/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.junit.jupiter.api.Assertions.fail;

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
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.Timeout;
import org.junit.jupiter.api.io.TempDir;

@Timeout(15)
class ServerTest {
    private static final java.nio.charset.Charset UTF8 = StandardCharsets.UTF_8;

    @TempDir
    Path dir;

    private SocutilServer server;

    @AfterEach
    void stop() throws IOException {
        if (server != null) {
            server.close();
            server = null;
        }
    }

    @Test
    void v1RunsACommandWithTtyAndStatus() throws Exception {
        server = SocutilServer.builder(dir.resolve("v1.sock"))
                .command("probe", context -> {
                    context.print("tty=" + context.tty()
                            .map(tty -> tty.stdin() + "," + tty.stdout() + "," + tty.stderr())
                            .orElse("unknown") + "\n");
                    return 7;
                })
                .build();
        server.start();

        String response = callV1(
                "{\"v\":1,\"command\":\"probe\",\"args\":[],\"cwd\":\"" + jsonPath()
                        + "\",\"tty\":{\"stdin\":true,\"stdout\":false,\"stderr\":true}}\n",
                new byte[0]);
        assertTrue(response.startsWith("7 \n"), response);
        assertTrue(response.contains("tty=true,false,true"), response);
    }

    @Test
    void v1CommandFailureBecomesStatusOne() throws Exception {
        server = SocutilServer.builder(dir.resolve("fail.sock"))
                .command("fail", context -> {
                    throw new IllegalStateException("boom");
                })
                .build();
        server.start();

        String response = callV1(
                "{\"v\":1,\"command\":\"fail\",\"args\":[],\"cwd\":\"" + jsonPath() + "\"}\n",
                new byte[0]);
        assertTrue(response.startsWith("1 boom\n"), response);
    }

    @Test
    void binaryHelloStdinStdoutAndExit() throws Exception {
        server = SocutilServer.builder(dir.resolve("tui.sock"))
                .tui("app", context -> {
                    context.write("tty=" + context.tty()
                            .map(tty -> tty.stdin() + "," + tty.stdout() + "," + tty.stderr())
                            .orElse("unknown")
                            + " size=" + context.rows() + "x" + context.cols() + "\n");
                    return 0;
                })
                .build();
        server.start();

        try (SocketChannel channel = connect()) {
            OutputStream output = Channels.newOutputStream(channel);
            InputStream input = Channels.newInputStream(channel);
            output.write(Frames.encode(Frames.HELLO, hello("app", 24, 80,
                    "{\"stdin\":true,\"stdout\":true,\"stderr\":false}")));
            output.flush();

            Frames.Frame serverHello = readUntil(input, Frames.HELLO);
            assertTrue(text(serverHello).contains("\"session\":\""), text(serverHello));

            Frames.Frame stdout = readUntil(input, Frames.STDOUT);
            assertEquals("tty=true,true,false size=24x80\n", text(stdout));
            assertEquals(0, status(readUntil(input, Frames.EXIT)));
        }
    }

    @Test
    void binaryResizeAndCancelBecomeExit130() throws Exception {
        server = SocutilServer.builder(dir.resolve("control.sock"))
                .tui("app", context -> {
                    context.write("start=" + context.rows() + "x" + context.cols() + "\n");
                    context.onResize(size -> {
                        try {
                            context.write("resize=" + size.rows() + "x" + size.cols() + "\n");
                        } catch (IOException ignored) {
                            // The connection is closing; the read loop will see it.
                        }
                    });
                    try {
                        context.stdin().readAllBytes();
                    } catch (IOException ignored) {
                        // Canceled.
                    }
                    return 0;
                })
                .build();
        server.start();

        try (SocketChannel channel = connect()) {
            OutputStream output = Channels.newOutputStream(channel);
            InputStream input = Channels.newInputStream(channel);
            output.write(Frames.encode(Frames.HELLO, hello("app", 24, 80, "null")));
            output.flush();
            readUntil(input, Frames.HELLO);
            assertEquals("start=24x80\n", text(readUntil(input, Frames.STDOUT)));

            output.write(Frames.encode(Frames.RESIZE,
                    "{\"rows\":30,\"cols\":100,\"width_px\":0,\"height_px\":0}"
                            .getBytes(UTF8)));
            output.flush();
            assertEquals("resize=30x100\n", text(readUntil(input, Frames.STDOUT)));

            output.write(Frames.encode(Frames.CANCEL, new byte[0]));
            output.flush();
            assertEquals(130, status(readUntil(input, Frames.EXIT)));
        }
    }

