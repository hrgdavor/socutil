/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.tui;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.StandardProtocolFamily;
import java.net.UnixDomainSocketAddress;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.channels.Channels;
import java.nio.channels.ServerSocketChannel;
import java.nio.channels.SocketChannel;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.List;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;
import org.junit.jupiter.api.Assumptions;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/** Binary client tests against a real local AF_UNIX fake server. */
class BinaryClientTest {
    @TempDir
    Path tempDir;

    @Test
    void helloCarriesRequestAndEnvironmentAndServerHelloIsRead() throws Exception {
        assumeUnix();
        Path socket = tempDir.resolve("hello.sock");
        String cwd = tempDir.toAbsolutePath().toString();
        CompletableFuture<String> captured = new CompletableFuture<>();
        FakeServer server = start(socket, channel -> {
            InputStream input = Channels.newInputStream(channel);
            OutputStream output = Channels.newOutputStream(channel);
            BinaryFrame.Frame hello = BinaryFrame.read(input);
            assertEquals(BinaryFrame.HELLO, hello.type());
            captured.complete(new String(hello.payload(), StandardCharsets.UTF_8));
            writeServerHello(output, "session-1", 24, 80);
        });

        try (BinaryClient client = BinaryClient.connect(
                socket, new ClientHello(
                        "app.tui", List.of("--plain", "x"), cwd, 24, 80, new Tty(true, false, true)))) {
            assertEquals("session-1", client.serverHello().session());
            assertEquals(24, client.serverHello().rows());
            assertEquals(80, client.serverHello().cols());
        }
        server.await();

        String hello = captured.get(1, TimeUnit.SECONDS);
        assertTrue(hello.contains("\"v\":1"), hello);
        assertTrue(hello.contains("\"command\":\"app.tui\""), hello);
        assertTrue(hello.contains("\"args\":[\"--plain\",\"x\"]"), hello);
        assertTrue(hello.contains("\"cwd\":\"" + Json.escape(cwd) + "\""), hello);
        assertTrue(hello.contains("\"rows\":24"), hello);
        assertTrue(hello.contains("\"cols\":80"), hello);
        assertTrue(hello.contains(
                "\"tty\":{\"stdin\":true,\"stdout\":false,\"stderr\":true}"), hello);
        assertTrue(hello.contains("\"env\":{"), hello);
        assertTrue(hello.contains("\"TERM\":"), hello);
    }

    @Test
    void stdoutFrameIsRead() throws Exception {
        assumeUnix();
        Path socket = tempDir.resolve("stdout.sock");
        FakeServer server = start(socket, channel -> {
            InputStream input = Channels.newInputStream(channel);
            OutputStream output = Channels.newOutputStream(channel);
            BinaryFrame.read(input);
            writeServerHello(output, "s", 24, 80);
            output.write(BinaryFrame.encode(BinaryFrame.STDOUT, "hello\n".getBytes(StandardCharsets.UTF_8)));
            output.flush();
        });

        try (BinaryClient client = BinaryClient.connect(
                socket, new ClientHello("echo", List.of(), "/tmp", 24, 80))) {
            BinaryFrame.Frame output = client.readFrame();
            assertEquals(BinaryFrame.STDOUT, output.type());
            assertEquals("hello\n", new String(output.payload(), StandardCharsets.UTF_8));
        }
        server.await();
    }

    @Test
    void resizeSendsTheCurrentSize() throws Exception {
        assumeUnix();
        Path socket = tempDir.resolve("resize.sock");
        CompletableFuture<String> captured = new CompletableFuture<>();
        FakeServer server = start(socket, channel -> {
            InputStream input = Channels.newInputStream(channel);
            OutputStream output = Channels.newOutputStream(channel);
            BinaryFrame.read(input);
            writeServerHello(output, "s", 24, 80);
            BinaryFrame.Frame resize = BinaryFrame.read(input);
            assertEquals(BinaryFrame.RESIZE, resize.type());
            captured.complete(new String(resize.payload(), StandardCharsets.UTF_8));
            output.write(BinaryFrame.encode(BinaryFrame.EXIT, "{\"status\":0,\"errtext\":\"\"}".getBytes()));
            output.flush();
        });

        try (BinaryClient client = BinaryClient.connect(
                socket, new ClientHello("app", List.of(), "/tmp", 24, 80))) {
            client.sendResize(30, 100);
            BinaryFrame.Frame exit = client.readFrame();
            assertEquals(BinaryFrame.EXIT, exit.type());
        }
        server.await();
        String json = captured.get(1, TimeUnit.SECONDS);
        assertTrue(json.contains("\"rows\":30"), json);
        assertTrue(json.contains("\"cols\":100"), json);
    }

