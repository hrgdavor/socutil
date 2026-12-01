# Archive: command registry — Step 1

**Status: archived 2026-12-01.** This is the full decision and implementation record for Step 1: the v1 command
registry, the status-line response, the Zig server, the migrated `tiny`, the Java client and the conformance
fixture, released as **0.3.0**. The active plan for remaining work is
[../command-registry.md](../command-registry.md). The later Step 2/3 and backlog sections are kept for historical
context; the active plan supersedes them.

**Historical status (2026-11-30):** Step 1 implemented with the status-line response and conformance fixture. This
document proposed that a socutil endpoint is a daemon hosting **named commands (methods)**, each with its own help and
parameters, rather than a relay that runs an executable path. It is the design contract for a Zig server library, a
Java client library, and daemons that embed either. Step 1 — the protocol spec, the Zig registry/server, `tiny`, and
the Java client — is implemented in `src/registry.zig`, `src/serve.zig`, `shell/cli_tiny.zig` and `java/`.

The current state is in [README.md](../../README.md) and [TINY-PROTOCOL.md](../../TINY-PROTOCOL.md). The short version: the
v1 command protocol has a Zig server library and a development daemon (`socutil serve`), a migrated `tiny`, a Java
client, and a shared conformance fixture/vector suite under `conformance/command-registry/`. The existing HTTP UI
remains a raw relay; no HTTP endpoint invokes commands yet.

## 0. Decisions

The table is the decision record. Each question is expanded below with its options, recommendation and chosen
decision. Step 1 decisions are closed; Q14’s fixture details and the Step 2 HTTP patterns remain deferred.

| ID  | Question                                                               | Recommendation                                    | Decision              |
| --- | ---------------------------------------------------------------------- | ------------------------------------------------- | --------------------- |
| Q1  | Call shape: argv only, named JSON params, or both                      | both shapes; exactly one per request              | decided               |
| Q2  | Command names: dot-separated, no path; bare = default namespace        | dotted identifiers; `sys.` reserved               | decided: grammar      |
| Q3  | Introspection: `sys.help` output modes; optional for daemons           | `--json`, `--names`, `--info`; default info       | decided: pattern      |
| Q4  | Command descriptor schema: custom minimal or JSON Schema               | minimal types; full descriptor                    | decided               |
| Q5  | Errors and exit status: v1 status line, no separate stderr             | exit+errtext or bare errtext; assumed 1           | decided               |
| Q6  | Response scope: status, separate stderr, control, multiplexing         | status only; no separate stderr/control           | decided               |
| Q7  | Streaming methods: lifetime, cancellation, concurrency                 | kill on disconnect; no cancel; no max             | decided               |
| Q8  | `cwd` and `env` authority and defaults                                 | cwd authoritative; env opt-in per method          | decided               |
| Q9  | Authorization: peer checks, per-method ACL; HTTP exposure is Step 2    | same-uid only; HTTP Step 2                        | decided: same-uid     |
| Q10 | Ownership: socutil serve mode; Java core server scope                  | dev serve; Java server separate module            | decided               |
| Q11 | Scripts and shebang compatibility                                      | daemon-provided `run` method                      | decided: run method   |
| Q12 | HTTP config/UI: Step 2 pattern, not Step 1 implementation              | Step 2 pattern; own plan; no impl yet             | decided: step 2       |
| Q13 | Versioning: change v1 in place or add a new `v`                        | v1 in place; migrate `tiny`                       | decided               |
| Q14 | Conformance fixture and shared vectors                                 | socutil-owned; Java fake server                   | implemented           |
| Q15 | Java artifact location, coordinates and versioning                     | `hr.hrg.socutil`, versioned with Zig              | decided: this repo    |
| Q16 | `tiny` migration: parse the status line and exit with it               | yes; tiny exits with the daemon status            | decided               |
| Q17 | Response status line: exit+errtext, bare errtext, empty=1              | `<exit> <errtext>` / `<errtext>`; negative signal | decided               |
| Q18 | HTTP relay and the status line: per-socket flag (Step 2 pattern)       | per-socket protocol/raw flag                      | decided: step 2       |

### Q1. Call shape — decided: both shapes

The protocol accepts both shapes. A single request carries exactly one of them:

- **`args` — the argv shape.** The CLI form: `tiny` forwards the first positional as `command` and the rest verbatim
  as `args`; the daemon parses them against the command descriptor. No schema round trip, no JSON quoting.
- **`params` — the named shape.** A JSON object of named values, bound by the same descriptor. This is for Java, the
  browser UI, generated forms, and any client that prefers names and types over shell-like flags.

Under that rule, a request with both or with neither is an invalid-params error. The descriptor is the single source
of truth: one handler is written once, and the framework derives an argv binder and a named-params binder from it.
Both binders produce the same parsed argument set, apply the same defaults, and reject the same missing or unknown
values. The same call in both shapes:

```json
{"v":1,"command":"scan","args":["--limit","10","."],"cwd":"/proj"}
{"v":1,"command":"scan","params":{"limit":10,"path":"."},"cwd":"/proj"}
```

Binding rules to pin down:

