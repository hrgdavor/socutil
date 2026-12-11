/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.Map;
import org.junit.jupiter.api.Test;

class ScreenTest {
    @Test
    void enterAndCloseWrapTheAlternateScreen() throws Exception {
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        StdinQueue stdin = new StdinQueue();
        TuiContext context = new TuiContext(
                stdin,
                new FrameWriter(bytes),
                Path.of("").toAbsolutePath(),
                Map.of(),
                null,
                new Size(24, 80));

        try (Screen screen = Screen.enter(context)) {
            screen.clear().moveTo(2, 3).bold().print("hello").resetStyle();
        }

        String output = stdoutText(bytes.toByteArray());
        assertTrue(output.contains("\u001b[?1049h"), output);
        assertTrue(output.contains("\u001b[?25l"), output);
        assertTrue(output.contains("\u001b[2J"), output);
        assertTrue(output.contains("\u001b[2;3H"), output);
        assertTrue(output.contains("hello"), output);
        assertTrue(output.contains("\u001b[?1049l"), output);
        assertTrue(output.contains("\u001b[?25h"), output);
    }

    private static String stdoutText(byte[] frames) throws Exception {
        StringBuilder text = new StringBuilder();
        ByteArrayInputStream input = new ByteArrayInputStream(frames);
        while (true) {
            Frames.Frame frame = Frames.read(input, Frames.MAX_PAYLOAD);
            if (frame == null) {
                break;
            }
            if (frame.type() == Frames.STDOUT) {
                text.append(new String(frame.payload(), StandardCharsets.UTF_8));
            }
        }
        return text.toString();
    }
}
