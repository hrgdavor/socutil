# Tests

From the project root, build once, then run the default suite with one command:

```sh
bun run build      # -> zig-out/bin/socutil[.exe], socutil-cli[.exe], socutil-fixture[.exe]
bun run test       # the default suite: toolchain check, end-to-end test, CLI test
zig build test     # Zig unit tests + v1 end-to-end + shared conformance vectors
mvn -o -f java/pom.xml test       # the Java client and conformance call cases
mvn -o -f java-tui/pom.xml test   # the standalone JLine TUI module
mvn -o -f java-server/pom.xml test # the Java daemon-side library (PTY tests on Linux)
```

`bun run test` runs `run-tests.mjs`, which executes the steps below in order and stops at the first
failure. The runner only orchestrates — order, a bounded timeout per step, one line per step, a final
summary and a non-zero exit — and each script keeps its own assertions and `ok`/`PASS` output. A missing
build artifact is reported with the command that produces it (`bun run build`) rather than being skipped.

| Script          | What it covers                                                      | In `bun run test`     |
| --------------- | ------------------------------------------------------------------- | --------------------- |
| `check-zig.mjs` | resolves and validates the Zig 0.17 toolchain                       | yes, first            |
| `e2e.mjs`       | HTTP server end to end: embedded UI, config/static, both transports | yes                   |
| `cli-test.mjs`  | `socutil-cli` against a live fs-meta socket                         | yes                   |
| `ui-smoke.mjs`  | the classic page and `/xterm` demo in a real browser                | no, `bun run test:ui` |

The browser smoke test needs a real Chromium-compatible browser and is slow, so it is opt-in:

```sh
bun run test:ui    # bun ui-smoke.mjs
```

The UI smoke covers the classic page and the self-contained `/xterm` demo: it checks that the
vendored xterm.js/JSX6 page loads, sends one configured binary HELLO, renders STDOUT, and sends
CANCEL. The xterm assets are embedded in the binary, so no network is needed at view time.
 
The Zig unit tests are separate (`zig build test`): session-id validation, query decoding, JSON escaping,
static/config parsing, status-line parsing, suffixes, and now the command registry and v1 server.
`bun run test` is the process-level suite.

`zig build test` covers the HTTP Step 2 surface too:

- `src/http_config.zig` — strict JSON: unknown and duplicate keys at every level, loopback hosts,
  absolute socket paths, unique names/paths, `/api` reservation, one `/` root, static-directory
  resolution relative to the config file, and protocol defaults;
- `src/static.zig` — percent decoding, `..` rejection, root confinement, symlink-escape refusal,
  file/directory/missing resolution, MIME types and HEAD/405-compatible file reads;
- `src/server.zig` — static mount boundary and longest-prefix matching, status-line parsing
  (`<exit> <errtext>`, bare errtext, empty response, negative/overflow), and the existing relay
  lifecycle.

`e2e.mjs` adds a second server with `--config`: a `/` root replacing the embedded page, a longest-prefix
`/assets` mount, directory redirects, 404 without embedded fallback, traversal and symlink-escape
refusal, HEAD/405, configured+scanned `/api/sockets` order and `protocol`, raw byte-exact relay, and
`socutil` status-line stripping surfaced through SSE and the WebSocket close reason. It also proves
`--port` overrides a config port and `--dir` adds scanned sockets.

`zig build test` covers the command protocol in two layers:

- binary framing and the terminal session in `src/binary.zig` and `src/serve_test.zig`: HELLO
  exchange and opaque session, initial size, STDIN/STDOUT frames, resize callback, cancel -> 130,
  handler errors -> EXIT 1, invalid flags/length/type/hello, first-byte detection and silent close,
  `STDIN_EOF` ending input without cancel, plus the unchanged JSON v1 empty-preamble regression;
- client `tty` metadata in `src/serve_test.zig`: the object in v1 and binary HELLO, `null` and an
  absent key as “not reported”, and rejection of a partial, extra or non-boolean object;
- unit tests in `src/registry.zig` and `src/serve.zig` — name grammar, descriptor validation, both
  binders sharing defaults and errors, request-envelope parsing (exactly one shape, duplicate keys,
  limits, UTF-8/NUL), `sys.help` modes and the status-line codec;
