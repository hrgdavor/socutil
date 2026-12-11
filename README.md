# socutil

A tiny browser UI for **unix-domain sockets**: it lists the sockets in the directories you name, connects
to one, and relays it to the page like a terminal. It is a library plus two binaries:

- **`socutil`** — the HTTP server with the page embedded (`@embedFile`), so there is nothing to install
  and no build step for the UI. The same binary has a `serve` subcommand: a development daemon for the
  v1 command protocol, with no HTTP.
- **`socutil-cli`** — a `socat` alternative: connects to a Unix socket and relays stdin/stdout. A
  forking path for shell scripts that need a socket relay without a browser.
- **`shell/tiny`** — a 160 KB static client: relay stdin to a socket, or send one JSON command
  preamble, relay stdin/stdout and exit with the daemon's status. No threads and no allocator, so it
  costs about what starting any process costs (0.58 ms here, against 0.13 ms for a bash builtin and
  1.05 ms for `socutil-cli`). Build it and use it in any shell; see [SHELL.md](SHELL.md) and
  [TINY-PROTOCOL.md](TINY-PROTOCOL.md).

The command side is the v1 protocol in [TINY-PROTOCOL.md](TINY-PROTOCOL.md): a named-command
registry, an argv or named-params call, and one `<exit> <errtext>` status line before stdout. The
descriptor and the optional `sys.help` introspection are in [REGISTRY.md](REGISTRY.md); the Java
client lives in [`java/`](java/), and the Java daemon-side library in [`java-server/`](java-server/).

See [SHELL.md](SHELL.md) for how to call Unix sockets from the shell, and how to skip the fork where
the shell allows it.

Two transports share the relay:

- the **WebSocket byte tunnel** (`/api/ws`), the page's default: raw bytes both ways, no base64, no
  envelope;
- the **tail transport** (`/api/events` + `POST /api/input`), for a line-based socket: send the handshake
  command once, then follow the output as Server-Sent Events.

Sockets are **selected by name, never by path**. A configured directory has a name (`--dir db=/var/run`), a
socket in it is `<dir-name>.<file-name>` (`db.postgres.sock`), and that is the only selector a request may
send. Paths appear in the listing for display and nowhere in a request.

It was written to answer the everyday question *"what is listening on a unix socket right now, and what
does it say?"* without `socat`, `nc`, and a second terminal. The socket side is byte-transparent; the page
shows the bytes as UTF-8 text.

The classic page is **deliberately vanilla** — one self-contained file, no framework, no bundler, no
`node_modules`, no CDN and no network at view time. That is the minimal-UI half of DEC-027 (a JCodeBuddy
decision record, referenced by name because this project lives outside that checkout), and it is what
lets the binary embed the page and a fresh clone run the tool with no JavaScript build step. A page that grows navigation or
review workflows would be a different kind of page; this one is a list, a terminal and a form.

The separate **`/xterm` demo** is the exception: it uses the vendored xterm.js 6.0.0 + fit addon and
JSX6 1.19.1 assets under `src/ui/vendor/`, still with no CDN or build step. It is a full terminal
surface for `protocol:"binary"` sockets; the classic page remains the default byte-terminal UI.

## Build and run

The source is written against **Zig 0.17**, which moved the whole I/O surface (`std.Io`,
`std.process.Init`). A wrong compiler is refused by name instead of producing a wall of mismatched symbols.
`check-zig.mjs` resolves 0.17 via `--zig <path>`, `$ZIG`, the recorded checkout
`D:\wrk\zig\17\zig.exe`, then `zig` on `PATH`, and fails with the path to use.

From the project root:

```sh
bun run build                      # the build, with the Zig this project requires
bun check-zig.mjs                  # just verify the toolchain
zig build                          # only when `zig` on PATH is already 0.17
zig build run -- --dir /run        # build and run, arguments after `--` passed through
```

