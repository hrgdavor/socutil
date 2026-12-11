// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
package hr.hrg.socutil;

import static java.nio.charset.StandardCharsets.UTF_8;
import static org.junit.jupiter.api.Assertions.assertArrayEquals;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Base64;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Assumptions;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

/**
 * Java runner for the shared command-registry conformance cases.
 *
 * <p>Only {@code kind:"call"} cases run here: they exercise the client's request encoding and
 * status/stdout decoding against the vector's expected response. {@code kind:"wire"} cases are
 * server-side framing and rejection checks, so the Zig runner owns them; the Java client cannot
 * produce a raw malformed request by design.
 *
 * <p>Each call case starts a fresh in-process {@link FakeDaemon} that returns the expected bytes.
 * That is enough to test the client half without a Zig binary. The fixture's {@code sys.help
 * --json} envelope is parsed as a {@link Schema}, which also checks that the descriptor format is
 * the one this client understands.
 */
class ConformanceTest {

    @BeforeEach
    void requireUnixSockets() {
        Assumptions.assumeTrue(FakeDaemon.unixSocketsSupported(),
                "this host cannot open AF_UNIX sockets; the Java conformance runner is untested here");
    }

    @Test
    void callVectorsPass() throws Exception {
        Map<String, Object> vectors = loadVectors();
        assertEquals("command-registry", string(vectors.get("suite")));
        assertEquals(1L, vectors.get("version"));

        Path root = Files.createTempDirectory("socutil-conformance-java-");
        try {
            int callCases = 0;
            for (Object value : list(vectors.get("cases"))) {
                Map<String, Object> vector = map(value);
                if (!"call".equals(string(vector.get("kind")))) {
                    // kind:"wire" is a server-side framing/rejection check; the Zig runner covers it.
                    continue;
                }
                callCases++;
                runCallCase(vector, root);
            }
            assertTrue(callCases > 0, "the vector file has no call cases");
        } finally {
            Files.deleteIfExists(root);
        }
    }

    @Test
    void fixtureHelpIsAValidSchema() throws Exception {
        Schema schema = Schema.fromJson(readConformanceFile("fixture-v1.json"));
        assertEquals(1, schema.schema());
        assertEquals(1, schema.protocol());
        assertEquals("socutil-fixture", schema.daemonName());
        assertEquals("1.0.0", schema.daemonVersion());
        assertEquals(11, schema.commands().size());
        assertTrue(schema.command("sys.help").isPresent());
        assertTrue(schema.command("args").isPresent());

        List<String> names = new ArrayList<>();
        for (CommandDescriptor command : schema.commands()) {
            names.add(command.name());
        }
        List<String> sorted = new ArrayList<>(names);
        sorted.sort(String::compareTo);
        assertEquals(sorted, names, "fixture commands must be sorted by name");
    }

    private static void runCallCase(Map<String, Object> vector, Path root) throws Exception {
        String name = string(vector.get("name"));
        String method = string(vector.get("method"));
        String shape = string(vector.get("shape"));
        Map<String, Object> expect = map(vector.get("expect"));
        int status = Math.toIntExact((Long) expect.get("status"));
        byte[] expectedStdout = expectedStdout(expect, root);
        String expectedErrtext = expectedErrtext(expect);
        byte[] stdin = vector.containsKey("stdin_b64")
                ? Base64.getDecoder().decode(string(vector.get("stdin_b64")))
                : new byte[0];
        Map<String, String> env = vector.containsKey("env") ? stringMap(vector.get("env")) : null;
        Tty tty = tty(vector);

        try (FakeDaemon daemon = FakeDaemon.start(
                request -> FakeDaemon.Response.status(status, expectedErrtext, expectedStdout))) {
            SocutilClient client = SocutilClient.connect(daemon.path()).withCwd(root);
            if (env != null) {
                client.withEnv(env);
            }
            if (tty != null) {
                client.withTty(tty);
            }

            ByteArrayOutputStream stdout = new ByteArrayOutputStream();
            CallResult result;
            if ("args".equals(shape)) {
                result = client.call(method, stringList(vector.get("args")),
                        new ByteArrayInputStream(stdin), stdout);
            } else if ("params".equals(shape)) {
                result = client.call(method, map(vector.get("params")),
                        new ByteArrayInputStream(stdin), stdout);
            } else {
                throw new AssertionError(name + ": unknown shape " + shape);
            }

            assertEquals(status, result.status(), name + ": status");
            assertArrayEquals(expectedStdout, stdout.toByteArray(), name + ": stdout");
            if (expect.containsKey("errtext")) {
                assertEquals(string(expect.get("errtext")), result.errorText(), name + ": errtext");
            } else if (expect.containsKey("errtext_contains")) {
                assertTrue(result.errorText().contains(string(expect.get("errtext_contains"))),
                        name + ": errtext contains");
            } else {
                assertEquals("", result.errorText(), name + ": errtext");
            }

            Map<String, Object> request = map(Json.parse(daemon.lastRequest().line()));
            assertEquals(1L, request.get("v"), name + ": protocol version");
            assertEquals(method, request.get("command"), name + ": command");
            assertEquals(root.toString(), request.get("cwd"), name + ": cwd");
            assertArrayEquals(stdin, daemon.lastRequest().body(), name + ": stdin bytes");
            if ("args".equals(shape)) {
                assertEquals(stringList(vector.get("args")), request.get("args"), name + ": args encoded");
                assertTrue(!request.containsKey("params"), name + ": no params in args shape");
            } else {
                assertEquals(map(vector.get("params")), request.get("params"), name + ": params encoded");
                assertTrue(!request.containsKey("args"), name + ": no args in params shape");
            }
            if (env != null) {
                assertEquals(env, request.get("env"), name + ": env encoded");
            }
            if (tty != null) {
                assertEquals(map(vector.get("tty")), request.get("tty"), name + ": tty encoded");
            } else {
                assertFalse(request.containsKey("tty"), name + ": no tty when not reported");
            }
        }
    }