- named params bind by `name`; `kind` (positional/flag) describes the argv presentation only;
- a repeatable param is repeated in argv (`--tag a --tag b`) and an array in `params`;
- a boolean flag is `--verbose` in argv and `true`/`false` in `params`;
- unknown names, missing required values and type mismatches are invalid-params errors in both shapes;
- defaults come from the descriptor, so an omitted value means the same thing in both shapes.

**Version placement.** `params` is an additive **v1** alternative to `args`: there is no separate version to put it
in, and `tiny` never sends it, so one request schema covers both clients. The only open part is whether to keep it in
v1 at all; a strict minimal v1 would accept argv alone.

**Why both.** `tiny` exists to be the freakishly fast, dependency-free CLI for any daemon: an app should not have to
ship its own CLI executable to be usable from a shell. That makes argv a first-class, permanent shape, and it makes
every command required to be callable as a CLI. Named params exist for clients that cannot or should not build argv —
Java, the web UI, generated forms — without forcing those clients to emulate shell quoting.

Consequences:

- `tiny` stays argv-only. It does not fetch `sys.help --json`, parse JSON params, or grow a `--params` quoting surface.
- `sys.help` must be good enough to be the CLI's help; `sys.help --json` is for machines.
- `tiny` migrates to the v1 status-line response: one JSON line, then raw stdin; the response is a status line
  (`<exit> <errtext>` or bare `<errtext>`), then raw stdout. It writes `errtext` to stderr and exits with the daemon's
  status (Q16/Q17).
- This constrains parameter types: anything a command takes must be expressible as argv. A nested object or an
  arbitrary binary argument belongs in stdin or in a file path, not in a parameter.
- Shell completion or man pages, if wanted, are generated from `sys.help --json` by separate tooling; they are not `tiny`
  features.

**Decision (2026-11-30):** both shapes are in v1; `tiny` remains argv-only and parses the v1 status line.
**Exactly one shape per request** is confirmed: a request with both `args` and `params` is invalid.

### Q2. Command names — decided: dot-separated, no path

A command name is a dot-separated identifier. There are no filesystem paths and no path separators: a command is never
resolved as a file, a `PATH` entry or a relative path. With no dot, the name belongs to the daemon's **default/global
namespace**; with one or more dots, the daemon interprets the prefix as its own namespace. The protocol only carries
the string and does not know namespaces as objects.

Grammar: `^[A-Za-z][A-Za-z0-9-]*(\.[A-Za-z][A-Za-z0-9-]*)*$`, maximum 64 bytes, case-sensitive, ASCII. Lowercase and
uppercase letters, digits and hyphens are allowed; underscores are not. No leading, trailing or consecutive dots.
`sys` is reserved for framework introspection (`sys.help`); a daemon cannot define `sys.*`.

**There are no aliases in the spec.** A daemon may alias internally if it pleases, but the wire only sees the canonical
names it exposes; a client never infers or asks for an alias. Clients use the exact names returned by
`sys.help --json`; `tiny` passes the name through unchanged.

**Hidden and experimental names are the daemon's choice.** The recommendation is to omit them from `sys.help --json`
(and from `--names`/`--info`), but a daemon that implements `sys.help` decides. If it includes them, the descriptor's
`hidden`/`deprecated` flags tell a client what they are.

**Decision:** decided — dot-separated names, no paths, no dots = default/global namespace; letters, digits and
hyphens, max 64; `sys` reserved; no aliases in the spec; hidden/experimental inclusion is the daemon's choice
(recommended to omit).

### Q3. Introspection — decided: optional `sys.help` pattern

A daemon is **not required** to implement introspection. When it does, it recognizes one command, `sys.help`, with
three output modes:

- `sys.help --json` — the descriptive, machine-readable list: the descriptor object in Q4 (names, summaries, params,
  flags), encoded as JSON, with commands sorted by name.
- `sys.help --names` — one command name per LF-terminated line, no header, no blank lines, sorted by name.
- `sys.help --info` — one command per LF-terminated line as `name<TAB>summary`, sorted by name; `summary` is the
  single-line short description.

No output flag defaults to `--info`. At most one mode flag is allowed; a conflicting or unknown flag is an
invalid-params error. The command takes no positional argument; per-command detail comes from `--json`. The daemon
decides whether hidden/experimental commands appear; omitting them from `--names`/`--info` is recommended. When
`--json` includes them, it carries the `hidden`/`deprecated` flags so a client can filter.

The pattern is recognizable: a client that sees `sys.help` succeed can rely on these three modes; a daemon that does
not implement it answers unknown method, and clients must degrade gracefully. The framework may provide `sys.help` for
free, but a hand-written daemon can omit it.

**Decision:** decided — optional `sys.help` pattern with `--json`, `--names`, `--info`; default `--info`.

### Q4. Descriptor schema

Proposed minimal shape, returned by `sys.help --json`:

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

**Decision:** minimal types and the full descriptor. `type` is one of `string`, `int`, `uint`, `bool`, `path` or
`enum` (with a `values` list for `enum`). `output` is `text`, `json` or `binary` — not a MIME type. Every command
carries `name`, `summary`, `usage`, `params`, `output`, `streaming`, `mutating`, `hidden` and `deprecated`; an
optional `description` and examples may be added later. `kind` is the argv presentation (`positional` or `flag`);
named params bind by `name`; a repeatable param uses `repeatable: true`, and a variadic positional uses
`variadic: true`. The private format is used instead of JSON Schema, and new fields are additive.

