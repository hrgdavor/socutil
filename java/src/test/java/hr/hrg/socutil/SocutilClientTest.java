// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
package hr.hrg.socutil;

import static java.nio.charset.StandardCharsets.UTF_8;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.nio.file.Path;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Assumptions;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

class SocutilClientTest {

    private static final String SCHEMA = """
            {"schema":1,"protocol":1,"daemon":{"name":"fixture","version":"0.0.0"},"commands":[{
              "name":"scan","summary":"Scan a tree","usage":"scan [--limit N] [path]",
              "params":[
                {"name":"path","kind":"positional","type":"string","required":false},
                {"name":"limit","kind":"flag","type":"uint","required":false,"default":0}
              ],
              "output":"text","streaming":false,"mutating":true,"hidden":false,"deprecated":false
            },{
              "name":"sys.help","summary":"Describe commands","usage":"sys.help [--json|--names|--info]",
              "params":[{"name":"json","kind":"flag","type":"bool","required":false}],
              "output":"text","streaming":false,"mutating":false,"hidden":false,"deprecated":false
            }]}""";

    private FakeDaemon daemon;

    @BeforeEach
    void requireUnixSockets() {
        Assumptions.assumeTrue(FakeDaemon.unixSocketsSupported(),
                "this host cannot open AF_UNIX sockets; the Java client is untested here");
    }

    @AfterEach
    void stopDaemon() {
        if (daemon != null) {
            daemon.close();
            daemon = null;
        }
    }

    @Test
    void argvCallEncodesAndDecodes() throws Exception {
        daemon = FakeDaemon.start(request -> FakeDaemon.Response.status(0, "", "out"));
        try (SocutilClient client = SocutilClient.connect(daemon.path())) {
            ByteArrayOutputStream stdout = new ByteArrayOutputStream();
            CallResult result = client.call("scan", List.of("--limit", "10", "."), null, stdout);

            assertEquals(0, result.status());
            assertTrue(result.success());
            assertEquals("", result.errorText());
            assertEquals(3, result.stdoutBytes());
            assertEquals("out", stdout.toString(UTF_8));
        }

        Map<String, Object> request = parse(daemon.lastRequest().line());
        assertEquals("scan", request.get("command"));
        assertEquals(List.of("--limit", "10", "."), request.get("args"));
        assertFalse(request.containsKey("params"));
        assertFalse(request.containsKey("env"));
    }

    @Test
    void namedCallEncodesNamedParamsAndReadsASignal() throws Exception {
        daemon = FakeDaemon.start(request -> FakeDaemon.Response.status(-11, "signal", "boom"));
        Map<String, Object> params = new LinkedHashMap<>();
        params.put("limit", 10L);
        params.put("verbose", true);
        params.put("tag", List.of("a", "b"));

        try (SocutilClient client = SocutilClient.connect(daemon.path())) {
            ByteArrayOutputStream stdout = new ByteArrayOutputStream();
            CallResult result = client.call("scan", params, null, stdout);

            assertEquals(-11, result.status());
            assertEquals("signal", result.errorText());
            assertEquals(11, result.signal().orElseThrow());
            assertTrue(result.exitCode().isEmpty());
            assertEquals("boom", stdout.toString(UTF_8));
        }

        Map<String, Object> request = parse(daemon.lastRequest().line());
        assertEquals(params, request.get("params"));
        assertFalse(request.containsKey("args"));
    }

    @Test
    void withTtyAddsTheReportToTheRequest() throws Exception {
        daemon = FakeDaemon.start(request -> FakeDaemon.Response.status(0, "", ""));
        try (SocutilClient client = SocutilClient.connect(daemon.path())
                .withTty(new Tty(true, false, true))) {
            client.call("scan", List.of());
        }

        Map<String, Object> request = parse(daemon.lastRequest().line());
        assertEquals(Map.of("stdin", true, "stdout", false, "stderr", true), request.get("tty"));
    }

    @Test
    void aPositiveStatusIsAnExitCode() throws Exception {
        daemon = FakeDaemon.start(request -> FakeDaemon.Response.status(7, "", ""));
        try (SocutilClient client = SocutilClient.connect(daemon.path())) {
            CallResult result = client.call("status", Map.of("code", 7));
            assertEquals(7, result.status());
            assertEquals("", result.errorText());
            assertEquals(7, result.exitCode().orElseThrow());
            assertTrue(result.signal().isEmpty());
        }
    }

    @Test
    void aCompletelyEmptyResponseIsFailure() throws Exception {
        daemon = FakeDaemon.start(request -> FakeDaemon.Response.raw(new byte[0]));
        try (SocutilClient client = SocutilClient.connect(daemon.path())) {
            CallResult result = client.call("empty", List.of());
            assertEquals(1, result.status());
            assertEquals("", result.errorText());
            assertEquals(0, result.stdoutBytes());
        }
    }

    @Test
    void aWellFormedEmptyResultIsSuccess() throws Exception {
        daemon = FakeDaemon.start(request -> FakeDaemon.Response.status(0, "", ""));
        try (SocutilClient client = SocutilClient.connect(daemon.path())) {
            CallResult result = client.call("empty", List.of());
            assertEquals(0, result.status());
            assertEquals("", result.errorText());
            assertEquals(0, result.stdoutBytes());
        }
    }

    @Test
    void aStatusLineWithoutLfIsStillParsed() throws Exception {
        daemon = FakeDaemon.start(request -> FakeDaemon.Response.raw("12 boom".getBytes(UTF_8)));
        try (SocutilClient client = SocutilClient.connect(daemon.path())) {
            CallResult result = client.call("empty", List.of());
            assertEquals(12, result.status());
            assertEquals("boom", result.errorText());
            assertEquals(0, result.stdoutBytes());
        }
    }

