/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.tui;

import static org.junit.jupiter.api.Assertions.assertArrayEquals;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import org.junit.jupiter.api.Test;

class BinaryFrameTest {
    @Test
    void roundTripsAHeaderAndPayload() throws IOException {
        byte[] encoded = BinaryFrame.encode(BinaryFrame.STDOUT, new byte[] {1, 2, (byte) 0xff});
        BinaryFrame.Frame frame = BinaryFrame.read(new ByteArrayInputStream(encoded));
        assertEquals(BinaryFrame.STDOUT, frame.type());
        assertArrayEquals(new byte[] {1, 2, (byte) 0xff}, frame.payload());
    }

    @Test
    void rejectsNonZeroFlags() {
        byte[] header = header(BinaryFrame.HELLO, 1, 0);
        IOException error = assertThrows(IOException.class,
                () -> BinaryFrame.read(new ByteArrayInputStream(header)));
        assertEquals("invalid binary frame: flags must be 0", error.getMessage());
    }

    @Test
    void rejectsUnknownTypes() {
        byte[] header = header(0x09, 0, 0);
        assertThrows(IOException.class, () -> BinaryFrame.read(new ByteArrayInputStream(header)));
    }

    @Test
    void readsTheEmptyStdinEofFrame() throws IOException {
        BinaryFrame.Frame frame = BinaryFrame.read(
                new ByteArrayInputStream(BinaryFrame.encode(BinaryFrame.STDIN_EOF, new byte[0])));
        assertEquals(BinaryFrame.STDIN_EOF, frame.type());
        assertEquals(0, frame.payload().length);
    }

    @Test
    void rejectsOversizedPayloads() {
        byte[] header = header(BinaryFrame.STDOUT, 0, BinaryFrame.MAX_PAYLOAD + 1L);
        assertThrows(IOException.class, () -> BinaryFrame.read(new ByteArrayInputStream(header)));
    }

    @Test
    void rejectsOversizedHello() {
        byte[] header = header(BinaryFrame.HELLO, 0, BinaryFrame.MAX_HELLO + 1L);
        assertThrows(IOException.class, () -> BinaryFrame.read(new ByteArrayInputStream(header)));
    }

    @Test
    void rejectsTruncatedPayload() {
        byte[] full = BinaryFrame.encode(BinaryFrame.EXIT, new byte[] {1, 2});
        byte[] truncated = new byte[full.length - 1];
        System.arraycopy(full, 0, truncated, 0, truncated.length);
        assertThrows(IOException.class,
                () -> BinaryFrame.read(new ByteArrayInputStream(truncated)));
    }

    @Test
    void encodedHeaderIsLittleEndian() throws IOException {
        ByteArrayOutputStream output = new ByteArrayOutputStream();
        output.write(BinaryFrame.encode(BinaryFrame.CONTROL, new byte[] {9}));
        byte[] encoded = output.toByteArray();
        assertEquals(6 + 1, encoded.length);
        assertEquals(1, ByteBuffer.wrap(encoded, 2, 4).order(ByteOrder.LITTLE_ENDIAN).getInt());
    }

    private static byte[] header(int type, int flags, long length) {
        byte[] header = new byte[6];
        header[0] = (byte) type;
        header[1] = (byte) flags;
        ByteBuffer.wrap(header, 2, 4).order(ByteOrder.LITTLE_ENDIAN).putInt((int) length);
        return header;
    }
}