- deterministic fuzz/property tests in `src/fuzz_test.zig`: seeded random inputs up to the 1 MiB
  preamble boundary against `parseRequest`/`parseHello`, and random/truncated/oversized frame headers
  and payloads. Fixed seeds and arenas keep them bounded; no external fuzzer, network or threads;
- stability pins in `src/stability_test.zig`: JSON/binary protocol versions, frame type IDs and limits,
  HTTP protocol names/loopback rule, and SHA-256 hashes of the vendored xterm.js/JSX6 assets;
- an end-to-end suite in `src/serve_test.zig` over a real `AF_UNIX` listener with a **test-only
  registry** (`args`, `echo`, `status`, `signal`, `empty`, `stream`, `sys.help`): args/params
  equivalence, positive/negative/empty statuses, stdin bytes preserved after the request line,
  protocol rejections as bare errtext lines (assumed status 1), and a client disconnect stopping a
  streaming handler.

The shared conformance suite is [`conformance/command-registry/`](conformance/command-registry/).
It is separate from the implementation tests above and is deliberately authored from
[TINY-PROTOCOL.md](TINY-PROTOCOL.md) and [REGISTRY.md](REGISTRY.md), not generated from one
implementation:

- `socutil-fixture` (`src/fixture.zig`) is a fixed, compiled-in registry (`echo`, `args`, `status`,
  `fail`, `signal`, `empty`, `stream`, `env`, `cwd`, `tty`, `sys.help`) over one `AF_UNIX` socket. `zig
  build` installs it; release archives do not copy it.
- `vectors-v1.json` has `call` cases (method, shape, args or params, cwd, env, tty, stdin, expected
  status/errtext/stdout) and `wire` cases (exact request bytes, status, `errtext_contains`, close).
  `<ROOT>` is the runner's temporary directory; binary fields are base64.
