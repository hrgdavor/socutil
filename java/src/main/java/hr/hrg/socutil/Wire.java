// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
package hr.hrg.socutil;

import java.nio.ByteBuffer;
import java.nio.CharBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CharsetEncoder;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.regex.Pattern;

/**
 * The v1 wire codec: one request line and the 4-byte status header.
 *
 * <p>Request: {@code <one LF-terminated JSON line>}, then raw stdin. Response:
 * {@code <int32 little-endian status><raw stdout>}. This class owns the encoding rules and the
 * validation that can be done before a byte reaches the socket, so the client class stays about
 * the connection.
 */
final class Wire {
    static final int MAX_PREAMBLE = 1 << 20;
    static final int MAX_ARGS = 4096;
    static final int MAX_ENV = 4096;
    static final int MAX_COMMAND = 64;

    private static final Pattern COMMAND_NAME =
            Pattern.compile("\\A[A-Za-z][A-Za-z0-9-]*(\\.[A-Za-z][A-Za-z0-9-]*)*\\z");

    private Wire() {
    }

    /**
     * Encode one request. Exactly one of {@code args} and {@code params} must be non-null; that is
     * the protocol's shape rule, checked here before anything is sent.
     */
    static byte[] encodeRequest(
            String command,
            List<String> args,
            Map<String, ?> params,
            Path cwd,
            Map<String, String> env) throws ProtocolException {
        validateCommand(command);
        if ((args == null) == (params == null)) {
            throw new ProtocolException("a request carries exactly one of args or params");
        }
        Objects.requireNonNull(cwd, "cwd");

        Path absoluteCwd = cwd.toAbsolutePath();
        if (!absoluteCwd.isAbsolute()) {
            throw new ProtocolException("cwd must be an absolute path: " + cwd);
        }
        String cwdText = absoluteCwd.toString();
        checkText(cwdText, "cwd");

        Map<String, Object> request = new LinkedHashMap<>();
        request.put("v", 1);
        request.put("command", command);

        if (args != null) {
            if (args.size() > MAX_ARGS) {
                throw new ProtocolException("too many args: " + args.size() + " (max " + MAX_ARGS + ")");
            }
            List<String> copy = new ArrayList<>(args.size());
            for (String arg : args) {
                if (arg == null) {
                    throw new ProtocolException("an argv element must not be null");
                }
                checkText(arg, "an argv element");
                copy.add(arg);
            }
            request.put("args", copy);
        } else {
            Map<String, Object> copy = new LinkedHashMap<>();
            for (Map.Entry<String, ?> entry : params.entrySet()) {
                String name = entry.getKey();
                if (name == null || name.isEmpty()) {
                    throw new ProtocolException("a parameter name must not be empty");
                }
                checkText(name, "a parameter name");
                copy.put(name, entry.getValue());
            }
            request.put("params", copy);
        }

        request.put("cwd", cwdText);

        if (env != null) {
            if (env.size() > MAX_ENV) {
                throw new ProtocolException("too many env entries: " + env.size() + " (max " + MAX_ENV + ")");
            }
            Map<String, String> copy = new LinkedHashMap<>();
            for (Map.Entry<String, String> entry : env.entrySet()) {
                String name = entry.getKey();
                String value = entry.getValue();
                if (name == null || name.isEmpty()) {
                    throw new ProtocolException("an environment name must not be empty");
                }
                if (name.indexOf('=') >= 0) {
                    throw new ProtocolException("an environment name must not contain '=': " + name);
                }
                checkText(name, "an environment name");
                if (value == null) {
                    throw new ProtocolException("the value of " + name + " must not be null");
                }
                checkText(value, "the value of " + name);
                copy.put(name, value);
            }
            request.put("env", copy);
        }

        StringBuilder line = new StringBuilder();
        Json.write(request, line);
        line.append('\n');
        byte[] bytes = utf8(line.toString(), "the request preamble");
        if (bytes.length > MAX_PREAMBLE) {
            throw new ProtocolException(
                    "the request preamble is " + bytes.length + " bytes; the maximum is " + MAX_PREAMBLE + " including LF");
        }
        return bytes;
    }

    static void validateCommand(String command) throws ProtocolException {
        if (command == null || command.isEmpty()) {
            throw new ProtocolException("command must not be empty");
        }
        if (command.length() > MAX_COMMAND) {
            throw new ProtocolException("command is longer than " + MAX_COMMAND + " bytes");
        }
        if (!COMMAND_NAME.matcher(command).matches()) {
            throw new ProtocolException(
                    "command is not a dot-separated name: " + command + " (letters, digits and '-', no paths or underscores)");
        }
    }

    /** The response header: 4-byte signed little-endian int32. */
    static byte[] statusHeader(int status) {
        ByteBuffer buffer = ByteBuffer.allocate(4).order(java.nio.ByteOrder.LITTLE_ENDIAN);
        buffer.putInt(status);
        return buffer.array();
    }

    /**
     * Decode a status header. A completely empty response is success ({@code 0}); one to three
     * bytes are a truncated header and a protocol error.
     */
    static int decodeStatus(byte[] header) throws ProtocolException {
        if (header.length == 0) {
            return 0;
        }
        if (header.length != 4) {
            throw new ProtocolException("truncated status header: " + header.length + " of 4 bytes");
        }
        return ByteBuffer.wrap(header).order(java.nio.ByteOrder.LITTLE_ENDIAN).getInt();
    }

    private static void checkText(String value, String what) throws ProtocolException {
        if (value.indexOf('\0') >= 0) {
            throw new ProtocolException(what + " contains NUL");
        }
        utf8(value, what);
    }

    static byte[] utf8(String value, String what) throws ProtocolException {
        CharsetEncoder encoder = StandardCharsets.UTF_8.newEncoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT);
        try {
            ByteBuffer encoded = encoder.encode(CharBuffer.wrap(value));
            byte[] bytes = new byte[encoded.remaining()];
            encoded.get(bytes);
            return bytes;
        } catch (CharacterCodingException e) {
            throw new ProtocolException(what + " is not valid UTF-8", e);
        }
    }
}
