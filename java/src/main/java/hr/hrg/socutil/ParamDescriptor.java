// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
package hr.hrg.socutil;

import java.util.List;
import java.util.Objects;

/**
 * One parameter from {@code sys.help --json}.
 *
 * <p>{@code default} keeps the JSON value as decoded: a {@link String}, {@link Long} or
 * {@link Boolean}, or {@code null}. {@code kind} is the argv presentation ({@code positional} or
 * {@code flag}); named params bind by {@code name}. {@code values} is non-empty only for the
 * {@code enum} type.
 */
public record ParamDescriptor(
        String name,
        String kind,
        String type,
        boolean required,
        Object defaultValue,
        boolean repeatable,
        boolean variadic,
        List<String> values,
        String summary) {

    public ParamDescriptor {
        Objects.requireNonNull(name, "name");
        Objects.requireNonNull(kind, "kind");
        Objects.requireNonNull(type, "type");
        values = values == null ? List.of() : List.copyOf(values);
    }
}
