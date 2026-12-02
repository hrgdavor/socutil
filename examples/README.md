# xterm demo

A runnable ANSI terminal demo for the `/xterm` page. The page and its vendored xterm.js/JSX6 assets are on
`main`; they are not in the v0.5.0 release, so build from this checkout.

The demo daemon is Python and uses `AF_UNIX`, so run both the daemon and `socutil` under Linux/WSL. On a
Windows host, WSL is the simplest path; the browser can use the forwarded `127.0.0.1` port.

## Build the Linux binary

From the repository root on Windows PowerShell:

```powershell
& 'D:\wrk\zig\17\zig.exe' build -Dtarget=x86_64-linux-musl
```

That writes a Linux `zig-out/bin/socutil` containing the embedded `/xterm` page.

## Terminal 1 — demo daemon

```sh
wsl
cd /mnt/d/wrk/core/socutil
chmod +x zig-out/bin/socutil
python3 examples/xterm-demo.py /tmp/socutil-xterm-demo.sock
```

The daemon binds `/tmp/socutil-xterm-demo.sock`, waits for a binary client, draws the screen, handles
`RESIZE`, and exits on `q` or Ctrl-C/CANCEL. It enters the terminal's alternate screen (`?1049h`) and leaves it on
exit, so redraws do not grow the scrollback. `socutil-tui` deliberately does not own the screen; a TUI command must
do this itself.

That separation is intentional. `socutil-tui` is a transport bridge, not terminal magic: it only does raw mode,
byte relay, resize and Ctrl-C/CANCEL. The daemon command owns the alternate screen, cursor, colors and redraw
policy, so the same command can run in its own TUI test harness without `socutil-tui`. Testing the command does not
require the bridge; the bridge is for integration testing.

## Terminal 2 — HTTP front end

```sh
wsl
cd /mnt/d/wrk/core/socutil
./zig-out/bin/socutil --config examples/xterm-demo.json
```

It listens on `http://127.0.0.1:8765/`. Open:

<http://127.0.0.1:8765/xterm>

Select **xterm-demo** and click **Connect**. Resize the window; press `q` to quit, or Ctrl-C to send
CANCEL. The classic UI is still at <http://127.0.0.1:8765/>.

If WSL2 localhost forwarding is not working on your setup, use `wsl hostname -I` and a port proxy, or
run the browser inside the WSL desktop.

## Terminal-only check

`socutil-tui` can drive the same daemon without a browser:

```sh
./zig-out/bin/socutil-tui --socket /tmp/socutil-xterm-demo.sock demo
```

That proves the binary frames and ANSI output before involving the HTTP page.
