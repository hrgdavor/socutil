/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.Map;

/** The binary frame envelope: {@code [type][flags][length u32 LE][payload]}. */
final class Frames {
    static final int HELLO = 0x01;
    static final int STDIN = 0x02;
    static final int STDOUT = 0x03;
    static final int RESIZE = 0x04;
    static final int CANCEL = 0x05;
    static final int EXIT = 0x06;
    static final int CONTROL = 0x07;
    static final int STDIN_EOF = 0x08;

    static final int HEADER = 6;
    static final int MAX_PAYLOAD = 16 << 20;
    static final int MAX_HELLO = 1 << 20;

    record Frame(int type, int flags, byte[] payload) {
    }

    private Frames() {
    }

    /** @return the next frame, or {@code null} at a clean end of stream before a header. */
    static Frame read(InputStream input, int limit) throws IOException {
        int first = input.read();
        if (first < 0) {
            return null;
        }
        byte[] header = new byte[HEADER];
        header[0] = (byte) first;
        int read = input.readNBytes(header, 1, HEADER - 1);
        if (read != HEADER - 1) {
            throw new EOFException("truncated frame header");
        }
        int type = header[0] & 0xff;
        int flags = header[1] & 0xff;
        long length = (header[2] & 0xffL)
                | ((header[3] & 0xffL) << 8)
                | ((header[4] & 0xffL) << 16)
                | ((header[5] & 0xffL) << 24);
        if (flags != 0) {
            throw new ProtocolException("invalid binary frame: flags must be 0");
        }
        if (length > limit || length > MAX_PAYLOAD) {
            throw new ProtocolException("invalid binary frame: payload too large");
        }
        byte[] payload = input.readNBytes((int) length);
        if (payload.length != length) {
            throw new EOFException("truncated frame payload");
        }
        return new Frame(type, flags, payload);
    }

    static byte[] encode(int type, byte[] payload) {
        if (payload.length > MAX_PAYLOAD) {
            throw new IllegalArgumentException("frame payload exceeds 16 MiB");
        }
        byte[] frame = new byte[HEADER + payload.length];
        frame[0] = (byte) type;
        frame[1] = 0;
        frame[2] = (byte) (payload.length & 0xff);
        frame[3] = (byte) ((payload.length >>> 8) & 0xff);
        frame[4] = (byte) ((payload.length >>> 16) & 0xff);
        frame[5] = (byte) ((payload.length >>> 24) & 0xff);
        System.arraycopy(payload, 0, frame, HEADER, payload.length);
        return frame;
    }

    static void write(OutputStream output, int type, byte[] payload) throws IOException {
        output.write(encode(type, payload));
        output.flush();
    }

    static byte[] json(Map<String, Object> value) throws ProtocolException {
        StringBuilder out = new StringBuilder(128);
        Json.write(value, out);
        return out.toString().getBytes(java.nio.charset.StandardCharsets.UTF_8);
    }
}
