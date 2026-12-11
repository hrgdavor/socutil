/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.jupiter.api.Assumptions;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.Timeout;
import org.junit.jupiter.api.condition.EnabledOnOs;
import org.junit.jupiter.api.condition.OS;

/** Linux-only: the PTY runner uses libc through java.lang.foreign. */
@Timeout(15)
@EnabledOnOs(OS.LINUX)
class PtyTest {
    private static final Path CWD = Path.of("/");
    private static final Map<String, String> ENV = Map.of("PATH", "/usr/bin:/bin", "TERM", "xterm-256color");

    @Test
    void runsAProgramOnAPtyAndReturnsItsStatus() throws Exception {
        Assumptions.assumeTrue(Pty.supported(), "PTY support is unavailable in this JVM");
        ByteArrayOutputStream frames = new ByteArrayOutputStream();
        StdinQueue stdin = new StdinQueue();
        TuiContext context = context(frames, stdin);

        int status = PosixPty.run(context,
                List.of("/bin/sh", "-c", "printf ready; exit 7"), CWD, ENV);

        assertEquals(7, status);
        assertTrue(stdout(frames).contains("ready"), stdout(frames));
    }

    @Test
    void resizeReachesThePtyWindowSize() throws Exception {
        Assumptions.assumeTrue(Pty.supported(), "PTY support is unavailable in this JVM");
        ByteArrayOutputStream frames = new ByteArrayOutputStream();
        StdinQueue stdin = new StdinQueue();
        TuiContext context = context(frames, stdin);
        AtomicInteger status = new AtomicInteger(-999);

        Thread runner = Thread.ofVirtual().start(() -> {
            try {
                status.set(PosixPty.run(context,
                        List.of("/bin/sh", "-c", "read line; stty size"), CWD, ENV));
            } catch (Exception failure) {
                throw new RuntimeException(failure);
            }
        });
        Thread.sleep(300);
        context.applyResize(new Size(40, 120));
        stdin.push("x\n".getBytes(StandardCharsets.UTF_8));
        runner.join(5000);

        assertTrue(!runner.isAlive(), "the PTY runner did not finish");
        assertEquals(0, status.get());
        assertTrue(stdout(frames).contains("40 120"), stdout(frames));
    }

    @Test
    void cancelSendsSignalAndReturnsANegativeStatus() throws Exception {
        Assumptions.assumeTrue(Pty.supported(), "PTY support is unavailable in this JVM");
        ByteArrayOutputStream frames = new ByteArrayOutputStream();
        TuiContext context = context(frames, new StdinQueue());
        AtomicInteger status = new AtomicInteger(-999);

        Thread runner = Thread.ofVirtual().start(() -> {
            try {
                status.set(PosixPty.run(context, List.of("/bin/sh", "-c", "sleep 5"), CWD, ENV));
            } catch (Exception failure) {
                throw new RuntimeException(failure);
            }
        });
        Thread.sleep(300);
        context.applyCancel();
        runner.join(5000);

        assertTrue(!runner.isAlive(), "the PTY runner did not finish after cancel");
        assertTrue(status.get() < 0, "expected a signal status, got " + status.get());
    }

    private static TuiContext context(ByteArrayOutputStream frames, StdinQueue stdin) {
        return new TuiContext(
                stdin,
                new FrameWriter(frames),
                CWD,
                ENV,
                null,
                new Size(24, 80));
    }

    private static String stdout(ByteArrayOutputStream frames) throws Exception {
        StringBuilder text = new StringBuilder();
        ByteArrayInputStream input = new ByteArrayInputStream(frames.toByteArray());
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