### Q5. Errors and exit status — decided: v1 status line

The v1 response starts with one status line, then raw stdout (Q17):

- **A.** `<exit> <errtext>` when the first token is a signed decimal int32.
- **B.** `<errtext>` when it is not; the assumed exit is `1`.
- `0` is success, a positive value is the exit code, a negative value is `-signal`.
- `errtext` is the diagnostic text; `tiny` writes it to stderr, never stdout.
- A protocol rejection uses form B and is therefore exit 1.
- A completely empty response is exit 1, not success.
- There is no separate stderr channel; diagnostics travel on the status line or to the daemon log.

No frames and no trailer. A client that parses the line (`tiny`, Java, the web UI) can distinguish success from
failure; a raw relay cannot.

**Decision:** decided — one status line, exit+errtext or bare errtext; no separate stderr.

### Q6. Response scope — decided: status only

The v1 response carries the exit status and stdout. It does not carry separate stderr, control messages, or
multiplexing. Those are out of scope until a client needs them; adding them would need a channel and a new design, not
a field in this response.

**Decision:** decided — status only; no stderr, control, or multiplexing.

### Q7. Streaming and lifetime — decided

Long-running methods (`watch`, `subscribe`, a TUI session) need a defined lifetime. Proposed: a method runs until it
returns or the client closes; while connected the connection is full-duplex, so output can stream while input is
still open. **There is no explicit cancel:** closing the connection is the only way to stop a command.

**Streaming is not a client concern.** A client reads the status line and then copies bytes until EOF; it does not
care whether the daemon buffered or streamed. The daemon decides per command whether it can supply the real status
(buffer) or writes `0 ` first and streams (direct output). No protocol-level streaming flag is required; a descriptor
flag may exist for help or the UI.

**Disconnect is decided: kill.** When the client closes the connection, the daemon terminates the child or worker and
releases its resources; there is no orphan/detach mode in v1. **There is no explicit cancel channel**; closing is the
only stop.

**Implementation note (Step 1):** the reference server implements this cooperatively. A failed output write sets
`canceled` and fails the output sink; a handler reading stdin sees EOF. A handler that neither reads nor writes cannot
be interrupted by the framework — the connection ends when it returns. A process/thread-cancel watcher would be a
later enhancement, not part of this step.

**No maximum lifetime yet.** A command runs until it returns or the connection closes. A lifetime limit can be added
later as a command parameter or daemon policy; it is not part of the v1 protocol. v1 is one call per connection, so
there is no shared-connection case to design before multiplexing.

**Decision:** decided — kill on disconnect, no explicit cancel, no maximum lifetime; sharing is deferred.

### Q8. `cwd` and `env`

v1 declares `cwd` authoritative and `env` optional. With methods, both become context rather than program resolution.

Proposed: relative path parameters resolve against `cwd`; the server may reject a `cwd` that does not exist or is not
a directory; `env` is informational and ignored unless a method declares that it uses it; `env` is never logged and
never echoed in errors. `tiny --no-env` stays the way to omit it.

**Decision:** decided — `cwd` is authoritative for relative path parameters; `env` is opt-in per method and never
logged. A daemon may require a clean environment; omitting `cwd` is deferred to a later version.

### Q9. Authorization — local now, HTTP in Step 2

**Step 1 is local only.** The socket is the boundary: owner-only mode and a same-uid peer check on POSIX, with the
documented gap on Windows. **The rule is same-uid only:** any command in the registry is callable by the socket owner.
There is no per-method allowlist in Step 1; `mutating`/`privileged` are informational flags for help and the UI, not
an authorization gate.

**HTTP is not implemented in Step 1.** The HTTP exposure pattern belongs to Step 2 (Q12): relay-only, a read-only
method subset, or a token plus an Origin check. There is no HTTP server for the command registry yet; the existing
socutil HTTP UI is unchanged, and the Java core will not have one. The browser-as-RCE risk is recorded for that step,
not solved now.

**Decision:** decided — same-uid only in Step 1; no per-method allowlist; HTTP deferred to Step 2.

### Q10. Ownership and implementation

**Decision:** the daemon owns its socket and registry. The `socutil` binary gets a **dev/test `serve` mode** built
from the library (a fixture/development daemon; no HTTP). The Java core is client-only and has **no HTTP server** (not
planned); a Unix-socket command server, if one is ever built, is a **separate module/artifact**, not part of the core.
The protocol is specified independently of either implementation, and socutil does not take over an existing daemon's
socket — fs-meta keeps `<root>/.fs-meta/socket` and its peer checks.

### Q11. Scripts and shebang

With command names having no path (Q2), a shebang that sends a script path as the command no longer maps. Options:

- a daemon-provided `run` method whose first argument is the script path, with its own policy;
- a small wrapper script that calls `tiny ... run <script> ...`;
- drop the shebang recipe from the docs.

Recommendation: `run` method for daemons that need it; the protocol never treats a path as a command name. The
shebang becomes `#!/path/to/tiny --socket=/run/daemon.sock run`.

**Decision:** decided — use a daemon-provided `run` method; a script path is an argument, never a command name.

### Q12. HTTP and configuration — decided: Step 2 pattern only

