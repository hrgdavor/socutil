/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

import java.io.IOException;

/**
 * A small ANSI screen helper over a {@link TuiContext}. It owns only the sequences it writes;
 * the command still decides what to draw and when.
 *
 * <pre>{@code
 * try (Screen screen = Screen.enter(ctx)) {
 *     screen.clear().moveTo(1, 1).bold().print("hello").resetStyle();
 * }
 * }</pre>
 */
public final class Screen implements AutoCloseable {
    private static final String ESC = "\u001b";

    private final TuiContext context;
    private final boolean alternate;
    private boolean closed;

    private Screen(TuiContext context, boolean alternate) {
        this.context = context;
        this.alternate = alternate;
    }

    /** Enter the alternate screen, hide the cursor, clear and home. */
    public static Screen enter(TuiContext context) throws IOException {
        Screen screen = new Screen(context, true);
        context.write(ESC + "[?1049h" + ESC + "[?25l" + ESC + "[2J" + ESC + "[H");
        context.flush();
        return screen;
    }

    /** Wrap the context without touching the screen. */
    public static Screen plain(TuiContext context) {
        return new Screen(context, false);
    }

    public Screen clear() throws IOException {
        context.write(ESC + "[2J" + ESC + "[H");
        return this;
    }

    public Screen home() throws IOException {
        context.write(ESC + "[H");
        return this;
    }

    /** Move to a 1-based row and column. */
    public Screen moveTo(int row, int col) throws IOException {
        context.write(ESC + "[" + Math.max(1, row) + ";" + Math.max(1, col) + "H");
        return this;
    }

    public Screen hideCursor() throws IOException {
        context.write(ESC + "[?25l");
        return this;
    }

    public Screen showCursor() throws IOException {
        context.write(ESC + "[?25h");
        return this;
    }

    public Screen bold() throws IOException {
        context.write(ESC + "[1m");
        return this;
    }

    public Screen dim() throws IOException {
        context.write(ESC + "[2m");
        return this;
    }

    public Screen foreground(int color) throws IOException {
        context.write(ESC + "[" + (color >= 8 ? 90 + color - 8 : 30 + Math.max(0, color)) + "m");
        return this;
    }

    public Screen background(int color) throws IOException {
        context.write(ESC + "[" + (color >= 8 ? 100 + color - 8 : 40 + Math.max(0, color)) + "m");
        return this;
    }

    public Screen resetStyle() throws IOException {
        context.write(ESC + "[0m");
        return this;
    }

    public Screen print(String text) throws IOException {
        context.write(text);
        return this;
    }

    public Screen flush() throws IOException {
        context.flush();
        return this;
    }

    public Size size() {
        return context.size();
    }

    public int rows() {
        return context.rows();
    }

    public int cols() {
        return context.cols();
    }

    @Override
    public void close() throws IOException {
        if (closed) {
            return;
        }
        closed = true;
        if (alternate) {
            context.write(ESC + "[0m" + ESC + "[?25h" + ESC + "[?1049l");
        } else {
            context.write(ESC + "[0m" + ESC + "[?25h");
        }
        context.flush();
    }
}