    @Test
    void aBareErrtextLineAssumesStatusOne() throws Exception {
        daemon = FakeDaemon.start(request -> FakeDaemon.Response.raw("unknown command: nope\n".getBytes(UTF_8)));
        try (SocutilClient client = SocutilClient.connect(daemon.path())) {
            CallResult result = client.call("nope", List.of());
            assertEquals(1, result.status());
            assertEquals("unknown command: nope", result.errorText());
            assertEquals(0, result.stdoutBytes());
        }
    }

    @Test
    void stdinIsRelayedAndStdoutIsCopied() throws Exception {
        daemon = FakeDaemon.start(request -> FakeDaemon.Response.status(0, "", request.body()));
        try (SocutilClient client = SocutilClient.connect(daemon.path())) {
            ByteArrayOutputStream stdout = new ByteArrayOutputStream();
            CallResult result = client.call(
                    "echo", List.of(), new ByteArrayInputStream("abc".getBytes(UTF_8)), stdout);

            assertEquals(0, result.status());
            assertEquals("abc", stdout.toString(UTF_8));
            assertEquals(3, result.stdoutBytes());
        }
        assertEquals("abc", new String(daemon.lastRequest().body(), UTF_8));
    }

    @Test
    void schemaParsesTheDescriptorEnvelope() throws Exception {
        daemon = FakeDaemon.start(request -> {
            assertTrue(request.line().contains("\"command\":\"sys.help\""));
            assertTrue(request.line().contains("\"args\":[\"--json\"]"));
            return FakeDaemon.Response.status(0, "", SCHEMA);
        });

        try (SocutilClient client = SocutilClient.connect(daemon.path())) {
            Schema schema = client.schema();
            assertEquals(1, schema.schema());
            assertEquals(1, schema.protocol());
            assertEquals("fixture", schema.daemonName());
            assertEquals("0.0.0", schema.daemonVersion());
            assertEquals(2, schema.commands().size());

            CommandDescriptor scan = schema.command("scan").orElseThrow();
            assertEquals("Scan a tree", scan.summary());
            assertTrue(scan.mutating());
            assertFalse(scan.streaming());
            assertEquals("text", scan.output());
            assertEquals(2, scan.params().size());
            ParamDescriptor limit = scan.params().get(1);
            assertEquals("limit", limit.name());
            assertEquals("flag", limit.kind());
            assertEquals("uint", limit.type());
            assertEquals(0L, limit.defaultValue());

            CommandDescriptor help = schema.command("sys.help").orElseThrow();
            assertEquals("bool", help.params().get(0).type());
            assertTrue(schema.command("nope").isEmpty());
        }
    }

    @Test
    void helpConvenienceDelegatesToSchema() throws Exception {
        daemon = FakeDaemon.start(request -> FakeDaemon.Response.status(0, "", SCHEMA));
        try (SocutilClient client = SocutilClient.connect(daemon.path())) {
            assertEquals("scan", client.help("scan").orElseThrow().name());
            assertTrue(client.help("nope").isEmpty());
        }
    }

    @Test
    void commandFailureIsAResultNotAnException() throws Exception {
        daemon = FakeDaemon.start(request -> FakeDaemon.Response.status(2, "unknown command: nope", ""));
        try (SocutilClient client = SocutilClient.connect(daemon.path())) {
            ByteArrayOutputStream stdout = new ByteArrayOutputStream();
            CallResult result = client.call("nope", List.of(), null, stdout);

            assertEquals(2, result.status());
            assertFalse(result.success());
            assertEquals("unknown command: nope", result.errorText());
            assertEquals("", stdout.toString(UTF_8));
        }
    }

    @Test
    void schemaThrowsWhenTheDaemonRejectsIntrospection() throws Exception {
        daemon = FakeDaemon.start(
                request -> FakeDaemon.Response.raw("unknown command: sys.help\n".getBytes(UTF_8)));
        try (SocutilClient client = SocutilClient.connect(daemon.path())) {
            ProtocolException error = assertThrows(ProtocolException.class, client::schema);
            assertTrue(error.getMessage().contains("status 1"));
            assertTrue(error.getMessage().contains("unknown command"));
        }
    }

    @Test
    void cwdAndEnvAreEncoded() throws Exception {
        daemon = FakeDaemon.start(request -> FakeDaemon.Response.status(0, "", ""));
        Path cwd = Path.of("").toAbsolutePath();
        try (SocutilClient client = SocutilClient.connect(daemon.path())
                .withCwd(cwd)
                .withEnv(Map.of("A", "b"))) {
            client.call("scan", List.of());
        }

        Map<String, Object> request = parse(daemon.lastRequest().line());
        assertEquals(cwd.toString(), request.get("cwd"));
        assertEquals(Map.of("A", "b"), request.get("env"));
    }

    @Test
    void invalidArgumentsFailBeforeConnecting() {
        try (SocutilClient client = SocutilClient.connect(Path.of("unused.sock"))) {
            assertThrows(ProtocolException.class, () -> client.call("a/b", List.of()));
            assertThrows(ProtocolException.class, () -> client.call("scan", List.of("a\0b")));
        }
    }

    private static Map<String, Object> parse(String line) throws ProtocolException {
        @SuppressWarnings("unchecked")
        Map<String, Object> request = (Map<String, Object>) Json.parse(line);
        return request;
    }
}
