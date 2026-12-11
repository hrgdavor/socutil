# Control/TUI — Step 3

**Status: implemented. The control protocol shipped in 0.5.0; the `/xterm` demo in 0.6.0.** This is the binary,
in-band control protocol for terminal commands, the thin terminal bridges, and the HTTP/WebSocket path. JSON v1 is
unchanged and `tiny` stays v1. The binary protocol is detected from the first byte, shares the same socket, and is
developed in place as v1 while it stabilizes.

## 1. Scope

- One socket accepts either:
  - a JSON v1 request (first byte `{`, 0x7B), or
  - a binary framed session (first byte is a frame type, never 0x7B).
- Binary frames carry the request hello, stdin, stdout, resize, cancel and exit.
- A daemon-assigned session id is returned in the server hello.
- A handler may opt in to resize and cancel callbacks.
- Three thin bridges: `socutil-tui` (Zig), a Java TUI module (JLine), and the existing browser terminal (binary
  WebSocket frames). The bridge only relays bytes/events; the TUI logic lives in the daemon command.
- No separate control socket and no second connection.

## 2. Detection

- Empty connection: wait for the first byte.
- First byte `0x7B` (`{`): JSON v1 exactly as today (one LF-terminated JSON line, raw stdin, status line, raw stdout).
- First byte `0x01` (`HELLO`): binary framed session.
- Any other first byte: close the connection. There is no error line because the client is not speaking a known
  framing.
- Compatibility exception: a bare LF is treated as a v1 empty preamble, so the v1 missing-preamble rejection is
  preserved byte for byte.
- The binary and JSON protocols never mix on one connection. A binary client sends no JSON preamble.

## 3. Frame layout

```text
byte 0      frame type
byte 1      flags (reserved, 0 for now)
bytes 2..5  payload length, u32 little-endian
bytes 6..   payload
```

- A zero-length payload is valid for frames that need no data (`CANCEL`).
- Maximum payload: 16 MiB. A larger frame is rejected with `EXIT 1` (when a server hello has been sent) and the
  connection closes.
- Flags are reserved and must be 0; a nonzero flag is rejected the same way.
- The first frame from the client must be `HELLO` (0x01). Any other first type closes the connection.

| type      | name      | direction       | payload                      |
| --------- | --------- | --------------- | ---------------------------- |
| 0x01      | `HELLO`   | both            | UTF-8 JSON object            |
| 0x02      | `STDIN`   | client → server | raw bytes                    |
| 0x03      | `STDOUT`  | server → client | raw bytes                    |
| 0x04      | `RESIZE`  | client → server | UTF-8 JSON object            |
| 0x05      | `CANCEL`  | client → server | empty                        |
| 0x06      | `EXIT`    | server → client | UTF-8 JSON object            |
| 0x07      | `CONTROL` | both            | reserved for future metadata |
| 0x08      | `STDIN_EOF` | client → server | empty                      |
| 0x09–0x7A | —         | —               | reserved                     |
| 0x7B      | —         | —               | reserved: JSON v1 first byte |

## 4. Hello

### Client hello (first frame)

`HELLO` payload, JSON:

```json
{
  "v": 1,
  "command": "app",
  "args": [],
  "cwd": "/home/me/proj",
  "tty": { "stdin": true, "stdout": true, "stderr": false },
  "env": { "TERM": "xterm-256color" },
  "rows": 24,
  "cols": 80,
  "width_px": 0,
  "height_px": 0
}
```

- Exactly one of `args` or `params`, as in v1. `command`, `cwd`, and the request rules are the same; the hello replaces
  the JSON preamble and nothing else.
- `tty` is the same client-reported stdio object as v1: three booleans, or `null`/absent for “not reported”. A bridge
  sends the `isatty` result of its own streams; `/xterm` reports stdin/stdout true because it is a terminal-emulator
  surface; the classic page reports all false.
- `rows`/`cols` are the initial terminal size; `width_px`/`height_px` may be 0 when unknown.
- The client may omit `env`; `cwd` is required.
- Unknown hello fields are ignored (the hello is the place for expansion).
- `v` is currently 1.

