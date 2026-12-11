/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.tui;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;
import org.jline.terminal.Attributes;
import org.jline.terminal.Size;
import org.jline.terminal.Terminal;
import org.jline.terminal.TerminalBuilder;

/**
 * Thin JLine bridge for the socutil binary TUI protocol. It owns raw mode and the terminal size,
 * but no screen, alternate buffer, cursor addressing or redraw logic; the daemon command owns the TUI.
 */
public final class Main {
    private static final String VERSION = "0.6.0";
    private static final int STDIN_CHUNK = 8192;

    private Main() {
    }

    public static void main(String[] args) {
        System.exit(run(args));
    }

    static int run(String[] args) {
        String socket = null;
        List<String> positionals = new ArrayList<>();
        boolean options = true;
        for (int i = 0; i < args.length; i++) {
            String arg = args[i];
            if (options) {
                if ("-h".equals(arg) || "--help".equals(arg)) {
                    printUsage();
                    return 0;
                }
                if ("-V".equals(arg) || "--version".equals(arg)) {
                    System.out.println("socutil-tui " + VERSION);
                    return 0;
                }
                if ("--socket".equals(arg)) {
                    if (++i >= args.length) {
                        System.err.println("socutil-tui: --socket needs a path");
                        return 2;
                    }
                    socket = args[i];
                    continue;
                }
                if (arg.startsWith("--socket=")) {
                    socket = arg.substring("--socket=".length());
                    continue;
                }
                if ("--".equals(arg)) {
                    options = false;
                    continue;
                }
                if (arg.startsWith("-")) {
                    System.err.println("socutil-tui: unknown option " + arg);
                    return 2;
                }
                options = false;
            }
            positionals.add(arg);
        }
        if (socket == null || positionals.isEmpty()) {
            printUsage();
            return 2;
        }
        String command = positionals.get(0);
        List<String> commandArgs = positionals.subList(1, positionals.size());
        if (socket.isEmpty() || command.isEmpty()) {
            System.err.println("socutil-tui: socket path and command must not be empty");
            return 2;
        }

        Terminal terminal = null;
        BinaryClient client = null;
        Attributes original = null;
        Thread reader = null;
        Thread inputThread = null;
        AtomicBoolean hardClosed = new AtomicBoolean();
        AtomicBoolean cancelSent = new AtomicBoolean();
        AtomicReference<Json.ExitInfo> exit = new AtomicReference<>();
        CountDownLatch done = new CountDownLatch(1);
        String cwd = Path.of("").toAbsolutePath().normalize().toString();

        try {
            terminal = TerminalBuilder.builder().system(true).build();
            original = terminal.enterRawMode();
            Size size = terminal.getSize();
            int rows = size == null ? 0 : size.getRows();
            int cols = size == null ? 0 : size.getColumns();
            ClientHello hello = new ClientHello(command, commandArgs, cwd, rows, cols, Tty.detect());
            client = BinaryClient.connect(Path.of(socket), hello);

            Terminal activeTerminal = terminal;
            BinaryClient activeClient = client;
            terminal.handle(Terminal.Signal.WINCH, signal -> {
                Size resized = activeTerminal.getSize();
                if (resized != null) {
                    try {
                        activeClient.sendResize(resized.getRows(), resized.getColumns());
                    } catch (IOException ignored) {
                        // The reader thread will surface the connection state.
                    }
                }
            });
            // JLine keeps ISIG on in raw mode, so Ctrl-C arrives as SIGINT, not as a 0x03 byte.
            // Handle it here; the byte path below remains for a dumb terminal or a pipe.
            terminal.handle(Terminal.Signal.INT, signal -> {
                if (cancelSent.get()) {
                    hardClosed.set(true);
                    activeClient.close();
                    return;
                }
                try {
                    activeClient.sendCancel();
                    cancelSent.set(true);
                } catch (IOException failure) {
                    activeClient.close();
                }
            });
            reader = Thread.startVirtualThread(
                    () -> readLoop(activeTerminal, activeClient, exit, done));
            inputThread = Thread.startVirtualThread(() -> inputLoop(
                    activeTerminal, activeClient, exit, cancelSent, hardClosed));

            // The input thread owns the blocking terminal read. Waiting here lets the reader
            // record EXIT/close the client even when input has not reached EOF. Terminal teardown
            // belongs to this thread's finally block, never to a worker.
            done.await();
            if (exit.get() == null && !hardClosed.get()) {
                activeClient.close();
                reader.join(1000);
            }

            Json.ExitInfo result = exit.get();
            int status;
            if (hardClosed.get()) {
                status = 130;
            } else if (result != null) {
                status = result.exitCode();
                if (!result.errtext().isEmpty()
                        && !(cancelSent.get() && result.status() == 130)) {
                    System.err.println("socutil-tui: " + result.errtext());
                }
            } else if (cancelSent.get()) {
                status = 130;
            } else {
                status = 1;
            }
            return status;
        } catch (Exception error) {
            System.err.println("socutil-tui: " + error.getMessage());
            return 1;
        } finally {
            // Main owns the terminal. Close the client and let the reader stop writing first, then
            // restore the original attributes before closing the terminal; closing the terminal is
            // what unblocks the input thread's terminal read.
            if (client != null) {
                client.close();
            }
            if (reader != null) {
                try {
                    reader.join(1000);
                } catch (InterruptedException interrupted) {
                    Thread.currentThread().interrupt();
                }
            }
            if (terminal != null) {
                if (original != null) {
                    try {
                        terminal.setAttributes(original);
                    } catch (RuntimeException ignored) {
                        // Some providers reject setAttributes once the terminal is gone.
                    }
                }
                closeQuietly(terminal);
            }
            if (inputThread != null) {
                try {
                    inputThread.join(500);
                } catch (InterruptedException interrupted) {
                    Thread.currentThread().interrupt();
                }
            }
        }
    }

