/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.tui;

import java.nio.charset.StandardCharsets;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/** Minimal JSON string helpers; the module deliberately has no JSON runtime dependency. */
final class Json {
    private static final Pattern STATUS = Pattern.compile("\"status\"\\s*:\\s*(-?\\d+)");
    private static final Pattern ERRTEXT =
            Pattern.compile("\"errtext\"\\s*:\\s*\"((?:\\\\.|[^\"\\\\])*)\"");

    private Json() {
    }

    static String escape(String text) {
        StringBuilder result = new StringBuilder(text.length() + 8);
        for (int i = 0; i < text.length(); i++) {
            char c = text.charAt(i);
            switch (c) {
                case '"' -> result.append("\\\"");
                case '\\' -> result.append("\\\\");
                case '\n' -> result.append("\\n");
                case '\r' -> result.append("\\r");
                case '\t' -> result.append("\\t");
                default -> {
                    if (c < 0x20) {
                        result.append(String.format("\\u%04x", (int) c));
                    } else {
                        result.append(c);
                    }
                }
            }
        }
        return result.toString();
    }

    static String unescape(String text) {
        StringBuilder result = new StringBuilder(text.length());
        for (int i = 0; i < text.length(); i++) {
            char c = text.charAt(i);
            if (c != '\\' || i + 1 >= text.length()) {
                result.append(c);
                continue;
            }
            char next = text.charAt(++i);
            switch (next) {
                case 'n' -> result.append('\n');
                case 'r' -> result.append('\r');
                case 't' -> result.append('\t');
                case 'b' -> result.append('\b');
                case 'f' -> result.append('\f');
                case '"' -> result.append('"');
                case '\\' -> result.append('\\');
                case '/' -> result.append('/');
                case 'u' -> {
                    if (i + 4 < text.length()) {
                        try {
                            result.append((char) Integer.parseInt(text.substring(i + 1, i + 5), 16));
                            i += 4;
                        } catch (NumberFormatException error) {
                            result.append("\\u");
                        }
                    } else {
                        result.append("\\u");
                    }
                }
                default -> result.append(next);
            }
        }
        return result.toString();
    }

    /** The EXIT payload. */
    record ExitInfo(int status, String errtext) {
        static ExitInfo parse(byte[] payload) {
            String json = new String(payload, StandardCharsets.UTF_8);
            Matcher status = STATUS.matcher(json);
            int code = 1;
            if (status.find()) {
                try {
                    code = Integer.parseInt(status.group(1));
                } catch (NumberFormatException error) {
                    code = 1;
                }
            }
            Matcher errtext = ERRTEXT.matcher(json);
            String text = errtext.find() ? unescape(errtext.group(1)) : "";
            return new ExitInfo(code, text);
        }

        int exitCode() {
            long code;
            if (status < 0) {
                code = 128L - status;
            } else {
                code = status;
            }
            return (int) Math.min(code, 255L);
        }
    }
}
