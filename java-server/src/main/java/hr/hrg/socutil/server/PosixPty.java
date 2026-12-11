/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

import java.io.IOException;
import java.lang.foreign.Arena;
import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.foreign.MemorySegment;
import java.lang.foreign.SymbolLookup;
import java.lang.foreign.ValueLayout;
import java.lang.invoke.MethodHandle;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * The Linux PTY implementation. It deliberately has no JNI/JNA dependency: everything is
 * {@code java.lang.foreign} downcalls to libc. The child is started with {@code setsid -c} when
 * available so the PTY slave is its controlling terminal (job control and SIGWINCH work).
 */
final class PosixPty {
    private static final boolean LINUX =
            System.getProperty("os.name", "").toLowerCase(Locale.ROOT).contains("linux");
    private static final Linker LINKER = LINUX ? linkerOrNull() : null;
    private static final SymbolLookup LIBC = LINKER == null ? null : LINKER.defaultLookup();

    private static final int O_RDWR = 0x2;
    private static final int O_NOCTTY = 0x100;
    private static final long TIOCSWINSZ = 0x5414L;
    private static final int SIGWINCH = 28;
    private static final int SIGTERM = 15;
    private static final int SIGKILL = 9;
    private static final int MAX_PTY_CHUNK = 65536;

    private static final MethodHandle OPENPT = down("posix_openpt",
            FunctionDescriptor.of(ValueLayout.JAVA_INT, ValueLayout.JAVA_INT));
    private static final MethodHandle GRANTPT = down("grantpt",
            FunctionDescriptor.of(ValueLayout.JAVA_INT, ValueLayout.JAVA_INT));
    private static final MethodHandle UNLOCKPT = down("unlockpt",
            FunctionDescriptor.of(ValueLayout.JAVA_INT, ValueLayout.JAVA_INT));
    private static final MethodHandle PTSNAME_R = down("ptsname_r",
            FunctionDescriptor.of(ValueLayout.JAVA_INT, ValueLayout.JAVA_INT,
                    ValueLayout.ADDRESS, ValueLayout.JAVA_LONG));
    private static final MethodHandle OPEN = down("open",
            FunctionDescriptor.of(ValueLayout.JAVA_INT, ValueLayout.ADDRESS, ValueLayout.JAVA_INT));
    private static final MethodHandle CLOSE = down("close",
            FunctionDescriptor.of(ValueLayout.JAVA_INT, ValueLayout.JAVA_INT));
    private static final MethodHandle READ = down("read",
            FunctionDescriptor.of(ValueLayout.JAVA_LONG, ValueLayout.JAVA_INT,
                    ValueLayout.ADDRESS, ValueLayout.JAVA_LONG));
    private static final MethodHandle WRITE = down("write",
            FunctionDescriptor.of(ValueLayout.JAVA_LONG, ValueLayout.JAVA_INT,
                    ValueLayout.ADDRESS, ValueLayout.JAVA_LONG));
    private static final MethodHandle IOCTL = down("ioctl",
            FunctionDescriptor.of(ValueLayout.JAVA_INT, ValueLayout.JAVA_INT,
                    ValueLayout.JAVA_LONG, ValueLayout.ADDRESS));
    private static final MethodHandle KILL = down("kill",
            FunctionDescriptor.of(ValueLayout.JAVA_INT, ValueLayout.JAVA_INT, ValueLayout.JAVA_INT));
    private static final MethodHandle WAITPID = down("waitpid",
            FunctionDescriptor.of(ValueLayout.JAVA_INT, ValueLayout.JAVA_INT,
                    ValueLayout.ADDRESS, ValueLayout.JAVA_INT));
    private static final MethodHandle SPAWNP = down("posix_spawnp",
            FunctionDescriptor.of(ValueLayout.JAVA_INT, ValueLayout.ADDRESS, ValueLayout.ADDRESS,
                    ValueLayout.ADDRESS, ValueLayout.ADDRESS, ValueLayout.ADDRESS, ValueLayout.ADDRESS));
    private static final MethodHandle ACTIONS_INIT = down("posix_spawn_file_actions_init",
            FunctionDescriptor.of(ValueLayout.JAVA_INT, ValueLayout.ADDRESS));
    private static final MethodHandle ACTIONS_DESTROY = down("posix_spawn_file_actions_destroy",
            FunctionDescriptor.of(ValueLayout.JAVA_INT, ValueLayout.ADDRESS));
    private static final MethodHandle ACTIONS_DUP2 = down("posix_spawn_file_actions_adddup2",
            FunctionDescriptor.of(ValueLayout.JAVA_INT, ValueLayout.ADDRESS,
                    ValueLayout.JAVA_INT, ValueLayout.JAVA_INT));
    private static final MethodHandle ACTIONS_CLOSE = down("posix_spawn_file_actions_addclose",
            FunctionDescriptor.of(ValueLayout.JAVA_INT, ValueLayout.ADDRESS, ValueLayout.JAVA_INT));
    private static final MethodHandle ACTIONS_CHDIR = down("posix_spawn_file_actions_addchdir_np",
            FunctionDescriptor.of(ValueLayout.JAVA_INT, ValueLayout.ADDRESS, ValueLayout.ADDRESS));

