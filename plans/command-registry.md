# Plan: command registry — next steps

**Status: Step 1 and Step 2 complete; released as 0.4.0. Step 3 is specified in
[control-tui.md](control-tui.md); implementation is pending.** The full Step 1 decision and implementation record —
Q1–Q18, the v1 registry, the status-line response, the Zig server, `tiny`, the Java client and the conformance fixture
— is archived in [archive/command-registry-step1.md](archive/command-registry-step1.md). The Step 2 HTTP decisions and
implementation are in [http-patterns.md](http-patterns.md). This document is the active plan: **Step 3 (control/TUI)**
and the known backlog.

## 1. Current state

- v1 protocol: one JSON request line + raw stdin; one `<exit> <errtext>` (or bare `<errtext>`) status line + raw
  stdout. See [TINY-PROTOCOL.md](../TINY-PROTOCOL.md).
- The command registry, descriptor schema, both binders and `sys.help` are in
  [REGISTRY.md](../REGISTRY.md), `src/registry.zig` and `src/serve.zig`.
- `socutil serve` is the development daemon (`echo`, `status`, `sys.help`); real daemons build their own registry.
- `tiny` parses the status line, writes `errtext` to stderr, exits with the daemon status.
- `hr.hrg.socutil` (Java 25) is client-only; no HTTP and no server.
- `socutil-fixture` and the shared vectors live in
  [conformance/command-registry/](../conformance/command-registry/).
- The HTTP front end is a **relay**, not a method API: optional JSON config, configured or scanned sockets, static
  roots, and raw/socutil status-line handling. No `/api/call` endpoint exists.

No protocol decision is open. The remaining planned step is the control/TUI channel; the rest is backlog.

## 2. Invariants to keep

These are settled; Step 2/3 must not regress them.

- **Names:** dot-separated command names, no paths; no dot = daemon default namespace; `sys` reserved; no aliases in
  the spec; hidden/experimental inclusion is the daemon's choice.
- **Request:** exactly one of `args` (argv) or `params` (named); `cwd` authoritative; `env` opt-in; one request per
  connection.
- **Response:** one status line, then raw stdout. `0` success, positive exit, negative `-signal`. Bare `<errtext>` is
  assumed exit 1. Empty response is exit 1. No separate stderr stream; `errtext` is the diagnostic slot.
- **`tiny`:** argv-only, frame-free; writes `errtext` to stderr; no explicit cancel and no maximum lifetime; closing
  the connection is the only stop. Kill-on-disconnect is cooperative (a handler that neither reads nor writes can only
  stop when it returns). The binary TUI protocol adds cooperative cancel; JSON v1 and `tiny` stay close-only.
- **Authorization:** same-uid only on POSIX, owner-only socket; Windows ACL gap documented. `mutating`/`privileged` are
  informational, not gates.
- **Versioning:** v1 in place, no v2; additive optional fields only.
- **`sys.help`:** optional for a daemon; `--json`, `--names`, `--info`, default `--info`.

## 3. Step 2 — HTTP patterns (implemented)

The decisions are recorded in [http-patterns.md](http-patterns.md) and released in 0.4.0. The UI remains the raw
terminal plus socket list; a configurable static root can replace the embedded page.

### Decided

- **Config.** JSON file via `socutil --config <path>`; CLI `--listen`/`--port` override, CLI `--dir` adds scanned
  sockets. Unknown keys are rejected.
- **Sockets.** Config entries are `{name, path, protocol}`: an absolute socket path and a public name. Requests use only
  the public name, never the path.
- **URL shape.** Query parameter only: `/api/ws?name=<public>`, `/api/events?name=<public>`, plus the existing input
  and close endpoints. No per-socket URL mounts.
- **Static.** One `/` root plus additional URL-prefix-to-folder mounts. A configured `/` replaces the embedded UI;
  without one the embedded UI stays. Longest prefix wins; `/api` is reserved.
- **Socket mode.** `raw` default; `socutil` opt-in. `raw` is byte-exact; `socutil` strips the status line and surfaces
  status/errtext.
- **Exposure.** Relay only, loopback listener, no HTTP method invocation. No auth in this step.
- **UI.** Raw terminal + configured/scanned socket list; no schema-driven forms.
- **Schema cache.** Not used by the raw UI. “Cache until manual refresh” applies if a schema-aware UI is added later.

### Delivered

- Config parser and validation, static serving with traversal/symlink protection, `/api/sockets` including configured
  sockets and `protocol`, raw/socutil relay handling, loopback-only enforcement, CLI/config precedence.
