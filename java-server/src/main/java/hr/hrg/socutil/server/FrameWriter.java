/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

import java.io.IOException;
import java.io.OutputStream;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * Handler stdout as {@code STDOUT} frames. Writes, HELLO and EXIT share one lock, so a resize or
 * cancel callback cannot interleave frame bytes. Once EXIT is sent, output is refused.
 */
final class FrameWriter extends OutputStream {
    private final OutputStream output;
    private final Object lock = new Object();
    private boolean exitSent;
    private boolean failed;

    FrameWriter(OutputStream output) {
        this.output = output;
    }

    void sendHello(String session, Size size) throws IOException {
        Map<String, Object> hello = new LinkedHashMap<>();
        hello.put("v", 1);
        hello.put("session", session);
        hello.put("rows", (long) size.rows());
        hello.put("cols", (long) size.cols());
        hello.put("width_px", (long) size.widthPx());
        hello.put("height_px", (long) size.heightPx());
        send(Frames.HELLO, Frames.json(hello));
    }

    void sendExit(int status, String errtext) {
        byte[] payload;
        try {
            Map<String, Object> exit = new LinkedHashMap<>();
            exit.put("status", (long) status);
            exit.put("errtext", errtext == null ? "" : errtext);
            payload = Frames.json(exit);
        } catch (ProtocolException failedToEncode) {
            synchronized (lock) {
                failed = true;
            }
            return;
        }

        synchronized (lock) {
            if (exitSent || failed) {
                return;
            }
            exitSent = true;
            try {
                writeFrameLocked(Frames.EXIT, payload);
            } catch (IOException writeFailed) {
                failed = true;
            }
        }
    }

    boolean exitSent() {
        synchronized (lock) {
            return exitSent;
        }
    }

    void send(int type, byte[] payload) throws IOException {
        synchronized (lock) {
            if (exitSent || failed) {
                throw new IOException("binary session is closed");
            }
            writeFrameLocked(type, payload);
        }
    }

    private void writeFrameLocked(int type, byte[] payload) throws IOException {
        int offset = 0;
        while (offset < payload.length) {
            int end = Math.min(payload.length, offset + Frames.MAX_PAYLOAD);
            byte[] chunk = java.util.Arrays.copyOfRange(payload, offset, end);
            output.write(Frames.encode(type, chunk));
            offset = end;
        }
        if (payload.length == 0) {
            output.write(Frames.encode(type, new byte[0]));
        }
        output.flush();
    }

    @Override
    public void write(int value) throws IOException {
        write(new byte[] {(byte) value}, 0, 1);
    }

    @Override
    public void write(byte[] bytes, int offset, int length) throws IOException {
        if (length == 0) {
            return;
        }
        send(Frames.STDOUT, java.util.Arrays.copyOfRange(bytes, offset, offset + length));
    }

    @Override
    public void flush() throws IOException {
        // Every write is a complete frame and already flushed.
    }

}
