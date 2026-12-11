/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.tui;

import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.StandardProtocolFamily;
import java.net.UnixDomainSocketAddress;
import java.nio.channels.Channels;
import java.nio.channels.SocketChannel;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.Map;
import java.util.TreeMap;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * A standalone binary client for the TUI protocol. It intentionally does not use the core
 * {@code hr.hrg.socutil} classes, so this module can be built and used independently.
 */
final class BinaryClient implements AutoCloseable {
    private static final int MAX_ENV_BYTES = 32 * 1024;
    private static final int MAX_ENV_ENTRIES = 1024;

    private final SocketChannel channel;
    private final InputStream input;
    private final OutputStream output;
    private final AtomicBoolean closed = new AtomicBoolean();
    private final Object writeLock = new Object();
    private ServerHello serverHello;

    private BinaryClient(SocketChannel channel) {
        this.channel = channel;
        this.input = Channels.newInputStream(channel);
        this.output = Channels.newOutputStream(channel);
    }

    static BinaryClient connect(Path socket, ClientHello hello) throws IOException {
        SocketChannel channel = SocketChannel.open(StandardProtocolFamily.UNIX);
        try {
            channel.connect(UnixDomainSocketAddress.of(socket));
            BinaryClient client = new BinaryClient(channel);
            byte[] helloPayload = client.buildHello(hello);
            if (helloPayload.length > BinaryFrame.MAX_HELLO) {
                throw new IOException("client HELLO exceeds 1 MiB");
            }
            client.writeFrame(BinaryFrame.HELLO, helloPayload);
            BinaryFrame.Frame frame = client.readFrame();
            if (frame.type() != BinaryFrame.HELLO) {
                throw new IOException("expected server HELLO, got frame " + frame.type());
            }
            if (frame.payload().length > BinaryFrame.MAX_HELLO) {
                throw new IOException("server HELLO exceeds 1 MiB");
            }
            client.serverHello = ServerHello.parse(frame.payload());
            return client;
        } catch (IOException | RuntimeException error) {
            try {
                channel.close();
            } catch (IOException ignored) {
                // Keep the original failure.
            }
            throw error;
        }
    }

    ServerHello serverHello() {
        return serverHello;
    }

    BinaryFrame.Frame readFrame() throws IOException {
        return BinaryFrame.read(input);
    }

    void sendStdin(byte[] bytes) throws IOException {
        writeFrame(BinaryFrame.STDIN, bytes);
    }

    void sendResize(int rows, int cols) throws IOException {
        String json = "{\"rows\":" + Math.max(0, rows)
                + ",\"cols\":" + Math.max(0, cols)
                + ",\"width_px\":0,\"height_px\":0}";
        writeFrame(BinaryFrame.RESIZE, json.getBytes(StandardCharsets.UTF_8));
    }

    void sendStdinEof() throws IOException {
        writeFrame(BinaryFrame.STDIN_EOF, new byte[0]);
    }

    void sendCancel() throws IOException {
        writeFrame(BinaryFrame.CANCEL, new byte[0]);
    }

    private void writeFrame(int type, byte[] payload) throws IOException {
        synchronized (writeLock) {
            if (closed.get()) {
                throw new IOException("connection is closed");
            }
            output.write(BinaryFrame.encode(type, payload));
            output.flush();
        }
    }

    private byte[] buildHello(ClientHello hello) {
        String cwd = hello.cwd();
        if (cwd == null || cwd.isEmpty() || !Path.of(cwd).isAbsolute()) {
            cwd = Path.of("").toAbsolutePath().normalize().toString();
        }
        StringBuilder json = new StringBuilder(512);
        json.append("{\"v\":1,\"command\":\"").append(Json.escape(hello.command())).append("\",\"args\":[");
        for (int i = 0; i < hello.args().size(); i++) {
            if (i != 0) {
                json.append(',');
            }
            json.append('"').append(Json.escape(hello.args().get(i))).append('"');
        }
        json.append("],\"cwd\":\"").append(Json.escape(cwd)).append('"');
        json.append(",\"tty\":");
        Tty tty = hello.tty();
        if (tty == null) {
            json.append("null");
        } else {
            json.append("{\"stdin\":").append(tty.stdin())
                    .append(",\"stdout\":").append(tty.stdout())
                    .append(",\"stderr\":").append(tty.stderr()).append('}');
        }
        json.append(",\"env\":{");
        appendEnvironment(json);
        json.append("},\"rows\":").append(hello.rows())
                .append(",\"cols\":").append(hello.cols())
                .append(",\"width_px\":0,\"height_px\":0}");
        return json.toString().getBytes(StandardCharsets.UTF_8);
    }

    private static void appendEnvironment(StringBuilder json) {
        TreeMap<String, String> env = new TreeMap<>(System.getenv());
        if (!env.containsKey("TERM")) {
            env.put("TERM", "dumb");
        }
        int used = 0;
        int entries = 0;
        boolean first = true;
        for (Map.Entry<String, String> entry : env.entrySet()) {
            String key = entry.getKey();
            String value = entry.getValue();
            if (key.isEmpty() || key.indexOf('=') >= 0 || value == null) {
                continue;
            }
            if (entries >= MAX_ENV_ENTRIES) {
                break;
            }
            int cost = key.length() + value.length() + 6;
            if (used + cost > MAX_ENV_BYTES) {
                break;
            }
            used += cost;
            entries++;
            if (!first) {
                json.append(',');
            }
            first = false;
            json.append('"').append(Json.escape(key)).append("\":\"")
                    .append(Json.escape(value)).append('"');
        }
    }

    @Override
    public void close() {
        if (!closed.compareAndSet(false, true)) {
            return;
        }
        try {
            channel.close();
        } catch (IOException ignored) {
            // Best effort.
        }
    }

    boolean isClosed() {
        return closed.get();
    }
}
