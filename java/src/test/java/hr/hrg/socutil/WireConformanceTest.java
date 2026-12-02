// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
package hr.hrg.socutil;

import static java.nio.charset.StandardCharsets.UTF_8;
import static org.junit.jupiter.api.Assertions.assertArrayEquals;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.net.StandardProtocolFamily;
import java.net.UnixDomainSocketAddress;
import java.nio.ByteBuffer;
import java.nio.channels.Channels;
import java.nio.channels.SocketChannel;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Base64;
import java.util.Comparator;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.stream.Stream;
import org.junit.jupiter.api.Assumptions;
import org.junit.jupiter.api.Test;

/**
 * Runs the shared {@code kind:"wire"} vectors against the real Zig fixture daemon.
 *
 * <p>These are deliberately raw socket requests, not {@link SocutilClient} calls: the point is to
 * send malformed bytes that the client would never construct. When the fixture is absent the test
 * is skipped with a clear message; the normal in-process fake-daemon conformance tests still run.
 */
class WireConformanceTest {
    private static final int READ_TIMEOUT_SECONDS = 10;

    @Test
    void wireVectorsPassAgainstTheFixture() throws Exception {
        Assumptions.assumeTrue(FakeDaemon.unixSocketsSupported(),
                "this host cannot open AF_UNIX sockets; the Java wire runner is untested here");
        Path fixture = locateFixture();
        Assumptions.assumeTrue(fixture != null,
                "socutil-fixture was not found; build it with `zig build` or set SOCUTIL_FIXTURE");
        Map<String, Object> vectors = loadVectors();
        Path target = Path.of("target");
        Files.createDirectories(target);
        Path temp = Files.createTempDirectory(target, "socutil-wire-");
        Path socket = temp.resolve("sock");
        Process process = null;
        try {
            process = startFixture(fixture, socket, temp.resolve("fixture.log"));
            int wireCases = 0;
            for (Object value : list(vectors.get("cases"))) {
                Map<String, Object> vector = map(value);
                if (!"wire".equals(string(vector.get("kind")))) {
                    continue;
                }
                wireCases++;
                runWireCase(socket, vector);
            }
            assertTrue(wireCases > 0, "the vector file has no wire cases");
        } finally {
            stopFixture(process);
            deleteTree(temp);
        }
    }

    private static void runWireCase(Path socket, Map<String, Object> vector) throws Exception {
        String name = string(vector.get("name"));
        byte[] request = Base64.getDecoder().decode(string(vector.get("request_b64")));
        byte[] stdin = vector.containsKey("stdin_b64")
                ? Base64.getDecoder().decode(string(vector.get("stdin_b64")))
                : new byte[0];
        Map<String, Object> expect = map(vector.get("expect"));
        int expectedStatus = Math.toIntExact(((Number) expect.get("status")).longValue());

        byte[] response;
        try (SocketChannel channel = SocketChannel.open(StandardProtocolFamily.UNIX)) {
            channel.connect(UnixDomainSocketAddress.of(socket));
            writeAll(channel, request);
            if (stdin.length != 0) {
                writeAll(channel, stdin);
            }
            channel.shutdownOutput();
            response = readAll(channel);
        }

        int lf = indexOf(response, (byte) '\n');
        String line = lf < 0
                ? new String(response, UTF_8)
                : new String(response, 0, lf, UTF_8);
        byte[] stdout = lf < 0 ? new byte[0] : java.util.Arrays.copyOfRange(response, lf + 1, response.length);
        int status = 1;
        String errtext = line;
        if (!line.isEmpty()) {
            int space = line.indexOf(' ');
            String token = space < 0 ? line : line.substring(0, space);
            if (isSignedDecimal(token)) {
                status = Integer.parseInt(token);
                errtext = space < 0 ? "" : line.substring(space + 1);
            }
        }

        assertEquals(expectedStatus, status, name + ": status");
        if (expect.containsKey("errtext")) {
            assertEquals(string(expect.get("errtext")), errtext, name + ": errtext");
        } else if (expect.containsKey("errtext_contains")) {
            assertTrue(errtext.contains(string(expect.get("errtext_contains"))),
                    name + ": errtext contains " + expect.get("errtext_contains") + " in " + errtext);
        } else {
            assertEquals("", errtext, name + ": errtext");
        }
        assertArrayEquals(expectedStdout(expect), stdout, name + ": stdout");
        // readAll() only returns after the daemon closes; every wire vector expects close:true.
    }

    private static byte[] expectedStdout(Map<String, Object> expect) {
        if (expect.containsKey("stdout")) {
            return string(expect.get("stdout")).getBytes(UTF_8);
        }
        if (expect.containsKey("stdout_b64")) {
            return Base64.getDecoder().decode(string(expect.get("stdout_b64")));
        }
        return new byte[0];
    }

