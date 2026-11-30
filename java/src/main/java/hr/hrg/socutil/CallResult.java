// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
package hr.hrg.socutil;

import java.util.OptionalInt;

/**
 * The result of one v1 call: the status line and how many stdout bytes were relayed.
 *
 * <p>The status is the protocol's signed int32: {@code 0} is success, a positive value is an exit
 * code, and a negative value is {@code -signal}. {@link #errorText()} is the daemon's diagnostic
 * text from the status line; it is not a second output stream.
 */
public final class CallResult {
    private final int status;
    private final String errorText;
    private final long stdoutBytes;

    CallResult(int status, String errorText, long stdoutBytes) {
        this.status = status;
        this.errorText = errorText == null ? "" : errorText;
        this.stdoutBytes = stdoutBytes;
    }

    /** The raw signed int32 from the status line. */
    public int status() {
        return status;
    }

    /** The daemon's error/diagnostic text from the status line; empty when absent. */
    public String errorText() {
        return errorText;
    }

    /** {@code true} only for status {@code 0}. */
    public boolean success() {
        return status == 0;
    }

    /**
     * The exit code, when the status is not a signal.
     *
     * @return the positive or zero exit code, or empty when the command was killed by a signal
     */
    public OptionalInt exitCode() {
        return status >= 0 ? OptionalInt.of(status) : OptionalInt.empty();
    }

    /**
     * The signal number, when the status is negative.
     *
     * @return {@code -status}, or empty for an exit code
     */
    public OptionalInt signal() {
        if (status >= 0) {
            return OptionalInt.empty();
        }
        long signal = -(long) status;
        return OptionalInt.of((int) Math.min(signal, Integer.MAX_VALUE));
    }

    /** How many stdout bytes followed the status line (counted even when the sink was null). */
    public long stdoutBytes() {
        return stdoutBytes;
    }

    @Override
    public String toString() {
        return "CallResult[status=" + status + ", errorText=" + errorText
                + ", stdoutBytes=" + stdoutBytes + "]";
    }
}
