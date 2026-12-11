/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;
import java.util.Optional;

/**
 * The v1 request a {@link Command} sees. Exactly one of {@link #args()} and {@link #params()} is
 * non-null. Output goes to {@link #stdout()}; the server writes the status line before it.
 */
public final class CallContext {
    private final List<String> args;
    private final Map<String, Object> params;
    private final Path cwd;
    private final Map<String, String> env;
    private final Tty tty;
    private final InputStream stdin;
    private final OutputStream stdout;

    CallContext(
            List<String> args,
            Map<String, Object> params,
            Path cwd,
            Map<String, String> env,
            Tty tty,
            InputStream stdin,
            OutputStream stdout) {
        this.args = args;
        this.params = params;
        this.cwd = cwd;
        this.env = env;
        this.tty = tty;
        this.stdin = stdin;
        this.stdout = stdout;
    }

    /** The argv shape, or {@code null} when this was a named-params call. */
    public List<String> args() {
        return args;
    }

    /** The named shape, or {@code null} when this was an argv call. */
    public Map<String, Object> params() {
        return params;
    }

    public Path cwd() {
        return cwd;
    }

    public Map<String, String> env() {
        return env;
    }

    public Optional<Tty> tty() {
        return Optional.ofNullable(tty);
    }

    /** The bytes after the request line. */
    public InputStream stdin() {
        return stdin;
    }

    public OutputStream stdout() {
        return stdout;
    }

    public void write(String text) {
        try {
            stdout.write(text.getBytes(StandardCharsets.UTF_8));
        } catch (java.io.IOException failure) {
            throw new java.io.UncheckedIOException(failure);
        }
    }

    public void print(String text) {
        write(text);
    }
}