`bun run build` is `build.mjs`, which resolves the compiler through `check-zig.mjs` and then runs it. That
matters on a machine whose `PATH` has an older Zig first: a bare `zig build` would pick 0.16 and be refused,
while `bun run build` finds the recorded 0.17. A bare `zig build` uses the `zig` on `PATH`; to force a
specific compiler for either form, set `ZIG` (or pass `--zig` to `check-zig.mjs`).

The Java client is a separate Maven module (`java/`), built with JDK 25:

```sh
mvn -o -f java/pom.xml test      # offline; JUnit is test-only, there are no runtime dependencies
```

Its default tests use an in-process fake `AF_UNIX` server, so they need no Zig binary.

```sh
socutil                              # scan the platform defaults, listen on 127.0.0.1:8765
socutil --port 0 /run /tmp           # any free port; names derive from the basenames
socutil --dir db=/var/run --port 9000 # the sockets are named db.<file-name>
socutil --config ./socutil.json      # configured sockets and static roots
socutil --version                    # socutil 0.6.0
```

The other core Zig binaries report their own versions: `socutil-cli --version`, `socutil-fixture --version`,
`socutil-tui --version` (Linux) and `tiny --version` (Linux).

| Option                | Meaning                                                                                 |
| --------------------- | --------------------------------------------------------------------------------------- |
| `--config <path>`     | JSON config: listener, static roots and configured sockets                              |
| `--listen <host>`     | loopback address to bind; also spelled `--host` (default `127.0.0.1`)                   |
| `--port <port>`       | TCP port to bind; `0` picks a free one (default `8765`)                                 |
| `--dir [name=]<path>` | a directory to scan; repeatable, and bare arguments work; default name is the basename  |
| `-h`, `--help`        | usage                                                                                   |
| `-V`, `--version`     | print `socutil <version>`                                                               |

The listener is **loopback-only**: `127.0.0.1`, `::1` or `localhost`. Any other `--listen`/`listen.host`
value is an error (exit 2), not a warning.

With no directory arguments and no `--config`, the defaults are `$XDG_RUNTIME_DIR`, `/tmp`, `/var/run`,
`/run` and `.` on POSIX, and `%TEMP%`, `%TMP%` and `.` on Windows. The startup line prints the URL that was
actually bound, which is what the end-to-end test reads to find its port.

### Configuration file

`--config` adds configured sockets and static websites while keeping the same relay API:

```json
{
  "listen": { "host": "127.0.0.1", "port": 8765 },
  "static": [
    { "url": "/", "dir": "./ui" },
    { "url": "/assets", "dir": "./assets" }
  ],
  "sockets": [
    { "name": "db", "path": "/var/run/postgresql/.s.PGSQL.5432", "protocol": "raw" },
    { "name": "fsmeta", "path": "/run/fsmeta.sock", "protocol": "socutil" },
    {
      "name": "tui",
      "path": "/run/app.sock",
      "protocol": "binary",
      "command": "app.tui",
      "args": ["--plain"],
      "cwd": "/work"
    }
  ]
}
```

- `listen` is optional (default `127.0.0.1:8765`); CLI `--listen`/`--port` override it.
- `static[].dir` is relative to the config file, or absolute. A `/` root replaces the embedded page;
  without one, the embedded page stays at `/`. Prefixes may overlap and the longest wins; `/api` is
  reserved, a missing file under a configured root is `404` (never the embedded page), and `/` or a
  directory URL ending `/` serves `index.html`.
- `sockets[].path` must be absolute and is never accepted from an HTTP request. The public `name`
  (`[A-Za-z0-9._-]+`) is unique; requests use only that name. `protocol` is `raw` (default, byte-exact),
  `socutil` (the first status line is parsed and hidden, then stdout is relayed), or `binary` (framed
  terminal protocol).
- A `binary` socket requires a non-empty `command`; `args` is an optional array of strings and `cwd` an
  optional absolute path (default `/`). The browser builds its client HELLO from that trusted metadata,
  and binary sockets are WebSocket-only. `command`, `args` and `cwd` are rejected on `raw`/`socutil`
  sockets.
- CLI `--dir` adds scanned sockets alongside configured ones. `/api/sockets` lists configured sockets
  first, then scanned ones, each with its `protocol`; binary entries also carry `command`, `args` and `cwd`.