    private static final String SETSID = setsidPath();

    private PosixPty() {
    }

    static boolean supported() {
        return LINUX
                && OPENPT != null && GRANTPT != null && UNLOCKPT != null && PTSNAME_R != null
                && OPEN != null && CLOSE != null && READ != null && WRITE != null && IOCTL != null
                && KILL != null && WAITPID != null && SPAWNP != null
                && ACTIONS_INIT != null && ACTIONS_DESTROY != null
                && ACTIONS_DUP2 != null && ACTIONS_CLOSE != null;
    }

    static int run(TuiContext context, List<String> argv, Path cwd, Map<String, String> env)
            throws IOException {
        if (!supported()) {
            throw new UnsupportedOperationException(
                    "PTY runner needs Linux and --enable-native-access=ALL-UNNAMED");
        }

        try (Arena arena = Arena.ofConfined()) {
            Size initial = context.size().known() ? context.size() : new Size(24, 80);
            int master = openPty(arena, initial);
            int slave = -1;
            boolean bridged = false;
            try {
                slave = openSlave(arena, master);
                int child = spawn(arena, argv, cwd, env, master, slave);
                closeFd(slave);
                slave = -1;
                bridged = true;
                return bridge(context, master, child);
            } finally {
                if (slave >= 0) {
                    closeFd(slave);
                }
                if (!bridged) {
                    closeFd(master);
                }
            }
        }
    }

    private static int openPty(Arena arena, Size size) throws IOException {
        int master = callInt(OPENPT, O_RDWR | O_NOCTTY);
        if (master < 0) {
            throw new IOException("posix_openpt failed");
        }
        if (callInt(GRANTPT, master) != 0 || callInt(UNLOCKPT, master) != 0) {
            closeFd(master);
            throw new IOException("cannot prepare the PTY");
        }
        writeWinsize(master, size);
        return master;
    }

    private static int openSlave(Arena arena, int master) throws IOException {
        MemorySegment name = arena.allocate(256);
        if (callInt(PTSNAME_R, master, name, 256L) != 0) {
            closeFd(master);
            throw new IOException("ptsname_r failed");
        }
        MemorySegment path = arena.allocateFrom(name.getString(0));
        int slave = callInt(OPEN, path, O_RDWR);
        if (slave < 0) {
            closeFd(master);
            throw new IOException("cannot open the PTY slave");
        }
        return slave;
    }

