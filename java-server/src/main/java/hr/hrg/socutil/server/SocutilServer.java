/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.io.PushbackInputStream;
import java.net.StandardProtocolFamily;
import java.net.UnixDomainSocketAddress;
import java.nio.channels.Channels;
import java.nio.channels.ClosedChannelException;
import java.nio.channels.ServerSocketChannel;
import java.nio.channels.SocketChannel;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.attribute.PosixFilePermissions;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Objects;
import java.util.regex.Pattern;

/**
 * A daemon-side server for the socutil protocols on one AF_UNIX socket.
 *
 * <p>A connection whose first byte is {@code {} (or LF) is a v1 request; a first byte of
 * {@code 0x01} is a binary HELLO. Both paths use the same command tables:
 * {@link #builder(Path)} registers v1 {@link Command}s and binary {@link TuiHandler}s. A binary
 * session for a name that only has a {@link Command} adapts it: its stdout becomes STDOUT frames.
 *
 * <p>The listener is loopback-by-filesystem: Unix-domain socket permissions are set to
 * {@code 0600} where the platform supports it. Peer credentials are not checked; run the daemon
 * as the user who owns the socket.
 */
public final class SocutilServer implements AutoCloseable {
    private static final System.Logger LOG = System.getLogger(SocutilServer.class.getName());
    private static final Pattern NAME = Pattern.compile("[A-Za-z][A-Za-z0-9-]*(\\.[A-Za-z][A-Za-z0-9-]*)*");

    private final Path socketPath;
    private final String name;
    private final String version;
    private final Map<String, Command> commands;
    private final Map<String, TuiHandler> tuiHandlers;
    private final Object lifecycle = new Object();

    private ServerSocketChannel listener;
    private Thread acceptThread;
    private boolean bound;
    private boolean closed;

    private SocutilServer(
            Path socketPath,
            String name,
            String version,
            Map<String, Command> commands,
            Map<String, TuiHandler> tuiHandlers) {
        this.socketPath = socketPath;
        this.name = name;
        this.version = version;
        this.commands = Map.copyOf(commands);
        this.tuiHandlers = Map.copyOf(tuiHandlers);
    }

    public static Builder builder(Path socketPath) {
        return new Builder(Objects.requireNonNull(socketPath, "socketPath"));
    }

    public Path socketPath() {
        return socketPath;
    }

    public String daemonName() {
        return name;
    }

    public String daemonVersion() {
        return version;
    }

    /** Bind, then accept in the calling thread until {@link #close()} is called. */
    public void serve() throws IOException {
        bind();
        acceptLoop();
    }

    /** Bind and accept on a platform thread; returns this server. */
    public SocutilServer start() throws IOException {
        bind();
        synchronized (lifecycle) {
            acceptThread = Thread.ofPlatform()
                    .name("socutil-accept")
                    .start(this::acceptLoop);
        }
        return this;
    }

    private void bind() throws IOException {
        ServerSocketChannel channel = ServerSocketChannel.open(StandardProtocolFamily.UNIX);
        try {
            channel.bind(UnixDomainSocketAddress.of(socketPath));
        } catch (IOException failed) {
            channel.close();
            throw failed;
        }
        try {
            Files.setPosixFilePermissions(socketPath, PosixFilePermissions.fromString("rw-------"));
        } catch (UnsupportedOperationException | IOException ignored) {
            // Windows and filesystems without POSIX modes: the directory is the boundary.
        }
        synchronized (lifecycle) {
            listener = channel;
            bound = true;
        }
    }

    private void acceptLoop() {
        while (true) {
            ServerSocketChannel current;
            synchronized (lifecycle) {
                if (closed) {
                    return;
                }
                current = listener;
            }
            SocketChannel connection;
            try {
                connection = current.accept();
            } catch (ClosedChannelException stopped) {
                return;
            } catch (IOException failure) {
                synchronized (lifecycle) {
                    if (closed) {
                        return;
                    }
                }
                LOG.log(System.Logger.Level.WARNING, "accept failed: " + failure.getMessage());
                continue;
            }
            Thread.ofVirtual().name("socutil-session").start(() -> handle(connection));
        }
    }

    private void handle(SocketChannel channel) {
        try (channel;
                InputStream raw = new BufferedInputStream(Channels.newInputStream(channel), 8192);
                OutputStream output = new BufferedOutputStream(Channels.newOutputStream(channel), 8192)) {
            PushbackInputStream input = new PushbackInputStream(raw, 1);
            int first = input.read();
            if (first < 0) {
                return;
            }
            input.unread(first);
            if (first == '{' || first == '\n') {
                V1Session.run(this, input, output);
            } else if (first == 0x01) {
                BinarySession.run(this, channel, input, output);
            }
            // Any other first byte has no framing to answer with; close.
        } catch (IOException failure) {
            if (!isClosed()) {
                LOG.log(System.Logger.Level.DEBUG, "connection ended: " + failure.getMessage());
            }
        } catch (RuntimeException failure) {
            LOG.log(System.Logger.Level.WARNING, "connection failed", failure);
        }
    }

    Command command(String name) {
        return commands.get(name);
    }

    TuiHandler tuiHandler(String name) {
        return tuiHandlers.get(name);
    }

    boolean isClosed() {
        synchronized (lifecycle) {
            return closed;
        }
    }

    @Override
    public void close() throws IOException {
        ServerSocketChannel current;
        Thread thread;
        boolean hadBound;
        synchronized (lifecycle) {
            if (closed) {
                return;
            }
            closed = true;
            current = listener;
            thread = acceptThread;
            hadBound = bound;
            listener = null;
        }
        if (current != null) {
            current.close();
        }
        if (thread != null && thread != Thread.currentThread()) {
            try {
                thread.join(2000);
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
            }
        }
        if (hadBound) {
            try {
                Files.deleteIfExists(socketPath);
            } catch (IOException ignored) {
                // Best effort: an already-unlinked socket is not an error.
            }
        }
    }

    /** Builder for a server's command tables. */
    public static final class Builder {
        private final Path socketPath;
        private final Map<String, Command> commands = new LinkedHashMap<>();
        private final Map<String, TuiHandler> tuiHandlers = new LinkedHashMap<>();
        private String name = "socutil-java";
        private String version = "0.6.0";

        private Builder(Path socketPath) {
            this.socketPath = socketPath;
        }

        public Builder name(String daemonName) {
            this.name = requireName(daemonName, "daemon name");
            return this;
        }

        public Builder version(String daemonVersion) {
            this.version = Objects.requireNonNull(daemonVersion, "daemonVersion");
            return this;
        }

        public Builder command(String commandName, Command command) {
            String name = requireName(commandName, "command name");
            if (commands.putIfAbsent(name, Objects.requireNonNull(command, "command")) != null) {
                throw new IllegalArgumentException("duplicate command: " + name);
            }
            return this;
        }

        public Builder tui(String commandName, TuiHandler handler) {
            String name = requireName(commandName, "command name");
            if (tuiHandlers.putIfAbsent(name, Objects.requireNonNull(handler, "handler")) != null) {
                throw new IllegalArgumentException("duplicate TUI command: " + name);
            }
            return this;
        }

        public SocutilServer build() {
            return new SocutilServer(socketPath, name, version, commands, tuiHandlers);
        }

        private static String requireName(String value, String what) {
            if (value == null || value.isEmpty() || value.length() > 64 || !NAME.matcher(value).matches()) {
                throw new IllegalArgumentException(what + " must be a dot-separated name: " + value);
            }
            return value;
        }
    }
}
