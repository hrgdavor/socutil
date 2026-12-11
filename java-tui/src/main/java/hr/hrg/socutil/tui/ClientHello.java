/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.tui;

import java.util.List;

/** The trusted request metadata the bridge puts in the client HELLO. */
record ClientHello(String command, List<String> args, String cwd, int rows, int cols, Tty tty) {
    ClientHello {
        args = List.copyOf(args);
        rows = Math.max(0, rows);
        cols = Math.max(0, cols);
    }

    /** A hello without a stdio report; the wire carries {@code "tty": null}. */
    ClientHello(String command, List<String> args, String cwd, int rows, int cols) {
        this(command, args, cwd, rows, cols, null);
    }
}
