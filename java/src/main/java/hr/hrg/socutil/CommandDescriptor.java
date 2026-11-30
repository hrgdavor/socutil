// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
package hr.hrg.socutil;

import java.util.List;
import java.util.Objects;

/**
 * One command descriptor from {@code sys.help --json}.
 *
 * <p>{@code hidden} and {@code deprecated} are informational, not an authorization gate; a daemon
 * may omit hidden commands from {@code --names}/{@code --info} but still list them here.
 */
public record CommandDescriptor(
        String name,
        String summary,
        String usage,
        String description,
        List<ParamDescriptor> params,
        String output,
        boolean streaming,
        boolean mutating,
        boolean hidden,
        boolean deprecated) {

    public CommandDescriptor {
        Objects.requireNonNull(name, "name");
        Objects.requireNonNull(summary, "summary");
        Objects.requireNonNull(usage, "usage");
        Objects.requireNonNull(output, "output");
        params = params == null ? List.of() : List.copyOf(params);
    }
}