    private static int spawn(
            Arena arena,
            List<String> argv,
            Path cwd,
            Map<String, String> env,
            int master,
            int slave) throws IOException {
        MemorySegment actions = arena.allocate(128, 8);
        if (callInt(ACTIONS_INIT, actions) != 0) {
            throw new IOException("posix_spawn_file_actions_init failed");
        }
        try {
            for (int fd = 0; fd < 3; fd++) {
                requireZero(callInt(ACTIONS_DUP2, actions, slave, fd), "cannot wire the PTY slave");
            }
            if (ACTIONS_CLOSE != null) {
                requireZero(callInt(ACTIONS_CLOSE, actions, slave), "cannot close the PTY slave");
                requireZero(callInt(ACTIONS_CLOSE, actions, master), "cannot close the PTY master");
            }
            if (ACTIONS_CHDIR != null && cwd != null) {
                requireZero(callInt(ACTIONS_CHDIR, actions, arena.allocateFrom(cwd.toString())),
                        "cannot set the child working directory");
            }

            List<String> command = new ArrayList<>();
            if (SETSID != null) {
                command.add(SETSID);
                command.add("-c");
                command.add("--");
            }
            command.addAll(argv);
            MemorySegment file = arena.allocateFrom(command.get(0));
            MemorySegment argvArray = stringArray(arena, command);
            MemorySegment envpArray = stringArray(arena, environment(env));
            MemorySegment pid = arena.allocate(ValueLayout.JAVA_INT);

            int result = callInt(SPAWNP, pid, file, actions, MemorySegment.NULL, argvArray, envpArray);
            if (result != 0) {
                throw new IOException("posix_spawnp failed with errno " + result);
            }
            int child = pid.get(ValueLayout.JAVA_INT, 0);
            if (child <= 0) {
                throw new IOException("posix_spawnp returned no pid");
            }
            return child;
        } finally {
            callInt(ACTIONS_DESTROY, actions);
        }
    }

    private static int bridge(TuiContext context, int master, int child) throws IOException {
        AtomicBoolean finished = new AtomicBoolean();
        context.onResize(size -> {
            writeWinsize(master, size);
            signal(child, SIGWINCH);
            signal(-child, SIGWINCH);
        });
        context.onCancel(() -> {
            signal(child, SIGTERM);
            Thread.ofVirtual().start(() -> {
                try {
                    Thread.sleep(2000);
                } catch (InterruptedException interrupted) {
                    Thread.currentThread().interrupt();
                }
                if (!finished.get()) {
                    signal(child, SIGKILL);
                }
            });
        });

        Thread writer = Thread.ofVirtual().name("socutil-pty-stdin").start(() -> {
            byte[] buffer = new byte[8192];
            try (Arena arena = Arena.ofConfined()) {
                while (!finished.get()) {
                    int count = context.stdin().read(buffer);
                    if (count < 0) {
                        break;
                    }
                    MemorySegment bytes = arena.allocate(count);
                    bytes.asByteBuffer().put(buffer, 0, count);
                    long written = callLong(WRITE, master, bytes, (long) count);
                    if (written <= 0) {
                        break;
                    }
                }
            } catch (Throwable ignored) {
                // EOF or a closing session: stop relaying and let the child end.
            }
            // A pty has no half-close: stdin EOF means the terminal is gone, so stop the
            // program rather than leaving it blocked on a terminal that will never type.
            signal(child, SIGTERM);
        });

        try (Arena arena = Arena.ofConfined()) {
            MemorySegment buffer = arena.allocate(MAX_PTY_CHUNK);
            while (!finished.get()) {
                long count = callLong(READ, master, buffer, (long) MAX_PTY_CHUNK);
                if (count <= 0) {
                    break;
                }
                context.write(buffer.asSlice(0, count).toArray(ValueLayout.JAVA_BYTE));
            }
        } catch (IOException failure) {
            throw failure;
        } catch (Throwable failure) {
            throw new IOException("PTY read failed", failure);
        } finally {
            finished.set(true);
            writer.interrupt();
            closeFd(master);
        }

        try {
            writer.join(1000);
        } catch (InterruptedException interrupted) {
            Thread.currentThread().interrupt();
        }
        return waitFor(child);
    }