    private static Tty tty(Map<String, Object> vector) {
        if (!vector.containsKey("tty") || vector.get("tty") == null) {
            return null;
        }
        Map<String, Object> tty = map(vector.get("tty"));
        return new Tty(
                (Boolean) tty.get("stdin"),
                (Boolean) tty.get("stdout"),
                (Boolean) tty.get("stderr"));
    }

    private static String expectedErrtext(Map<String, Object> expect) {
        if (expect.containsKey("errtext")) {
            return string(expect.get("errtext"));
        }
        if (expect.containsKey("errtext_contains")) {
            // The fake daemon must produce text that satisfies the vector's contains assertion.
            return string(expect.get("errtext_contains"));
        }
        return "";
    }

    private static byte[] expectedStdout(Map<String, Object> expect, Path root) {
        if (expect.containsKey("stdout")) {
            return string(expect.get("stdout")).replace("<ROOT>", root.toString()).getBytes(UTF_8);
        }
        if (expect.containsKey("stdout_b64")) {
            return Base64.getDecoder().decode(string(expect.get("stdout_b64")));
        }
        throw new AssertionError("a call vector needs an exact stdout or stdout_b64");
    }

    private static Map<String, Object> loadVectors() throws Exception {
        Map<String, Object> vectors = map(Json.parse(readConformanceFile("vectors-v1.json")));
        assertEquals("command-registry", string(vectors.get("suite")));
        return vectors;
    }

    private static String readConformanceFile(String name) throws IOException {
        List<Path> candidates = List.of(
                Path.of("conformance", "command-registry", name),
                Path.of("..", "conformance", "command-registry", name));
        for (Path candidate : candidates) {
            if (Files.isRegularFile(candidate)) {
                return Files.readString(candidate, UTF_8);
            }
        }
        throw new AssertionError("cannot read conformance/command-registry/" + name
                + "; looked from the working directory and one level up");
    }

    private static String string(Object value) {
        if (!(value instanceof String text)) {
            throw new AssertionError("expected a JSON string, got " + value);
        }
        return text;
    }

    private static List<Object> list(Object value) {
        if (!(value instanceof List<?> items)) {
            throw new AssertionError("expected a JSON array, got " + value);
        }
        @SuppressWarnings("unchecked")
        List<Object> typed = (List<Object>) items;
        return typed;
    }

    private static List<String> stringList(Object value) {
        List<String> result = new ArrayList<>();
        for (Object item : list(value)) {
            result.add(string(item));
        }
        return result;
    }

    private static Map<String, Object> map(Object value) {
        if (!(value instanceof Map<?, ?> entries)) {
            throw new AssertionError("expected a JSON object, got " + value);
        }
        @SuppressWarnings("unchecked")
        Map<String, Object> typed = (Map<String, Object>) entries;
        return typed;
    }

    private static Map<String, String> stringMap(Object value) {
        Map<String, String> result = new LinkedHashMap<>();
        for (Map.Entry<String, Object> entry : map(value).entrySet()) {
            result.put(entry.getKey(), string(entry.getValue()));
        }
        return result;
    }
}
