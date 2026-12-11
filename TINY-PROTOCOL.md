# tiny socket protocol — v1

**Status: implemented.** The client is `shell/cli_tiny.zig`; the server library is
`src/registry.zig` + `src/serve.zig`, and `socutil serve` is the development daemon built from it.
The Java v1 client is in `java/` ([REGISTRY.md](REGISTRY.md) covers the descriptor and `sys.help`).
The 0.1.2 line-per-argument mode is superseded and not coming back.

## 1. Scope

A socutil endpoint is a daemon hosting **named commands**, not a relay that runs an executable
path. `tiny` hands one call to that daemon over a Unix-domain socket. The request is a single
UTF-8 JSON line carrying the command name, its arguments in exactly one of two shapes, the
caller's working directory and, optionally, the environment. Every byte after that line is the
command's stdin. The reply is one `<exit> <errtext>` status line, then the command's stdout as raw
bytes.

The protocol exists so a daemon can run a command without the caller forking the daemon's binary,
while `tiny` still behaves like a normal program: its stdin is the command's stdin, its stdout is
the command's stdout, its stderr is its own, and it exits with the daemon's status. It is not a
general RPC protocol: there is no stderr channel, no frame, no explicit cancel and no
multiplexing in v1.

The descriptor is the single source of truth. One command is written once; the framework derives
the argv binder (`tiny`) and the named-params binder (Java, the browser UI) from the same
descriptor, so both apply the same defaults and reject the same unknown, missing and mistyped
values. [REGISTRY.md](REGISTRY.md) defines the descriptor and the optional `sys.help` pattern.

## 2. Transport

- One `SOCK_STREAM` connection over an `AF_UNIX` socket per request.
- No greeting and no handshake: the client sends first.
- The first byte of the connection is `{`; a server that multiplexes other protocols can classify
  on it.
- One request per connection. The server closes the connection when the response is complete.
- The endpoint is chosen by `--socket`/`--socket=PATH` or `TINY_SOCKET`; it is not part of the JSON.
- The socket is the authorization boundary: owner-only permissions and a same-uid peer check on
  POSIX. The Windows gap is documented in §10.

## 3. Request

### 3.1 Framing

```text
<one line of JSON>\n
<raw stdin bytes ...>
```

- The JSON object is UTF-8, contains no raw LF (JSON strings escape it), and is terminated by one
  LF (`0x0A`). No CRLF, no BOM, no leading whitespace requirement; a parser may accept leading
  spaces, but the first byte is expected to be `{`.
- The maximum preamble line is **1 MiB including the LF**. A server may reject a longer line; the
  client must not emit one.
- The LF is not part of the JSON. Every byte after it is stdin, unchanged and unframed.
- The client half-closes its write side at stdin EOF (`shutdown(SHUT_WR)`); it does not send a
  length or a sentinel.
- The server must read exactly one line. If it uses a buffered reader, bytes after the LF belong to
  stdin and must not be discarded by the line reader.

**UTF-8 is forced.** The preamble, and every string in it, MUST be valid UTF-8. A server rejects the
line before parsing if it is not; there is no lossy conversion, no WTF-8/CESU-8 and no base64
fallback in v1. `command`, every `args` element, `params` names and string values, `cwd`, and every
`env` name/value are subject to the same rule, and a decoded NUL is invalid. This is a deliberate
v1 restriction: `argv` is bytes on Unix, but this protocol only carries UTF-8 text. The response is
raw bytes and is not required to be UTF-8.

### 3.2 JSON object

```json
{"v":1,"command":"scan","args":["--limit","10","."],"cwd":"/home/me/proj","tty":{"stdin":true,"stdout":false,"stderr":true},"env":{"PATH":"/usr/bin"}}
```

| key       | type                                 | required | rules                                                                                  |
| --------- | ------------------------------------ | -------- | -------------------------------------------------------------------------------------- |
| `v`       | integer                              | yes      | protocol version; exactly `1`                                                          |
| `command` | string                               | yes      | the command name grammar below; no NUL; valid UTF-8                                    |
| `args`    | array of strings                     | one of   | the argv shape; may be empty; order and empty strings preserved; no NUL in any element |
| `params`  | object of name to value              | one of   | the named shape; values are string, number, boolean, or an array for a repeated param  |
| `cwd`     | string                               | yes      | absolute, non-empty; no NUL; valid UTF-8; authoritative for relative path parameters   |
| `tty`     | object or `null`                     | no       | client-reported stdio shape; see below; `null` and an absent key both mean “not reported” |
| `env`     | object of string to string           | no       | informational; names contain no `=` and no NUL; values contain no NUL; valid UTF-8     |

