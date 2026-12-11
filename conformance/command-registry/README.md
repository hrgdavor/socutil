# Command-registry conformance

This directory is the shared contract between the Zig implementation, the Java client and any
external implementation of the socutil v1 command protocol. The wire format is
[TINY-PROTOCOL.md](../../TINY-PROTOCOL.md); the command descriptor is
[REGISTRY.md](../../REGISTRY.md).

The files are deliberately authored from those two documents, not generated from one
implementation. If an implementation disagrees with a case, the question is which side is wrong; a
case changes only when the specification changes.

## What the fixture is

`socutil-fixture` is a test-only executable built from
[`src/fixture.zig`](../../src/fixture.zig). `zig build` installs it beside `socutil` and
`socutil-cli`. The release archives carry `socutil`, `socutil-cli` and (on Linux) `tiny`, but not
the fixture; it is not a released binary.

It has a fixed, compiled-in registry (no runtime JSON configuration), listens on one `AF_UNIX`
socket, and serves until killed:

```sh
socutil-fixture /tmp/socutil-fixture.sock
# socutil-fixture: listening on unix:/tmp/socutil-fixture.sock
```

`-h`/`--help` prints usage. The daemon name in `sys.help --json` is `socutil-fixture`, version
`1.0.0`.

## Fixture commands

| command    | behaviour                                                                                       |
| ---------- | ----------------------------------------------------------------------------------------------- |
| `echo`     | streaming; stdin bytes to stdout unchanged                                                      |
| `args`     | `path` positional (default `.`), `--limit` uint (default 0), `--tag` repeated string, `--verbose`; prints exactly `path=<v>\nlimit=<n>\nverbose=<true\|false>\ntags=<a,b>\n` (tags comma-joined, empty when absent) |
| `status`   | `--code N` int flag (default 0); returns `N`                                                    |
| `fail`     | prints `failed\n`, then returns `error.FixtureFailure`; server writes `1 command failed: FixtureFailure` on the status line before the stdout |
| `signal`   | `--sig N` uint flag (default 11); returns `-N`                                                  |
| `empty`    | returns `0`, no output                                                                          |
| `stream`   | streaming; writes `a\nb\n`, returns `0`                                                         |
| `env`      | `--name NAME` string flag, required; prints the request `env` value or `unset`, then LF         |
| `cwd`      | prints the request `cwd`, then LF                                                               |
| `tty`      | prints `stdin=<tty\|pipe> stdout=<tty\|pipe> stderr=<tty\|pipe>` or `tty=unknown`                |
| `sys.help` | the automatic introspection command: `--json`, `--names`, `--info`, default `--info`            |

`conformance/command-registry/fixture-v1.json` is the expected `sys.help --json` envelope for this
registry. It is compared semantically (JSON objects, not byte order) by the Zig runner, and parsed
as a `Schema` by the Java runner.

## Vector format

`vectors-v1.json`:

```json
{
  "suite": "command-registry",
  "version": 1,
  "cases": []
}
```

Two case kinds. `kind: "call"` describes one call through the command protocol:

```json
{
  "name": "args/argv",
  "kind": "call",
  "method": "args",
  "shape": "args",
  "args": ["--limit", "10", "--tag", "a", "--tag", "b", "--verbose", "."],
  "cwd": "<ROOT>",
  "env": { "FOO": "bar" },
  "stdin_b64": "aGVsbG8K",
  "expect": { "status": 0, "stdout": "path=.\nlimit=10\nverbose=true\ntags=a,b\n" }
}
```

- `method` is the command; `shape` is exactly one of `args` or `params`. An `args` case carries
  `args`; a `params` case carries a flat `params` object (numbers, booleans, strings, or arrays for
  repeated parameters).
- `cwd` is the request working directory. The literal `<ROOT>` is replaced by the runner's temporary
  directory, so a `cwd` case can check what the daemon received. `<ROOT>` is also replaced in an
  expected `stdout` string.
- `env` is optional; when present it is the request's informational environment. `stdin_b64` is
  optional base64 of the raw stdin bytes.
- `tty` is optional: the client's stdio report object, or `null`. A call case with the object also
  checks that the client encodes it; a `null`/absent case is usually a `wire` case because a client
  may legitimately omit “not reported”.
- `expect.status` is the signed int32 status (`0`, a positive exit code, or `-signal`).
- `expect.errtext` is the exact status-line errtext; `expect.errtext_contains` is the substring form
  used for rejections and command diagnostics, where the text is human-readable but not
  machine-stable. Success cases may omit both (the reference response is `0 \n`).