    @Test
    void cancelIsEmptyAndExit130IsRead() throws Exception {
        assumeUnix();
        Path socket = tempDir.resolve("cancel.sock");
        FakeServer server = start(socket, channel -> {
            InputStream input = Channels.newInputStream(channel);
            OutputStream output = Channels.newOutputStream(channel);
            BinaryFrame.read(input);
            writeServerHello(output, "s", 24, 80);
            BinaryFrame.Frame cancel = BinaryFrame.read(input);
            assertEquals(BinaryFrame.CANCEL, cancel.type());
            assertEquals(0, cancel.payload().length);
            output.write(BinaryFrame.encode(BinaryFrame.EXIT,
                    "{\"status\":130,\"errtext\":\"canceled\"}".getBytes(StandardCharsets.UTF_8)));
            output.flush();
        });

        try (BinaryClient client = BinaryClient.connect(
                socket, new ClientHello("app", List.of(), "/tmp", 24, 80))) {
            client.sendCancel();
            BinaryFrame.Frame exit = client.readFrame();
            assertEquals(BinaryFrame.EXIT, exit.type());
            Json.ExitInfo info = Json.ExitInfo.parse(exit.payload());
            assertEquals(130, info.exitCode());
        }
        server.await();
    }

    @Test
    void exitStatusIsMapped() throws Exception {
        assumeUnix();
        Path socket = tempDir.resolve("exit.sock");
        FakeServer server = start(socket, channel -> {
            InputStream input = Channels.newInputStream(channel);
            OutputStream output = Channels.newOutputStream(channel);
            BinaryFrame.read(input);
            writeServerHello(output, "s", 24, 80);
            output.write(BinaryFrame.encode(BinaryFrame.EXIT, "{\"status\":7,\"errtext\":\"\"}".getBytes()));
            output.flush();
        });

        try (BinaryClient client = BinaryClient.connect(
                socket, new ClientHello("app", List.of(), "/tmp", 24, 80))) {
            BinaryFrame.Frame exit = client.readFrame();
            assertEquals(7, Json.ExitInfo.parse(exit.payload()).exitCode());
        }
        server.await();
    }

    @Test
    void malformedServerFramesAreRejected() throws Exception {
        assumeUnix();
        Path socket = tempDir.resolve("bad.sock");
        FakeServer server = start(socket, channel -> {
            InputStream input = Channels.newInputStream(channel);
            OutputStream output = Channels.newOutputStream(channel);
            BinaryFrame.read(input);
            writeServerHello(output, "s", 24, 80);
            output.write(rawHeader(BinaryFrame.STDOUT, 1, 0));
            output.flush();
        });

        try (BinaryClient client = BinaryClient.connect(
                socket, new ClientHello("app", List.of(), "/tmp", 24, 80))) {
            assertThrows(IOException.class, client::readFrame);
        }
        server.await();
    }

    private static void writeServerHello(OutputStream output, String session, int rows, int cols)
            throws IOException {
        String json = "{\"v\":1,\"session\":\"" + session + "\",\"rows\":" + rows
                + ",\"cols\":" + cols + ",\"width_px\":0,\"height_px\":0}";
        output.write(BinaryFrame.encode(BinaryFrame.HELLO, json.getBytes(StandardCharsets.UTF_8)));
        output.flush();
    }

    private static byte[] rawHeader(int type, int flags, int length) {
        byte[] header = new byte[6];
        header[0] = (byte) type;
        header[1] = (byte) flags;
        ByteBuffer.wrap(header, 2, 4).order(ByteOrder.LITTLE_ENDIAN).putInt(length);
        return header;
    }

    private static void assumeUnix() {
        boolean supported;
        try (SocketChannel channel = SocketChannel.open(StandardProtocolFamily.UNIX)) {
            supported = channel.isOpen();
        } catch (UnsupportedOperationException | IOException error) {
            supported = false;
        }
        Assumptions.assumeTrue(supported, "AF_UNIX is not supported on this platform");
    }

    private static FakeServer start(Path path, Handler handler) throws IOException {
        ServerSocketChannel server = ServerSocketChannel.open(StandardProtocolFamily.UNIX);
        server.bind(UnixDomainSocketAddress.of(path));
        return new FakeServer(server, handler);
    }

    @FunctionalInterface
    private interface Handler {
        void handle(SocketChannel channel) throws Exception;
    }

    private static final class FakeServer implements AutoCloseable {
        private final ServerSocketChannel server;
        private final AtomicBoolean closed = new AtomicBoolean();
        private final AtomicReference<Throwable> failure = new AtomicReference<>();
        private final Thread thread;

        private FakeServer(ServerSocketChannel server, Handler handler) {
            this.server = server;
            this.thread = Thread.startVirtualThread(() -> {
                try (SocketChannel channel = server.accept()) {
                    handler.handle(channel);
                } catch (Throwable error) {
                    if (!closed.get()) {
                        failure.set(error);
                    }
                } finally {
                    try {
                        server.close();
                    } catch (IOException ignored) {
                        // Best effort.
                    }
                }
            });
        }

        private void await() throws Exception {
            thread.join(5000);
            if (thread.isAlive()) {
                throw new AssertionError("fake server did not finish");
            }
            Throwable error = failure.get();
            if (error != null) {
                throw new AssertionError("fake server failed", error);
            }
        }

        @Override
        public void close() throws IOException {
            closed.set(true);
            server.close();
        }
    }
}
