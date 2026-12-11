# Stability pins

**Status: reviewed 2026-12-02; no protocol or feature changes.** This is the guardrail list for the JSON v1 protocol,
the binary TUI framing, the HTTP relay boundary and the vendored browser assets. Values here should only change with
a deliberate spec update and matching tests.

## 1. JSON v1

| invariant               | pinned value                                                   | enforcement                                       |
| ----------------------- | -------------------------------------------------------------- | ------------------------------------------------- |
| protocol version        | `v:1`                                                          | `registry.protocol_version`, `serve.parseRequest` |
| descriptor schema       | `1`                                                            | `registry.schema_version`, `sys.help --json`      |
| request shape           | exactly one of `args` / `params`                               | server tests, Java `WireValidationTest`           |
| command grammar         | `^[A-Za-z][A-Za-z0-9-]*(\.[A-Za-z][A-Za-z0-9-]*)*$`, ≤64 bytes | registry/Java tests                               |
| status line             | `<exit> <errtext>` or bare `<errtext>` (assumed 1)             | `serve_test`, `binary`/Java status tests          |
| empty response          | exit 1                                                         | server/tiny tests                                 |
| preamble                | 1 MiB including LF                                             | server/Java tests                                 |
| command/args/env limits | 64 bytes / 4096 / 4096                                         | server/Java tests                                 |
| no v2                   | no second JSON version                                         | docs and tests                                    |

## 2. Binary TUI framing

| invariant       | pinned value                                     | enforcement                                 |
| --------------- | ------------------------------------------------ | ------------------------------------------- |
| detection       | first byte `{` = JSON, `0x01` = `HELLO`          | `serve_test`, `stability_test`              |
| frame header    | `type:u8`, `flags:u8`, `length:u32 LE` (6 bytes) | `binary.header_len`, `stability_test`       |
| frame types     | `HELLO=0x01`, `STDIN=0x02`, `STDOUT=0x03`, `RESIZE=0x04`, `CANCEL=0x05`, `EXIT=0x06`, `CONTROL=0x07`, `STDIN_EOF=0x08` | `binary.FrameType`, `stability_test` |
| payload limit   | 16 MiB                                           | `binary.max_payload`, fuzz tests            |
| hello limit     | 1 MiB                                            | `binary.max_hello_payload`, fuzz tests      |
| flags           | must be 0                                        | `serve_test`                                |
| hello version   | `v:1`                                            | `binary.protocol_version`, `stability_test` |
| cancel          | cooperative, exit 130                            | `serve_test`, Java TUI tests                |
| bridge contract | transport only; daemon owns screen/ANSI/redraw   | `control-tui.md` §6, `socutil-tui` help     |

## 3. HTTP relay boundary

| invariant           | pinned value                     | enforcement                       |
| ------------------- | -------------------------------- | --------------------------------- |
| listener            | loopback only                    | `http_config.isLoopbackHost`, e2e |
| transport           | relay only; no method API        | e2e `/api/call` 404               |
| protocol names      | `raw`, `socutil`, `binary`       | config tests, `stability_test`    |
| socket selector     | query `name`, never a path       | API/e2e tests                     |
| `/api` reservation  | static URLs cannot use `/api`    | config tests                      |
| binary transport    | WebSocket only; SSE/input reject | e2e/UI smoke                      |
| no Java HTTP server | core is client-only              | docs/CI                           |

## 4. Vendored browser assets

Versions are pinned in [`src/ui/vendor/NOTICE.md`](../src/ui/vendor/NOTICE.md):

- `@xterm/xterm` 6.0.0 (`xterm.mjs`, `xterm.css`)
- `@xterm/addon-fit` 0.11.0 (`addon-fit.mjs`)
- `@jsx6/jsx6` 1.19.1 (`jsx6.mjs`)

The bytes are pinned by SHA-256 in `src/stability_test.zig`. `.gitattributes` forces LF for these files, so a Windows
checkout does not change the hashes. Updating an asset means updating the version, the SHA-256 constants, NOTICE.md
and the test together.

## 5. Verification

```sh
zig build test                 # protocol/frame/HTTP/vendor pin tests
bun run test                   # e2e, including /api/call 404
bun run test:ui                # browser classic + /xterm
mvn -o -B -f java/pom.xml test # Java validation + wire runner when fixture is built
```

The pins live in `src/stability_test.zig`; the HTTP codec names and loopback rule are also checked there. The e2e check
proves the relay-only boundary (`/api/call` is not an endpoint).

## 6. Change policy

- A protocol/frame/HTTP-boundary change requires a spec update, new conformance vectors where applicable, a version
  note and a deliberate pin update.
- A vendor upgrade requires the upstream version, the new SHA-256, the license/notice and UI smoke.
- Additive fields are allowed only where the spec says unknown fields are ignored; do not change a pinned value
  silently.
- Keep the bridge contract: no terminal magic in `socutil-tui`, Java TUI or `/xterm`; daemon commands own the screen.
