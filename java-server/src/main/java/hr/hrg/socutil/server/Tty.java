/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

/**
 * The client's report of its own standard streams. {@code true} means that stream is a terminal
 * (or a terminal-emulator surface, for the browser). {@code null} at a use site means the client
 * did not report it.
 */
public record Tty(boolean stdin, boolean stdout, boolean stderr) {
}
