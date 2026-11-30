// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
package hr.hrg.socutil;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.util.Arrays;
import java.util.Map;
import org.junit.jupiter.api.Test;

class JsonTest {

    @Test
    void parsesObjectsArraysAndNumbers() throws Exception {
        Object value = Json.parse("{\"a\":[1,-2,3.5,true,false,null],\"b\":\"x\\u0020y\"}");
        assertTrue(value instanceof Map<?, ?>);
        Map<?, ?> map = (Map<?, ?>) value;
        assertEquals(Arrays.asList(1L, -2L, 3.5, true, false, null), map.get("a"));
        assertEquals("x y", map.get("b"));
    }

    @Test
    void rejectsDuplicateKeys() {
        assertThrows(ProtocolException.class, () -> Json.parse("{\"a\":1,\"a\":2}"));
        assertThrows(ProtocolException.class, () -> Json.parse("{\"a\":{\"b\":1,\"b\":2}}"));
    }

    @Test
    void rejectsTrailingDataAndMalformedInput() {
        assertThrows(ProtocolException.class, () -> Json.parse("{\"a\":1} extra"));
        assertThrows(ProtocolException.class, () -> Json.parse("{\"a\":}"));
        assertThrows(ProtocolException.class, () -> Json.parse("[1,]"));
        assertThrows(ProtocolException.class, () -> Json.parse("\"unterminated"));
    }

    @Test
    void rejectsUnpairedSurrogates() {
        assertThrows(ProtocolException.class, () -> Json.parse("\"\\uD800\""));
        assertThrows(ProtocolException.class, () -> Json.parse("\"\\uDC00\""));
        assertThrows(ProtocolException.class, () -> Json.parse("\"\\uD800x\""));
    }

    @Test
    void writesEscapesAndRoundTrips() throws Exception {
        StringBuilder out = new StringBuilder();
        Json.write(Map.of("quote", "a\"b\\c\n\t", "nul", "\u0000"), out);
        Object parsed = Json.parse(out.toString());
        assertTrue(parsed instanceof Map<?, ?>);
        assertEquals("a\"b\\c\n\t", ((Map<?, ?>) parsed).get("quote"));
        assertEquals("\u0000", ((Map<?, ?>) parsed).get("nul"));
    }
}