- Unknown or duplicate keys at any level are rejected, as are relative socket paths, duplicate names or
  paths, bad static URLs and missing static directories. Config errors print a reason and exit 2.

## Command protocol

`socutil serve <socket-path>` is a small development daemon for the v1 command protocol: one
`AF_UNIX` listener, no HTTP, and a built-in registry of `echo`, `status` and `sys.help`. It is built
from the same library an embedding daemon uses, so it is also the thing to point a new client at.

```sh
socutil serve /tmp/socutil-dev.sock
tiny --socket /tmp/socutil-dev.sock sys.help --info
tiny --socket /tmp/socutil-dev.sock sys.help --json
printf 'hello\n' | tiny --socket /tmp/socutil-dev.sock echo
tiny --socket /tmp/socutil-dev.sock status --code 7   # exits 7
```

A command is a dot-separated method name (`scan`, `git.status`), never a path. The request carries
exactly one of `args` (argv, what `tiny` sends) or `params` (named values, what Java sends); the
response is one status line, `<exit> <errtext>\n`, followed by raw stdout. `0` is success, a positive
value is the exit code, and a negative value is `-signal`. `tiny` writes `errtext` to stderr; there
is no separate stderr channel in the protocol. The details are
[TINY-PROTOCOL.md](TINY-PROTOCOL.md) and [REGISTRY.md](REGISTRY.md).

Both envelopes also carry an optional `tty` object — `{"stdin":true,"stdout":false,"stderr":true}` —
or `null`/an absent key when the client cannot tell. It reports whether the caller's streams are
terminals, which is what lets a command choose ANSI/TUI output without guessing from `TERM`.

`socutil serve` also accepts the binary framed terminal protocol on the same socket: a first byte of
`0x01` starts a HELLO/STDIN/STDOUT/RESIZE/CANCEL/EXIT session, while `{` remains JSON v1 exactly as
above. The Linux-only `socutil-tui` bridge is a thin raw-terminal client for it:

```sh
socutil-tui --socket /tmp/socutil-dev.sock <command> [args...]
socutil-tui /tmp/socutil-dev.sock <command> [args...]   # or set TUI_SOCKET
```

It sends the client HELLO, relays terminal bytes, turns Ctrl-C into CANCEL, forwards SIGWINCH as
RESIZE, and restores the terminal on every exit path. It is intentionally a **dumb transport bridge**,
not a terminal emulator: it does not enter/leave the alternate screen, clear scrollback, position the
cursor, interpret ANSI, or implement line editing. The daemon command owns the screen and sends those
sequences itself.

A client whose stdin reaches EOF sends `STDIN_EOF` (`0x08`); the daemon sees end-of-input without a
cancel, so a piped command can finish normally. `CANCEL` remains the deliberate stop.

That is deliberate. The daemon's TUI code must be reusable and testable in its own TUI/test harness;
**testing a daemon command does not require `socutil-tui`**. The bridge exists to prove the socket and
terminal integration, not to be a dependency of the command. The same command also works through the
Java bridge and `/xterm`. `socutil-tui --version` prints `socutil-tui 0.6.0`.

The browser equivalent is `/xterm` (linked from the classic page). It uses the vendored xterm.js +
fit addon and JSX6 assets, lists only `protocol:"binary"` sockets, sends the same binary HELLO, and
maps terminal input/resize/Ctrl-C to STDIN/RESIZE/CANCEL. It is a full ANSI terminal surface; the
classic page remains the raw text surface. The third-party files and licenses are listed in
[`src/ui/vendor/NOTICE.md`](src/ui/vendor/NOTICE.md). A runnable daemon and config are in
[`examples/xterm-demo.py`](examples/xterm-demo.py) and
[`examples/xterm-demo.json`](examples/xterm-demo.json); see
[`examples/README.md`](examples/README.md) for the two-terminal WSL setup.

The Java client is `hr.hrg.socutil` under [`java/`](java/), JDK 25, no runtime dependencies and
client-only:

```java
try (SocutilClient client = SocutilClient.connect(Path.of("/tmp/socutil-dev.sock"))) {
    Schema schema = client.schema();
    CallResult result = client.call("echo", List.of(), stdin, stdout);
    int status = result.status();
}
```

Every call opens its own connection because v1 is one call per connection. The HTTP UI stays what it
was: a raw relay over sockets selected by name; no HTTP endpoint invokes commands in this step.
The optional `withTty(Tty)` reports the caller's stdin/stdout/stderr shape; it is omitted by
default, which the daemon treats as “not reported”.

A separate Java TUI bridge lives in [`java-tui/`](java-tui/) (`hr.hrg.socutil.tui`). It is a standalone
Maven module using JLine 3 and does not add a dependency to the core client. It is the same dumb
transport contract: raw mode, binary frames, STDIN/STDOUT, RESIZE, Ctrl-C → CANCEL, terminal restore,
and no screen/redraw logic. Its HELLO reports `isatty` for its own stdin/stdout/stderr, or `null` when
the native check is unavailable. The command stays testable without this module. Tests need only a
fake `AF_UNIX` server, not a TTY:

```sh
mvn -o -B -f java-tui/pom.xml test
mvn -o -B -f java-tui/pom.xml package dependency:build-classpath \
  -Dmdep.outputFile=java-tui/target/classpath.txt
java --enable-native-access=ALL-UNNAMED \
  -cp "java-tui/target/classes:$(cat java-tui/target/classpath.txt)" \
  hr.hrg.socutil.tui.Main --socket /tmp/socutil-dev.sock <command> [args...]
```

The Java bridge reports `socutil-tui 0.6.0`; use `--enable-native-access=ALL-UNNAMED` for the JLine FFM
provider. (`java-tui/` is not part of the core `java/` artifact.)

A **daemon-side** Java library lives in [`java-server/`](java-server/) (`hr.hrg.socutil.server`).
It binds the AF_UNIX listener, serves v1 and binary sessions, exposes `TuiContext` with
stdin/stdout/size/tty/resize/cancel, and provides `Screen` ANSI helpers plus a `Pty` runner for
existing programs (`htop`, `vim`, …). It has no runtime dependencies; the PTY runner uses
`java.lang.foreign` on Linux and needs `--enable-native-access=ALL-UNNAMED`.

```sh
mvn -o -B -f java-server/pom.xml test
```

The shared conformance fixture is a separate test-only executable, `socutil-fixture`, built from
`src/fixture.zig` and installed by `zig build`. Its fixed registry and the v1 vectors live in
[`conformance/command-registry/`](conformance/command-registry/); the binary terminal vectors
(`tty` in the HELLO and `STDIN_EOF`) live in [`conformance/terminal/`](conformance/terminal/). The
fixture is not part of a release archive.

## Binary releases

GitHub Releases carry prebuilt binaries for Linux (x86_64/aarch64, static musl), macOS (x86_64/aarch64) and Windows
(x86_64): <https://github.com/hrgdavor/socutil/releases>. Each archive contains `socutil`, `socutil-cli`, `README.md`,
`SHELL.md`, `TINY-PROTOCOL.md` and `REGISTRY.md`; the Linux archives also contain the statically linked `tiny` shell
client and the `socutil-tui` terminal bridge. The conformance fixture `socutil-fixture` is built by `zig build` for
local/CI use but is deliberately not copied into these archives. The release is published by
[`.github/workflows/release.yml`](.github/workflows/release.yml) when a `v*` tag is pushed.

## Names, not paths

This is the API's central rule: **no request carries a filesystem path.** A request chooses a socket by
name; it cannot express a path at all.

- Each configured directory has a name: explicit with `--dir name=/path`, otherwise its basename
  (`/var/run` → `run`). The name is restricted to letters, digits, `-` and `_`, and made unique
  (`run`, `run-2`) so it can never contain a separator or a dot.