**Decision (2026-11-30):** HTTP is **Step 2**, and Step 2 defines patterns only — Step 1 adds no HTTP implementation
for the command registry, and the existing socutil HTTP UI stays unchanged. The Java core will not have an HTTP
server at all (not planned). socutil's registry-facing HTTP server is deferred; its config/URL/relay design gets its
own plan.

Step 2 patterns to define: static roots, socket directories, per-socket URL, the protocol/raw flag (Q18), whether the
UI may call methods or only relay (Q9), and auth exposure. Implementation follows separately.

Open details for that plan: config format and schema; path-based URL mounts versus query parameters; per-socket schema
caching; static-root precedence.

### Q13. Versioning — decided: change v1 in place

`TINY-PROTOCOL.md` §11 says a change to a required key's meaning is a new `v`. This plan changes both the method
meaning and the response shape, and it deliberately does not add a new version: there is one user, `tiny` is migrated
with the daemon, and no compatibility layer is carried. `v` stays `1`; the field remains for a future change that
actually needs a second version.

**Decision:** decided — v1 in place, migrate `tiny`, no v2.

### Q14. Conformance and tests — fixture implemented

**Decided:** socutil-owned JSON vectors, run by both Zig and Java. The Java default test uses a **fake server**; the
`socutil-fixture` daemon is available for optional external integration but is not spawned by the default Java test.

**Implemented (2026-11-30):** the conformance fixture and suite. `socutil-fixture` is a test-only executable from
`src/fixture.zig` with a compiled-in deterministic registry. `src/conformance_test.zig` runs all 30 vectors against
that registry in-process; the Java `ConformanceTest` runs the 16 call vectors against a fake server; wire cases are
server-side and run by Zig. The fixture is installed by `zig build` but is not copied into release archives.

**Layout:**

- `src/fixture.zig` — the `socutil-fixture` executable and its compiled-in registry.
- `src/conformance_test.zig` — the Zig runner, imported from `src/lib.zig`’s test block.
- `conformance/command-registry/vectors-v1.json` — 30 cases: 16 call, 14 wire.
- `conformance/command-registry/fixture-v1.json` — the expected `sys.help --json` envelope, compared semantically.
- `conformance/command-registry/README.md` — fixture commands, vector format, how to run, and the rule that expected
  bytes are authored from the spec, never regenerated from an implementation to make a test pass.
- `java/src/test/java/hr/hrg/socutil/ConformanceTest.java` — the Java runner for the 16 call cases.

**Case shape.** Semantic cases name a fixture command and the shape used, so the runner builds the request:

```json
{
  "name": "echo/stdin",
  "kind": "call",
  "method": "echo",
  "shape": "args",
  "args": [],
  "cwd": "<ROOT>",
  "stdin_b64": "...",
  "expect": { "status": 0, "stdout_b64": "..." }
}
```

Wire cases carry exact bytes for framing and rejection:

```json
{
  "name": "preamble/missing-lf",
  "kind": "wire",
  "request_b64": "...",
  "expect": { "status": 2, "stdout_b64": "...", "close": true }
}
```

`<ROOT>` is substituted with the runner's temporary directory. Binary fields are base64; text fields may stay JSON
strings. Size-limit cases (1 MiB preamble) are generated by the runner rather than stored as huge JSON.

**Fixture commands:** `echo` (stdin → stdout), `args` (canonical bound values, so the two shapes can be compared),
`status` (parameterized exit code), `fail`, `signal` (returns `-11`), `empty`, `stream` (status `0`, then `a\nb\n`),
`env` (opt-in environment), `cwd` (placeholder root), and `sys.help` in all three modes.

**Self-test:** the fixture daemon's `sys.help --json` must match `fixture-v1.json` (envelope aside). That makes
introspection part of conformance instead of a separate hand-written expectation.

**Runners:**

- Zig: `zig build test-conformance` starts the fixture daemon, feeds each vector, and compares status, stdout and
  close behaviour.
- Java: JUnit reads the same file. Byte-level cases run against a fake server; semantic cases assert the encoded call
  against the fake server's expectations, and `CallResult` decodes the expected response. No Zig binary is needed for
  the Java codec tests. An optional integration profile runs the same cases against the Zig fixture daemon.
- Existing [TESTING.md](../../TESTING.md) suites remain the process-level tests; conformance is additive.
- Fuzzing stays a separate target, and peer-uid/permission checks stay platform integration tests — they are not
  portable JSON vectors.

**CI:**

- `test.yml`’s existing `zig build test` runs the conformance suite; no separate job is needed.
- The Java job uses JDK 25 and `mvn -B -f java/pom.xml test` (online in CI; local runs use `-o`).
- Linux is required; a Windows Java-client job is optional and skips Unix-socket cases with a documented reason.
- Zig and Java both read the same vectors; neither owns the expectations.

**Versioning:** a new protocol version gets a new `vectors-vN.json`; adding a case is fine, changing an expectation is
a spec decision, never a regeneration.

**Decision:** decided and implemented — all 30 vectors run in Zig, the 16 call vectors also run in Java against a fake
server, the 14 wire cases are server-side (Zig only), and `fixture-v1.json` is compared semantically with the fixture’s
`sys.help --json`.

### Q15. Java artifact