    private static void flushStdin(BinaryClient client, ByteArrayOutputStream pending)
            throws IOException {
        if (pending.size() == 0) {
            return;
        }
        client.sendStdin(pending.toByteArray());
        pending.reset();
    }

    private static void inputLoop(
            Terminal terminal,
            BinaryClient client,
            AtomicReference<Json.ExitInfo> exit,
            AtomicBoolean cancelSent,
            AtomicBoolean hardClosed) {
        try {
            InputStream input = terminal.input();
            byte[] buffer = new byte[STDIN_CHUNK];
            while (exit.get() == null && !hardClosed.get()) {
                int count = input.read(buffer);
                if (count < 0) {
                    // The local terminal is gone, but the daemon may still be drawing. Tell it
                    // stdin ended and keep reading its output until it exits.
                    client.sendStdinEof();
                    return;
                }
                if (count == 0) {
                    continue;
                }
                ByteArrayOutputStream pending = new ByteArrayOutputStream(count);
                for (int i = 0; i < count; i++) {
                    byte value = buffer[i];
                    if ((value & 0xff) != 0x03) {
                        pending.write(value);
                        continue;
                    }
                    flushStdin(client, pending);
                    if (cancelSent.get()) {
                        hardClosed.set(true);
                        client.close();
                        return;
                    }
                    client.sendCancel();
                    cancelSent.set(true);
                }
                flushStdin(client, pending);
            }
        } catch (IOException error) {
            // Unblock the reader; it records EXIT or "connection closed" for the main thread.
            client.close();
        }
    }

    private static void readLoop(
            Terminal terminal,
            BinaryClient client,
            AtomicReference<Json.ExitInfo> exit,
            CountDownLatch done) {
        try {
            while (!client.isClosed()) {
                BinaryFrame.Frame frame = client.readFrame();
                switch (frame.type()) {
                    case BinaryFrame.STDOUT -> {
                        OutputStream output = terminal.output();
                        output.write(frame.payload());
                        output.flush();
                    }
                    case BinaryFrame.EXIT -> {
                        exit.compareAndSet(null, Json.ExitInfo.parse(frame.payload()));
                        return;
                    }
                    case BinaryFrame.CONTROL -> {
                        // Reserved; ignored in binary v1.
                    }
                    default -> throw new IOException("unexpected server frame type " + frame.type());
                }
            }
        } catch (IOException error) {
            exit.compareAndSet(null, new Json.ExitInfo(1, "connection closed"));
        } catch (RuntimeException error) {
            exit.compareAndSet(null, new Json.ExitInfo(1, "terminal output failed"));
        } finally {
            client.close();
            done.countDown();
        }
    }

    private static void closeQuietly(Terminal terminal) {
        try {
            terminal.close();
        } catch (IOException | RuntimeException ignored) {
            // Best effort.
        }
    }

    private static void printUsage() {
        System.err.println("""
                socutil-tui: JLine bridge for the socutil binary TUI protocol

                Usage:
                  java --enable-native-access=ALL-UNNAMED -cp <classpath> \\
                    hr.hrg.socutil.tui.Main --socket <path> <command> [args...]

                  -h, --help       this text
                  -V, --version    print the version
                """);
    }
}
