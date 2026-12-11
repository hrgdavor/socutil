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
    void encodesTheTtyReportAndOmitsItWhenUnknown() throws Exception {
        Path cwd = Path.of("").toAbsolutePath();
        Map<String, Object> request = parseRequest(new String(
                Wire.encodeRequest("scan", List.of(), null, cwd, null, new Tty(true, false, true)),
                UTF_8));
        assertEquals(Map.of("stdin", true, "stdout", false, "stderr", true), request.get("tty"));

        Map<String, Object> unknown = parseRequest(new String(
                Wire.encodeRequest("scan", List.of(), null, cwd, null),
                UTF_8));
        assertFalse(unknown.containsKey("tty"));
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
    void encodesTheStatusLine() {
        assertArrayEquals("0 \n".getBytes(UTF_8), Wire.statusLine(0, ""));
        assertArrayEquals("7 \n".getBytes(UTF_8), Wire.statusLine(7, ""));
        assertArrayEquals("-11 \n".getBytes(UTF_8), Wire.statusLine(-11, ""));
        assertArrayEquals("1 boom\n".getBytes(UTF_8), Wire.statusLine(1, "boom"));
        // LF, CR and NUL stay on one line.
        assertArrayEquals("1 a b c d\n".getBytes(UTF_8), Wire.statusLine(1, "a\nb\rc\u0000d"));
    }

    @Test
    void decodesTheStatusLineForms() throws Exception {
        assertEquals(new Wire.Status(1, ""), Wire.decodeStatusLine(null));
        assertEquals(new Wire.Status(1, ""), Wire.decodeStatusLine(new byte[0]));
        assertEquals(new Wire.Status(0, ""), Wire.decodeStatusLine("0 ".getBytes(UTF_8)));
        assertEquals(new Wire.Status(0, ""), Wire.decodeStatusLine("0".getBytes(UTF_8)));
        assertEquals(new Wire.Status(7, ""), Wire.decodeStatusLine("7 ".getBytes(UTF_8)));
        assertEquals(new Wire.Status(-11, ""), Wire.decodeStatusLine("-11".getBytes(UTF_8)));
        assertEquals(new Wire.Status(12, "boom"), Wire.decodeStatusLine("12 boom".getBytes(UTF_8)));
        assertEquals(new Wire.Status(0, "a  b"), Wire.decodeStatusLine("0 a  b".getBytes(UTF_8)));

        // B: a non-numeric first token is the whole errtext and the assumed status is 1.
        assertEquals(new Wire.Status(1, "boom"), Wire.decodeStatusLine("boom".getBytes(UTF_8)));
        assertEquals(new Wire.Status(1, "+2"), Wire.decodeStatusLine("+2".getBytes(UTF_8)));
        assertEquals(new Wire.Status(1, " leading"), Wire.decodeStatusLine(" leading".getBytes(UTF_8)));
    }

    private static Map<String, Object> parseRequest(String line) throws ProtocolException {
        @SuppressWarnings("unchecked")
        Map<String, Object> request = (Map<String, Object>) Json.parse(line.substring(0, line.length() - 1));
        return request;
    }
}
