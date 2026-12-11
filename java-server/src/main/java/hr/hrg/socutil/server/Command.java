/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

/**
 * A v1 command. The return value is the status: {@code 0} success, a positive exit code, or a
 * negative {@code -signal}. Output goes to {@link CallContext#stdout()}; the server writes the
 * status line before those bytes (this library buffers v1 output so the status is always real).
 */
@FunctionalInterface
public interface Command {
    int run(CallContext context) throws Exception;
}
