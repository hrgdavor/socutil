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
 * <p><strong>Status.</strong> The first response line is decoded into {@link CallResult}; a positive
 * or zero value is an exit code and a negative value is {@code -signal}. {@link CallResult#errorText()}
 * carries the line's diagnostic text; there is no separate stderr stream.
 */
public final class SocutilClient implements AutoCloseable {
    private static final int COPY_BUFFER = 8192;

    private final Path socketPath;
    private Path cwd;
    private Map<String, String> env;
    private Tty tty;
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

    /**
     * The optional client stdio report sent with each call; {@code null} omits the key. The
     * library cannot know its caller's streams, so it is opt-in and "not reported" by default.
     */
    public SocutilClient withTty(Tty tty) {
        ensureOpen();
        this.tty = tty;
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
        byte[] request = Wire.encodeRequest(command, args, null, cwd, env, tty);
        return exchange(request, stdin, stdout);
    }

    /** Call with named params; {@code stdin} and {@code stdout} may be null. */
    public CallResult call(String command, Map<String, ?> params, InputStream stdin, OutputStream stdout)
            throws IOException {
        byte[] request = Wire.encodeRequest(command, null, params, cwd, env, tty);
        return exchange(request, stdin, stdout);
    }

    /**
     * Fetch and parse {@code sys.help --json}.
     *
     * <p>A daemon is allowed to omit introspection. It then answers a rejection line (assumed
     * status 1) and this method throws {@link ProtocolException} carrying that text, which the
     * caller can use to degrade gracefully.
     */
    public Schema schema() throws IOException {
        ByteArrayOutputStream stdout = new ByteArrayOutputStream();
        CallResult result = call("sys.help", List.of("--json"), null, stdout);
        String text = stdout.toString(StandardCharsets.UTF_8);
        if (!result.success()) {
            throw new ProtocolException(
                    "sys.help failed with status " + result.status() + ": " + result.errorText());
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
                StatusLineAndRemainder header = readStatusLine(channel);
                Wire.Status parsed = Wire.decodeStatusLine(header.line());

                long copied = 0;
                if (header.remainder().length != 0) {
                    if (stdout != null) {
                        stdout.write(header.remainder());
                    }
                    copied += header.remainder().length;
                }
                copied += copyStdout(channel, stdout);
                return new CallResult(parsed.status(), parsed.errorText(), copied);
            } finally {
                if (pump != null) {
                    pump.interrupt();
                }
            }
        }
    }

    private record StatusLineAndRemainder(byte[] line, byte[] remainder) {
    }

    /**
     * Read one LF-terminated status line and preserve every byte after the LF. The line is bounded
     * by {@link Wire#MAX_STATUS_LINE}; a missing LF before close means the bytes so far are the
     * whole line, and a completely empty response is an empty line (status 1).
     */
    private static StatusLineAndRemainder readStatusLine(SocketChannel channel) throws IOException {
        ByteArrayOutputStream line = new ByteArrayOutputStream();
        ByteBuffer buffer = ByteBuffer.allocate(COPY_BUFFER);
        while (true) {
            int n = channel.read(buffer);
            if (n < 0) {
                break;
            }
            if (n == 0) {
                continue;
            }
            buffer.flip();
            int limit = buffer.limit();
            int lf = -1;
            for (int i = 0; i < limit; i++) {
                if (buffer.get(i) == '\n') {
                    lf = i;
                    break;
                }
            }
            if (lf >= 0) {
                if (line.size() + lf > Wire.MAX_STATUS_LINE) {
                    throw new ProtocolException("the status line exceeds " + Wire.MAX_STATUS_LINE + " bytes");
                }
                line.write(buffer.array(), 0, lf);
                int remainderLength = limit - (lf + 1);
                byte[] remainder = new byte[remainderLength];
                System.arraycopy(buffer.array(), lf + 1, remainder, 0, remainderLength);
                return new StatusLineAndRemainder(line.toByteArray(), remainder);
            }
            line.write(buffer.array(), 0, limit);
            if (line.size() > Wire.MAX_STATUS_LINE) {
                throw new ProtocolException("the status line exceeds " + Wire.MAX_STATUS_LINE + " bytes");
            }
            buffer.clear();
        }
        return new StatusLineAndRemainder(line.toByteArray(), new byte[0]);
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