- A socket's name is `<directory-name>.<file-name>`, e.g. `run.postgres.sock`. That is what
  `/api/sockets` lists and what `/api/events` and `/api/ws` accept. A socket from `--config` uses its
  configured public `name` instead and is listed before the scanned sockets.
- The server resolves a configured name against the config first, then a scanned name against a **fresh
  scan of the configured directories**. An unknown name — and a path sent where a name belongs is just an
  unknown name — is `404`. Nothing from a request is ever joined into a path, so a request can only reach
  a socket those directories or the config contain.
- The listing still shows `dir`, `path` and `file` for display and for copy/paste into a shell. They are
  output only.

## How a socket is recognised

Discovery differs by platform, and the difference is not cosmetic:

- **POSIX** — the directory entry reports `File.Kind.unix_domain_socket`, or a stat of it does; that is
  authoritative.
- **Windows** — an `AF_UNIX` socket is a reparse point. A directory entry shows up as a symlink and
  `statFile` fails with `IO_REPARSE_TAG_NOT_HANDLED`, so there is no portable way to tell it from an
  ordinary symlink without connecting. Windows therefore uses the **name convention**: an entry ending in
  `.sock` or `.socket` is offered as a socket, and so is one whose whole name is `socket` — both
  case-insensitive. The bare name exists because an endpoint is not always spelled with a suffix: fs-meta
  publishes `<root>/.fs-meta/socket`, and on Windows, where `stat` cannot follow the reparse point, that
  name is all the scanner has, so without it that directory listed nothing at all. Name your Windows
  sockets accordingly.

A directory that cannot be opened is logged and skipped — one bad default directory must not hide the
sockets in the rest.

## HTTP API

Every plain response uses `connection: close`; a WebSocket request upgrades instead and stays open.

| Request                          | Response                                                                     |
| -------------------------------- | ---------------------------------------------------------------------------- |
| `GET /`                          | the embedded page, or the configured `/` static root's `index.html`          |
| `GET /app.js`, `GET /style.css`  | the embedded assets (when no `/` static root is configured)                  |
| `GET /api/sockets`               | `{"dirs":[{"name","path"}],"sockets":[{"name","file","dirName","dir","path","protocol",...}]}` — configured first, then a fresh scan; a binary entry also has `command`, `args`, `cwd` |
| `GET /api/events?id=&name=`      | an SSE stream for one listed socket: `ready`, then `out` events, then `exit`; binary sockets require `/api/ws` |
| `GET /api/ws?id=&name=`          | a WebSocket byte tunnel (see below); a plain request is `426`                |
| `POST /api/input?id=`            | writes the request body to the socket; `{"ok":true,"written":<bytes>}`       |
| `POST /api/close?id=`            | shuts the socket down and ends the session                                   |
| `GET /favicon.ico`               | `204` when no static root handles it                                         |

`name` is a configured public name, or `<directory-name>.<file-name>` for a socket the fresh scan finds:
the request never carries a path, and a name the server cannot resolve is `404`. Session ids are 1–64
alphanumeric, `-` or `_` characters, and identify the live connection on later `POST`s for either
transport.

With `--dir db=/var/run`, the socket `/var/run/postgres.sock` is listed as:

```json
{"name":"db.postgres.sock","file":"postgres.sock","dirName":"db","dir":"/var/run","path":"/var/run/postgres.sock","protocol":"raw"}
```

and every request refers to it as `name=db.postgres.sock`. A configured socket appears first in the
listing with the same fields derived from its path and its configured `protocol`.

The page uses the tunnel by default; add `?transport=sse` to the page URL to use the tail transport.
A binary socket is WebSocket-only and appears with its `binary` protocol; selecting it sends the client
HELLO from the configured command/args/cwd, measures the output area for the initial size, sends RESIZE
on window changes and exposes a Cancel action that sends CANCEL. Its input row sends binary STDIN frames;
responses are reassembled from binary WebSocket messages and STDOUT is shown as text. There is no
alternate screen or ANSI terminal emulator behind that surface.

The SSE stream carries three event types:

