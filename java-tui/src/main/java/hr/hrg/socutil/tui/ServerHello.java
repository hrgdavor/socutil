/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.tui;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/** The accepted size/session returned by the daemon's first HELLO frame. */
record ServerHello(String session, int rows, int cols, int widthPx, int heightPx, String raw) {
    private static final Pattern VERSION = Pattern.compile("\"v\"\\s*:\\s*1");
    private static final Pattern SESSION = Pattern.compile("\"session\"\\s*:\\s*\"((?:\\\\.|[^\"\\\\])*)\"");
    private static final Pattern ROWS = Pattern.compile("\"rows\"\\s*:\\s*(\\d+)");
    private static final Pattern COLS = Pattern.compile("\"cols\"\\s*:\\s*(\\d+)");
    private static final Pattern WIDTH = Pattern.compile("\"width_px\"\\s*:\\s*(\\d+)");
    private static final Pattern HEIGHT = Pattern.compile("\"height_px\"\\s*:\\s*(\\d+)");

    static ServerHello parse(byte[] payload) throws IOException {
        String json = new String(payload, StandardCharsets.UTF_8);
        if (!VERSION.matcher(json).find()) {
            throw new IOException("server hello has no v:1");
        }
        Matcher session = SESSION.matcher(json);
        if (!session.find()) {
            throw new IOException("server hello has no session");
        }
        return new ServerHello(
                Json.unescape(session.group(1)),
                intField(ROWS, json),
                intField(COLS, json),
                intField(WIDTH, json),
                intField(HEIGHT, json),
                json);
    }

    private static int intField(Pattern pattern, String json) {
        Matcher matcher = pattern.matcher(json);
        if (!matcher.find()) {
            return 0;
        }
        try {
            return Integer.parseInt(matcher.group(1));
        } catch (NumberFormatException error) {
            return 0;
        }
    }
}
