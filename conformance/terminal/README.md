# Terminal conformance

This directory is the shared contract for the binary terminal protocol in
[`plans/control-tui.md`](../../plans/control-tui.md). The fixture is the same
[`socutil-fixture`](../command-registry/README.md) daemon used by the v1 suite; the cases here cover
what v1 cannot express: the `tty` report inside the HELLO, and `STDIN_EOF` as a finish without a
cancel.

## Case format

`vectors-binary.json`:

```json
{
  "suite": "terminal",
  "version": 1,
  "cases": []
}
```

A case builds one client HELLO and drives one binary session:

```json
{
  "name": "stdin-eof/text",
  "kind": "binary",
  "method": "echo",
  "shape": "args",
  "args": [],
  "cwd": "<ROOT>",
  "stdin_b64": "aGVsbG8K",
  "stdin_eof": true,
  "expect": { "status": 0, "stdout": "hello\n" }
}
```

- `method`, `shape`, `args`/`params` and `cwd` are the same fields as the v1 `call` vector, and are
  placed in the HELLO. `<ROOT>` is replaced by the runner's temporary directory.
- `tty` is optional: an object of three booleans, `null`, or absent. The runner includes the key
  exactly when the vector has it, so `"tty": null` and an absent key are separate cases.
- `env` is optional.
- `rows`, `cols`, `width_px`, `height_px` default to `0`.
- `stdin_b64` is optional; when present its bytes are sent in one or more `STDIN` frames.
- `stdin_eof: true` sends one `STDIN_EOF` (`0x08`) frame after stdin. This is the case under test:
  the handler sees EOF and the session ends with its normal status, not `130`.
- `expect.status`, `expect.stdout`, `expect.stdout_b64`, `expect.stdout_contains`,
  `expect.errtext` and `expect.errtext_contains` have the same meaning as in the v1 suite.

## Running

`zig build test` runs `src/conformance_test.zig`, which starts the fixture and executes every case
over a real `AF_UNIX` socket: HELLO → server HELLO → STDIN → STDIN_EOF → STDOUT → EXIT.

An external implementation can run the same file against its own daemon:

1. Connect to its socket.
2. Send a `HELLO` frame with the case's fields.
3. Read the server `HELLO`.
4. Send `STDIN` payloads and, when `stdin_eof` is true, one empty `STDIN_EOF` frame.
5. Read `STDOUT` frames until `EXIT`; compare `status`, `errtext` and stdout with `expect`.

The fixture commands used here are `tty` (reports the client flags) and `echo` (reads stdin until
EOF). Their behaviour is listed in the [command-registry README](../command-registry/README.md).