Recommendation: `hr.hrg.socutil`, Java 25, no runtime dependencies, versioned with the Zig release; client classes
only. A Unix-socket server, if ever built, is a separate module/artifact. A `mio` dependency is optional and only if
buffering proves it valuable.

**Decision:** decided — `hr.hrg.socutil`, a `java/` module in this repository, versioned with the Zig release. A
Unix-socket server, if ever built, is a separate module/artifact (Q10).

### Q16. `tiny` migrates to the status line — decided

`tiny` keeps its shape — one LF-terminated JSON line, then raw stdin — and gains one parsing step on the response: it
reads the first line, writes its `errtext` to stderr, exits with the status, and relays the remaining bytes to stdout.
`--relay` mode stays a raw byte pump with no status line.

**Decision (2026-11-30):** update `tiny` with the daemon. There is one user, so there is no compatibility mode and no
v2: the v1 response changes in place and `tiny` is migrated in the same change. `socutil-cli` remains a raw relay for
arbitrary sockets and does not interpret the line.

Consequences:

- A shell script calling `tiny --socket P cmd ...` gets the daemon's exit status, with no frames and no second
  channel. A negative status becomes `128 + signal` (139 for SIGSEGV); a positive status passes through.
- `tiny` writes the line's `errtext` to stderr, so stdout stays the command's output.
- `tiny` still does not parse JSON params or fetch `sys.help --json`; it remains argv-only.
- `--relay` and the bare `tiny <socket>` form are untouched because they never speak the command protocol.
- A raw tool such as `socutil-cli` pointed at a protocol socket shows the status line as bytes; it is not a protocol
  client.

### Q17. v1 status-line response — decided: one line, no binary header

Every v1 command response starts with one LF-terminated **status line**, then the command's stdout:

```text
<status line>\n
<raw stdout bytes ...>
```

The line has two accepted forms:

- **A. `<exit> <errtext>`** — the first token before the first space is a signed decimal int32; `errtext` is
  everything after that first space (may be empty; internal spaces preserved).
- **B. `<errtext>`** — the first token is not a signed decimal int32; the whole line is `errtext` and the assumed exit
  is `1`.

Strict token grammar: optional `-`, then one or more digits. No `+`, whitespace or other characters. A numeric token
with no space (`0\n`) is valid with empty errtext. An empty response means exit 1; a line without a final LF is parsed
at EOF.

`0` is success, a positive value is the exit code, and a negative value is `-signal` (`-11` SIGSEGV, `-9` SIGKILL).
`tiny` converts a negative status to `128 + signal`; Java exposes the exit code and signal separately. Timeouts stay
positive (`124`); there is no explicit cancel (Q7).

There is **no separate stderr channel** and no binary header. `errtext` is where a daemon puts diagnostics; `tiny`
writes it to stderr, and Java exposes it as `CallResult.errorText()`. Bytes after the line are exactly the command's
stdout. A streaming command writes `0 \n` first and then streams; a later failure cannot change the line.

**Decision (2026-11-30):** the status line is part of **v1**, not a new version; `v` stays `1` and `tiny` is migrated
with the daemon (Q13/Q16). A well-behaved daemon always writes the line, even for empty output (`0 \n`); a completely
empty response is a failure.

Why this shape: it gives exit codes and diagnostic text without a binary header, frames or a trailer; a failure path
can simply write its error text and let the client assume 1; and it costs a client one line read before piping the
rest of the bytes.

### Q18. HTTP relay and the status line — decided: per-socket flag

**Decision (2026-11-30):** a socket is configured as `socutil` or `raw`. For `socutil`, the relay reads the status
line, strips it, and surfaces the status and errtext (SSE `exit` event or WebSocket close reason); a `raw` socket
stays byte-exact. This is a **Step 2 pattern**; no relay implementation happens in Step 1.

A per-socket flag was chosen over “treat every socket as protocol” because a raw socket's first bytes must not be
eaten.

## 1. Settled in discussion

These are treated as given for the plan; change them here if that is wrong.

1. **`command` is an RPC method name, not an executable path.** A handler may exec a process internally, but the
   protocol never resolves a path or consults `PATH`.
2. **A daemon hosts multiple commands.** Each command has its own help and parameters, discoverable by clients.
3. **The daemon owns the socket and the registry.** One socket is one daemon and one namespace. socutil does not
   take over an existing daemon's socket.
4. **A call carries the method's arguments in exactly one of two shapes: `args` (argv) or `params` (named).** `tiny`
   always uses `args`; named params are for structured clients (Q1).
5. **The v1 response carries one status line: `<exit> <errtext>` or a bare `<errtext>` assumed to be exit 1, then raw
   stdout.** There is no separate stderr channel; `errtext` is the diagnostic slot (Q17). A separate stderr stream and
   TUI control, if ever needed, are later work.
6. **A Java client library is required.** Its core is client-only: it has no HTTP server (not planned), and a Java
   daemon that hosts commands would be a separate server implementation, not the core library.
7. **HTTP is Step 2, pattern-only.** Step 1 adds no HTTP support for the command registry; the existing socutil HTTP
   UI stays unchanged. Step 2 defines the patterns for static roots, socket directories, per-socket URLs and the
   relay; implementation is deferred, and the Java core will not have an HTTP server.
