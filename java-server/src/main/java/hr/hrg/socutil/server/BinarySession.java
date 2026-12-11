/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

import java.io.IOException;
import java.io.OutputStream;
import java.io.PushbackInputStream;
import java.nio.channels.SocketChannel;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.UUID;

/** The binary terminal session: HELLO, STDIN/STDOUT, RESIZE, CANCEL, EXIT. */
final class BinarySession {
    private BinarySession() {
    }

    static void run(
            SocutilServer server,
            SocketChannel channel,
            PushbackInputStream input,
            OutputStream output) throws IOException {
        Frames.Frame first = Frames.read(input, Frames.MAX_HELLO);
        if (first == null || first.type() != Frames.HELLO) {
            return;
        }

        Envelope hello;
        try {
            hello = Envelope.parse(V1Session.decodeUtf8(first.payload()), true);
        } catch (ProtocolException rejection) {
            new FrameWriter(output).sendExit(1, rejection.getMessage());
            return;
        }

        FrameWriter stdout = new FrameWriter(output);
        stdout.sendHello(sessionId(), hello.size);

        TuiHandler tui = server.tuiHandler(hello.command);
        Command command = tui == null ? server.command(hello.command) : null;
        if (tui == null && command == null) {
            stdout.sendExit(1, "unknown command: " + hello.command);
            return;
        }

        StdinQueue stdin = new StdinQueue();
        TuiContext context = new TuiContext(
                stdin, stdout, hello.cwd, hello.env, hello.tty, hello.size);

        Thread control = Thread.ofVirtual()
                .name("socutil-control")
                .start(() -> controlLoop(input, stdout, stdin, context));

        int status;
        String errtext = "";
        try {
            if (tui != null) {
                status = tui.handle(context);
            } else {
                status = command.run(new CallContext(
                        hello.args,
                        hello.params,
                        hello.cwd,
                        hello.env,
                        hello.tty,
                        stdin,
                        stdout));
            }
        } catch (Exception failure) {
            status = 1;
            errtext = V1Session.describe(failure);
        }

        int finalStatus = context.canceled() ? 130 : status;
        if (!stdout.exitSent()) {
            stdout.sendExit(finalStatus, context.canceled() ? "canceled" : errtext);
        }
        context.shutdown();
        try {
            channel.shutdownInput();
        } catch (IOException ignored) {
            // The control read is already unblocked by the handler's completion.
        }
        try {
            control.join(1000);
        } catch (InterruptedException interrupted) {
            Thread.currentThread().interrupt();
        }
        if (control.isAlive()) {
            control.interrupt();
        }
    }

    private static void controlLoop(
            PushbackInputStream input,
            FrameWriter stdout,
            StdinQueue stdin,
            TuiContext context) {
        boolean stdinEnded = false;
        while (true) {
            Frames.Frame frame;
            try {
                frame = Frames.read(input, Frames.MAX_PAYLOAD);
            } catch (IOException failure) {
                if (!stdout.exitSent()) {
                    stdout.sendExit(1, V1Session.describe(failure));
                }
                context.applyCancel();
                return;
            }
            if (frame == null) {
                context.applyCancel();
                return;
            }

            switch (frame.type()) {
                case Frames.STDIN -> {
                    if (stdinEnded) {
                        fail(stdout, context, "invalid binary frame: stdin after stdin_eof");
                        return;
                    }
                    try {
                        stdin.push(frame.payload());
                    } catch (ProtocolException rejected) {
                        fail(stdout, context, rejected.getMessage());
                        return;
                    }
                }
                case Frames.RESIZE -> {
                    try {
                        context.applyResize(resize(frame.payload()));
                    } catch (ProtocolException rejected) {
                        fail(stdout, context, rejected.getMessage());
                        return;
                    }
                }
                case Frames.STDIN_EOF -> {
                    if (frame.payload().length != 0 || stdinEnded) {
                        fail(stdout, context, "invalid stdin_eof frame");
                        return;
                    }
                    stdinEnded = true;
                    stdin.closeInput();
                }
                case Frames.CANCEL -> {
                    if (frame.payload().length != 0) {
                        fail(stdout, context, "invalid cancel frame: payload must be empty");
                        return;
                    }
                    context.applyCancel();
                    return;
                }
                case Frames.CONTROL -> {
                    // Reserved for future metadata; ignored in binary v1.
                }
                default -> {
                    fail(stdout, context, "invalid binary frame type");
                    return;
                }
            }
        }
    }

    private static void fail(FrameWriter stdout, TuiContext context, String message) {
        if (!stdout.exitSent()) {
            stdout.sendExit(1, message);
        }
        context.applyCancel();
    }

    private static Size resize(byte[] payload) throws ProtocolException {
        Object root = Json.parse(V1Session.decodeUtf8(payload));
        if (!(root instanceof Map<?, ?> raw)) {
            throw new ProtocolException("invalid resize: rows and cols are required non-negative integers");
        }
        @SuppressWarnings("unchecked")
        Map<String, Object> object = (Map<String, Object>) raw;
        Long rows = dimension(object.get("rows"));
        Long cols = dimension(object.get("cols"));
        if (rows == null || cols == null) {
            throw new ProtocolException("invalid resize: rows and cols are required non-negative integers");
        }
        return new Size(
                rows.intValue(),
                cols.intValue(),
                optionalDimension(object.get("width_px")),
                optionalDimension(object.get("height_px")));
    }

    private static Long dimension(Object value) throws ProtocolException {
        if (value == null) {
            return null;
        }
        if (!(value instanceof Long number) || number < 0 || number > Integer.MAX_VALUE) {
            throw new ProtocolException("invalid resize: rows and cols are required non-negative integers");
        }
        return number;
    }

    private static int optionalDimension(Object value) throws ProtocolException {
        Long number = dimension(value);
        return number == null ? 0 : number.intValue();
    }

    private static String sessionId() {
        return UUID.randomUUID().toString().replace("-", "");
    }

    static Map<String, Object> jsonObject(byte[] payload) throws ProtocolException {
        Object root = Json.parse(V1Session.decodeUtf8(payload));
        if (!(root instanceof Map<?, ?> raw)) {
            throw new ProtocolException("payload is not a JSON object");
        }
        @SuppressWarnings("unchecked")
        Map<String, Object> object = new LinkedHashMap<>((Map<String, Object>) raw);
        return object;
    }
}
