# Plan: command registry — next steps

**Status: all planned steps complete; latest release 0.6.0.** The historical decision and implementation records are
archived:

- [archive/command-registry-step1.md](archive/command-registry-step1.md) — Q1–Q18, v1 registry, status line, Java
  client and conformance fixture.
- [archive/steps-2-3.md](archive/steps-2-3.md) — HTTP patterns and the binary control/TUI step.

The full reference specs remain [http-patterns.md](http-patterns.md) and [control-tui.md](control-tui.md). This
document is the active plan for the remaining backlog and the next-step review.

## 1. Current state

- v1 JSON protocol: one request line + raw stdin; one status line + raw stdout. See
  [TINY-PROTOCOL.md](../TINY-PROTOCOL.md).
- The command registry, descriptors, both binders and `sys.help` are in [REGISTRY.md](../REGISTRY.md),
  `src/registry.zig` and `src/serve.zig`.
- `socutil serve` is the development daemon; real daemons build their own registry.
- `tiny` is the small v1 argv client; `socutil-tui` is the Linux binary-protocol bridge.
- `hr.hrg.socutil` is the Java 25 client; `java-tui/` is the separate JLine bridge.
- The HTTP front end is a relay-only server: JSON config, static roots, configured or scanned sockets, and
  raw/socutil/binary socket modes. No `/api/call` endpoint.
- The classic page and the `/xterm` xterm.js/JSX6 page cover the text and ANSI browser surfaces.
- Runnable terminal examples live in [`examples/`](../examples/).
- `socutil-fixture` and the shared vectors live in
  [conformance/command-registry/](../conformance/command-registry/).

No protocol decision is open. There is no planned feature step left; the remaining work is hardening and
consumption.

## 2. Invariants to keep

- **Names:** dot-separated command names, no paths; no dot = daemon default namespace; `sys` reserved; no aliases in
  the spec; hidden/experimental inclusion is the daemon's choice.
- **Request:** exactly one of `args` (argv) or `params` (named); `cwd` authoritative; `env` opt-in; one request per
  connection.
- **Client stdio:** `tty` is an optional client-reported object (`stdin`/`stdout`/`stderr` booleans); `null` or an
  absent key means “not reported”, never “all pipes”. It is informational, not an authorization boundary.
- **Response:** one status line, then raw stdout. `0` success, positive exit, negative `-signal`. Bare `<errtext>` is
  assumed exit 1. Empty response is exit 1. No separate stderr stream; `errtext` is the diagnostic slot.
- **`tiny`:** argv-only, frame-free; writes `errtext` to stderr; no explicit cancel and no maximum lifetime; closing
  the connection is the only stop. Kill-on-disconnect is cooperative.
- **Binary TUI:** first-byte framing (`{` = JSON v1, `0x01` = HELLO); cooperative cancel; the bridge is a dumb
  transport and the daemon command owns alternate screen, cursor, ANSI and redraw.
- **HTTP:** relay only, loopback listener, no method-invocation endpoint; raw/socutil/binary modes as documented.
- **Authorization:** same-uid only on POSIX, owner-only socket; Windows ACL gap documented. `mutating`/`privileged` are
  informational, not gates.
- **Versioning:** v1 in place, no v2; additive optional fields only.

## 3. Completed

- **Step 1** — v1 registry, status-line protocol, Zig server, `tiny`, Java client, conformance fixture.
- **Step 2** — JSON config, configured/scanned sockets, static roots, safe static serving, raw/socutil relay modes,
  loopback-only.
- **Step 3** — binary frame protocol, resize/cancel, `socutil-tui`, Java JLine TUI, browser binary WebSocket mode,
  `/xterm` xterm.js/JSX6 demo, runnable examples, dumb-bridge contract.
- **Stability pins** — JSON/binary/HTTP invariants and the vendored xterm/JSX6 bytes have guard tests.
- Released as 0.6.0; the release archives include `socutil`, `socutil-cli`, `socutil-tui`, `tiny` and docs.

## 4. Backlog / known gaps

| Item                           | State                                                                  | Next action                                                |
| ------------------------------ | ---------------------------------------------------------------------- | ---------------------------------------------------------- |
| Cooperative kill-on-disconnect | Accepted limitation for handlers that neither read nor write           | A watcher/process-cancel design if it becomes painful      |
| Java client timeouts           | Not implemented                                                        | Add per-call timeout when a caller needs it                |
| Maven publication              | `hr.hrg.socutil:0.6.0` builds from `java/` but is not on Maven Central | Add distribution config and release procedure              |
| fs-meta socutil pin            | fs-meta pins v0.1.1                                                    | Bump and build if fs-meta should consume 0.6.0             |
| Java wire-case parity          | Done: `WireConformanceTest` runs the 14 wire vectors against the Zig fixture; `WireValidationTest` covers client-validatable rules | Keep CI building the fixture; the runner skips when absent |
| Fuzzing                        | Done: deterministic `src/fuzz_test.zig` parser/frame properties        | Extend only when a new parser/frame edge appears           |
| Windows peer credentials       | Documented gap; ACL is the boundary                                    | Fronting proxy for cross-user deployments                  |
| CI hardening                   | Java job uses online Maven; setup-java not SHA-pinned                  | Cache Maven, pin the action                                |

## 5. Next-step review

1. **Hardening (done):** Java wire-case parity and deterministic parser/frame fuzzing are in place.
2. **Consumption:** publish the Java artifact or bump fs-meta's pin only when that consumer is ready.
3. **Ergonomics:** Java timeouts and better cooperative cancellation only when a user hits the limitation.
4. **CI:** cache Maven, pin `setup-java` to a SHA, and keep the Java TUI job.
5. **Windows:** cross-user deployments need a fronting proxy; the local same-uid rule is unchanged.
6. **Stability (done):** protocol/frame/HTTP/vendor invariants are pinned in
   [stability.md](stability.md) and `src/stability_test.zig`; keep them stable.

## 6. References

- [archive/command-registry-step1.md](archive/command-registry-step1.md) — Step 1 history.
- [archive/steps-2-3.md](archive/steps-2-3.md) — Steps 2 and 3 history.
- [http-patterns.md](http-patterns.md) — HTTP config, static roots, relay and security.
- [control-tui.md](control-tui.md) — binary control/TUI protocol, bridges and bridge contract.
- [stability.md](stability.md) — pinned JSON/binary/HTTP/vendor invariants and verification.
- [TINY-PROTOCOL.md](../TINY-PROTOCOL.md) — request, status line, limits, security, versioning.
- [REGISTRY.md](../REGISTRY.md) — descriptors, binders, `sys.help`.
- [conformance/command-registry/README.md](../conformance/command-registry/README.md) — fixture, vectors, external
  implementations.
- [README.md](../README.md), [SHELL.md](../SHELL.md), [TESTING.md](../TESTING.md) — usage and suites.
