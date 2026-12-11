/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.io.PushbackInputStream;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;

/** The v1 request path: one LF-terminated JSON line, stdin, one status line, stdout. */
final class V1Session {
    private static final int MAX_PREAMBLE = 1 << 20;

    private V1Session() {
    }

    static void run(SocutilServer server, PushbackInputStream input, OutputStream output) throws IOException {
        byte[] line;
        try {
            line = readLine(input);
        } catch (ProtocolException rejection) {
            writeError(output, rejection.getMessage());
            return;
        }

        Envelope request;
        try {
            request = Envelope.parse(decodeUtf8(line), false);
        } catch (ProtocolException rejection) {
            writeError(output, rejection.getMessage());
            return;
        }

        Command command = server.command(request.command);
        if (command == null) {
            writeError(output, "unknown command: " + request.command);
            return;
        }

        ByteArrayOutputStream buffer = new ByteArrayOutputStream();
        int status;
        String errtext = "";
        CallContext context = new CallContext(
                request.args,
                request.params,
                request.cwd,
                request.env,
                request.tty,
                input,
                buffer);
        try {
            status = command.run(context);
        } catch (Exception failure) {
            status = 1;
            errtext = describe(failure);
        }

        writeStatus(output, status, errtext);
        buffer.writeTo(output);
        output.flush();
    }

    private static byte[] readLine(InputStream input) throws IOException {
        ByteArrayOutputStream line = new ByteArrayOutputStream(256);
        while (true) {
            int next = input.read();
            if (next < 0) {
                throw new ProtocolException("invalid request: the preamble must end with LF");
            }
            if (next == '\n') {
                return line.toByteArray();
            }
            if (next == '\r') {
                throw new ProtocolException("invalid request: CR is not part of the v1 framing");
            }
            if (line.size() >= MAX_PREAMBLE) {
                throw new ProtocolException("invalid request: the preamble exceeds 1 MiB");
            }
            line.write(next);
        }
    }

    static String decodeUtf8(byte[] bytes) throws ProtocolException {
        try {
            return StandardCharsets.UTF_8
                    .newDecoder()
                    .onMalformedInput(CodingErrorAction.REPORT)
                    .onUnmappableCharacter(CodingErrorAction.REPORT)
                    .decode(ByteBuffer.wrap(bytes))
                    .toString();
        } catch (CharacterCodingException invalid) {
            throw new ProtocolException("invalid request: the preamble is not valid UTF-8");
        }
    }

    private static void writeStatus(OutputStream output, int status, String errtext) throws IOException {
        output.write((status + " " + sanitize(errtext) + "\n").getBytes(StandardCharsets.UTF_8));
    }

    static void writeError(OutputStream output, String text) throws IOException {
        output.write((sanitize(text) + "\n").getBytes(StandardCharsets.UTF_8));
        output.flush();
    }

    static String sanitize(String text) {
        if (text == null) {
            return "";
        }
        int end = text.length();
        while (end > 0 && (text.charAt(end - 1) == '\n' || text.charAt(end - 1) == '\r')) {
            end--;
        }
        StringBuilder clean = new StringBuilder(end);
        for (int i = 0; i < end; i++) {
            char c = text.charAt(i);
            clean.append(c == '\n' || c == '\r' || c == '\0' ? ' ' : c);
        }
        return clean.toString();
    }

    static String describe(Throwable failure) {
        String message = failure.getMessage();
        return message == null || message.isEmpty() ? failure.getClass().getSimpleName() : message;
    }
}
