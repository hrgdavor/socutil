# socutil-server

A Java daemon-side library for the socutil protocols. It owns the listener and the sessions; you
provide command handlers.

- **v1** — one JSON request line, raw stdin, a status line and raw stdout. The library buffers the
  handler's output so the status line is always the real one.
- **Binary terminal** — HELLO/STDIN/STDOUT/RESIZE/CANCEL/EXIT on the same socket, with the client's
  `tty` report, initial size, cooperative cancel and resize callbacks. `STDIN_EOF` (`0x08`) ends
  handler stdin without canceling the call.
- **Screen** — alternate-screen and ANSI helpers for handlers that draw themselves.
- **PTY** — run an existing TUI program (`htop`, `vim`, …) on a pseudo-terminal; the library relays
  bytes, applies resize, and turns cancel into a signal.

Both protocols share one command table. A binary HELLO for a name registered only as a `Command`
adapts it: its stdout becomes `STDOUT` frames.

## Example

```java
Path socket = Path.of("/run/myapp.sock");

SocutilServer server = SocutilServer.builder(socket)
    .name("myapp")
    .version("1.0.0")
    .command("status", context -> {
        context.print("status\n");
        return 0;
    })
    .tui("dashboard", context -> {
        try (Screen screen = Screen.enter(context)) {
            screen.clear().moveTo(1, 1).bold().print("myapp").resetStyle();
        }
        return 0;
    })
    .tui("htop", Pty.handler("htop"))
    .build();

server.serve();
```

Run with native access enabled for the PTY runner:

```sh
java --enable-native-access=ALL-UNNAMED -cp ... com.example.Main
```

`Pty.handler` checks `Pty.supported()`: it is true on Linux with a working Java FFM linker. On
other platforms the handler reports a normal `EXIT 1` with an explanatory message.

## Handler surfaces

| type | gets | returns |
| --- | --- | --- |
| `Command` | `CallContext` with argv/params, cwd, env, `tty`, stdin, stdout | status (positive, or `-signal`) |
| `TuiHandler` | `TuiContext` with blocking stdin, framed stdout, size, `tty`, `onResize`, `onCancel`, `canceled` | status |
| `Pty` | the same `TuiHandler`, backed by a program on a PTY | the program's exit/signal |

`TuiContext.size()` tracks RESIZE. `onResize` and `onCancel` run on the session's control thread;
keep them short. `canceled()` is the cooperative flag: a handler that ignores it can delay EXIT, and
closing the connection remains the hard stop.

For a `Pty` handler, stdin EOF is terminal loss, not a half-close: the program gets SIGTERM because a
pseudo-terminal has no way to signal EOF without closing the master.

## Behaviour and limits

- One command per connection, as in v1.
- Binary frame limits: 16 MiB payload, 1 MiB HELLO; flags must be 0.
- v1 output is buffered so the status line is real; for unbounded streaming, register the command
  as a `TuiHandler` and use the binary framing.
- The socket is chmod `0600` on POSIX. Peer credentials are not checked: run the daemon as the user
  who owns the socket.
- The listener binds and accepts; `close()` stops accepting and removes the socket file.

## Tests

```sh
mvn -o -B -f java-server/pom.xml test
```

The PTY tests are Linux-only and require `--enable-native-access=ALL-UNNAMED` (configured for
Surefire). They spawn `/bin/sh`, exercise resize and cancel, and are skipped on other platforms.
