/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

import java.nio.file.Path;
import java.util.List;
import java.util.Map;

/**
 * PTY support for existing terminal programs. A handler returned by {@link #handler(List)} runs
 * the program on a pseudo-terminal and bridges it to the binary session:
 *
 * <ul>
 *   <li>handler stdin goes to the PTY, PTY output becomes STDOUT frames;</li>
 *   <li>RESIZE updates the PTY window size and sends SIGWINCH;</li>
 *   <li>CANCEL sends SIGTERM, then SIGKILL after a grace period;</li>
 *   <li>the program's exit status becomes EXIT.status (negative for a signal).</li>
 * </ul>
 *
 * <p>Supported on Linux with a working {@link java.lang.foreign} linker. The server must be
 * started with {@code --enable-native-access=ALL-UNNAMED}. On any other platform
 * {@link #supported()} is false and the handler throws {@link UnsupportedOperationException}.
 */
public final class Pty {
    private Pty() {
    }

    /** {@code true} when this JVM/platform can open a PTY and spawn a program. */
    public static boolean supported() {
        try {
            return PosixPty.supported();
        } catch (Throwable unavailable) {
            return false;
        }
    }

    /**
     * A handler that runs {@code argv} on a PTY in the request cwd and environment.
     *
     * @throws IllegalArgumentException when {@code argv} is empty
     */
    public static TuiHandler handler(List<String> argv) {
        List<String> command = List.copyOf(argv);
        if (command.isEmpty()) {
            throw new IllegalArgumentException("argv must not be empty");
        }
        return context -> PosixPty.run(context, command, context.cwd(), context.env());
    }

    public static TuiHandler handler(String... argv) {
        return handler(List.of(argv));
    }

    public static TuiHandler handler(List<String> argv, Path cwd, Map<String, String> env) {
        List<String> command = List.copyOf(argv);
        if (command.isEmpty()) {
            throw new IllegalArgumentException("argv must not be empty");
        }
        return context -> PosixPty.run(context, command, cwd, env);
    }
}