    @Test
    void binaryStdinEofEndsInputWithoutCancel() throws Exception {
        server = SocutilServer.builder(dir.resolve("eof.sock"))
                .tui("cat", context -> {
                    context.write(context.stdin().readAllBytes());
                    return 0;
                })
                .build();
        server.start();

        try (SocketChannel channel = connect()) {
            OutputStream output = Channels.newOutputStream(channel);
            InputStream input = Channels.newInputStream(channel);
            output.write(Frames.encode(Frames.HELLO, hello("cat", 24, 80, "null")));
            output.flush();
            readUntil(input, Frames.HELLO);

            output.write(Frames.encode(Frames.STDIN, "abc".getBytes(UTF8)));
            output.write(Frames.encode(Frames.STDIN_EOF, new byte[0]));
            output.flush();

            assertEquals("abc", text(readUntil(input, Frames.STDOUT)));
            assertEquals(0, status(readUntil(input, Frames.EXIT)));
        }
    }

    @Test
    void aV1CommandCanServeABinarySession() throws Exception {
        server = SocutilServer.builder(dir.resolve("fallback.sock"))
                .command("echo", context -> {
                    context.print("from-command");
                    return 5;
                })
                .build();
        server.start();

        try (SocketChannel channel = connect()) {
            OutputStream output = Channels.newOutputStream(channel);
            InputStream input = Channels.newInputStream(channel);
            output.write(Frames.encode(Frames.HELLO, hello("echo", 10, 20, "null")));
            output.flush();
            readUntil(input, Frames.HELLO);
            assertEquals("from-command", text(readUntil(input, Frames.STDOUT)));
            assertEquals(5, status(readUntil(input, Frames.EXIT)));
        }
    }

    @Test
    void anUnknownBinaryCommandGetsExitOne() throws Exception {
        server = SocutilServer.builder(dir.resolve("unknown.sock")).build();
        server.start();

        try (SocketChannel channel = connect()) {
            OutputStream output = Channels.newOutputStream(channel);
            InputStream input = Channels.newInputStream(channel);
            output.write(Frames.encode(Frames.HELLO, hello("nope", 24, 80, "null")));
            output.flush();
            assertEquals(1, status(readUntil(input, Frames.EXIT)));
        }
    }

    private SocketChannel connect() throws IOException {
        SocketChannel channel = SocketChannel.open(StandardProtocolFamily.UNIX);
        channel.connect(UnixDomainSocketAddress.of(server.socketPath()));
        return channel;
    }

    private String callV1(String line, byte[] stdin) throws IOException {
        try (SocketChannel channel = connect()) {
            OutputStream output = Channels.newOutputStream(channel);
            output.write(line.getBytes(UTF8));
            output.write(stdin);
            channel.shutdownOutput();
            return new String(Channels.newInputStream(channel).readAllBytes(), UTF8);
        }
    }

    private String jsonPath() {
        return dir.toAbsolutePath().toString().replace("\\", "\\\\");
    }

    private static byte[] hello(String command, int rows, int cols, String tty) {
        String json = "{\"v\":1,\"command\":\"" + command
                + "\",\"args\":[],\"cwd\":\"" + Path.of("").toAbsolutePath().toString().replace("\\", "\\\\")
                + "\",\"tty\":" + tty
                + ",\"rows\":" + rows + ",\"cols\":" + cols
                + ",\"width_px\":0,\"height_px\":0}";
        return json.getBytes(UTF8);
    }

    private static Frames.Frame readUntil(InputStream input, int type) throws IOException {
        while (true) {
            Frames.Frame frame = Frames.read(input, Frames.MAX_PAYLOAD);
            if (frame == null) {
                fail("connection closed before frame type " + type);
            }
            if (frame.type() == type) {
                return frame;
            }
        }
    }

    private static String text(Frames.Frame frame) {
        return new String(frame.payload(), UTF8);
    }

    private static int status(Frames.Frame exit) throws ProtocolException {
        @SuppressWarnings("unchecked")
        Map<String, Object> payload = (Map<String, Object>) Json.parse(text(exit));
        return ((Long) payload.get("status")).intValue();
    }
}
