# The command registry

A socutil endpoint hosts **named commands**, not executable paths. This document is the companion
to [TINY-PROTOCOL.md](TINY-PROTOCOL.md): the wire envelope, framing and status line are there;
here are the command names, the descriptor, the two binders and the optional `sys.help`
introspection pattern.

The implementation is `src/registry.zig` (descriptors, validation, both binders, dispatch,
`sys.help`), `src/serve.zig` (the v1 server and the development registry) and the Java client in
`java/`. The design contract is [plans/command-registry.md](plans/command-registry.md).

## 1. Command names

A command is a method name, never a filesystem path:

```text
^[A-Za-z][A-Za-z0-9-]*(\.[A-Za-z][A-Za-z0-9-]*)*$
```

- ASCII, case-sensitive, at most **64 bytes**.
- Letters, digits and `-`; **no underscores**, no `/`, no `\`, no spaces.
- No leading, trailing or consecutive dots.
- A name with no dot is in the daemon's default/global namespace. A dotted prefix is a namespace the
  daemon interprets; the protocol only carries the string.
- `sys` is reserved for framework introspection (`sys.help`). A daemon cannot register `sys` or
  `sys.*`; an unknown `sys.*` name is an error.

**No aliases.** The wire sees canonical names only. A daemon may alias internally, but a client never
infers or asks for an alias. Clients use the exact names returned by `sys.help`.

A script path is never a command name (TINY-PROTOCOL.md §3.3). A daemon that wants shebang support
provides a `run` method and takes the script path as its first argument.

## 2. The two call shapes

One request carries exactly one shape (TINY-PROTOCOL.md §3.2):

```json
{"v":1,"command":"scan","args":["--limit","10","."],"cwd":"/proj"}
{"v":1,"command":"scan","params":{"limit":10,"path":"."},"cwd":"/proj"}
```

`args` is the CLI shape used by `tiny`; `params` is the structured shape used by Java and a future
UI. Both binders come from the same descriptor and converge on one internal argument set:

- named parameters bind by `name`; `kind` only says how the parameter appears in argv;
- a `repeatable` parameter is `--tag a --tag b` in argv and `["a","b"]` in `params`;
- `variadic` is a positional that consumes all remaining argv elements (and is an array in
  `params`);
- a boolean flag is `--verbose` (means true), `--verbose=false`, or `true`/`false` in `params`;
- unknown names, missing required values and type mismatches are invalid params in both shapes;
- defaults come from the descriptor, so an omitted value means the same thing in either shape.

These rules are what make `params` an additive v1 alternative to `args`: there is no second
protocol, no schema round trip and no JSON quoting for `tiny`.

## 3. Descriptor schema

`sys.help --json` returns this envelope:

```json
{
  "schema": 1,
  "protocol": 1,
  "daemon": { "name": "fsmeta", "version": "0.3.13" },
  "commands": [
    {
      "name": "scan",
      "summary": "Scan a tree",
      "usage": "scan [--limit N] [path]",
      "params": [
        { "name": "path", "kind": "positional", "type": "string", "required": false },
        { "name": "limit", "kind": "flag", "type": "uint", "required": false, "default": 0 }
      ],
      "output": "text",
      "streaming": false,
      "mutating": true,
      "hidden": false,
      "deprecated": false
    }
  ]
}
```

| field         | type                   | always? | meaning                                                                 |
| ------------- | ---------------------- | ------- | ----------------------------------------------------------------------- |
| `name`        | string                 | yes     | command name, §1                                                        |
| `summary`     | string                 | yes     | one-line short description, no control characters                       |
| `usage`       | string                 | yes     | a short usage line, e.g. `scan [--limit N] [path]`                      |
| `description` | string                 | no      | longer help; additive, may grow later                                   |
| `params`      | array                  | yes     | parameter descriptors; may be empty                                     |
| `output`      | `text`/`json`/`binary` | yes     | what the command writes; not a MIME type                                |
| `streaming`   | boolean                | yes     | the daemon writes status `0` and streams; informational                 |
| `mutating`    | boolean                | yes     | informational for help/UI; **not** an authorization gate                |
| `hidden`      | boolean                | yes     | a daemon may omit it from `--names`/`--info`; not a security control    |
| `deprecated`  | boolean                | yes     | informational                                                           |

### 3.1 Parameter descriptor

```json
{"name":"tag","kind":"flag","type":"string","required":false,"repeatable":true,"summary":"a tag"}
```

| field        | type                | always?    | meaning                                                                     |
| ------------ | ------------------- | ---------- | --------------------------------------------------------------------------- |
| `name`       | string              | yes        | the binding name, unique within the command                                 |
| `kind`       | `positional`/`flag` | yes        | argv presentation only                                                      |
| `type`       | §3.2                | yes        | the value type                                                              |
| `required`   | boolean             | yes        | a missing value is invalid params                                           |
| `default`    | typed               | no         | applied when the value is omitted in either shape                           |
| `repeatable` | boolean             | no         | repeat the flag in argv, send an array in `params`                          |
| `variadic`   | boolean             | no         | the last positional consumes the rest of argv; an array in `params`         |
| `values`     | array of strings    | for `enum` | the allowed values                                                          |
| `summary`    | string              | no         | one line of parameter help; additive                                        |

Descriptor validation happens at registration: duplicate parameter names, a variadic that is not the
last positional, an optional positional followed by a required one, an `enum` without values, a
default of the wrong type or outside `values`, a reserved `sys.*` name, and a duplicate command are
all errors. A daemon fails at startup, not per request.

### 3.2 Types

The vocabulary is deliberately minimal:

| type     | argv                         | `params`                     |
| -------- | ---------------------------- | ---------------------------- |
| `string` | any UTF-8 string             | JSON string                  |
| `int`    | `-1`, `0`, `42`              | JSON integer                 |
| `uint`   | `0`, `42`                    | JSON integer, non-negative   |
| `bool`   | `--flag`, `--flag=false`     | JSON `true`/`false`          |
| `path`   | any UTF-8 string             | JSON string                  |
| `enum`   | one of the declared values   | JSON string, one of `values` |

Anything nested or binary belongs in stdin or a file path, not in a parameter. A new type is an
additive descriptor change, not a new wire shape.

### 3.3 Defaults and required values

A default is a typed value in the descriptor, so both shapes agree: an omitted `--limit` and an
omitted `"limit"` both mean the descriptor's default. A required parameter with no value is invalid
params in both shapes. A repeatable parameter's default is a single-element value; a repeatable
parameter with no default and no values is simply absent.

## 4. `sys.help`

A daemon is **not required** to implement introspection. When it does, it recognizes one command,
`sys.help`, with three output modes:

| invocation          | output                                                                 |
| ------------------- | ---------------------------------------------------------------------- |
| `sys.help --json`   | the descriptor envelope from §3, commands sorted by name               |
| `sys.help --names`  | one command name per LF-terminated line, sorted by name, no header     |
| `sys.help --info`   | one `name<TAB>summary` line per command, sorted by name                |
| `sys.help`          | the same as `--info`                                                   |

- At most one mode flag may be given. A second mode flag is an invalid-params response (the handler
  writes status `2` and its explanation to stdout).
- The command takes no positional argument.
- Hidden/experimental commands are the daemon's choice. The reference registry includes them in
  `--json` with their `hidden`/`deprecated` flags, and omits `hidden` commands from `--names` and
  `--info`.
- A daemon that does not implement `sys.help` answers unknown command; clients must degrade
  gracefully rather than assume introspection exists.
- `sys.help` is an ordinary command on the wire; there is no special handshake and no separate
  introspection connection.

Example:

```text
$ tiny --socket /run/app.sock sys.help
scan    Scan a tree
sys.help        Describe the commands this daemon serves
$ tiny --socket /run/app.sock sys.help --names
scan
sys.help
$ tiny --socket /run/app.sock sys.help --json
{"schema":1,"protocol":1,"daemon":{"name":"app","version":"1.0.0"},"commands":[...]}
```

`tiny` does not fetch `--json` for itself; it passes `sys.help` through like any other command. A
client that wants structured help (Java, a future UI, shell completion) parses `--json`.

## 5. Using the registry (Zig)

A daemon builds a `Registry`, registers descriptors and handlers, and starts the listener:

```zig
const socutil = @import("socutil");
const registry = socutil.registry;
const serve = socutil.serve;

