/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.tui;

import static org.junit.jupiter.api.Assertions.assertEquals;

import org.junit.jupiter.api.Test;

class MainTest {
    @Test
    void versionExitsZero() {
        assertEquals(0, Main.run(new String[] {"--version"}));
    }

    @Test
    void missingArgumentsExitTwo() {
        assertEquals(2, Main.run(new String[0]));
        assertEquals(2, Main.run(new String[] {"--socket", "/tmp/x"}));
    }
}