### Server hello (first server frame)

`HELLO` payload, JSON:

```json
{
  "v": 1,
  "session": "8f3c...",
  "rows": 24,
  "cols": 80,
  "width_px": 0,
  "height_px": 0
}
```

- `session` is daemon-assigned and unique for the life of the connection. Treat it as an opaque string in logs/UI;
  frames do not need to repeat it.
- The size is the initial size accepted by the daemon.
- The server sends this before any `STDOUT`.
- If the client hello is invalid, the server sends `EXIT` with `status:1` and `errtext` if it can, then closes.

Sequence: client `HELLO` → server `HELLO` → either side's frames → server `EXIT` → close.

## 5. Data, resize and cancel

### Client frames

- `STDIN`: raw terminal input bytes. No newline is added or interpreted.
- `STDIN_EOF`: empty. The client's stdin reached end-of-stream; the server closes the handler's stdin
  queue without canceling the call. A `STDIN` frame after `STDIN_EOF` is a protocol error. This is the
  binary equivalent of v1's half-close, and it lets a piped command finish normally instead of being
  canceled.
- `RESIZE`: JSON `{"rows":24,"cols":80,"width_px":0,"height_px":0}`. Rows/cols are required; pixel fields default to
  0. The server calls the handler's resize callback if registered; otherwise it stores the latest size.
- `CANCEL`: empty. The server marks the call canceled and calls the optional cancel callback. The handler observes
  cancellation cooperatively and returns. The server then sends `EXIT` with `status:130` and closes. A handler that
  ignores cancellation can delay the exit; closing the connection remains a hard stop.
- `CONTROL`: reserved; ignored in v1.

### Server frames

- `STDOUT`: raw command output bytes. Order is preserved across frames.
- `EXIT`: JSON `{"status":0,"errtext":""}`. `status` is a signed int32; negative values keep the `-signal` meaning.
  `errtext` may be empty. This frame replaces the v1 status line in binary mode. After `EXIT`, the server closes.
- `CONTROL`: reserved.

### Handler API

- `Context.onResize` optional callback receives `(rows, cols, width_px, height_px)`.
- `Context.onCancel` optional callback; the existing cooperative cancellation flag is set as well.
- A handler that does not register callbacks can ignore both events; the framework still stores the latest size and
  cancel flag.
- Resize and cancel callbacks run on the control/read path, not the stdout path. They must not block indefinitely.

## 6. Bridges

### The bridge contract — intentionally no terminal magic

All three clients (`socutil-tui`, the Java TUI, and `/xterm`) are **transport adapters**, not terminal emulators.
They put the local terminal in raw mode, move bytes and control events in both directions, and restore termios/cursor
on exit. They deliberately do **not**:

- enter or leave the alternate screen,
- clear the screen or scrollback,
- position the cursor, change colors, or interpret ANSI output,
- implement line editing, key bindings beyond Ctrl-C, or redraw policy.

The daemon command owns all of that and sends the escape sequences it wants. This is intentional: the same command
code must work through `socutil-tui`, the Java bridge, the browser xterm surface, or the daemon's own TUI test
harness without a branch. A bridge is an integration adapter, not a dependency of the command.

Consequences:

- A daemon TUI can be tested by running the command in its own TUI/test harness; **testing the command does not
  require `socutil-tui`**. The bridge is used to prove the socket/terminal integration, not the command's screen.
- The command must enter the alternate screen itself when it wants scrollback-free redraws (`?1049h`/`?1049l`);
  `CSI 2J` alone clears only the visible screen.
- No bridge may grow command-specific screen logic just because one frontend needs it. The frontend provides bytes,
  resize and cancel; the command owns the screen.

### `socutil-tui` (Zig)

- New thin executable, separate from `tiny` (which stays v1 and single-purpose).
- Connects, puts the terminal in raw mode, reads the initial size, sends the client `HELLO`, then:
  - terminal stdin bytes → `STDIN` frames,
  - stdin EOF → one `STDIN_EOF` frame, then keeps reading output,
  - `SIGWINCH` → `RESIZE` with rows/cols/pixels,
  - `STDOUT` frames → terminal stdout,
  - `Ctrl-C` → `CANCEL` (not a raw byte),
  - `EXIT` → restore the terminal and exit with the status (negative → 128 + signal).
