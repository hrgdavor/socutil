// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
package hr.hrg.socutil;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.StandardProtocolFamily;
import java.net.UnixDomainSocketAddress;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.channels.SocketChannel;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.Optional;

/**
 * A client for one socutil command socket.
 *
 * <pre>{@code
 * try (SocutilClient client = SocutilClient.connect(Path.of("/run/app.sock"))) {
 *     Schema schema = client.schema();
 *     CallResult result = client.call("scan", List.of("--limit", "10", "."));
 *     if (result.status() != 0) { ... }
 * }
 * }</pre>
 *
 * <p><strong>One call per connection.</strong> v1 is one request per connection, so every
 * {@link #call} opens its own {@link SocketChannel}. That is what makes a client reusable without
 * a shared-connection state machine; it is also why {@link #close()} has no open resource to
 * release. {@code connect} binds the client to an endpoint; it does not keep a socket open.
 *
 * <p><strong>Shapes.</strong> {@code call(command, List)} is argv; {@code call(command, Map)} is
 * named params. A request carries exactly one of them. There is no client-side flag parsing:
 * argv strings go to the daemon verbatim.
 *
 * <p><strong>Status.</strong> The response header is decoded into {@link CallResult}; a positive
 * status is an exit code and a negative status is {@code -signal}. There is no stderr stream:
 * diagnostics arrive as stdout bytes.
 */
public final class SocutilClient implements AutoCloseable {
    private static final int COPY_BUFFER = 8192;

    private final Path socketPath;
    private Path cwd;
    private Map<String, String> env;
    private boolean closed;

    private SocutilClient(Path socketPath, Path cwd, Map<String, String> env) {
        this.socketPath = socketPath;
        this.cwd = cwd;
        this.env = env;
    }

    /**
     * Bind a client to {@code socketPath}. The path is not opened until the first call.
     *
     * @throws NullPointerException if the path is null
     */
    public static SocutilClient connect(Path socketPath) {
        Objects.requireNonNull(socketPath, "socketPath");
        return new SocutilClient(socketPath.toAbsolutePath(), Path.of("").toAbsolutePath(), null);
    }

    /** The authoritative working directory sent with each call; default is the process cwd. */
    public SocutilClient withCwd(Path cwd) {
        ensureOpen();
        this.cwd = Objects.requireNonNull(cwd, "cwd").toAbsolutePath();
        return this;
    }

    /** The informational environment sent with each call; {@code null} omits the key. */
    public SocutilClient withEnv(Map<String, String> env) {
        ensureOpen();
        this.env = env == null ? null : new LinkedHashMap<>(env);
        return this;
    }

    public Path socketPath() {
        return socketPath;
    }

    /** Call with argv and no stdin/stdout streams (stdout is discarded but counted). */
    public CallResult call(String command, List<String> args) throws IOException {
        return call(command, args, null, null);
    }

    /** Call with named params and no stdin/stdout streams. */
    public CallResult call(String command, Map<String, ?> params) throws IOException {
        return call(command, params, null, null);
    }

    /** Call with argv; {@code stdin} and {@code stdout} may be null. */
    public CallResult call(String command, List<String> args, InputStream stdin, OutputStream stdout)
            throws IOException {
        byte[] request = Wire.encodeRequest(command, args, null, cwd, env);
        return exchange(request, stdin, stdout);
    }

    /** Call with named params; {@code stdin} and {@code stdout} may be null. */
    public CallResult call(String command, Map<String, ?> params, InputStream stdin, OutputStream stdout)
            throws IOException {
        byte[] request = Wire.encodeRequest(command, null, params, cwd, env);
        return exchange(request, stdin, stdout);
    }

