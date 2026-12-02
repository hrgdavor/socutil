// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
package hr.hrg.socutil;

import static java.nio.charset.StandardCharsets.UTF_8;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

/**
 * Client-validatable wire rules, kept independent of the Zig fixture. These are the checks the Java
 * client can guarantee before a request ever reaches a socket; the wire runner covers server-side
 * framing and rejections when the fixture is present.
 */
class WireValidationTest {
    @Test
    void rejectsMalformedCommandsAndShapes() {
        Path cwd = Path.of("").toAbsolutePath();
        for (String bad : List.of("", "a/b", "a_b", "a b", ".a", "a.", "a..b", "1a")) {
            assertThrows(ProtocolException.class,
                    () -> Wire.encodeRequest(bad, List.of(), null, cwd, null), bad);
        }
        assertThrows(ProtocolException.class,
                () -> Wire.encodeRequest("scan", null, null, cwd, null));
        assertThrows(ProtocolException.class,
                () -> Wire.encodeRequest("scan", List.of(), Map.of(), cwd, null));
    }

    @Test
    void rejectsInvalidTextEnvironmentAndLimits() {
        Path cwd = Path.of("").toAbsolutePath();
        assertThrows(ProtocolException.class,
                () -> Wire.encodeRequest("scan", List.of("a\0b"), null, cwd, null));
        assertThrows(ProtocolException.class,
                () -> Wire.encodeRequest("scan", List.of("a\uD800b"), null, cwd, null));
        assertThrows(ProtocolException.class,
                () -> Wire.encodeRequest("scan", List.of(), null, cwd, Map.of("A=B", "x")));
        assertThrows(ProtocolException.class,
                () -> Wire.encodeRequest("scan", List.of(), null, cwd, Map.of("A", "x\0y")));

        List<String> tooManyArgs = new ArrayList<>(Collections.nCopies(Wire.MAX_ARGS + 1, "x"));
        assertThrows(ProtocolException.class,
                () -> Wire.encodeRequest("scan", tooManyArgs, null, cwd, null));

        Map<String, String> tooManyEnv = new LinkedHashMap<>();
        for (int i = 0; i <= Wire.MAX_ENV; i++) {
            tooManyEnv.put("K" + i, "v");
        }
        assertThrows(ProtocolException.class,
                () -> Wire.encodeRequest("scan", List.of(), null, cwd, tooManyEnv));
    }

    @Test
    void relativeCwdIsEncodedAbsolute() throws Exception {
        Path relative = Path.of("relative");
        byte[] bytes = Wire.encodeRequest("scan", List.of(), null, relative, null);
        String line = new String(bytes, UTF_8);
        @SuppressWarnings("unchecked")
        Map<String, Object> request = (Map<String, Object>) Json.parse(
                line.substring(0, line.length() - 1));
        assertTrue(Path.of((String) request.get("cwd")).isAbsolute());
    }
}
