// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
package hr.hrg.socutil;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * A small, dependency-free JSON reader/writer.
 *
 * <p>The client needs two things from JSON and nothing else: it writes a request object with an
 * ordered key set, and it reads the {@code sys.help --json} envelope. This class covers exactly
 * that: objects become {@link LinkedHashMap}, arrays {@link ArrayList}, integers {@link Long},
 * other numbers {@link Double}. Duplicate keys are rejected, as the request contract requires.
 *
 * <p>Package-private on purpose: the public surface is the client API, not a JSON library.
 */
final class Json {
    private static final int MAX_DEPTH = 64;

    private Json() {
    }

    /** Parse one JSON document. Trailing non-whitespace is an error. */
    static Object parse(String text) throws ProtocolException {
        Parser parser = new Parser(text);
        Object value = parser.parseValue(0);
        parser.skipWhitespace();
        if (!parser.atEnd()) {
            throw parser.error("trailing data");
        }
        return value;
    }

    /** Serialize a value: {@link Map} with string keys, {@link Iterable}, {@link String}, number, boolean or null. */
    static void write(Object value, StringBuilder out) throws ProtocolException {
        if (value == null) {
            out.append("null");
            return;
        }
        if (value instanceof String string) {
            writeString(string, out);
            return;
        }
        if (value instanceof Boolean bool) {
            out.append(bool ? "true" : "false");
            return;
        }
        if (value instanceof Long || value instanceof Integer || value instanceof Short || value instanceof Byte) {
            out.append(value);
            return;
        }
        if (value instanceof Double || value instanceof Float) {
            double number = ((Number) value).doubleValue();
            if (!Double.isFinite(number)) {
                throw new ProtocolException("a JSON number cannot be NaN or infinite");
            }
            out.append(number);
            return;
        }
        if (value instanceof Map<?, ?> map) {
            out.append('{');
            boolean first = true;
            for (Map.Entry<?, ?> entry : map.entrySet()) {
                if (!(entry.getKey() instanceof String key)) {
                    throw new ProtocolException("JSON object keys must be strings");
                }
                if (!first) {
                    out.append(',');
                }
                first = false;
                writeString(key, out);
                out.append(':');
                write(entry.getValue(), out);
            }
            out.append('}');
            return;
        }
        if (value instanceof Iterable<?> items) {
            out.append('[');
            boolean first = true;
            for (Object item : items) {
                if (!first) {
                    out.append(',');
                }
                first = false;
                write(item, out);
            }
            out.append(']');
            return;
        }
        throw new ProtocolException("cannot encode a " + value.getClass().getName() + " as JSON");
    }

    private static void writeString(String value, StringBuilder out) {
        out.append('"');
        for (int i = 0; i < value.length(); i++) {
            char c = value.charAt(i);
            switch (c) {
                case '"' -> out.append("\\\"");
                case '\\' -> out.append("\\\\");
                case '\n' -> out.append("\\n");
                case '\r' -> out.append("\\r");
                case '\t' -> out.append("\\t");
                case '\b' -> out.append("\\b");
                case '\f' -> out.append("\\f");
                default -> {
                    if (c < 0x20) {
                        out.append("\\u00");
                        out.append(Character.forDigit(c >> 4, 16));
                        out.append(Character.forDigit(c & 0xf, 16));
                    } else {
                        out.append(c);
                    }
                }
            }
        }
        out.append('"');
    }

    private static final class Parser {
        private final String text;
        private int index;

        Parser(String text) {
            this.text = text;
        }

        boolean atEnd() {
            return index >= text.length();
        }

        ProtocolException error(String message) {
            return new ProtocolException("invalid JSON at byte " + index + ": " + message);
        }

        void skipWhitespace() {
            while (index < text.length()) {
                char c = text.charAt(index);
                if (c == ' ' || c == '\t' || c == '\n' || c == '\r') {
                    index++;
                } else {
                    break;
                }
            }
        }

        Object parseValue(int depth) throws ProtocolException {
            if (depth > MAX_DEPTH) {
                throw error("nesting is too deep");
            }
            skipWhitespace();
            if (atEnd()) {
                throw error("unexpected end of input");
            }
            return switch (text.charAt(index)) {
                case '{' -> parseObject(depth);
                case '[' -> parseArray(depth);
                case '"' -> parseString();
                case 't' -> parseLiteral("true", Boolean.TRUE);
                case 'f' -> parseLiteral("false", Boolean.FALSE);
                case 'n' -> parseLiteral("null", null);
                default -> parseNumber();
            };
        }

        private Object parseLiteral(String literal, Object value) throws ProtocolException {
            if (!text.startsWith(literal, index)) {
                throw error("expected " + literal);
            }
            index += literal.length();
            return value;
        }

