/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.Consumer;

/**
 * Everything a binary-terminal handler gets: blocking stdin, stdout as frames, the current size,
 * the client's tty report, resize/cancel callbacks, and the cooperative cancel flag.
 *
 * <p>The handler owns the screen. {@link Screen} is a convenience, not a requirement.
 */
public final class TuiContext {
    private final StdinQueue stdin;
    private final FrameWriter stdout;
    private final Path cwd;
    private final Map<String, String> env;
    private final Tty tty;
    private final AtomicReference<Size> size;
    private final AtomicBoolean canceled = new AtomicBoolean();
    private final List<Consumer<Size>> resizeListeners = new CopyOnWriteArrayList<>();
    private final List<Runnable> cancelListeners = new CopyOnWriteArrayList<>();

    TuiContext(
            StdinQueue stdin,
            FrameWriter stdout,
            Path cwd,
            Map<String, String> env,
            Tty tty,
            Size size) {
        this.stdin = stdin;
        this.stdout = stdout;
        this.cwd = cwd;
        this.env = env;
        this.tty = tty;
        this.size = new AtomicReference<>(size);
    }

    /** The bytes the client sent after HELLO; blocks, and returns EOF when the client closes it. */
    public InputStream stdin() {
        return stdin;
    }

    /** A writer whose bytes become {@code STDOUT} frames. */
    public OutputStream stdout() {
        return stdout;
    }

    public void write(byte[] bytes) throws IOException {
        stdout.write(bytes);
    }

    public void write(String text) throws IOException {
        stdout.write(text.getBytes(StandardCharsets.UTF_8));
    }

    public void print(String text) throws IOException {
        write(text);
    }

    public void flush() throws IOException {
        stdout.flush();
    }

    public Size size() {
        return size.get();
    }

    public int rows() {
        return size.get().rows();
    }

    public int cols() {
        return size.get().cols();
    }

    /** The client's report, or empty when it did not send one. */
    public Optional<Tty> tty() {
        return Optional.ofNullable(tty);
    }

    public Path cwd() {
        return cwd;
    }

    public Map<String, String> env() {
        return env;
    }

    public boolean canceled() {
        return canceled.get();
    }

    /** Register a resize callback; it runs on the control thread. */
    public void onResize(Consumer<Size> listener) {
        if (listener != null) {
            resizeListeners.add(listener);
        }
    }

    /** Register a cancel callback; it runs on the control thread. */
    public void onCancel(Runnable listener) {
        if (listener != null) {
            cancelListeners.add(listener);
        }
    }

    void applyResize(Size next) {
        size.set(next);
        for (Consumer<Size> listener : resizeListeners) {
            try {
                listener.accept(next);
            } catch (RuntimeException ignored) {
                // A callback bug must not kill the control thread and strand the session.
            }
        }
    }

    void applyCancel() {
        if (!canceled.compareAndSet(false, true)) {
            return;
        }
        stdin.closeInput();
        for (Runnable listener : cancelListeners) {
            try {
                listener.run();
            } catch (RuntimeException ignored) {
                // See applyResize: callbacks are handler code and stay isolated.
            }
        }
    }

    void shutdown() {
        canceled.set(true);
        stdin.shutdown();
    }
}
