/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.tui;

import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.foreign.MemorySegment;
import java.lang.foreign.ValueLayout;
import java.lang.invoke.MethodHandle;
import java.util.Optional;

/**
 * The client's report of its own standard streams. {@code true} means that stream is a terminal.
 *
 * <p>The bridge reports all three streams when it can. {@link #detect()} returns {@code null}
 * when the native {@code isatty} call is unavailable (no native-access grant, an unsupported
 * platform, or a lookup failure); the HELLO then carries {@code "tty": null}, which the daemon
 * treats as "not reported", exactly like an absent key.
 */
record Tty(boolean stdin, boolean stdout, boolean stderr) {
    private static final MethodHandle ISATTY = lookupIsatty();

    private static MethodHandle lookupIsatty() {
        try {
            Linker linker = Linker.nativeLinker();
            var symbols = linker.defaultLookup();
            Optional<MemorySegment> symbol = symbols.find("isatty");
            if (symbol.isEmpty()) {
                symbol = symbols.find("_isatty");
            }
            if (symbol.isEmpty()) {
                return null;
            }
            return linker.downcallHandle(
                    symbol.get(),
                    FunctionDescriptor.of(ValueLayout.JAVA_INT, ValueLayout.JAVA_INT));
        } catch (Throwable unavailable) {
            // JLine's FFM provider already requires --enable-native-access; if this call is not
            // permitted, "unknown" is the honest report rather than failing the whole bridge.
            return null;
        }
    }

    private static Boolean isatty(int fd) {
        MethodHandle handle = ISATTY;
        if (handle == null) {
            return null;
        }
        try {
            int result = (int) handle.invokeExact(fd);
            return result != 0;
        } catch (Throwable failed) {
            return null;
        }
    }

    /** All three streams, or {@code null} when any of them could not be determined. */
    static Tty detect() {
        Boolean stdin = isatty(0);
        Boolean stdout = isatty(1);
        Boolean stderr = isatty(2);
        if (stdin == null || stdout == null || stderr == null) {
            return null;
        }
        return new Tty(stdin, stdout, stderr);
    }
}