8. **`tiny` is the universal CLI front-end for argv calls.** An app should not need to ship its own CLI executable
   just to be usable from a shell: every command is callable via argv and `sys.help` serves as CLI help. `tiny` is
   migrated to parse the v1 status line, write `errtext` to stderr, and exit with the daemon's status (Q16/Q17).
   Named params are a structured-client convenience, not a replacement for argv.

## 2. Goal and non-goals

### Goal

A daemon exposes a set of named commands over one Unix socket. A client can discover the command set, render help,
validate parameters, call a command with stdin, and stream a long-running command. The v1 response carries the exit
status and diagnostics on one status line; `tiny` parses it, sends `errtext` to stderr, and exits with the daemon's
status. The same command can be called by argv (`tiny`) or by named params (Java, browser), both binding against the
same descriptor. The same semantics work from a shell and from Java in Step 1, and later from the browser through the
Step 2 HTTP relay. The Zig and Java implementations are separately testable against the same vectors.

### Non-goals (for this plan)

- A generic arbitrary-exec server as the transport model.
- Multiplexing many concurrent calls in v1.
- Authentication and TLS in socutil; a fronting proxy owns those.
- Replacing fs-meta's server or its `{{ exec` dialect.
- Shell parsing or quoting in the protocol; argv strings are opaque.
- A full RPC framework (service discovery, schemas for nested objects, generated stubs) before a client needs it.

## 3. Model

- **Endpoint** is one Unix socket. `AF_UNIX`, `SOCK_STREAM`, owner-only permissions.
- **Daemon** is the process that listens, owns the registry and executes handlers.
- **Command** is a named method with help, parameters, an output kind and flags (streaming, mutating, hidden).
- **Call** is one request: method name, exactly one of argv (`args`) or named params (`params`), `cwd`, optional
  `env`, then raw stdin. One call per connection in v1.
- **Response** is one status line (`<exit> <errtext>` or bare `<errtext>`), followed by raw stdout; there is no
  separate stderr channel (Q17).
- **Introspection** is itself a set of commands (`sys.*`), so there is no special handshake in v1.

`socutil`'s existing HTTP layer keeps its current role: it lists sockets, connects to one, and relays bytes. A
schema-aware UI is a later phase.

## 4. Wire protocol

### 4.1 v1 request and response

```text
<one line of JSON>\n
<raw stdin bytes ...>
```

```json
{"v":1,"command":"scan","args":["--limit","10","."],"cwd":"/proj","env":{"PATH":"/usr/bin"}}
{"v":1,"command":"scan","params":{"limit":10,"path":"."},"cwd":"/proj","env":{"PATH":"/usr/bin"}}
```

