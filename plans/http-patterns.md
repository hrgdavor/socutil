# HTTP patterns — Step 2

**Status: implemented.** The code is `src/http_config.zig` (strict config), `src/static.zig` (safe
static resolution), and the static/relay paths in `src/server.zig`; unit tests live beside them and the config
scenario is in `e2e.mjs`. The `binary` socket protocol and its browser WebSocket path are the Step 3 Phase 2
extension to this surface. This is the HTTP surface for the command-registry era: a configurable static
front end and a byte relay to configured Unix sockets. It is not a method-call API; the browser may relay
bytes, not invoke commands directly. The socket protocol is [TINY-PROTOCOL.md](../TINY-PROTOCOL.md); the
registry is [REGISTRY.md](../REGISTRY.md).

## 1. Scope

- One HTTP listener, loopback only.
- A JSON config selects the listener, static folders and the sockets that may be relayed.
- A socket is addressed over HTTP by its **public name** in the existing query parameter:
  `/api/ws?name=<public>`, `/api/events?name=<public>`, `/api/input?id=<session>`, `/api/close?id=<session>`.
- `raw` sockets are relayed byte-exactly. `socutil` sockets have the first status line stripped and surfaced as
  status/errtext while stdout is relayed. `binary` sockets relay the framed terminal traffic byte-exactly and are
  WebSocket-only.
- The UI stays the existing raw terminal plus socket list. A configured `/` static root replaces the embedded page;
  a custom page can use the same API.
- No HTTP endpoint invokes a command. The browser can type command bytes into the relay, exactly as a terminal user
  could; that is byte relay, not a method API.

## 2. Config file

Selected with `socutil --config <path>`. Without `--config`, the existing CLI behavior and embedded UI are unchanged.
CLI `--listen`/`--port` override the config; CLI `--dir` adds scanned directories alongside configured sockets.
Unknown keys at any level are rejected. Relative `static[].dir` paths resolve relative to the config file’s directory;
socket `path` values must be absolute.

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

| field                | required | rules                                                                            |
| -------------------- | -------- | -------------------------------------------------------------------------------- |
| `listen.host`        | no       | must be loopback (`127.0.0.1`, `::1`, `localhost`); default `127.0.0.1`          |
| `listen.port`        | no       | `0` means any free port; default `8765`                                          |
| `static[].url`       | yes      | absolute URL prefix beginning `/`; `/` is the main page root; `/api` is reserved |
| `static[].dir`       | yes      | directory on disk; relative to the config file, or absolute                      |
| `sockets[].name`     | yes      | public selector: `[A-Za-z0-9._-]+`, unique, no `/` or `\`                        |
| `sockets[].path`     | yes      | absolute Unix socket path; never accepted from a request                         |
| `sockets[].protocol` | no       | `raw` (default), `socutil`, or `binary`                                          |
| `sockets[].command`  | binary   | non-empty command for the browser HELLO; rejected on raw/socutil                 |
| `sockets[].args`     | no       | binary only: array of strings for the browser HELLO                              |
| `sockets[].cwd`      | no       | binary only: absolute path for the browser HELLO; default `/`                    |

- At most one `static` entry may use `/`; additional prefixes may overlap, and the longest matching prefix wins.
- If no `static` entry uses `/`, the embedded UI remains at `/`; other static prefixes are still served.
- If a static root is configured, a missing file is 404; there is no fallback to the embedded page.
- Static requests never fall through to `/api` routes; API routes always win.

## 3. Static file serving

- URL path is percent-decoded, normalized and checked segment by segment; `..` is rejected, never resolved.
- The resolved filesystem path must stay under its configured root. Symlinks that escape the root are refused.
- `/` and a directory URL ending `/` serve `index.html`.
- A directory URL without a trailing slash redirects to the slash form.
- Content types cover at least: `.html`, `.css`, `.js`, `.mjs`, `.json`, `.svg`, `.png`, `.jpg`, `.jpeg`, `.gif`,
  `.ico`, `.txt`, `.wasm`; unknown extensions use `application/octet-stream`.
- `HEAD` behaves like `GET` without a body; other methods are 405.

## 4. Socket list and relay

`GET /api/sockets` lists configured sockets and scanned `--dir` sockets. Each entry keeps the existing UI shape
(`name`, `file`, `dir`, `path`) and adds `protocol`. A `binary` entry additionally carries `command`, `args` and
`cwd` so the page can build its client HELLO; scanned sockets have no binary metadata.

- A name resolves against configured sockets first, then scanned names. Duplicate names are a config error.
- A request never supplies a path; only the public name is accepted.
- `raw`: bytes are relayed unchanged in both directions.
- `socutil`: the server reads the first LF-terminated status line from the socket, parses it (`<exit> <errtext>` or
  bare `<errtext>` assumed 1), relays everything after the line, and surfaces the status/errtext on the SSE `exit`
  event or the WebSocket close reason. The status line is never rendered as terminal output.
- `binary`: bytes are relayed unchanged, with no status-line parsing and no SSE exit event. The browser uses the
  WebSocket tunnel only, sends a client HELLO built from the configured `command`/`args`/`cwd`, then exchanges
  binary frames. `/api/events` and `/api/input` reject a binary socket.
- The relay remains one session per connection; no method-aware HTTP endpoint exists.

## 5. Security

- The listener is loopback-only; a non-loopback `listen.host` is a config error, not a warning.
- There is no authentication in this step. The boundary is the loopback bind plus the Unix socket permissions.
- Config is trusted input; it may name any socket and static directory. Requests are untrusted: names only, no paths.
- No HTTP endpoint calls `sys.help`, invokes a command, or interprets command arguments. The relay carries bytes.
- Static path traversal and symlink escape are rejected as described above.
- The existing owner-only/same-uid rules on the Unix sockets are unchanged.

## 6. Schema cache

The chosen UI is the raw terminal, so it does **not** fetch `sys.help --json`. The decision “cache until manual
refresh” applies when a schema-aware UI is added; this step adds no schema endpoint and no cache. A custom static page
that wants schemas can relay `sys.help --json` itself, within the same relay-only rule.

## 7. Acceptance

- `--config` parses a valid file; unknown keys, duplicate names, non-loopback hosts, bad URLs and relative socket paths
  fail with a clear exit-2 message.
- A `/` static root replaces the embedded UI; `/assets`-style prefixes serve their folders; traversal and symlink
  escape are rejected.
- `/api/sockets` lists configured and scanned sockets with `protocol`, plus binary metadata.
- `raw` sockets are byte-exact; `socutil` sockets hide the status line and surface status/errtext; `binary` sockets
  relay frames and the page builds its HELLO from the configured metadata.
- The existing HTTP e2e tests still pass unchanged when no config is given.
- Config, static, relay and security behavior have tests; the browser smoke test remains opt-in.

## 8. Not in this step

- Method invocation over HTTP (no `/api/call`).
- Per-socket URL mounts; the selector stays `?name=`.
- Schema-driven UI or forms.
- Java HTTP server.
- A full ANSI terminal emulator; the binary browser path uses the existing text surface.
