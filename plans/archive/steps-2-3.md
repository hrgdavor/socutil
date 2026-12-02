# Archive: command registry — Steps 2 and 3

**Status: archived 2026-12-02.** Step 2 shipped in 0.4.0, Step 3 in 0.5.0, and the `/xterm` demo plus the
runnable examples and bridge contract in 0.6.0. The active plan is
[../command-registry.md](../command-registry.md). The full reference specs are
[../http-patterns.md](../http-patterns.md) and [../control-tui.md](../control-tui.md).

## Step 2 — HTTP patterns

The decisions are recorded in [http-patterns.md](../http-patterns.md) and released in 0.4.0. The UI remains the raw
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

## Step 3 — control/TUI

The full protocol is in [control-tui.md](../control-tui.md). The control protocol shipped in 0.5.0; the `/xterm` demo,
runnable examples, and the explicit dumb-bridge contract shipped in 0.6.0.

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
- **Bridges:** `socutil-tui` (Zig), a Java JLine TUI module, the classic browser page, and a `/xterm` browser demo
  using vendored xterm.js + JSX6 for full ANSI rendering over the same binary WebSocket envelope.
- **HTTP:** `protocol:"binary"` relays frames unchanged. The classic page remains a text surface; `/xterm` is the
  ANSI terminal surface.
- **Bridge contract:** the bridges are transport adapters only; the daemon command owns alternate screen, cursor,
  ANSI and redraw. The command is reusable and testable without `socutil-tui`.

The JSON v1 protocol and `tiny` are unchanged; the binary side may expand its hello fields while v1 is stabilizing.
