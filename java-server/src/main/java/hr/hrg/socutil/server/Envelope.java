/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

import java.nio.file.InvalidPathException;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.regex.Pattern;

/** A parsed v1 request or binary client HELLO. */
final class Envelope {
    private static final Pattern COMMAND =
            Pattern.compile("[A-Za-z][A-Za-z0-9-]*(\\.[A-Za-z][A-Za-z0-9-]*)*");
    private static final int MAX_COMMAND = 64;

    final String command;
    final List<String> args;
    final Map<String, Object> params;
    final Path cwd;
    final Map<String, String> env;
    final Tty tty;
    final Size size;

    private Envelope(
            String command,
            List<String> args,
            Map<String, Object> params,
            Path cwd,
            Map<String, String> env,
            Tty tty,
            Size size) {
        this.command = command;
        this.args = args;
        this.params = params;
        this.cwd = cwd;
        this.env = env;
        this.tty = tty;
        this.size = size;
    }

    static Envelope parse(String json, boolean hello) throws ProtocolException {
        Object root = Json.parse(json);
        if (!(root instanceof Map<?, ?> raw)) {
            throw new ProtocolException("invalid request: the envelope must be an object");
        }
        @SuppressWarnings("unchecked")
        Map<String, Object> object = (Map<String, Object>) raw;

        Object version = object.get("v");
        if (!(version instanceof Long number) || number != 1L) {
            throw new ProtocolException("invalid request: unsupported v (expected 1)");
        }

        String command = string(object.get("command"), "command");
        if (command.isEmpty() || command.length() > MAX_COMMAND || !COMMAND.matcher(command).matches()) {
            throw new ProtocolException("invalid request: command is not a valid command name");
        }

        List<String> args = null;
        Map<String, Object> params = null;
        if (object.containsKey("args")) {
            args = stringList(object.get("args"));
        }
        if (object.containsKey("params")) {
            params = objectValue(object.get("params"));
        }
        if ((args == null) == (params == null)) {
            throw new ProtocolException("invalid request: exactly one of args or params is required");
        }

        String cwdText = string(object.get("cwd"), "cwd");
        Path cwd;
        try {
            cwd = Path.of(cwdText);
        } catch (InvalidPathException invalid) {
            throw new ProtocolException("invalid request: cwd must be an absolute path");
        }
        if (cwdText.isEmpty() || !cwd.isAbsolute()) {
            throw new ProtocolException("invalid request: cwd must be an absolute path");
        }

        Map<String, String> env = object.containsKey("env") ? env(object.get("env")) : Map.of();
        Tty tty = tty(object.get("tty"));
        Size size = hello ? size(object) : Size.ZERO;
        return new Envelope(command, args, params, cwd, env, tty, size);
    }

    private static String string(Object value, String name) throws ProtocolException {
        if (!(value instanceof String text)) {
            throw new ProtocolException("invalid request: " + name + " must be a string");
        }
        if (text.indexOf('\0') >= 0) {
            throw new ProtocolException("invalid request: a string contains NUL");
        }
        return text;
    }

    private static List<String> stringList(Object value) throws ProtocolException {
        if (!(value instanceof List<?> items)) {
            throw new ProtocolException("invalid request: args must be an array of strings");
        }
        List<String> result = new ArrayList<>(items.size());
        for (Object item : items) {
            if (!(item instanceof String text) || text.indexOf('\0') >= 0) {
                throw new ProtocolException("invalid request: args must be an array of strings");
            }
            result.add(text);
        }
        return List.copyOf(result);
    }

    private static Map<String, Object> objectValue(Object value) throws ProtocolException {
        if (!(value instanceof Map<?, ?> raw)) {
            throw new ProtocolException("invalid request: params must be an object");
        }
        @SuppressWarnings("unchecked")
        Map<String, Object> map = (Map<String, Object>) raw;
        for (Map.Entry<String, Object> entry : map.entrySet()) {
            String key = entry.getKey();
            if (key.isEmpty() || key.indexOf('\0') >= 0) {
                throw new ProtocolException("invalid request: params must be an object");
            }
            if (!scalar(entry.getValue())) {
                throw new ProtocolException("invalid request: a param value must be a scalar or an array of scalars");
            }
        }
        return map;
    }

    private static boolean scalar(Object value) {
        if (value == null || value instanceof Number || value instanceof Boolean) {
            return true;
        }
        if (value instanceof String text) {
            return text.indexOf('\0') < 0;
        }
        if (value instanceof List<?> items) {
            for (Object item : items) {
                if (!(item == null || item instanceof Number || item instanceof Boolean
                        || (item instanceof String text && text.indexOf('\0') < 0))) {
                    return false;
                }
            }
            return true;
        }
        return false;
    }

    private static Map<String, String> env(Object value) throws ProtocolException {
        if (!(value instanceof Map<?, ?> raw)) {
            throw new ProtocolException("invalid request: env must be an object of strings");
        }
        Map<String, String> env = new LinkedHashMap<>();
        for (Map.Entry<?, ?> entry : raw.entrySet()) {
            if (!(entry.getKey() instanceof String name)
                    || name.isEmpty()
                    || name.indexOf('=') >= 0
                    || name.indexOf('\0') >= 0
                    || !(entry.getValue() instanceof String text)
                    || text.indexOf('\0') >= 0) {
                throw new ProtocolException("invalid request: env must be an object of strings");
            }
            env.put(name, text);
        }
        return Map.copyOf(env);
    }

    private static Tty tty(Object value) throws ProtocolException {
        if (value == null) {
            return null;
        }
        if (!(value instanceof Map<?, ?> raw) || raw.size() != 3) {
            throw new ProtocolException(
                    "invalid request: tty must be null or an object with boolean stdin, stdout and stderr");
        }
        Boolean stdin = flag(raw.get("stdin"));
        Boolean stdout = flag(raw.get("stdout"));
        Boolean stderr = flag(raw.get("stderr"));
        if (stdin == null || stdout == null || stderr == null) {
            throw new ProtocolException(
                    "invalid request: tty must be null or an object with boolean stdin, stdout and stderr");
        }
        return new Tty(stdin, stdout, stderr);
    }

    private static Boolean flag(Object value) {
        return value instanceof Boolean bool ? bool : null;
    }

    private static Size size(Map<String, Object> object) throws ProtocolException {
        return new Size(
                dimension(object.get("rows"), "rows"),
                dimension(object.get("cols"), "cols"),
                dimension(object.get("width_px"), "width_px"),
                dimension(object.get("height_px"), "height_px"));
    }

    private static int dimension(Object value, String name) throws ProtocolException {
        if (value == null) {
            return 0;
        }
        if (!(value instanceof Long number) || number < 0 || number > Integer.MAX_VALUE) {
            throw new ProtocolException(
                    "invalid request: rows, cols, width_px and height_px must be non-negative integers");
        }
        return number.intValue();
    }
}