    /**
     * Fetch and parse {@code sys.help --json}.
     *
     * <p>A daemon is allowed to omit introspection. It then answers unknown method (status 2) and
     * this method throws {@link ProtocolException} carrying that text, which the caller can use to
     * degrade gracefully.
     */
    public Schema schema() throws IOException {
        ByteArrayOutputStream stdout = new ByteArrayOutputStream();
        CallResult result = call("sys.help", List.of("--json"), null, stdout);
        String text = stdout.toString(StandardCharsets.UTF_8);
        if (!result.success()) {
            throw new ProtocolException("sys.help failed with status " + result.status() + ": " + text.strip());
        }
        return Schema.fromJson(text);
    }

    /** One command descriptor, if the daemon's schema lists it. */
    public Optional<CommandDescriptor> help(String command) throws IOException {
        return schema().command(command);
    }

    @Override
    public void close() {
        closed = true;
    }

    private void ensureOpen() {
        if (closed) {
            throw new IllegalStateException("client is closed");
        }
    }

    private CallResult exchange(byte[] request, InputStream stdin, OutputStream stdout) throws IOException {
        ensureOpen();
        try (SocketChannel channel = open()) {
            writeAll(channel, request);

            Thread pump = null;
            if (stdin != null) {
                pump = Thread.ofVirtual().name("socutil-stdin").start(() -> pumpStdin(channel, stdin));
            } else {
                channel.shutdownOutput();
            }

            try {
                byte[] header = new byte[4];
                int read = readFully(channel, header);
                int status;
                if (read == 0) {
                    // The "nothing sent" rule: a completely empty response is status 0.
                    status = 0;
                } else if (read < 4) {
                    throw new ProtocolException("truncated status header: " + read + " of 4 bytes");
                } else {
                    status = ByteBuffer.wrap(header).order(ByteOrder.LITTLE_ENDIAN).getInt();
                }
                long copied = copyStdout(channel, stdout);
                return new CallResult(status, copied);
            } finally {
                if (pump != null) {
                    pump.interrupt();
                }
            }
        }
    }

    private SocketChannel open() throws IOException {
        SocketChannel channel = SocketChannel.open(StandardProtocolFamily.UNIX);
        try {
            channel.connect(UnixDomainSocketAddress.of(socketPath));
            return channel;
        } catch (IOException e) {
            channel.close();
            throw e;
        }
    }

    private static void pumpStdin(SocketChannel channel, InputStream stdin) {
        byte[] buffer = new byte[COPY_BUFFER];
        try {
            int n;
            while ((n = stdin.read(buffer)) >= 0) {
                if (n == 0) {
                    continue;
                }
                writeAll(channel, ByteBuffer.wrap(buffer, 0, n));
            }
        } catch (IOException ignored) {
            // The response is authoritative; a write racing the daemon's close is not an error
            // the protocol can report, and there is no stderr channel to put it on.
        } finally {
            try {
                channel.shutdownOutput();
            } catch (IOException ignored) {
            }
        }
    }

    private static void writeAll(SocketChannel channel, byte[] bytes) throws IOException {
        writeAll(channel, ByteBuffer.wrap(bytes));
    }

    private static void writeAll(SocketChannel channel, ByteBuffer buffer) throws IOException {
        while (buffer.hasRemaining()) {
            channel.write(buffer);
        }
    }

    private static int readFully(SocketChannel channel, byte[] destination) throws IOException {
        int total = 0;
        while (total < destination.length) {
            int n = channel.read(ByteBuffer.wrap(destination, total, destination.length - total));
            if (n < 0) {
                break;
            }
            total += n;
        }
        return total;
    }

    private static long copyStdout(SocketChannel channel, OutputStream stdout) throws IOException {
        ByteBuffer buffer = ByteBuffer.allocate(COPY_BUFFER);
        long total = 0;
        while (true) {
            int n = channel.read(buffer);
            if (n < 0) {
                break;
            }
            if (n == 0) {
                continue;
            }
            buffer.flip();
            if (stdout != null) {
                stdout.write(buffer.array(), 0, buffer.limit());
            }
            total += n;
            buffer.clear();
        }
        return total;
    }
}