**Command names.** A command is a method name, never a filesystem path. The grammar is
`^[A-Za-z][A-Za-z0-9-]*(\.[A-Za-z][A-Za-z0-9-]*)*$`, maximum 64 bytes, ASCII, case-sensitive.
Letters, digits and hyphens are allowed; underscores, `/`, `\`, leading/trailing dots and
consecutive dots are not. A name with no dot belongs to the daemon's default/global namespace; the
daemon interprets a dotted prefix as its own namespace. `sys` is reserved for framework
introspection (`sys.help`); a daemon cannot define `sys.*`. Unknown `sys.*` names are an error.

**No aliases.** The wire only sees canonical names. A daemon may alias internally if it pleases,
but a client never infers or asks for an alias, and `tiny` passes the name through unchanged.
Clients use the exact names returned by `sys.help --json` (or `--names`/`--info`).

**Exactly one call shape.** A request carries `args` or `params`, never both and never neither. A
request with both or with neither is an invalid-params error. Both shapes bind against the same
descriptor:

- named params bind by `name`; `kind` (`positional`/`flag`) only describes the argv presentation;
- a repeatable parameter is repeated in argv (`--tag a --tag b`) and an array in `params`;
- a boolean flag is `--verbose` in argv and `true`/`false` in `params`;
- unknown names, missing required values and type mismatches are invalid-params errors in both
  shapes;
- defaults come from the descriptor, so an omitted value means the same thing in both shapes.

`tiny` only ever sends `args`; `params` exists for structured clients that should not have to
emulate shell quoting. Anything a command takes must still be expressible as argv: a nested object
or an arbitrary binary argument belongs in stdin or a file path, not in a parameter.

**`cwd` and `env`.** `cwd` is authoritative: relative path parameters resolve against it, and the
server may reject a `cwd` that is not absolute. `env` is informational and ignored unless a command
opts in; it is never logged, echoed in an error, or required. `--no-env` omits the key. A `PWD` in
`env` is not authoritative over `cwd`.

**`tty`.** The object has exactly three booleans, `stdin`, `stdout` and `stderr`; `true` means the
client's stream of that name is a terminal (for the browser's terminal emulator, a terminal-like
surface). It is the only way a daemon can know whether the caller can render ANSI or supply raw
keys: the daemon's own stdio is the socket. `tiny` sends the object with the `isatty` result of its
own descriptors 0, 1 and 2. A client that cannot determine the shape sends `"tty": null` or omits
the key; the server then reports `null` to the handler, never “all pipes”. A present object with a
missing, extra or non-boolean member is an invalid request. Like `env`, `tty` is informational and
must not be used as an authorization decision.

**Unknown keys are ignored**, so a v1 server can receive a future additive field without failing.
A duplicate JSON key is invalid at any level. All strings must be valid UTF-8, and a decoded NUL is
invalid in `command`, `args`, `params` names/strings, `cwd` or `env`.

Minimal request schema (the two shapes are an exclusive choice, which JSON Schema cannot express
directly; the prose above is authoritative):

```json
{
  "type": "object",
  "required": ["v", "command", "cwd"],
  "properties": {
    "v": { "const": 1 },
    "command": { "type": "string", "minLength": 1, "maxLength": 64 },
    "args": { "type": "array", "items": { "type": "string" } },
    "params": { "type": "object" },
    "cwd": { "type": "string", "minLength": 1 },
    "tty": {
      "type": ["object", "null"],
      "properties": {
        "stdin": { "type": "boolean" },
        "stdout": { "type": "boolean" },
        "stderr": { "type": "boolean" }
      },
      "required": ["stdin", "stdout", "stderr"],
      "additionalProperties": false
    },
    "env": { "type": "object", "additionalProperties": { "type": "string" } }
  },
  "additionalProperties": true
}
```

### 3.3 Examples

A call with argv, which is what `tiny --socket /run/app.sock scan --limit 10 .` sends:

```json
{"v":1,"command":"scan","args":["--limit","10","."],"cwd":"/home/me/proj","tty":{"stdin":true,"stdout":true,"stderr":true},"env":{"PATH":"/usr/bin","HOME":"/home/me"}}
```

The same call with named params, as a structured client may send it:

```json
{"v":1,"command":"scan","params":{"limit":10,"path":"."},"cwd":"/home/me/proj"}
```

Introspection is an ordinary command:

```json
{"v":1,"command":"sys.help","args":["--json"],"cwd":"/home/me/proj"}
```

With no dot, `scan` is in the daemon's default namespace; `fsmeta.match` would ask the daemon how
to interpret its `fsmeta` namespace. Neither is a path and neither consults `PATH`.

A script is **an argument, not a command name** (§11 of the plan). A daemon that wants shebang
support provides a `run` command:

```sh
#!/path/to/tiny --socket=/run/app.sock run
```

and `run /home/me/bin/report.sh --since 1h` reaches the daemon as:

```json
{"v":1,"command":"run","args":["/home/me/bin/report.sh","--since","1h"],"cwd":"/home/me/proj","env":{"PATH":"/usr/bin"}}
```

Arguments containing a newline, a quote or an empty string are ordinary JSON strings; the newline
is escaped, so the preamble remains one line:

```json
{"v":1,"command":"run","args":["a\nb","","quote\"x"],"cwd":"/tmp"}
```

`--no-env` omits `env`; a client that includes it sends the object shown above.

## 4. Input

- Every byte after the preamble's LF is stdin. It is not JSON, not framed, and may be empty or may
  contain LF, NUL or arbitrary binary data.
- The client writes it after the preamble, then half-closes at stdin EOF. The server may read all of
  it, read part of it, or ignore it.
- A server that ignores input should close its read side or drain and discard it; otherwise a client
  with a large stdin can block on backpressure.
- A server that responds before reading all input is allowed; the protocol is full-duplex.

## 5. Response

Every response is one **status line**, then the command's stdout as raw bytes:

```text
<status line>\n
<raw stdout bytes ...>
```

The status line is exactly one LF-terminated line of UTF-8 text, with no embedded LF or CR. It has
two accepted forms:

- **A. `<exit> <errtext>`**: the first token before the first space is a signed decimal `int32`;
  `errtext` is everything after that first space (it may be empty, and internal spaces are preserved).
- **B. `<errtext>`**: the first token is not a signed decimal int; the whole line is `errtext` and the
  assumed exit value is `1`.

First-token parsing is strict: an optional leading `-`, then one or more digits. No `+`, no
whitespace and no other characters. If it parses as an `int32`, it is the exit value; otherwise the
status is `1` and the entire line is `errtext`.

- A numeric line may have an empty `errtext`: `0 \n`, `7 \n`, `-11 \n`. A numeric token with no space
  at all (`0\n`) is also valid, with empty `errtext`.
- The line ends at the first LF. Every byte after that LF is raw stdout, unchanged.
- A completely empty response — the connection closes with no bytes before the line is complete —
  means exit `1` with no `errtext`. A well-behaved daemon always writes a line, even for empty output;
  no response at all is a failure.
- No LF before close: the bytes read so far are the status line, parsed by the same rules. They are
  not consumed as stdout.
- `0` is success; a positive value is the exit code; a negative value is `-signal` (`-11` is SIGSEGV,
  `-9` is SIGKILL).
- `errtext` is the daemon's diagnostic text. `tiny` writes it to stderr (adding a final LF when it is
  non-empty) and never to stdout. The Java client exposes it as `CallResult.errorText()`.
- There is **no separate stderr channel**: the line is the only diagnostic channel, and stdout after
  the line is the command's stdout only.
- No frames and no trailer. The connection close is the end of the response.

**Streaming is not a client concern.** A client reads the status line and then copies bytes until
EOF. The daemon decides per command: a buffered command can report its real status before its output,
while a streaming command writes `0 \n` first and streams. A streaming command that fails after the
line cannot change it; that is the price of not buffering. `streaming` in the descriptor is help for a
UI, not a wire flag.

**Lifetime.** A command runs until it returns or the client closes the connection. There is no
explicit cancel and no maximum lifetime in v1: closing is the only stop. A full-duplex connection
means output can stream while stdin is still open. On disconnect the daemon terminates the child or
worker and releases its resources; there is no orphan/detach mode. The reference server implements
this cooperatively: a failed write sets the context's `canceled` flag and fails the output sink,
and a handler that reads stdin sees EOF. A handler that neither reads nor writes cannot be
interrupted by the framework; closing the connection still ends its process when it returns.

Response cases:

| Case                      | status line, then bytes                              |
| ------------------------- | ---------------------------------------------------- |
| success with output       | `0 \n`, then stdout                                  |
| command failure           | positive exit code and diagnostics, then stdout      |
| killed by signal          | `-signum \n`, then output                            |
| success with no output    | `0 \n` and no bytes                                  |
| streaming / direct output | `0 \n`, then the stream                              |
| protocol rejection        | `<errtext>\n` (assumed exit 1), no stdout            |
| no response at all        | client failure, exit 1                               |

## 6. Client behavior

1. Build the preamble from `command`, `args`, the process cwd and, unless `--no-env` is given, the
   process environment. Validate the command against the name grammar before connecting; a path or
   an underscore is a usage error, not a server error.
2. Connect to `--socket`/`TINY_SOCKET`.
3. Write the preamble and its LF; flush it before relaying stdin.
4. Relay stdin to the socket and the response to stdout, both directions at once (`poll`), until the
   socket closes. At stdin EOF, `shutdown(SHUT_WR)` and continue reading the response. The status
   line is parsed incrementally while stdin is still being sent; its `errtext` goes to stderr, and
   only bytes after the line's LF go to stdout.
5. Exit with the daemon's status: a positive status passes through; a negative status becomes
   `128 + signal` (139 for SIGSEGV) because a POSIX exit code is 0–255. A completely empty response
   is `1`; a status line without an LF is still parsed as the line; an oversized status line exits
   `1` with what could be written to stderr. On connect/write/read failure, exit 1. On usage or an
   invalid preamble (invalid UTF-8, NUL, an oversized field, an invalid command name), exit 2. With
   `-t`, exit 124 when idle for the given time.

`tiny` does not parse JSON params or fetch `sys.help --json`; it remains argv-only. It does not
interpret the bytes after the status line: they are relayed to stdout unchanged.

**`--relay` is raw.** `tiny --relay <socket>` and the bare `tiny <socket>` form are the original
byte pump. They speak no command protocol, send no JSON line and do not parse a status line. The same
is true of `socutil-cli`: it is a raw relay for arbitrary sockets, not a protocol client.

## 7. Server behavior

1. Accept one connection. If the platform can report peer credentials, refuse a peer that is not the
   serving user; the socket is narrowed to owner-only before the first accept.
2. Read exactly one line up to the first LF; preserve any bytes already read after it as stdin.
3. Parse the line as JSON and validate the envelope, limits, command grammar and exactly-one-shape
   rule. A request that fails validation gets a bare `<errtext>` line (sanitized to one line) and the
   connection closes; there is no status code in that form, so the client assumes 1.
4. Resolve the command in the registry and bind the received shape against its descriptor. An
   unknown command or invalid params is the same bare `<errtext>` line; the handler is not called.
5. Run the handler. A buffered command's output is collected, then `<status> <errtext>` and the bytes
   are written. A buffered handler failure writes its positive status and sanitized diagnostics on
   the status line, then its stdout (diagnostics are never appended to stdout). A streaming command
   writes `0 \n` and then streams.
6. Sanitize `errtext`: replace LF, CR and NUL with spaces; the status line must stay one line.
7. Flush, close, and stop the handler if the client disconnected. Do not read a second request from
   the same connection.
8. Do not log the preamble at info level: `env` can contain secrets and `args` can contain paths.
   Never echo `env` in an error.

A malformed or oversized request fails closed; there is no fallback to a partial call.

## 8. Status and errors

- The status line is the whole status mechanism. `0` success, positive exit code, negative `-signal`.
- A well-behaved daemon always writes the line, even for an empty result. A completely empty response
  is a client failure (exit 1), not success.
- A protocol rejection is a bare `<errtext>` line; the client assumes exit 1. A command that runs and
  fails writes its own positive exit code and diagnostics on form A.
- `tiny` writes `errtext` to stderr. There is no stderr channel in the protocol; a daemon's
  diagnostics belong in the status line or its log.
- A streaming command reports `0`; a caller that needs the real code asks for a buffered command.
- Timeouts are positive (`124` in `tiny`); there is no explicit cancel.

## 9. Limits

| item                             | limit                     | enforced by                       |
| -------------------------------- | ------------------------- | --------------------------------- |
| preamble line                    | 1 MiB including LF        | server; client must not emit more |
| response status line             | 1 MiB including LF        | client; server keeps it short     |
| `command` name                   | 64 bytes                  | client and server                 |
| `args` count                     | 4096                      | server                            |
| `params` entries                 | 4096                      | server                            |
| `env` entries (if `env` present) | 4096                      | server                            |
| any one string                   | 1 MiB                     | server                            |
| total request                    | bounded by the line limit | server                            |

A request over a limit is an error response, not a truncated parse.

## 10. Security

- The socket is the authorization boundary: owner-only permissions and a same-uid peer check on
  POSIX. There is no per-method allowlist in v1; every registered command is callable by the socket
  owner. `mutating` and `hidden` are informational flags for help and the UI, not authorization
  gates.
- **Windows has a documented gap:** there are no POSIX mode bits and no `SO_PEERCRED` equivalent for
  an `AF_UNIX` socket that this code uses. The containing directory's ACL is then the boundary, and
  a daemon that needs a cross-user boundary must use a fronting proxy. Do not read this as a silent
  pass.
- `command`, `args`, `params`, `cwd` and, when present, `env` are untrusted input to the server. The
  server validates paths and arguments; it does not assume `cwd` exists, is a directory, or is the
  caller's real cwd.
- `env`, when present, can contain secrets. Do not log it, echo it, or include it in error responses.
- No shell. A handler that execs uses an explicit argv and its own path policy; that is not visible
  to the protocol.
- A malformed or oversized preamble fails closed; one request per connection; no fallback to a
  partial call.
- HTTP is not a boundary in Step 1: there is no HTTP server for the command registry. A browser must
  not be able to invoke methods until that pattern is designed (Step 2).

## 11. Versioning

- `v` is required and currently `1`. Additive optional keys are allowed; a v1 server ignores unknown
  keys.
- The v1 response shape changed in place twice: first to a 4-byte status prefix, then to the one-line
  `<exit> <errtext>` status. `tiny` is migrated with each change; there is no compatibility mode and
  no v2.
- A change to a required key's meaning, the framing, or the response shape is a new `v`. A future
  control channel (TUI resize) or a separate stderr channel would be new work, not a field in this
  response.
- A server that does not support the client's `v` writes a bare `<errtext>` line (assumed status 1)
  and closes.
- `sys.help --json` carries its own `schema` and `protocol` numbers; additive descriptor fields are
  allowed.

## 12. Implementation notes

- `tiny` needs a streaming JSON string encoder, not a full JSON library: write `{"v":1,"command":"..."` and each
  string with `"`/`\`/control-character escaping. It can use a small output buffer and no allocator.
- The preamble must be written before stdin is relayed; the server's first read must not consume
  stdin bytes.
- `cwd` comes from the process working directory; `env`, when included, from the process environment.
- A server must use a line reader that returns the remainder after the LF, or read byte-by-byte for
  the preamble. A buffered reader that discards the remainder corrupts stdin. The reference reader
  is one `Io.Reader` per connection whose buffer is reused as stdin after the line is consumed.
- A client must read the response line incrementally too: `tiny` keeps only an int32-sized token
  buffer, writes `errtext` straight to stderr, and sends every byte after the LF to stdout. The
  reference server sanitizes the line (LF, CR, NUL to spaces) and writes `<status> ` even for an
  empty `errtext`.
- A handler writes stdout through the framework's output sink; a failed write marks the call
  canceled. This is the cooperative form of "kill on disconnect".
- `socutil serve <socket>` is the development daemon: the library's `AF_UNIX` listener, no HTTP, and
  a minimal built-in registry (`echo`, `status`, `sys.help`). It is for development and tests, not a
  general service; a real daemon builds its own registry and calls the same library.
- The Java client (`java/`, `hr.hrg.socutil`) is client-only, has no runtime dependencies, opens
  `SocketChannel.open(StandardProtocolFamily.UNIX)`, decodes the status line into
  `CallResult.status()`/`errorText()`, and exposes the signal behind a negative status.
- The same socket also accepts the binary terminal protocol when the first byte is `0x01` (`HELLO`), while `{` keeps
  the JSON v1 path above unchanged. It carries HELLO/STDIN/STDOUT/RESIZE/CANCEL/EXIT frames for `socutil-tui` and the
  browser TUI; see [control-tui.md](plans/control-tui.md). A pure JSON client never sends that first byte.

## 13. Decisions and open questions

**Decided for v1:** both `args` and `params`, exactly one per request; dot-separated command names
with `sys` reserved and no aliases; the one-line `<exit> <errtext>` response with negative `-signal`;
no separate stderr, no explicit cancel and no maximum lifetime; kill on disconnect; `cwd`
authoritative and `env` opt-in; same-uid only; `sys.help` with `--json`/`--names`/`--info`; `tiny`
migrated to the status line in place.

Open (not blocking Step 1):

- Is 1 MiB the right preamble ceiling, and 4096 the right args/params/env ceiling?
- A control/TUI channel (resize) is later work; closing the connection stays the only stop.
- HTTP exposure of a command socket is Step 2, pattern-only for now.
- The shared conformance fixture and vectors live in `conformance/command-registry/`; a new protocol
  version starts a new `vectors-vN.json`, and a case changes only when this document changes.
