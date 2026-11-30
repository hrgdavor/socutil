// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
package hr.hrg.socutil;

import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.Optional;

/**
 * The {@code sys.help --json} envelope.
 *
 * <p>{@code schema} and {@code protocol} are version numbers; {@code commands} is sorted by name
 * as the protocol requires. A client that needs one command can use {@link #command(String)}.
 */
public record Schema(
        int schema,
        int protocol,
        String daemonName,
        String daemonVersion,
        List<CommandDescriptor> commands) {

    public Schema {
        Objects.requireNonNull(daemonName, "daemonName");
        Objects.requireNonNull(daemonVersion, "daemonVersion");
        commands = commands == null ? List.of() : List.copyOf(commands);
    }

    public Optional<CommandDescriptor> command(String name) {
        for (CommandDescriptor command : commands) {
            if (command.name().equals(name)) {
                return Optional.of(command);
            }
        }
        return Optional.empty();
    }

    static Schema fromJson(String text) throws ProtocolException {
        Map<String, Object> root = object(Json.parse(text), "the sys.help envelope");
        int schema = integer(root.get("schema"), "schema");
        int protocol = integer(root.get("protocol"), "protocol");

        Map<String, Object> daemon = object(root.get("daemon"), "daemon");
        String daemonName = text(daemon.get("name"), "daemon.name");
        String daemonVersion = text(daemon.get("version"), "daemon.version");

        List<Object> commandValues = array(root.get("commands"), "commands");
        List<CommandDescriptor> commands = new ArrayList<>(commandValues.size());
        for (Object value : commandValues) {
            commands.add(command(object(value, "a command")));
        }
        return new Schema(schema, protocol, daemonName, daemonVersion, commands);
    }

    private static CommandDescriptor command(Map<String, Object> map) throws ProtocolException {
        String name = text(map.get("name"), "a command name");
        String summary = text(map.get("summary"), "the summary of " + name);
        String usage = text(map.get("usage"), "the usage of " + name);
        String description = optionalText(map.get("description"), "the description of " + name);

        List<Object> paramValues = map.containsKey("params") ? array(map.get("params"), "params of " + name) : List.of();
        List<ParamDescriptor> params = new ArrayList<>(paramValues.size());
        for (Object value : paramValues) {
            params.add(param(object(value, "a parameter of " + name)));
        }

        String output = map.containsKey("output") ? text(map.get("output"), "the output of " + name) : "text";
        return new CommandDescriptor(
                name,
                summary,
                usage,
                description,
                params,
                output,
                booleanValue(map, "streaming"),
                booleanValue(map, "mutating"),
                booleanValue(map, "hidden"),
                booleanValue(map, "deprecated"));
    }

    private static ParamDescriptor param(Map<String, Object> map) throws ProtocolException {
        String name = text(map.get("name"), "a parameter name");
        String kind = text(map.get("kind"), "the kind of " + name);
        String type = text(map.get("type"), "the type of " + name);
        boolean required = booleanValue(map, "required");
        Object defaultValue = map.get("default");
        boolean repeatable = booleanValue(map, "repeatable");
        boolean variadic = booleanValue(map, "variadic");

        List<String> values = List.of();
        if (map.containsKey("values")) {
            List<Object> raw = array(map.get("values"), "the values of " + name);
            List<String> copy = new ArrayList<>(raw.size());
            for (Object value : raw) {
                copy.add(text(value, "a value of " + name));
            }
            values = copy;
        }
        String summary = optionalText(map.get("summary"), "the summary of " + name);
        return new ParamDescriptor(name, kind, type, required, defaultValue, repeatable, variadic, values, summary);
    }

    private static Map<String, Object> object(Object value, String what) throws ProtocolException {
        if (!(value instanceof Map<?, ?> map)) {
            throw new ProtocolException(what + " must be a JSON object");
        }
        @SuppressWarnings("unchecked")
        Map<String, Object> typed = (Map<String, Object>) map;
        return typed;
    }

    private static List<Object> array(Object value, String what) throws ProtocolException {
        if (!(value instanceof List<?> list)) {
            throw new ProtocolException(what + " must be a JSON array");
        }
        @SuppressWarnings("unchecked")
        List<Object> typed = (List<Object>) list;
        return typed;
    }

    private static String text(Object value, String what) throws ProtocolException {
        if (!(value instanceof String text)) {
            throw new ProtocolException(what + " must be a JSON string");
        }
        return text;
    }

    private static String optionalText(Object value, String what) throws ProtocolException {
        return value == null ? null : text(value, what);
    }

    private static int integer(Object value, String what) throws ProtocolException {
        if (!(value instanceof Long number)) {
            throw new ProtocolException(what + " must be a JSON integer");
        }
        if (number < Integer.MIN_VALUE || number > Integer.MAX_VALUE) {
            throw new ProtocolException(what + " is outside the int32 range");
        }
        return number.intValue();
    }

    private static boolean booleanValue(Map<String, Object> map, String key) throws ProtocolException {
        Object value = map.get(key);
        if (value == null) {
            return false;
        }
        if (!(value instanceof Boolean bool)) {
            throw new ProtocolException(key + " must be a JSON boolean");
        }
        return bool;
    }
}
