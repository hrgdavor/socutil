// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
package hr.hrg.socutil;

import java.io.IOException;

/**
 * A malformed request, a malformed response, or an unusable schema.
 *
 * <p>It is an {@link IOException} because the causes are all transport-shaped from the caller's
 * point of view: a bad request encoding, an oversized status line, or a daemon that answered
 * something the client cannot decode. A command's own non-zero exit status is <em>not</em> an
 * exception; it is {@link CallResult#status()}.
 */
public final class ProtocolException extends IOException {
    public ProtocolException(String message) {
        super(message);
    }

    public ProtocolException(String message, Throwable cause) {
        super(message, cause);
    }
}
