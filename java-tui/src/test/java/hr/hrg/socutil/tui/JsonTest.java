/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.tui;

import static org.junit.jupiter.api.Assertions.assertEquals;

import java.io.IOException;
import org.junit.jupiter.api.Test;

class JsonTest {
    @Test
    void exitStatusMapsSignalsAndClamps() {
        assertEquals(0, Json.ExitInfo.parse("{\"status\":0,\"errtext\":\"\"}".getBytes()).exitCode());
        assertEquals(7, Json.ExitInfo.parse("{\"status\":7}".getBytes()).exitCode());
        assertEquals(139, Json.ExitInfo.parse("{\"status\":-11}".getBytes()).exitCode());
        assertEquals(255, Json.ExitInfo.parse("{\"status\":-1000}".getBytes()).exitCode());
        assertEquals(255, Json.ExitInfo.parse("{\"status\":-2147483648}".getBytes()).exitCode());
        assertEquals(255, Json.ExitInfo.parse("{\"status\":300}".getBytes()).exitCode());
    }

    @Test
    void exitErrtextIsUnescaped() {
        Json.ExitInfo info = Json.ExitInfo.parse(
                "{\"status\":1,\"errtext\":\"bad\\nline \\\"q\\\"\"}".getBytes());
        assertEquals(1, info.status());
        assertEquals("bad\nline \"q\"", info.errtext());
    }

    @Test
    void serverHelloIsParsed() throws IOException {
        ServerHello hello = ServerHello.parse(
                ("{\"v\":1,\"session\":\"abc\",\"rows\":24,\"cols\":80,"
                        + "\"width_px\":0,\"height_px\":0}").getBytes());
        assertEquals("abc", hello.session());
        assertEquals(24, hello.rows());
        assertEquals(80, hello.cols());
    }

    @Test
    void jsonStringsRoundTrip() {
        String text = "a\"b\\c\n";
        assertEquals(text, Json.unescape(Json.escape(text)));
    }
}