```
event: ready
data: {"id":"…","path":"…"}

event: out
data: {"b":"<base64 of the socket bytes>"}

event: exit
data: {"reason":"eof","status":0,"errtext":""}
```

`out` data is base64 so arbitrary bytes survive the text protocol; the page decodes it with one streaming
`TextDecoder` per session, so a multi-byte character split across chunks is still decoded once. A
`: keepalive` comment is sent after about 15 seconds of silence. The reason on `exit` is one of `eof`,
`reset`, `closed`, `timeout`, `canceled`, `io error`, or `buffer overflow`. A failed keepalive write is how
a vanished browser is noticed, which then shuts the socket down.

For a `socutil` socket the first status line is consumed by the server and never appears in `out`:
`status` and `errtext` are added to the `exit` event, and the WebSocket close reason becomes
`exit <status>: <errtext>` (or `exit <status>` when errtext is empty). `raw` sockets have no status
fields and their bytes are relayed exactly.

### The WebSocket tunnel (`/api/ws`)

`GET /api/ws?id=<id>&name=<name>` upgrades a standard WebSocket (`sec-websocket-version: 13`; any other
version is `400`, and a plain request is `426`). After the `101`:

- the server sends one **binary** frame per read from the unix socket, up to 64 KiB;
- every **text or binary** frame from the browser is written to the socket unchanged — no newline is
  added and nothing is interpreted;
- a ping is answered with a pong, and the server pings after about 15 seconds of silence;
- a socket EOF closes with code `1000` and the reason, a frame over the read buffer is refused with
  `1009` (`message too big`), and a close frame from the browser shuts the socket down;
- for a `socutil` socket the first status line is consumed before any binary frame and the close reason
  carries `exit <status>: <errtext>`; a `binary` socket is relayed byte-for-byte and the page interprets
  its HELLO/STDOUT/EXIT frames.

The transport does **not** reassemble WebSocket fragments and does not grow a buffer to fit a message: one
frame must fit the 64 KiB read buffer, and a protocol that needs to move more uses its own continuation.
That limit is a constant today and can become a flag; nothing above it has to change.

Errors are JSON `{"error":"…"}` with these statuses: `400` missing/invalid id, name or WebSocket version,
`404` unknown session or socket name, `405` wrong method (with `Allow`), `409` session id already in use,
`413` a body of 64 KiB or more, `426` `/api/ws` without an upgrade, `502` the socket could not be connected
to or written.

## What it is not

- **Not authenticated, by design.** It is a local tool: it binds `127.0.0.1` and has no access control.
  Exposing it is a decision for a proxy — Caddy, nginx, or whatever fronts it — which is also where TLS and
  authentication belong. The code does not grow its own.
- **Never path-driven.** No endpoint reads a path from a request. The worst a malformed or hostile request
  can do is name a socket that is not in the scan, which is a `404`; it cannot reach a file the configured
  directories do not contain.
- **The classic page types text; `/xterm` is the binary/ANSI surface.** The classic input box encodes what
  you type as UTF-8 and appends a newline, and it renders output as UTF-8 text. The WebSocket transport
  itself passes bytes unchanged in both directions; `/xterm` uses that to carry binary frames and render
  ANSI.
- **Bounded.** Up to 1 MiB of unread socket output is buffered per session; beyond that a `raw` or `socutil`
  session drops the oldest half, while a `binary` session closes instead of truncating a frame. A WebSocket
  message must fit the 64 KiB read buffer.
- **`serve` is a development mode, not a service.** It hosts `echo`, `status` and `sys.help` on one
  `AF_UNIX` socket and has no HTTP; a real daemon owns its own socket and registry and calls the
  library. There is no HTTP method-invocation endpoint; a binary page names its command in the HELLO, as
  the protocol requires.

## Tests

```sh
bun run build      # -> zig-out/bin/socutil[.exe], socutil-cli[.exe] and socutil-fixture[.exe]
bun run test       # the default suite: toolchain check, end-to-end test, CLI test
zig build test     # unit tests, the v1 end-to-end suite, and the shared conformance vectors
mvn -o -f java/pom.xml test   # the Java client, including the same conformance call cases
mvn -o -f java-server/pom.xml test   # the Java daemon-side library (PTY tests on Linux)
bun run test:ui    # opt-in: the page in a real browser
```