fn scanHandler(context: *registry.Context) anyerror!i32 {
    const limit = context.uint("limit") orelse 0;
    const path = context.string("path") orelse ".";
    try context.print("scanning {s} (limit {d})\n", .{ path, limit });
    return 0;
}

var commands = try registry.Registry.init(gpa, "app", "1.0.0");
defer commands.deinit();
try commands.add(.{
    .name = "scan",
    .summary = "Scan a tree",
    .usage = "scan [--limit N] [path]",
    .params = &.{
        .{ .name = "path", .kind = .positional, .type = .path, .default = .{ .path = "." } },
        .{ .name = "limit", .kind = .flag, .type = .uint, .default = .{ .uint = 0 } },
    },
    .output = .text,
}, scanHandler);
try serve.run(io, gpa, "/run/app.sock", &commands);
```

A handler gets a `Context` with the bound parameters, the request's `cwd`, stdin and an output sink:

| item                                | meaning                                                              |
| ----------------------------------- | -------------------------------------------------------------------- |
| `ctx.string/int/uint/boolean(name)` | a bound scalar, or `null` when absent                                |
| `ctx.values(name)`                  | all values of a repeatable/variadic parameter                        |
| `ctx.value(name)`                   | the single value, when there is exactly one                          |
| `ctx.present(name)`                 | whether the parameter was bound (including a default)                |
| `ctx.stdin`                         | the bytes after the request line, as an `Io.Reader`                  |
| `ctx.write` / `ctx.print`           | stdout; a write failure is the disconnect signal                     |
| `ctx.flush`                         | flush a streaming command's output                                   |
| `ctx.resolvePath(path)`             | resolve a relative path against the authoritative `cwd`              |
| `ctx.envGet(name)`                  | opt-in access to the informational environment                       |
| `ctx.tty`                           | `?Tty` with `stdin`/`stdout`/`stderr` booleans; `null` when not reported |

The framework invokes the handler only after the request parsed, the command resolved and the shape
bound. A command-level failure is a positive status and diagnostics on the status line; a protocol
rejection is a bare errtext line (assumed status 1) and never calls the handler. A streaming command
(`streaming: true`) writes `0 \n` first and then its output; a buffered command writes its real
status and errtext, then its collected stdout, so a caller that needs the exit code should ask for
buffered.

`sys.help` is registered automatically by `Registry.init`; a daemon cannot override it.

## 6. `socutil serve`

`socutil serve <socket-path>` is the development/test daemon built from the library. It is not an
HTTP server and not a production service; it exists so the protocol is usable without writing a
daemon first. Its registry is:

| command    | what it does                                                   |
| ---------- | -------------------------------------------------------------- |
| `echo`     | copies stdin to stdout; streaming                              |
| `status`   | exits with `--code N` (or `0`)                                 |
| `sys.help` | the introspection command above                                |

```sh
socutil serve /tmp/socutil-dev.sock
tiny --socket /tmp/socutil-dev.sock sys.help --json
printf 'hello\n' | tiny --socket /tmp/socutil-dev.sock echo
tiny --socket /tmp/socutil-dev.sock status --code 7   # exits 7
```

The server prints `socutil serve: listening on unix:<path>` and loops until the process is
terminated. The socket is owner-only on POSIX; a stale socket file from an unclean exit makes the
next `serve` fail with an address-in-use error, which is deliberate — it does not delete a socket
another process may own.

## 7. Status and errors

The wire status is the v1 line (TINY-PROTOCOL.md §5):

- `0`: success;
- positive: the command's exit code;
- negative: `-signal`.

A protocol rejection has no code, so the client assumes `1`. There is no stderr: an unknown command
or invalid params writes a bare `<errtext>` line, and a command's own diagnostics are on its status
line (form A) while stdout stays exactly the command's stdout. A streaming command reports `0`; use a
buffered command when the exit code matters.

## 8. Security

Local auth is **same-uid only**: the socket is owner-only on POSIX and the server checks the peer
uid where the platform can report it. There is no per-method allowlist in v1. `mutating` and
`hidden` are informational flags for help and the UI, not gates; hiding a command is not a security
control.

Windows has a documented gap: no POSIX mode bits and no peer-credential query in this code, so the
containing directory's ACL is the boundary. A daemon that needs a cross-user boundary must use a
fronting proxy. `env` is never logged or echoed. HTTP exposure of the command registry is Step 2,
pattern-only, and no HTTP server exists for it in this step.

## 9. Tests and CI

- Zig unit tests: name grammar, descriptor validation, both binders (equivalence, defaults, errors),
  request parsing, `sys.help` modes and the status-line codec. `zig build test` runs them.
- Zig end-to-end: a test-only registry over a real `AF_UNIX` listener covering args/params
  equivalence, status/signal/empty, `sys.help`, malformed requests, stdin preservation and disconnect
  kill (`src/serve_test.zig`).
- Java: JUnit over an in-process fake `AF_UNIX` server (`java/src/test/java/hr/hrg/socutil/`), no Zig
  binary needed. CI runs `mvn -f java/pom.xml test` under JDK 25.
- Shared conformance: `conformance/command-registry/` has the fixed `socutil-fixture` registry, the
  expected `sys.help --json` envelope and `call`/`wire` vectors. `src/conformance_test.zig` runs the
  Zig side inside `zig build test`; the Java `ConformanceTest` runs the `call` cases against the
  same file. See [conformance/command-registry/README.md](conformance/command-registry/README.md).