        private Map<String, Object> parseObject(int depth) throws ProtocolException {
            index++; // '{'
            Map<String, Object> map = new LinkedHashMap<>();
            skipWhitespace();
            if (!atEnd() && text.charAt(index) == '}') {
                index++;
                return map;
            }
            while (true) {
                skipWhitespace();
                if (atEnd() || text.charAt(index) != '"') {
                    throw error("expected an object key");
                }
                String key = parseString();
                if (map.containsKey(key)) {
                    throw error("duplicate key \"" + key + "\"");
                }
                skipWhitespace();
                if (atEnd() || text.charAt(index) != ':') {
                    throw error("expected ':' after an object key");
                }
                index++;
                Object value = parseValue(depth + 1);
                map.put(key, value);
                skipWhitespace();
                if (atEnd()) {
                    throw error("unterminated object");
                }
                char c = text.charAt(index);
                if (c == '}') {
                    index++;
                    return map;
                }
                if (c != ',') {
                    throw error("expected ',' or '}'");
                }
                index++;
            }
        }

        private List<Object> parseArray(int depth) throws ProtocolException {
            index++; // '['
            List<Object> list = new ArrayList<>();
            skipWhitespace();
            if (!atEnd() && text.charAt(index) == ']') {
                index++;
                return list;
            }
            while (true) {
                list.add(parseValue(depth + 1));
                skipWhitespace();
                if (atEnd()) {
                    throw error("unterminated array");
                }
                char c = text.charAt(index);
                if (c == ']') {
                    index++;
                    return list;
                }
                if (c != ',') {
                    throw error("expected ',' or ']'");
                }
                index++;
            }
        }

        private String parseString() throws ProtocolException {
            index++; // opening quote
            StringBuilder out = new StringBuilder();
            while (true) {
                if (atEnd()) {
                    throw error("unterminated string");
                }
                char c = text.charAt(index++);
                if (c == '"') {
                    validateSurrogates(out);
                    return out.toString();
                }
                if (c == '\\') {
                    if (atEnd()) {
                        throw error("unterminated escape");
                    }
                    char escaped = text.charAt(index++);
                    switch (escaped) {
                        case '"' -> out.append('"');
                        case '\\' -> out.append('\\');
                        case '/' -> out.append('/');
                        case 'b' -> out.append('\b');
                        case 'f' -> out.append('\f');
                        case 'n' -> out.append('\n');
                        case 'r' -> out.append('\r');
                        case 't' -> out.append('\t');
                        case 'u' -> out.append(parseCodeUnit());
                        default -> throw error("invalid escape '\\" + escaped + "'");
                    }
                    continue;
                }
                if (c < 0x20) {
                    throw error("a raw control character in a string");
                }
                out.append(c);
            }
        }

        private char parseCodeUnit() throws ProtocolException {
            if (index + 4 > text.length()) {
                throw error("a short \\u escape");
            }
            int value = 0;
            for (int i = 0; i < 4; i++) {
                int digit = Character.digit(text.charAt(index + i), 16);
                if (digit < 0) {
                    throw error("a non-hex digit in a \\u escape");
                }
                value = (value << 4) | digit;
            }
            index += 4;
            return (char) value;
        }

        private void validateSurrogates(StringBuilder out) throws ProtocolException {
            for (int i = 0; i < out.length(); i++) {
                char c = out.charAt(i);
                if (Character.isHighSurrogate(c)) {
                    if (i + 1 >= out.length() || !Character.isLowSurrogate(out.charAt(i + 1))) {
                        throw error("an unpaired high surrogate");
                    }
                    i++;
                } else if (Character.isLowSurrogate(c)) {
                    throw error("an unpaired low surrogate");
                }
            }
        }

        private Object parseNumber() throws ProtocolException {
            int start = index;
            if (!atEnd() && text.charAt(index) == '-') {
                index++;
            }
            if (atEnd()) {
                throw error("expected a number");
            }
            if (text.charAt(index) == '0') {
                index++;
            } else if (text.charAt(index) >= '1' && text.charAt(index) <= '9') {
                while (!atEnd() && Character.isDigit(text.charAt(index))) {
                    index++;
                }
            } else {
                throw error("expected a number");
            }
            boolean integral = true;
            if (!atEnd() && text.charAt(index) == '.') {
                integral = false;
                index++;
                int digits = index;
                while (!atEnd() && Character.isDigit(text.charAt(index))) {
                    index++;
                }
                if (digits == index) {
                    throw error("a fraction needs at least one digit");
                }
            }
            if (!atEnd() && (text.charAt(index) == 'e' || text.charAt(index) == 'E')) {
                integral = false;
                index++;
                if (!atEnd() && (text.charAt(index) == '+' || text.charAt(index) == '-')) {
                    index++;
                }
                int digits = index;
                while (!atEnd() && Character.isDigit(text.charAt(index))) {
                    index++;
                }
                if (digits == index) {
                    throw error("an exponent needs at least one digit");
                }
            }
            String number = text.substring(start, index);
            try {
                // Do not use a ternary here: a `Long`/`Double` conditional is numerically
                // promoted and would turn every integer into a Double.
                if (integral) {
                    return Long.valueOf(number);
                }
                return Double.valueOf(number);
            } catch (NumberFormatException e) {
                throw error("a number outside the supported range");
            }
        }
    }
}
