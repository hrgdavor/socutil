/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil;

/**
 * Optional client-reported stdio shape. {@code true} means that stream is a terminal (or a
 * terminal-emulator surface). The client omits the key by default, which the server treats as
 * "not reported"; a library caller that knows its own streams can pass one to
 * {@link SocutilClient#withTty(Tty)}.
 */
public record Tty(boolean stdin, boolean stdout, boolean stderr) {
}
