// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
package hr.hrg.socutil;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.net.StandardProtocolFamily;
import java.net.UnixDomainSocketAddress;
import java.nio.ByteBuffer;
import java.nio.channels.ServerSocketChannel;
import java.nio.channels.SocketChannel;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Arrays;
import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;

/**
 * An in-process fake daemon for the Java tests.
 *
 * <p>It is a real {@code AF_UNIX} listener, not a mocked channel, so the client exercises the
 * actual {@link SocketChannel} path. It reads exactly the v1 request shape (one LF-terminated
 * line, then bytes until the client half-closes) and lets each test choose the raw response. No
 * Zig binary is involved.
 */
final class FakeDaemon implements AutoCloseable {

    record Recorded(String line, byte[] body) {
    }

    @FunctionalInterface
    interface Handler {
        Response handle(Recorded request) throws IOException;
    }

    /**
     * A full response. {@code raw} is written as-is, which is how a test can produce an empty or
     * unterminated status line; {@link #status(int, String, byte[])} builds the normal status line
     * plus stdout.
     */
    record Response(byte[] raw) {
        static Response raw(byte[] bytes) {
            return new Response(bytes.clone());
        }

        static Response status(int status, String errorText, byte[] stdout) {
            byte[] line = Wire.statusLine(status, errorText);
            byte[] response = new byte[line.length + stdout.length];
            System.arraycopy(line, 0, response, 0, line.length);
            System.arraycopy(stdout, 0, response, line.length, stdout.length);
            return new Response(response);
        }

        static Response status(int status, String errorText, String stdout) {
            return status(status, errorText, stdout.getBytes(StandardCharsets.UTF_8));
        }
    }

    private final Path directory;
    private final Path socketPath;
    private final ServerSocketChannel server;
    private final Handler handler;
    private final List<Recorded> recorded = new CopyOnWriteArrayList<>();
    private volatile IOException failure;
    private Thread thread;

    private FakeDaemon(Path directory, Path socketPath, ServerSocketChannel server, Handler handler) {
        this.directory = directory;
        this.socketPath = socketPath;
        this.server = server;
        this.handler = handler;
    }

    static FakeDaemon start(Handler handler) throws IOException {
        Path directory = Files.createTempDirectory("socutil-java-");
        Path socketPath = directory.resolve("sock");
        ServerSocketChannel server = ServerSocketChannel.open(StandardProtocolFamily.UNIX);
        try {
            server.bind(UnixDomainSocketAddress.of(socketPath));
        } catch (IOException | RuntimeException e) {
            server.close();
            Files.deleteIfExists(socketPath);
            Files.deleteIfExists(directory);
            throw e;
        }
        FakeDaemon daemon = new FakeDaemon(directory, socketPath, server, handler);
        daemon.thread = Thread.ofVirtual().name("socutil-fake-daemon").start(daemon::acceptLoop);
        return daemon;
    }

    Path path() {
        return socketPath;
    }

    List<Recorded> recorded() {
        return List.copyOf(recorded);
    }

    Recorded lastRequest() {
        if (recorded.isEmpty()) {
            throw new AssertionError("the fake daemon saw no request");
        }
        return recorded.get(recorded.size() - 1);
    }

    IOException failure() {
        return failure;
    }

    /** Whether this host can open an {@code AF_UNIX} channel at all. */
    static boolean unixSocketsSupported() {
        try (SocketChannel channel = SocketChannel.open(StandardProtocolFamily.UNIX)) {
            return channel.isOpen();
        } catch (IOException | UnsupportedOperationException e) {
            return false;
        }
    }

    private void acceptLoop() {
        try {
            while (true) {
                SocketChannel channel;
                try {
                    channel = server.accept();
                } catch (IOException e) {
                    if (!server.isOpen()) {
                        return;
                    }
                    throw e;
                }
                try {
                    serve(channel);
                } finally {
                    channel.close();
                }
            }
        } catch (IOException e) {
            if (server.isOpen()) {
                failure = e;
            }
        }
    }

    private void serve(SocketChannel channel) throws IOException {
        ByteArrayOutputStream received = new ByteArrayOutputStream();
        ByteBuffer buffer = ByteBuffer.allocate(8192);
        while (true) {
            int n = channel.read(buffer);
            if (n < 0) {
                break;
            }
            buffer.flip();
            received.write(buffer.array(), 0, buffer.limit());
            buffer.clear();
        }

        byte[] bytes = received.toByteArray();
        int lf = -1;
        for (int i = 0; i < bytes.length; i++) {
            if (bytes[i] == '\n') {
                lf = i;
                break;
            }
        }
        String line = lf < 0
                ? new String(bytes, StandardCharsets.UTF_8)
                : new String(bytes, 0, lf, StandardCharsets.UTF_8);
        byte[] body = lf < 0 ? new byte[0] : Arrays.copyOfRange(bytes, lf + 1, bytes.length);
        Recorded request = new Recorded(line, body);
        recorded.add(request);

        Response response = handler.handle(request);
        ByteBuffer out = ByteBuffer.wrap(response.raw());
        while (out.hasRemaining()) {
            channel.write(out);
        }
    }

    @Override
    public void close() {
        try {
            server.close();
        } catch (IOException ignored) {
        }
        if (thread != null) {
            try {
                thread.join(5000);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }
        try {
            Files.deleteIfExists(socketPath);
            Files.deleteIfExists(directory);
        } catch (IOException ignored) {
        }
    }
}