- Tests for config errors, static roots and traversal, socket listing, raw byte-exactness, socutil status-line
  stripping, and the no-config regression path.
- No `/api/call` or any method-invocation endpoint.

### Non-goals

- No per-socket URL mounts; the selector stays `?name=`.
- No schema-driven UI or forms.
- No Java HTTP server, now or in the core.
- No change to the v1 socket protocol.

## 4. Step 3 — control/TUI (specified; implementation pending)

The full protocol is in [control-tui.md](control-tui.md). The shape:

- **Binary in-band frames, detected by the first byte.** A JSON v1 request starts with `{` (0x7B); a binary session
  starts with `HELLO` (0x01). No JSON preamble in binary mode.
- **Frame:** type `u8`, flags `u8`, payload length `u32 LE`, then payload. Types: `HELLO`, `STDIN`, `STDOUT`,
  `RESIZE`, `CANCEL`, `EXIT`, reserved `CONTROL`.
- **Hello:** client `HELLO` carries the request (`command`, exactly one of `args`/`params`, `cwd`, `env`, initial
  rows/cols/pixels); server `HELLO` carries the daemon-assigned `session` and initial size. Client hello → server
  hello → frames.
- **Resize:** rows, columns and pixel width/height; optional handler callback.
- **Cancel:** cooperative; handler observes cancellation and returns; server sends `EXIT` with status 130, then
  closes. Closing the connection remains the hard stop.
- **Bridges:** `socutil-tui` (new Zig executable, raw terminal + resize + cancel, no screen logic), a Java JLine TUI
  module, and the existing browser page carrying the same binary envelope over WebSocket.
- **HTTP:** add `protocol:"binary"`; the relay passes frames unchanged. The browser page is a text surface, so
  full-screen ANSI rendering still needs xterm.js and is explicitly deferred.

The JSON v1 protocol and `tiny` are unchanged; the binary side is new and may expand its hello fields while v1 is
stabilizing.

## 5. Backlog / known gaps

| Item                           | State                                                                  | Next action                                           |
| ------------------------------ | ---------------------------------------------------------------------- | ----------------------------------------------------- |
| Cooperative kill-on-disconnect | Accepted limitation for handlers that neither read nor write           | A watcher/process-cancel design if it becomes painful |
| Java client timeouts           | Not implemented                                                        | Add per-call timeout when a caller needs it           |
| Maven publication              | `hr.hrg.socutil:0.4.0` builds from `java/` but is not on Maven Central | Add distribution config and release procedure         |
| fs-meta socutil pin            | fs-meta pins v0.1.1                                                    | Bump and build if fs-meta should consume 0.4.0        |
| Java wire-case parity          | Java runs the 16 call vectors; 14 wire cases are Zig-only              | Optional Java-against-Zig-fixture integration         |
| Fuzzing                        | Not implemented                                                        | Separate target for preamble, status line and frames  |
| Windows peer credentials       | Documented gap; ACL is the boundary                                    | Fronting proxy for cross-user deployments             |
| CI hardening                   | Java job uses online Maven; setup-java not SHA-pinned                  | Cache Maven, pin the action                           |
| TUI tests                      | Not implemented; spec is [control-tui.md](control-tui.md)              | Implement with Step 3                                 |

## 6. Recommended order

1. Implement Step 3 from [control-tui.md](control-tui.md): Zig binary server + `socutil-tui` first, then HTTP/browser,
   then the Java TUI module.
2. Pull a backlog item only when it blocks a user.
3. Java wire-case parity and fuzzing are the best next hardening work if no feature is pending.
4. Keep JSON v1 and the HTTP relay-only boundary unchanged while the binary side stabilizes.

## 7. References

- [archive/command-registry-step1.md](archive/command-registry-step1.md) — full Step 1 decision and implementation
  record.
- [http-patterns.md](http-patterns.md) — Step 2 config, static roots, relay and security.
- [control-tui.md](control-tui.md) — Step 3 binary control/TUI protocol and clients.
- [TINY-PROTOCOL.md](../TINY-PROTOCOL.md) — request, status line, limits, security, versioning.
- [REGISTRY.md](../REGISTRY.md) — descriptors, binders, `sys.help`.
- [conformance/command-registry/README.md](../conformance/command-registry/README.md) — fixture, vectors, external
  implementations.
- [README.md](../README.md), [SHELL.md](../SHELL.md), [TESTING.md](../TESTING.md) — usage and suites.
