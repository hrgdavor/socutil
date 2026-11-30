// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
package hr.hrg.socutil;

import static java.nio.charset.StandardCharsets.UTF_8;
import static org.junit.jupiter.api.Assertions.assertArrayEquals;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.nio.file.Path;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

class WireTest {

    @Test
    void encodesTheArgvShape() throws Exception {
        Path cwd = Path.of("").toAbsolutePath();
        byte[] bytes = Wire.encodeRequest("scan", List.of("--limit", "10", "."), null, cwd, null);
        String line = new String(bytes, UTF_8);
        assertTrue(line.endsWith("\n"));

        Map<String, Object> request = parseRequest(line);
        assertEquals(1L, request.get("v"));
        assertEquals("scan", request.get("command"));
        assertEquals(List.of("--limit", "10", "."), request.get("args"));
        assertEquals(cwd.toString(), request.get("cwd"));
        assertFalse(request.containsKey("params"));
        assertFalse(request.containsKey("env"));
    }

    @Test
    void encodesTheNamedShape() throws Exception {
        Path cwd = Path.of("").toAbsolutePath();
        Map<String, Object> params = new LinkedHashMap<>();
        params.put("limit", 10L);
        params.put("verbose", true);
        params.put("tag", List.of("a", "b"));

        byte[] bytes = Wire.encodeRequest("scan", null, params, cwd, null);
        Map<String, Object> request = parseRequest(new String(bytes, UTF_8));

        assertEquals("scan", request.get("command"));
        assertEquals(params, request.get("params"));
        assertFalse(request.containsKey("args"));
    }

    @Test
    void aRequestCarriesExactlyOneShape() {
        Path cwd = Path.of("").toAbsolutePath();
        assertThrows(ProtocolException.class,
                () -> Wire.encodeRequest("scan", List.of(), Map.of(), cwd, null));
        assertThrows(ProtocolException.class,
                () -> Wire.encodeRequest("scan", null, null, cwd, null));
    }

    @Test
    void rejectsNamesThatAreNotDotSeparatedIdentifiers() {
        Path cwd = Path.of("").toAbsolutePath();
        for (String bad : List.of("", "a/b", "a_b", "a b", ".a", "a.", "a..b", "1a")) {
            assertThrows(ProtocolException.class,
                    () -> Wire.encodeRequest(bad, List.of(), null, cwd, null), bad);
        }
        assertThrows(ProtocolException.class,
                () -> Wire.encodeRequest("a".repeat(65), List.of(), null, cwd, null));
    }

    @Test
    void rejectsNulAndInvalidUtf8() {
        Path cwd = Path.of("").toAbsolutePath();
        assertThrows(ProtocolException.class,
                () -> Wire.encodeRequest("scan", List.of("a\0b"), null, cwd, null));
        assertThrows(ProtocolException.class,
                () -> Wire.encodeRequest("scan", List.of("a\uD800b"), null, cwd, null));
        assertThrows(ProtocolException.class,
                () -> Wire.encodeRequest("scan", null, Map.of("tag", "\uDC00"), cwd, null));
        assertThrows(ProtocolException.class,
                () -> Wire.encodeRequest("scan", List.of(), null, cwd, Map.of("A", "x\0y")));
    }

    @Test
    void rejectsAnOversizedPreamble() {
        Path cwd = Path.of("").toAbsolutePath();
        String huge = "x".repeat(Wire.MAX_PREAMBLE);
        assertThrows(ProtocolException.class,
                () -> Wire.encodeRequest("scan", List.of(huge), null, cwd, null));
    }

    @Test
    void rejectsEnvNamesContainingEquals() {
        Path cwd = Path.of("").toAbsolutePath();
        assertThrows(ProtocolException.class,
                () -> Wire.encodeRequest("scan", List.of(), null, cwd, Map.of("A=B", "x")));
    }

    @Test
    void encodesTheStatusHeaderAsLittleEndianInt32() {
        assertArrayEquals(new byte[] {0, 0, 0, 0}, Wire.statusHeader(0));
        assertArrayEquals(new byte[] {7, 0, 0, 0}, Wire.statusHeader(7));
        assertArrayEquals(new byte[] {(byte) 0xf5, (byte) 0xff, (byte) 0xff, (byte) 0xff}, Wire.statusHeader(-11));
    }

    @Test
    void decodesStatusAndTreatsAnEmptyResponseAsZero() throws Exception {
        assertEquals(0, Wire.decodeStatus(new byte[0]));
        assertEquals(0, Wire.decodeStatus(Wire.statusHeader(0)));
        assertEquals(7, Wire.decodeStatus(Wire.statusHeader(7)));
        assertEquals(-11, Wire.decodeStatus(Wire.statusHeader(-11)));

        ProtocolException truncated = assertThrows(ProtocolException.class,
                () -> Wire.decodeStatus(new byte[] {0, 0, 0}));
        assertTrue(truncated.getMessage().contains("truncated status header"));
    }

    private static Map<String, Object> parseRequest(String line) throws ProtocolException {
        @SuppressWarnings("unchecked")
        Map<String, Object> request = (Map<String, Object>) Json.parse(line.substring(0, line.length() - 1));
        return request;
    }
}
