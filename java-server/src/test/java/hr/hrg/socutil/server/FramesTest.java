/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

import static org.junit.jupiter.api.Assertions.assertArrayEquals;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import org.junit.jupiter.api.Test;

class FramesTest {
    @Test
    void roundTripsAFrame() throws Exception {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        Frames.write(out, Frames.STDOUT, "hello".getBytes(StandardCharsets.UTF_8));

        byte[] encoded = out.toByteArray();
        assertEquals(6 + 5, encoded.length);
        assertEquals(Frames.STDOUT, encoded[0] & 0xff);
        assertEquals(0, encoded[1] & 0xff);
        assertEquals(5, encoded[2] & 0xff);

        Frames.Frame frame = Frames.read(new ByteArrayInputStream(encoded), Frames.MAX_PAYLOAD);
        assertEquals(Frames.STDOUT, frame.type());
        assertArrayEquals("hello".getBytes(StandardCharsets.UTF_8), frame.payload());
    }

    @Test
    void eofBeforeAHeaderIsNull() throws Exception {
        assertNull(Frames.read(new ByteArrayInputStream(new byte[0]), Frames.MAX_PAYLOAD));
    }

    @Test
    void rejectsFlagsAndOversizeLengths() {
        byte[] flags = {Frames.STDIN, 1, 0, 0, 0, 0};
        assertThrows(ProtocolException.class,
                () -> Frames.read(new ByteArrayInputStream(flags), Frames.MAX_PAYLOAD));

        byte[] oversize = {Frames.STDIN, 0, 0, 0, 0, 0x7f};
        assertThrows(ProtocolException.class,
                () -> Frames.read(new ByteArrayInputStream(oversize), Frames.MAX_PAYLOAD));
    }

    @Test
    void rejectsATruncatedPayload() {
        byte[] headerOnly = {Frames.STDIN, 0, 4, 0, 0, 0};
        assertThrows(java.io.EOFException.class,
                () -> Frames.read(new ByteArrayInputStream(headerOnly), Frames.MAX_PAYLOAD));
    }
}
