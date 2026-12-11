/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

import java.io.IOException;

/** A malformed request or frame. The server reports it on the protocol's error path. */
final class ProtocolException extends IOException {
    ProtocolException(String message) {
        super(message);
    }
}