    private static int waitFor(int child) throws IOException {
        try (Arena arena = Arena.ofConfined()) {
            MemorySegment status = arena.allocate(ValueLayout.JAVA_INT);
            while (true) {
                int result = callInt(WAITPID, child, status, 0);
                if (result == child) {
                    break;
                }
                if (result < 0) {
                    throw new IOException("waitpid failed");
                }
            }
            int value = status.get(ValueLayout.JAVA_INT, 0);
            if ((value & 0x7f) == 0) {
                return (value >> 8) & 0xff;
            }
            return -(value & 0x7f);
        } catch (IOException failure) {
            throw failure;
        } catch (Throwable failure) {
            throw new IOException("waitpid failed", failure);
        }
    }

    private static void writeWinsize(int master, Size size) {
        try (Arena arena = Arena.ofConfined()) {
            MemorySegment winsize = arena.allocate(8);
            winsize.set(ValueLayout.JAVA_SHORT, 0, (short) size.rows());
            winsize.set(ValueLayout.JAVA_SHORT, 2, (short) size.cols());
            winsize.set(ValueLayout.JAVA_SHORT, 4, (short) size.widthPx());
            winsize.set(ValueLayout.JAVA_SHORT, 6, (short) size.heightPx());
            callInt(IOCTL, master, TIOCSWINSZ, winsize);
        } catch (Throwable ignored) {
            // A resize on a closing PTY is best effort.
        }
    }

    private static void signal(int pid, int signal) {
        try {
            callInt(KILL, pid, signal);
        } catch (Throwable ignored) {
            // The child may already be gone.
        }
    }

    private static void closeFd(int fd) {
        try {
            callInt(CLOSE, fd);
        } catch (Throwable ignored) {
            // Already closed.
        }
    }

    private static int callInt(MethodHandle handle, Object... args) {
        try {
            return ((Number) handle.invokeWithArguments(args)).intValue();
        } catch (Throwable failure) {
            throw new IllegalStateException(failure);
        }
    }

    private static long callLong(MethodHandle handle, Object... args) {
        try {
            return ((Number) handle.invokeWithArguments(args)).longValue();
        } catch (Throwable failure) {
            throw new IllegalStateException(failure);
        }
    }

    private static MemorySegment stringArray(Arena arena, List<String> values) {
        MemorySegment array = arena.allocate(ValueLayout.ADDRESS, values.size() + 1L);
        for (int index = 0; index < values.size(); index++) {
            array.setAtIndex(ValueLayout.ADDRESS, index, arena.allocateFrom(values.get(index)));
        }
        array.setAtIndex(ValueLayout.ADDRESS, values.size(), MemorySegment.NULL);
        return array;
    }

    private static List<String> environment(Map<String, String> env) {
        Map<String, String> source = env == null || env.isEmpty()
                ? new LinkedHashMap<>(System.getenv())
                : env;
        List<String> entries = new ArrayList<>(source.size());
        for (Map.Entry<String, String> entry : source.entrySet()) {
            entries.add(entry.getKey() + "=" + entry.getValue());
        }
        return entries;
    }

    private static String setsidPath() {
        for (String candidate : List.of("/usr/bin/setsid", "/bin/setsid")) {
            if (Files.isExecutable(Path.of(candidate))) {
                return candidate;
            }
        }
        return null;
    }

    private static void requireZero(int value, String message) throws IOException {
        if (value != 0) {
            throw new IOException(message + " (error " + value + ")");
        }
    }

    private static Linker linkerOrNull() {
        try {
            return Linker.nativeLinker();
        } catch (Throwable unavailable) {
            return null;
        }
    }

    private static MethodHandle down(String name, FunctionDescriptor descriptor) {
        if (LIBC == null) {
            return null;
        }
        try {
            return LIBC.find(name)
                    .map(symbol -> LINKER.downcallHandle(symbol, descriptor))
                    .orElse(null);
        } catch (Throwable unavailable) {
            return null;
        }
    }
}
