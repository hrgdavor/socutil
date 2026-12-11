/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

/**
 * A binary-terminal command. The return value becomes {@code EXIT.status}; a negative value keeps
 * the {@code -signal} meaning. The handler owns the screen; {@link Screen} and {@link Pty} are
 * optional helpers.
 */
@FunctionalInterface
public interface TuiHandler {
    int handle(TuiContext context) throws Exception;
}