- `src/conformance_test.zig` runs every case against the fixture and compares the fixture's `sys.help
  --json` semantically with `fixture-v1.json`. It is imported by `src/lib.zig`'s test block, so
  `zig build test` runs it. The vector file is resolved from the repo root, then one directory up;
  a missing file fails clearly rather than skipping.
- `conformance/terminal/vectors-binary.json` is the binary companion: HELLO `tty`, `null`/absent
  tty, and `STDIN_EOF` cases. The same runner starts the fixture and drives a real binary session.
- `java/src/test/java/hr/hrg/socutil/ConformanceTest.java` reads the same vectors and runs the `call`
  cases against a fresh `FakeDaemon` per case, checking the encoded request (command, args or params,
  cwd, stdin, env, tty), status and stdout; it parses `fixture-v1.json` as a `Schema`.
  `WireConformanceTest` runs the `wire` cases against the real fixture, and skips cleanly when it is
  absent. Surefire runs in `java/`, so the runner resolves `../conformance/...` first.

`conformance/command-registry/README.md` documents the fixture, the vector format and how an
external implementation can run the same cases.

The Java client has its own Maven module and test suite:

```sh
JAVA_HOME="C:\Program Files\Java\jdk-25" mvn -o -f java/pom.xml test
```

It runs JUnit against an in-process fake `AF_UNIX` server, so no Zig binary is needed for the normal
tests: request encoding for both shapes, the status line (0, positive, `-signal`, empty response,
bare errtext, no-LF line), `sys.help --json` schema parsing, `errorText`, stdin/stdout relay, the
error cases, and the shared conformance `call` cases (`ConformanceTest`). `WireValidationTest` covers
the client-validatable wire rules independently of the fixture. When `zig-out/bin/socutil-fixture`
(or `$SOCUTIL_FIXTURE`) is present, `WireConformanceTest` starts it on a temporary socket and runs all
`kind:"wire"` vectors over a raw `AF_UNIX` socket; otherwise that test skips with a clear message. CI
installs Zig, builds the fixture, and then runs the same Maven command under JDK 25.

The standalone Java TUI bridge is a second module:

```sh
JAVA_HOME="C:\Program Files\Java\jdk-25" mvn -o -B -f java-tui/pom.xml test
```

Its 20 tests cover the local frame codec (round trip, flags, type, STDIN_EOF, 16 MiB/1 MiB limits), EXIT status
mapping, server HELLO parsing, and a real `AF_UNIX` fake server for client HELLO fields/env/tty, server
HELLO, STDIN/STDOUT, RESIZE, CANCEL -> EXIT 130 and malformed frames. The module has no test-time TTY
requirement; a separate dumb-terminal process smoke sends Ctrl-C through the bridge and confirms CANCEL
and exit 130. CI runs the same Maven command in a separate `java-tui` job under JDK 25.

The Java daemon-side library is a third module:

```sh
mvn -o -B -f java-server/pom.xml test
```

Its 15 tests cover the frame codec and limits, the v1 request/status path, binary HELLO, stdin,
stdout, `STDIN_EOF`, resize, cancel → EXIT 130, the tty report, v1-command-over-binary fallback, unknown
commands, and the Screen ANSI sequences. Three PTY tests are Linux-only: they run `/bin/sh` on a
pseudo-terminal and check output, resize (`stty size`) and cancel (a signal status). The module
needs no Zig binary.

The end-to-end test builds nothing: build first (it says so if the binary is missing). It starts the
server on port 0, reads the port from the server's own startup line, and drives a real unix socket with a
greeting, an echo round trip, a clean `EOF` exit, and the error statuses above, over both transports. It
selects the socket by the name the listing returned, refuses a path sent as a name, and proves a `path`
parameter is not a selector at all. The WebSocket half also checks the 64 KiB refusal (`1009`), the version
check and the upgrade requirement. Its fixture lives under the project's `.tmp/socutil-e2e/`, and it
always tears the process and socket down, including on failure. Use `--exe <path>` to test another build.

The CLI test needs both binaries: `zig-out/bin/socutil-cli[.exe]` from this project and
`../fs-meta/zig-out/bin/fsmeta[.exe]` from fs-meta (`FSMETA_DIR` overrides that location). It creates a
scratch trio under fs-meta's `.tmp/`, serves it with `fsmeta serve <root>`, and drives `socutil-cli` over
`<root>/.fs-meta/socket`. It checks the HELLO frame byte for byte, that the greeting arrives before any
`SUBSCRIBE` and with stdin still open, the replayed `START_BATCH`/`CHANGE_ENTRY`/`END_BATCH` frames, and
that the client exits 0 when the peer closes even though stdin never did. Every wait is bounded, a 45 s
watchdog turns a stuck run into a failure, and `--exe`/`--fsmeta` test other builds.

The browser test is the half the end-to-end test cannot see — the page's own `WebSocket`/`EventSource`
wiring, base64 or binary decoding, form, status line, and the name it sends — driven over the Chrome
DevTools Protocol. It runs the same scenario twice: the default tunnel, then the page reloaded with
`?transport=sse`. It looks for Chrome or a Chromium on the usual paths (`CHROME`, or `--chrome <path>`,
overrides that) and prints `SKIP` and exits 0 when none is installed; the server-side test is the mandatory
one, and this one is an enhancement. Its profile and fixture live under the project's
`.tmp/socutil-ui-smoke/`. The browser test also loads a configured `protocol:"binary"` socket and checks the
client HELLO (configured command/args/cwd, measured size and the `tty` report), binary reassembly across WS messages,
STDOUT/exit display, RESIZE on window resize, CANCEL, and that no text control frames are sent.

`socutil-tui` is Linux-only. `shell/tui-pty-test.py` runs `socutil serve` and the real bridge on a
PTY and checks raw mode, echo, SIGWINCH -> RESIZE, Ctrl-C -> CANCEL/130 and termios restoration; the
CI `test` job runs it after the build. The binary protocol itself is covered by `zig build test`
(`src/binary.zig` and the binary tests in `src/serve_test.zig`).

The bridge is intentionally not required to test a daemon command. The command should have its own TUI/test
harness so screen logic, alternate-screen entry/exit, redraw and key handling are tested without
`socutil-tui`; the bridge is an integration adapter for raw mode, byte relay, resize and Ctrl-C/CANCEL.
It owns no screen or ANSI policy.
