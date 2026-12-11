/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

/** A terminal size in cells and (optional) pixels. */
public record Size(int rows, int cols, int widthPx, int heightPx) {
    public static final Size ZERO = new Size(0, 0, 0, 0);

    public Size {
        rows = Math.max(0, rows);
        cols = Math.max(0, cols);
        widthPx = Math.max(0, widthPx);
        heightPx = Math.max(0, heightPx);
    }

    public Size(int rows, int cols) {
        this(rows, cols, 0, 0);
    }

    /** {@code true} when both the row and column count are known. */
    public boolean known() {
        return rows != 0 && cols != 0;
    }
}