- It owns no alternate screen, cursor or redraw logic; the daemon command does. It must restore termios and the cursor
  on every exit path. The command must not depend on `socutil-tui`; its own TUI tests run without the bridge.
- A second Ctrl-C after cancel closes the connection immediately.

### Java TUI

- Separate `java-tui` Maven module; the core `hr.hrg.socutil` stays dependency-free.
- Uses JLine for raw terminal mode and terminal size; speaks the same binary frames through its own small binary
  client, so the module is standalone.
- Same bridge contract as the Zig client: relay bytes, send resize, Ctrl-C → cancel, restore terminal; no screen
  logic. The daemon command remains testable without this module.

### Browser

- The existing page gains a binary mode: the WebSocket carries the same `[type][flags][length][payload]` envelope.
- No text frames for control. The page buffers WebSocket messages and reassembles frames; each WS message may contain
  a partial frame or several frames.
- A configured binary socket carries `command`, optional `args` and optional `cwd`; `/api/sockets` exposes them so the
  page can build the HELLO. Scanned sockets have no such metadata and are not binary-connectable from the page.
- It sends the client `HELLO` (with an initial measured size), `STDIN` from the input, `RESIZE` on window resize, and
  `CANCEL` on the disconnect/cancel action. It renders `STDOUT` as text and exits on `EXIT`.
- The classic page is still a `<pre>` text surface. A separate **`/xterm` demo** uses vendored xterm.js 6.0.0 + fit
  addon and JSX6 1.19.1 for full ANSI cursor rendering, with the same binary WS envelope and configured HELLO. It is
  linked from the classic page; no CDN or build step is needed.

## 7. HTTP relay

- Add `protocol:"binary"` to the config/API. The relay passes bytes unchanged and never parses a status line.
- `raw` stays byte-exact for arbitrary sockets; `socutil` keeps status-line stripping; `binary` is the framed mode.
- WebSocket only for binary TUI. SSE stays base64/text for the existing tail and is not a binary TUI transport.
- The browser's WS is binary-only for this mode; no text control frames.

## 8. Security and limits

- Same-uid/socket permissions as v1; binary mode is not a new authorization boundary.
- Maximum frame 16 MiB; the hello JSON is bounded by 1 MiB.
- Invalid type, flags, length, hello JSON or hello shape closes the connection.
- The relay remains loopback-only and does not add an HTTP method-call endpoint.
- No shell interpretation; `STDIN` is raw bytes.

## 9. Compatibility

- JSON v1 and `tiny` are unchanged.
- Detection by first byte means a JSON client can never be mistaken for binary; a binary client starts with 0x01.
- The binary hello is extensible and may gain fields while v1 stabilizes. A later incompatible change can introduce a
  new binary version inside the hello.
- `socutil-tui` is a new release binary; `tiny` remains the small non-TUI client.

## 10. Acceptance

- Frame codec, detection, hello exchange, stdout/stdin, stdin EOF without cancel, resize callback, cancel → exit 130, and bounds.
- Shared terminal vectors in `conformance/terminal/` cover HELLO `tty`, `null`/absent tty, and `STDIN_EOF`.
- Zig bridge raw-mode/resize/cancel/restore tests where the host allows a PTY.
- Java TUI module tests against a fake binary server; JLine only in the TUI module.
- Browser binary frame reassembly and WS relay tests; no text frames.
- HTTP `protocol:"binary"` relay byte-exactness.
- JSON v1 and `tiny` regression tests stay green.

## 11. Open items

- The `/xterm` demo vendors xterm.js 6.0.0, the fit addon 0.11.0 and JSX6 1.19.1; update those pins and
  `src/ui/vendor/NOTICE.md` together.
- Whether the server should coalesce rapid resize events; latest-size-wins is the default.
- Exact `session` string format is opaque; the daemon may use random hex.