- `expect.stdout` is the exact UTF-8 stdout after the status line; `expect.stdout_b64` is the exact
  binary stdout. Success and command-failure cases use one of those. The status line is never part
  of `stdout`.

The response is one status line, then raw stdout (TINY-PROTOCOL.md §5): `<status> <errtext>\n` or a
bare `<errtext>\n` with an assumed status of `1`. A protocol rejection is the bare form, so `expect`
uses `errtext_contains` and `stdout` is empty.

`kind: "wire"` carries exact request bytes:

```json
{
  "name": "wire/unknown-method",
  "kind": "wire",
  "request_b64": "eyJ2IjoxLCJjb21tYW5kIjoibm9wZSIsImFyZ3MiOltdLCJjd2QiOiIvIn0K",
  "expect": { "status": 1, "errtext_contains": "unknown command", "close": true }
}
```

The runner sends `request_b64` verbatim (it normally includes the request LF), half-closes, reads
the whole response, parses the status line, compares `status` with `errtext_contains`, and verifies
that the connection closed. Wire cases are server-side checks; the Java client runner skips them
because a client cannot construct a malformed wire request by design.

`<ROOT>` is not substituted inside `request_b64`; wire cases use a fixed absolute `cwd` such as `/`,
which is absolute on both POSIX and Windows in this protocol's terms.

## Running the checks

### Zig

```sh
zig build test
```

`src/conformance_test.zig` resolves `conformance/command-registry/vectors-v1.json` from the repo
root, falling back to `../conformance/...`, and fails with a clear message if neither exists. It
starts the fixture registry with `serve.listen` and an accept-loop thread, one connection per call
or wire case. A second test compares the fixture's `sys.help --json` with `fixture-v1.json`
semantically.

### Java

```sh
mvn -o -f java/pom.xml test
```

`ConformanceTest` resolves `../conformance/command-registry/...` first (Surefire runs in `java/`),
then `conformance/...` from the repo root. For each call case it starts a `FakeDaemon` that returns
the expected status line and stdout, calls the client with the vector's `args` or `params`, and
compares the status, `errorText`, captured stdout, and the encoded request (command, args/params,
cwd, stdin, and `env` when present). `fixture-v1.json` is parsed as a `Schema`.

`WireConformanceTest` runs the `kind:"wire"` vectors against a real `socutil-fixture` daemon over a
raw `AF_UNIX` socket, so malformed bytes are not forced through `SocutilClient`. It looks for
`$SOCUTIL_FIXTURE`, then `zig-out/bin/socutil-fixture[.exe]` under the current directory or its
parent. If the fixture is absent the test is skipped with a clear message; CI builds it before the
Java job. `WireValidationTest` covers the client-validatable rules (command grammar, exactly one
shape, NUL/invalid UTF-8, cwd absolute, limits, and env names) when no fixture is available.

### An external implementation

1. Build or obtain `socutil-fixture` (`zig build`, then `zig-out/bin/socutil-fixture`).
2. Start it on a temporary socket: `socutil-fixture /tmp/socutil-fixture.sock`.
3. Read `vectors-v1.json`; for each `kind: "call"` case, construct the request from `method`/`shape`,
   `cwd` (replacing `<ROOT>` with a temporary directory), optional `tty`, `env`, and decoded `stdin_b64`.
   Send the LF-terminated JSON line and stdin over one `AF_UNIX` connection, then half-close.
4. Read the status line (up to the first LF) and the remaining stdout; parse the line and compare
   status, `errtext`/`errtext_contains`, and stdout with the case's `expect`.
5. For each `kind: "wire"` case, send `request_b64` verbatim, half-close, and compare status,
   `errtext_contains` and close.
6. Call `sys.help --json` and compare it semantically with `fixture-v1.json`.

Do not regenerate expected bytes from an implementation to make a case pass. A case is edited only
when the specification changes, and then the text in TINY-PROTOCOL.md / REGISTRY.md changes first.

## Limits and ownership

The vectors cover the command-registry behaviour that is portable across implementations: request
shapes, both binders, statuses, stdout, stdin, `cwd`, `env`, the introspection envelope, framing and
rejections. Peer-uid/permission checks are platform integration tests and are not JSON vectors.
Fuzzing lives in `src/fuzz_test.zig` as deterministic seeded parser/frame properties, not in the JSON
vectors. A new protocol version gets a new `vectors-vN.json`; additive fixture commands are a fixture
change, not a new wire version.

The binary terminal protocol (HELLO `tty`, `STDIN_EOF`) has its own vectors in
[`../terminal/vectors-binary.json`](../terminal/vectors-binary.json), run by `zig build test`.