`zig build test` and the Java suite both read
`conformance/command-registry/vectors-v1.json`; the fixture's `sys.help --json` is checked against
`fixture-v1.json`, and `conformance/terminal/vectors-binary.json` covers the terminal protocol. The
Zig runner covers `call`, `wire` and binary cases; the Java runner covers the v1 `call` cases (the
server-side wire and binary cases are Zig-only by design).

Full detail on what each test covers: [TESTING.md](TESTING.md).

## Layout

| Path                            | What it is                                                                                          |
| ------------------------------- | --------------------------------------------------------------------------------------------------- |
| `src/lib.zig`                   | the library root: `Config`, `run`, `runServe`, re-exports `server`, `sockets`, `registry`, `serve`  |
| `src/main.zig`                  | the `socutil` binary: argument parsing, config loading, defaults, HTTP listener, `serve` subcommand |
| `src/cli.zig`                   | the `socutil-cli` binary: a `socat` alternative, stdin/stdout relay                                 |
| `src/http_config.zig`           | strict `--config` JSON parsing and validation: loopback, static roots, configured sockets           |
| `src/static.zig`                | safe static-file resolution, MIME types, traversal and symlink-escape refusal                       |
| `src/server.zig`                | HTTP routing, static mounts, the SSE tail and WebSocket tunnel, session lifecycle                   |
| `src/sockets.zig`               | socket discovery and the platform rules above                                                       |
| `src/registry.zig`              | the command registry: descriptors, both binders, `sys.help`                                         |
| `src/serve.zig`                 | the v1 and binary-frame server: AF_UNIX listener, request/frame parser, dev registry                |
| `src/serve_test.zig`            | the v1 end-to-end tests over a real socket                                                          |
| `src/fixture.zig`               | `socutil-fixture`: the fixed conformance registry and its executable                                |
| `src/conformance_test.zig`      | the Zig runner for the shared conformance vectors                                                   |
| `src/ui/`                       | the page, script and stylesheet, embedded at build time                                             |
| `java/`                         | `hr.hrg.socutil`, the JDK 25 v1 client (client-only, no runtime deps)                               |
| `java-tui/`                     | the standalone JDK 25 JLine binary TUI bridge (`hr.hrg.socutil.tui`)                                |
| `java-server/`                  | `hr.hrg.socutil.server`, the Java daemon library: listener, v1, binary TUI, Screen, PTY             |
| `conformance/command-registry/` | the fixture registry, `sys.help` envelope and shared `call`/`wire` vectors                          |
| `conformance/terminal/`         | the binary terminal vectors: HELLO `tty`, `STDIN_EOF`                                              |
| `TINY-PROTOCOL.md`              | the v1 wire: request, status line, limits, security                                                 |
| `REGISTRY.md`                   | the command names, descriptor schema and `sys.help` pattern                                         |
| `SHELL.md`                      | calling Unix sockets from the shell; fork-skipping per shell                                        |
| `shell/sock.zig`                | the bash loadable builtin: connect, half-close, close (see SHELL.md)                                |
| `shell/socutil_tui.zig`         | the Linux-only `socutil-tui` bridge: raw terminal + binary frames                                   |
| `src/binary.zig`                | the binary frame codec, hello size, stdin queue and frame writer                                    |
| `check-zig.mjs`                 | toolchain check: says which Zig to use instead of failing vaguely                                   |
| `e2e.mjs`                       | end-to-end: embedded UI, config/static, configured+scanned sockets, both transports                 |
| `cli-test.mjs`                  | the CLI against a live fs-meta socket, frame by frame                                               |
| `ui-smoke.mjs`                  | the page exercised in a real browser, both transports                                               |
| `run-tests.mjs`                 | the `bun run test` runner: order, timeouts, summary, exit code                                      |
| `package.json`                  | the house scripts: `test`, `test:ui`, `build`                                                       |
