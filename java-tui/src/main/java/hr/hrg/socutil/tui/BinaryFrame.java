/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.tui;

import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;

/**
 * The binary frame envelope used by the TUI protocol.
 *
 * <pre>
 * [type:u8][flags:u8][len:u32 LE][payload]
 * </pre>
 */
final class BinaryFrame {
    static final int MAX_PAYLOAD = 16 * 1024 * 1024;
    static final int MAX_HELLO = 1024 * 1024;

    static final int HELLO = 0x01;
    static final int STDIN = 0x02;
    static final int STDOUT = 0x03;
    static final int RESIZE = 0x04;
    static final int CANCEL = 0x05;
    static final int EXIT = 0x06;
    static final int CONTROL = 0x07;
    static final int STDIN_EOF = 0x08;

    private BinaryFrame() {
    }

    record Frame(int type, byte[] payload) {
    }

    static byte[] encode(int type, byte[] payload) {
        if (!validType(type)) {
            throw new IllegalArgumentException("invalid frame type: " + type);
        }
        if (payload.length > MAX_PAYLOAD) {
            throw new IllegalArgumentException("frame payload exceeds 16 MiB");
        }
        byte[] frame = new byte[6 + payload.length];
        frame[0] = (byte) type;
        frame[1] = 0;
        ByteBuffer.wrap(frame, 2, 4).order(ByteOrder.LITTLE_ENDIAN).putInt(payload.length);
        System.arraycopy(payload, 0, frame, 6, payload.length);
        return frame;
    }

    static Frame read(InputStream input) throws IOException {
        byte[] header = input.readNBytes(6);
        if (header.length != 6) {
            throw new EOFException("truncated binary frame header");
        }
        int type = header[0] & 0xff;
        int flags = header[1] & 0xff;
        if (flags != 0) {
            throw new IOException("invalid binary frame: flags must be 0");
        }
        if (!validType(type)) {
            throw new IOException("invalid binary frame type: " + type);
        }
        long length = Integer.toUnsignedLong(
                ByteBuffer.wrap(header, 2, 4).order(ByteOrder.LITTLE_ENDIAN).getInt());
        if (length > MAX_PAYLOAD) {
            throw new IOException("invalid binary frame: payload exceeds 16 MiB");
        }
        if (type == HELLO && length > MAX_HELLO) {
            throw new IOException("invalid hello: payload exceeds 1 MiB");
        }
        byte[] payload = input.readNBytes((int) length);
        if (payload.length != length) {
            throw new EOFException("truncated binary frame payload");
        }
        return new Frame(type, payload);
    }

    static boolean validType(int type) {
        return type >= HELLO && type <= STDIN_EOF;
    }
}
