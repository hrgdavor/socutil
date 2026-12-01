# Plan: command registry — next steps

**Status: Step 1 complete and released as 0.3.0.** The full decision and implementation record — Q1–Q18, the v1
registry, the status-line response, the Zig server, `tiny`, the Java client and the conformance fixture — is archived in
[archive/command-registry-step1.md](archive/command-registry-step1.md). This document is the active plan: **Step 2 (HTTP
patterns)**, **Step 3 (control/TUI)**, and the known backlog.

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
- The existing socutil HTTP UI remains a **raw relay**. No HTTP endpoint invokes commands.

No protocol decision is open. The remaining work is a new surface (HTTP) and a new channel (TUI/control), plus backlog.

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
  stop when it returns).
- **Authorization:** same-uid only on POSIX, owner-only socket; Windows ACL gap documented. `mutating`/`privileged` are
  informational, not gates.
- **Versioning:** v1 in place, no v2; additive optional fields only.
- **`sys.help`:** optional for a daemon; `--json`, `--names`, `--info`, default `--info`.

## 3. Step 2 — HTTP patterns (design only)

This step defines the pattern; it does not implement an HTTP command endpoint. Java will not have an HTTP server.

### Decisions to make

- **Config schema.** File format (JSON is the natural fit), location, precedence vs CLI, reload, unknown-key policy.
- **Socket selection.** Static named directories plus per-socket entries; keep the existing names-not-paths rule.
- **URL shape.** Per-socket mount (`/db/...`) versus the existing query parameter (`?name=db`); whether both coexist.
- **Static roots.** One or more static HTML roots, precedence, path traversal rules, MIME types, index handling.
- **Protocol/raw flag.** Per-socket `socutil`/`raw` (Q18). For `socutil`, the relay strips the status line and
  surfaces status/errtext; `raw` stays byte-exact.
- **Exposure and auth.** Relays only, read-only method subset, token + Origin, or no HTTP method invocation. The
  browser-as-RCE risk is the reason this is explicit, not implicit.
- **Schema caching.** Whether the UI fetches `sys.help --json` per socket and caches it, and for how long.

### Deliverable

A separate **HTTP patterns document** (not code) covering the config schema, URL mounts, static roots, relay behavior,
auth exposure, and the Java “no HTTP server” statement.

### Non-goals

- No HTTP implementation for the command registry in Step 2 design.
- No Java HTTP server, now or in the core.
- No change to the v1 socket protocol.

## 4. Step 3 — control/TUI

- Define a control channel (frames or a sideband) for terminal **resize**.
- **No explicit cancel** (Q7): closing the connection remains the only stop.
- A Java-hosted TUI needs a server implementation in a **separate module**, not the client core.
- TUI tests do not exist until this step is implemented.

## 5. Backlog / known gaps

| Item                           | State                                                                  | Next action                                           |
| ------------------------------ | ---------------------------------------------------------------------- | ----------------------------------------------------- |
| Cooperative kill-on-disconnect | Accepted limitation for handlers that neither read nor write           | A watcher/process-cancel design if it becomes painful |
| Java client timeouts           | Not implemented                                                        | Add per-call timeout when a caller needs it           |
| Maven publication              | `hr.hrg.socutil:0.3.0` builds from `java/` but is not on Maven Central | Add distribution config and release procedure         |
| fs-meta socutil pin            | fs-meta pins v0.1.1                                                    | Bump and build if fs-meta should consume 0.3.0        |
| Java wire-case parity          | Java runs the 16 call vectors; 14 wire cases are Zig-only              | Optional Java-against-Zig-fixture integration         |
| Fuzzing                        | Not implemented                                                        | Separate target for preamble, status line and frames  |
| Windows peer credentials       | Documented gap; ACL is the boundary                                    | Fronting proxy for cross-user deployments             |
| CI hardening                   | Java job uses online Maven; setup-java not SHA-pinned                  | Cache Maven, pin the action                           |
| HTTP/TUI tests                 | Do not exist                                                           | They belong to Steps 2 and 3                          |

## 6. Recommended order

1. Decide the Step 2 config/URL/auth questions and write the HTTP patterns document.
2. Only then implement the HTTP relay, if still wanted.
3. Step 3 after a real TUI client exists; resize is the only control need.
4. Pull backlog items only when they block a user.

## 7. References

- [archive/command-registry-step1.md](archive/command-registry-step1.md) — full Step 1 decision and implementation
  record.
- [TINY-PROTOCOL.md](../TINY-PROTOCOL.md) — request, status line, limits, security, versioning.
- [REGISTRY.md](../REGISTRY.md) — descriptors, binders, `sys.help`.
- [conformance/command-registry/README.md](../conformance/command-registry/README.md) — fixture, vectors, external
  implementations.
- [README.md](../README.md), [SHELL.md](../SHELL.md), [TESTING.md](../TESTING.md) — usage and suites.