    private static boolean isSignedDecimal(String token) {
        if (token.isEmpty()) {
            return false;
        }
        int start = token.charAt(0) == '-' ? 1 : 0;
        if (start == token.length()) {
            return false;
        }
        for (int i = start; i < token.length(); i++) {
            if (!Character.isDigit(token.charAt(i))) {
                return false;
            }
        }
        try {
            Integer.parseInt(token);
            return true;
        } catch (NumberFormatException error) {
            return false;
        }
    }

    private static int indexOf(byte[] bytes, byte value) {
        for (int i = 0; i < bytes.length; i++) {
            if (bytes[i] == value) {
                return i;
            }
        }
        return -1;
    }

    private static void writeAll(SocketChannel channel, byte[] bytes) throws IOException {
        ByteBuffer buffer = ByteBuffer.wrap(bytes);
        while (buffer.hasRemaining()) {
            channel.write(buffer);
        }
    }

    private static byte[] readAll(SocketChannel channel) throws Exception {
        try (var executor = Executors.newVirtualThreadPerTaskExecutor()) {
            Future<byte[]> future = executor.submit(() -> {
                ByteArrayOutputStream output = new ByteArrayOutputStream();
                try (var input = Channels.newInputStream(channel)) {
                    input.transferTo(output);
                }
                return output.toByteArray();
            });
            try {
                return future.get(READ_TIMEOUT_SECONDS, TimeUnit.SECONDS);
            } catch (TimeoutException timeout) {
                channel.close();
                future.cancel(true);
                throw new AssertionError("fixture did not close the wire response in "
                        + READ_TIMEOUT_SECONDS + "s");
            } catch (ExecutionException error) {
                throw new AssertionError("reading the wire response failed", error.getCause());
            }
        }
    }

    private static Path locateFixture() {
        String configured = System.getenv("SOCUTIL_FIXTURE");
        if (configured != null && !configured.isBlank()) {
            Path path = Path.of(configured);
            if (Files.isRegularFile(path)) {
                return path;
            }
        }
        List<Path> roots = List.of(Path.of("."), Path.of(".."));
        List<String> names = System.getProperty("os.name", "").toLowerCase().contains("win")
                ? List.of("socutil-fixture.exe", "socutil-fixture")
                : List.of("socutil-fixture", "socutil-fixture.exe");
        for (Path root : roots) {
            for (String name : names) {
                Path candidate = root.resolve("zig-out").resolve("bin").resolve(name);
                if (Files.isRegularFile(candidate)) {
                    return candidate.toAbsolutePath().normalize();
                }
            }
        }
        return null;
    }

    private static Process startFixture(Path fixture, Path socket, Path log) throws Exception {
        Files.deleteIfExists(socket);
        ProcessBuilder builder = new ProcessBuilder(fixture.toString(), socket.toString());
        builder.redirectErrorStream(true);
        builder.redirectOutput(log.toFile());
        Process process = builder.start();
        long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5);
        while (System.nanoTime() < deadline) {
            if (Files.exists(socket)) {
                return process;
            }
            if (!process.isAlive()) {
                throw new AssertionError("fixture exited before creating its socket: " + Files.readString(log));
            }
            Thread.sleep(25);
        }
        stopFixture(process);
        throw new AssertionError("fixture did not create a socket in 5s: " + Files.readString(log));
    }

    private static void stopFixture(Process process) {
        if (process == null) {
            return;
        }
        process.destroy();
        try {
            if (!process.waitFor(3, TimeUnit.SECONDS)) {
                process.destroyForcibly();
                process.waitFor(2, TimeUnit.SECONDS);
            }
        } catch (InterruptedException interrupted) {
            Thread.currentThread().interrupt();
            process.destroyForcibly();
        }
    }

    private static void deleteTree(Path root) {
        try (Stream<Path> paths = Files.walk(root)) {
            paths.sorted(Comparator.reverseOrder()).forEach(path -> {
                try {
                    Files.deleteIfExists(path);
                } catch (IOException ignored) {
                    // Best effort.
                }
            });
        } catch (IOException ignored) {
            // Best effort.
        }
    }

    private static Map<String, Object> loadVectors() throws Exception {
        return map(Json.parse(readConformanceFile("vectors-v1.json")));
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
        throw new AssertionError("cannot read conformance/command-registry/" + name);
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

    private static Map<String, Object> map(Object value) {
        if (!(value instanceof Map<?, ?> entries)) {
            throw new AssertionError("expected a JSON object, got " + value);
        }
        @SuppressWarnings("unchecked")
        Map<String, Object> typed = (Map<String, Object>) entries;
        return typed;
    }
}