- `command` is a dot-separated command name; a bare name is the daemon's default/global namespace. It is never a path:
  `/` or `\` is invalid. A daemon may expose a `run` method whose argument is a script path, but the path is an
  argument, not the command name (Q2/Q11).
- Exactly one of `args` (argv, used by `tiny`) or `params` (named object, used by Java/UI) is present.
- The daemon binds whichever shape it received against the command descriptor; both produce the same parsed
  arguments, defaults and validation errors.
- `cwd` and `env` are context per Q8.
- Limits, UTF-8 rules, one-line framing and half-close behaviour stay as [TINY-PROTOCOL.md](../../TINY-PROTOCOL.md)
  defines them.
- Response is one `<exit> <errtext>` (or bare `<errtext>`) status line, then the handler's stdout as raw bytes, then
  close. There is no separate stderr channel; `errtext` is the diagnostic slot. See Q5 and Q17.
- The status line is part of v1 and changes the response shape in place; `tiny` is migrated with it (Q13/Q16).
- This is `tiny`'s entire protocol: one LF-terminated JSON line, then raw stdin; the response is a status line, then
  raw stdout. `tiny` parses the line, writes `errtext` to stderr, and exits with the status.

### 4.2 Status line details

The response starts with one LF-terminated status line, then raw stdout.

- **A.** `<exit> <errtext>` when the first token is a signed decimal int32; `errtext` may be empty.
- **B.** `<errtext>` when it is not; the assumed exit is `1`.
- Strict token grammar: optional `-`, then digits; no `+`, whitespace or other characters. `0\n` is valid with empty
  errtext.
- `0` success, positive exit code, negative `-signal` (for example `-11`; Q17).
- There is no separate stderr channel; `errtext` belongs on the status line. `tiny` writes it to stderr, and Java
  exposes it as `CallResult.errorText()`.
- The client reads the line, then copies until EOF. A streaming command writes `0 \n` first; a buffered command can
  write its real status before output.
- A completely empty response is `1`. A line without a final LF is parsed at EOF; no bytes is failure.
- There are no frames. A separate stderr stream and TUI control (resize) are later work if they are ever needed.

### 4.3 Response cases

| Case                      | status line, then bytes                          |
| ------------------------- | ------------------------------------------------ |
| success with output       | `0 \n`, then stdout                              |
| command failure           | `<code> <errtext>\n`, then stdout                |
| killed by signal          | `-signum \n`, then output                        |
| success with no output    | `0 \n`, no bytes                                 |
| streaming / direct output | `0 \n`, then the stream                          |
| protocol rejection        | `<errtext>\n`, assumed exit 1                    |
| no response at all        | client failure, exit 1                           |

## 5. Registry and introspection

- The registry is declared in the daemon: a list of command descriptors plus handlers. A handler receives parsed
  parameters, stdin and an output sink, and returns an exit status.
- One descriptor yields both binders: the argv binder used by `tiny` and the named-params binder used by structured
  clients. A command is implemented once, not once per call shape.
- `sys.help` is the optional framework introspection pattern (Q3). A daemon may hide a command or mark it deprecated,
  but when it implements `sys.help` the framework decides how that is rendered. A hand-written daemon may omit it.
- The descriptor is the single source of truth: help text, validation, Java typed calls and the web forms all derive
  from it. Namespaces are only the dot-separated prefix of the name; the registry stores the exact string and does not
  model a namespace as an object (Q2).
- Unknown `sys.*` names are an error; a daemon cannot redefine a reserved name.

## 6. Security

- Socket mode owner-only; peer uid/gid checked on POSIX where available; the Windows gap is documented, not silently
  inherited. A daemon that needs a cross-user boundary must use a fronting proxy.
- The socket is the authorization boundary for a local client. **Same-uid only** in Step 1: any registered command
  is callable by the socket owner. There is no per-method allowlist; `mutating`/`privileged` are informational flags.
- HTTP adds a second boundary; it is **Step 2 pattern-only** and has no implementation yet. Do not let a browser
  invoke methods until that pattern is decided (Q9/Q12). A hidden command is not a security control.
- The preamble may contain secrets in `env` and paths in `args`; never log it at info level, and never echo `env` in
  an error.
- No shell. If a handler execs, it uses an explicit argv and its own path policy; that is not visible to the
  protocol.
- A malformed or oversized request fails closed; one request per connection; no fallback to a partial call.

## 7. Components and ownership

### 7.1 socutil (Zig)

- `src/registry.zig`: `Command`, `Param`, `Descriptor`, `Registry`, dispatch and validation.
- `src/serve.zig`: `AF_UNIX` listener, preamble reader (preserving stdin bytes), dispatch, v1 writer with the
  status line.
- `src/sys.zig` or equivalent: built-in `sys.*` commands.
- Library exports so an embedding daemon can register commands and start the server.
- The existing HTTP server/UI remains unchanged; extending it to the command registry is a **Step 2 pattern**, not
  Step 1 code.

### 7.2 Java

- Client: `SocutilClient.connect(Path)`, `schema()`, `help(name)`, `call(name, argv, stdin, stdout)` and a
  `CallResult` with the v1 status, error text, and the signal behind a negative status. There is no separate stderr
  stream; diagnostics arrive in `CallResult.errorText()`. Uses
  `SocketChannel.open(StandardProtocolFamily.UNIX)`; the fs-meta client is the reference for JDK 25 Unix-socket
  handling.
- No HTTP server in the core; it is not planned. A Unix-socket command server, if ever added, is separate from the
  client core and only if Q10 says yes.
- Tests run against a fake server by default; the Zig fixture is available for optional integration.

### 7.3 HTTP (Step 2 pattern; implementation deferred)

- Pattern only: config file, listen address, static root(s), named socket directories, URL per socket, and a
  protocol/raw flag per socket (Q18).
- The UI would fetch `sys.help --json` per socket and render a command palette and a form from the parameter
  descriptors.
- For a protocol socket the relay would strip the status line and surface its status and errtext; a raw socket stays
  byte-exact.

## 8. Steps and phases

**Step 1** is the protocol and the local implementation: Phases 0–2 — the spec, the Zig registry + v1 server + `tiny`,
and the Java v1 client. **It is implemented as of 2026-11-30.** **Step 2** is HTTP patterns only for the command
registry: no HTTP implementation yet, and the Java core will not have one. **Step 3** is the control/TUI channel. Each
phase ends with its tests green; a later step does not start by breaking an earlier contract.

### Phase 0 — Decisions and specification (Step 1)

- Fill §0.
- Rewrite `TINY-PROTOCOL.md` §3.2/§3.3 and its examples around registry semantics.
- Add the v1 status line (`<exit> <errtext>` or bare `<errtext>`, empty = 1, streaming, negative mapping) and the
  response cases.
- Add `REGISTRY.md` (or a section) with the descriptor schema and the `sys.help` pattern, or fold it into
  TINY-PROTOCOL.md.
- Update README/SHELL.md examples (`tiny --socket P scan .`, not `tiny --socket P fsmeta scan .`).
- Exit: every question blocking Step 1 is decided; HTTP questions can wait for Step 2; no code.

### Phase 1 — Zig registry and v1 server (Step 1)

- Registry, validation, dispatch, preamble reader, writer with the status line.
- `sys.help` with `--json`, `--names`, `--info` (the optional pattern in Q3).
- Both binders: argv (for `tiny`) and named `params` (for structured clients), with the same defaults and errors.
- Migrate `shell/cli_tiny.zig` command mode: parse the status line, write `errtext` to stderr, exit with the status,
  relay stdout; `--relay` untouched.
- A fixture daemon for tests and a `socutil serve` dev/test mode built from the library (Q10).
- Same-uid peer check on the socket; kill the child/worker when the client disconnects (Q9/Q7).
- Unit tests and an end-to-end test: `sys.help --json/--names/--info`, `tiny` lists and calls commands, exits with the
  daemon status, a named-params call produces the same result, and a disconnect kills the handler.
- Exit: fixture daemon works on Linux, macOS and Windows; `tiny` gets the status and errtext; raw `--relay` still
  works.

### Phase 2 — Java v1 client (Step 1)

- Maven module, Java 25, no runtime dependencies.
- Connect, schema, help, call with streams, timeouts, clear errors for v1's limits.
- The call API accepts named params (the natural Java shape) and can expose an argv overload; both serialize to the
  same request rule. It parses the status line into `CallResult.status()`, `errorText()` and `signal()`.
- No HTTP server; the core is client-only. A Unix-socket server, if ever, is a separate module (Q10).
- Tests against a fake server by default; the Zig fixture is available for optional integration; graceful skip where
  the host lacks Unix-socket support.
- Exit: the Java client lists and calls the same commands as `tiny`, and exposes their status and error text.

### Step 2 — HTTP patterns (design only, no implementation)

- Relay/status pattern (Q18): per-socket `socutil`/`raw` flag; strip the status line and surface the status/errtext for
  protocol sockets, keep raw sockets byte-exact.
- Config pattern (Q12): static roots, socket directories, per-socket URL, protocol flag, and auth exposure.
- Java: no HTTP server, now or in the core.
- Deliverable: a separate HTTP patterns document. No HTTP server code and no browser tests until Step 2 is executed.

### Step 3 — Control and TUI

- A later control channel (frames or a sideband) for resize and terminal control; **no explicit cancel** (Q7). A Java
  daemon that hosts a TUI would need its own server, separate from the core client.
- Exit: a TUI session over the socket survives resize; closing the connection is the only stop.

## 9. Testing

- Unit tests: descriptor validation, argv parsing, preamble parsing (including bytes after the LF), status-line codec.
- Introspection: `sys.help --json` parses as the descriptor, `--names` is one name per line, `--info` is
  `name<TAB>summary`, and a daemon without `sys.help` returns unknown method.
- Protocol vectors: request bytes and expected behaviour, shared by Zig and Java.
- End-to-end (Step 1): fixture daemon + `tiny` + Java client. HTTP relay/browser tests belong to Step 2.
- Security: peer uid refusal (POSIX), owner-only socket, oversize preamble, unknown method, invalid params, no
  preamble logging.
- Fuzz: preamble line and status line.
- CI: unit + e2e in the existing test workflow; Java matrix wherever Unix sockets are available; Windows job for the
  Java client with a documented skip if the host lacks support.

## 10. Documentation and releases

- `TINY-PROTOCOL.md`: method semantics, `sys.*`, examples, shebang decision, and the v1 status-line response (or a
  separate `STATUS-LINE.md` if it outgrows the document).
- New `REGISTRY.md` if the descriptor and help rules outgrow TINY-PROTOCOL.md.
- `README.md`: what socutil is now (HTTP front + client library + protocol spec), the daemon/library split, and what
  it still is not.
- `SHELL.md`: `tiny` examples; the bridge-mode note remains separate.
- `TESTING.md`: new suites and fixture.
- Release: **0.3.0** for the status-line change. The v1 response shape changes in place again; `tiny` is migrated in
  the same release, so older clients are not compatibility targets.

## 11. Risks

| Risk                                               | Mitigation                                                           |
| -------------------------------------------------- | -------------------------------------------------------------------- |
| Scope creep into a general RPC framework           | Q1/Q4 cap it: one descriptor, argv and a flat named-params object    |
| v1 response shape changes in place                 | Accepted (Q13); `tiny` migrates in the same change; docs updated     |
| Zig and Java drift                                 | Shared vectors and a spec that neither implementation defines        |
| HTTP turns a local tool into remote code execution | Step 2 pattern (Q9); relay-only default, explicit opt-in             |
| Windows peer credentials gap                       | Document; refuse cross-user claims; front with a proxy               |
| `env` leaks secrets into logs                      | Never log the preamble; tests assert it                              |
| Two binders drift from one descriptor              | One descriptor, shared vectors, one handler per command              |
| Older `tiny` and new daemon (or vice versa)        | Accepted; migrate `tiny` with the daemon (Q16); deploy both together |
| Empty response is failure                          | A daemon always writes the status line; empty = exit 1 (Q17)         |
| Streaming commands always report status 0          | Accepted (Q17); a caller needing the real code must not stream       |
| v1 has no separate stderr stream                   | Accepted (Q17); diagnostics travel in the status line's `errtext`    |
| HTTP relay displays the status line as data        | Step 2 pattern (Q18): per-socket flag; strip or raw                  |

## 12. References

- [TINY-PROTOCOL.md](../../TINY-PROTOCOL.md) — the current v1 preamble and its limits.
- [README.md](../../README.md) — HTTP API, names-not-paths rule, what socutil is not.
- [SHELL.md](../../SHELL.md) — `tiny`, `socutil-cli`, the bash builtin and the bridge options.
- [TESTING.md](../../TESTING.md) — the existing suites.
- [fs-meta FORMAT.socket.md](../../../fs-meta/FORMAT.socket.md) — the 8-byte framed protocol and the `{{ exec` dialect;
  prior art for multiplexed/typed channels, not the chosen status-line shape.
