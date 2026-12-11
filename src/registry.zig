// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
//! The command registry: named commands, their descriptors, and the two binders.
//!
//! A daemon exposes **commands**, not executable paths. A command has a dot-separated name
//! (`scan`, `git.status`), a descriptor that is the single source of truth for its help and
//! parameters, and one handler. The wire can call that handler in exactly one of two shapes:
//!
//!  * `args` — the argv shape used by `tiny`: `["--limit", "10", "."]`;
//!  * `params` — the named shape used by Java and the UI: `{"limit": 10, "path": "."}`.
//!
//! Both binders are derived from the same `Param` list, so they produce the same defaults and
//! reject the same unknown, missing and mistyped values. A command is written once.
//!
//! The registry also owns the optional introspection pattern, `sys.help` (q.v.). A daemon that
//! embeds this module gets it for free; a hand-written daemon may omit it, and a client must then
//! degrade gracefully.
//!
//! `sys` is reserved: a daemon may not register a command whose first segment is `sys`.

const std = @import("std");
const Io = std.Io;

/// The protocol version this module speaks (TINY-PROTOCOL.md).
pub const protocol_version: u8 = 1;
/// The descriptor schema version returned by `sys.help --json`.
pub const schema_version: u8 = 1;
/// A command name is at most this many bytes (TINY-PROTOCOL.md §3.2).
pub const max_command_len = 64;
/// The socutil library version, kept in sync with `build.zig.zon` and `java/pom.xml` through
/// `src/version.zig`.
pub const socutil_version = @import("version.zig").socutil;

pub const OutputKind = enum { text, json, binary };
pub const ParamKind = enum { positional, flag };

/// The minimal parameter type vocabulary. `enum` is a Zig keyword, so the tag is `enumeration`;
/// [`ParamType.wireName`] spells it `enum` on the wire.
pub const ParamType = enum {
    string,
    int,
    uint,
    bool,
    path,
    enumeration,

    pub fn wireName(self: ParamType) []const u8 {
        return switch (self) {
            .enumeration => "enum",
            else => @tagName(self),
        };
    }
};

/// A parameter default, tagged by the parameter type it belongs to.
pub const Default = union(ParamType) {
    string: []const u8,
    int: i64,
    uint: u64,
    bool: bool,
    path: []const u8,
    enumeration: []const u8,
};

pub const Param = struct {
    name: []const u8,
    kind: ParamKind = .flag,
    type: ParamType = .string,
    required: bool = false,
    default: ?Default = null,
    /// A repeated flag in argv, or an array in `params`.
    repeatable: bool = false,
    /// A variadic positional; it must be the last positional and consumes the rest of argv.
    variadic: bool = false,
    /// The allowed values for `enumeration`.
    values: []const []const u8 = &.{},
    /// One line of help for this parameter; the descriptor schema allows it to grow later.
    summary: ?[]const u8 = null,
};

pub const Descriptor = struct {
    name: []const u8,
    summary: []const u8,
    usage: []const u8,
    description: ?[]const u8 = null,
    params: []const Param = &.{},
    output: OutputKind = .text,
    streaming: bool = false,
    mutating: bool = false,
    hidden: bool = false,
    deprecated: bool = false,
};

pub const Handler = *const fn (ctx: *Context) anyerror!i32;

pub const Command = struct {
    descriptor: Descriptor,
    handler: Handler,
};

pub const NameError = error{
    Empty,
    TooLong,
    InvalidCharacter,
    LeadingDot,
    TrailingDot,
    ConsecutiveDots,
};

/// Validate the command-name grammar from TINY-PROTOCOL.md §3.2:
/// `^[A-Za-z][A-Za-z0-9-]*(\.[A-Za-z][A-Za-z0-9-]*)*$`, at most 64 bytes, ASCII, case-sensitive.
pub fn validateName(name: []const u8) NameError!void {
    if (name.len == 0) return error.Empty;
    if (name.len > max_command_len) return error.TooLong;
    if (!std.ascii.isAlphabetic(name[0])) return error.InvalidCharacter;

    var i: usize = 1;
    while (i < name.len) {
        const c = name[i];
        if (c == '.') {
            if (i + 1 == name.len) return error.TrailingDot;
            if (name[i + 1] == '.') return error.ConsecutiveDots;
            if (!std.ascii.isAlphabetic(name[i + 1])) return error.InvalidCharacter;
            i += 2;
            continue;
        }
        if (!std.ascii.isAlphanumeric(c) and c != '-') return error.InvalidCharacter;
        i += 1;
    }
}

pub fn isValidName(name: []const u8) bool {
    validateName(name) catch return false;
    return true;
}

/// `sys` itself and `sys.*` are the framework's. A daemon cannot register one.
pub fn isReservedName(name: []const u8) bool {
    return std.mem.eql(u8, name, "sys") or std.mem.startsWith(u8, name, "sys.");
}

fn validParamName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_command_len) return false;
    if (!std.ascii.isAlphabetic(name[0])) return false;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    }
    return true;
}

fn singleLine(text: []const u8) bool {
    for (text) |c| {
        if (c < 0x20 or c == 0x7f) return false;
    }
    return true;
}

pub const DescriptorError = error{
    InvalidName,
    EmptySummary,
    InvalidSummary,
    EmptyUsage,
    InvalidUsage,
    InvalidDescription,
    InvalidParamName,
    DuplicateParam,
    InvalidParamType,
    InvalidEnum,
    InvalidDefault,
    InvalidVariadic,
    InvalidParamOrder,
    TooManyParams,
};

/// Reject a descriptor that cannot be represented consistently by both binders and by
/// `sys.help`. This runs at registration, not per call.
pub fn validateDescriptor(descriptor: Descriptor) DescriptorError!void {
    validateName(descriptor.name) catch return error.InvalidName;

    if (descriptor.summary.len == 0) return error.EmptySummary;
    if (!singleLine(descriptor.summary)) return error.InvalidSummary;
    if (descriptor.usage.len == 0) return error.EmptyUsage;
    if (!singleLine(descriptor.usage)) return error.InvalidUsage;
    if (descriptor.description) |description| {
        if (std.mem.indexOfScalar(u8, description, 0) != null) return error.InvalidDescription;
    }

    if (descriptor.params.len > 4096) return error.TooManyParams;

    var saw_optional_positional = false;
    var saw_variadic = false;
    for (descriptor.params, 0..) |param, i| {
        if (!validParamName(param.name)) return error.InvalidParamName;
        for (descriptor.params[0..i]) |previous| {
            if (std.mem.eql(u8, previous.name, param.name)) return error.DuplicateParam;
        }

        if (param.type == .enumeration) {
            if (param.values.len == 0) return error.InvalidEnum;
            for (param.values, 0..) |value, vi| {
                if (value.len == 0 or std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidEnum;
                for (param.values[0..vi]) |previous| {
                    if (std.mem.eql(u8, previous, value)) return error.InvalidEnum;
                }
            }
        } else if (param.values.len != 0) {
            return error.InvalidEnum;
        }

        if (param.default) |value| {
            const matches = switch (value) {
                .string => param.type == .string,
                .path => param.type == .path,
                .enumeration => param.type == .enumeration,
                .int => param.type == .int,
                .uint => param.type == .uint,
                .bool => param.type == .bool,
            };
            if (!matches) return error.InvalidDefault;
            switch (value) {
                .enumeration => |s| {
                    var found = false;
                    for (param.values) |allowed| {
                        if (std.mem.eql(u8, allowed, s)) found = true;
                    }
                    if (!found) return error.InvalidDefault;
                },
                else => {},
            }
        }

        if (param.variadic) {
            if (param.kind != .positional) return error.InvalidVariadic;
            if (i + 1 != descriptor.params.len) return error.InvalidVariadic;
            if (saw_variadic) return error.InvalidVariadic;
            saw_variadic = true;
        }

        if (param.kind == .positional and !param.variadic) {
            if (saw_optional_positional and param.required) return error.InvalidParamOrder;
            if (!param.required) saw_optional_positional = true;
        }
    }
}

// --------------------------------------------------------------------------------------------- values

/// A bound scalar. `path` and `enum` values are `string` here: the descriptor's type is the
/// validator, and a handler reads the value the same way.
pub const Value = union(enum) {
    string: []const u8,
    int: i64,
    uint: u64,
    boolean: bool,
};

/// One value as it arrives in the named shape, before binding. Numbers stay JSON text so the
/// binder can apply the descriptor's int/uint rule without a lossy float round-trip.
pub const ParamInput = union(enum) {
    string: []const u8,
    number: []const u8,
    boolean: bool,
    array: []const ParamInput,
    null,
};

pub const NamedParam = struct {
    name: []const u8,
    value: ParamInput,
};

/// The result of binding one call. A name maps to zero, one or many values; scalars are a
/// one-element slice, repeated and variadic parameters keep their order.
pub const Bindings = struct {
    map: std.StringHashMapUnmanaged([]const Value) = .empty,

    pub fn deinit(self: *Bindings, allocator: std.mem.Allocator) void {
        var it = self.map.iterator();
        while (it.next()) |entry| allocator.free(entry.value_ptr.*);
        self.map.deinit(allocator);
    }

    pub fn values(self: *const Bindings, name: []const u8) []const Value {
        return self.map.get(name) orelse &.{};
    }

    pub fn value(self: *const Bindings, name: []const u8) ?Value {
        const list = self.values(name);
        return if (list.len == 1) list[0] else null;
    }

    pub fn present(self: *const Bindings, name: []const u8) bool {
        return self.map.contains(name);
    }

    pub fn string(self: *const Bindings, name: []const u8) ?[]const u8 {
        const v = self.value(name) orelse return null;
        return switch (v) {
            .string => |s| s,
            else => null,
        };
    }

    pub fn int(self: *const Bindings, name: []const u8) ?i64 {
        const v = self.value(name) orelse return null;
        return switch (v) {
            .int => |n| n,
            else => null,
        };
    }

    pub fn uint(self: *const Bindings, name: []const u8) ?u64 {
        const v = self.value(name) orelse return null;
        return switch (v) {
            .uint => |n| n,
            else => null,
        };
    }

    pub fn boolean(self: *const Bindings, name: []const u8) ?bool {
        const v = self.value(name) orelse return null;
        return switch (v) {
            .boolean => |b| b,
            else => null,
        };
    }
};

/// The output sink a handler writes to. It never exposes stderr: a diagnostic is stdout bytes or
/// the daemon's log. A failed write means the client disconnected; `canceled` is the cooperative
/// kill signal for a long-running handler.
pub const Output = struct {
    writer: *Io.Writer,
    canceled: *std.atomic.Value(bool),
    failed: bool = false,

    pub fn write(self: *Output, bytes: []const u8) !void {
        if (self.failed) return error.Disconnected;
        self.writer.writeAll(bytes) catch |err| {
            self.failed = true;
            self.canceled.store(true, .release);
            return err;
        };
    }

    pub fn print(self: *Output, comptime fmt: []const u8, args: anytype) !void {
        if (self.failed) return error.Disconnected;
        self.writer.print(fmt, args) catch |err| {
            self.failed = true;
            self.canceled.store(true, .release);
            return err;
        };
    }

    pub fn flush(self: *Output) !void {
        if (self.failed) return error.Disconnected;
        self.writer.flush() catch |err| {
            self.failed = true;
            self.canceled.store(true, .release);
            return err;
        };
    }
};

/// Everything a handler gets. The framework fills it in; a handler reads parameters through the
/// convenience accessors and writes stdout through `write`/`print`.
pub const Resize = struct {
    rows: u32 = 0,
    cols: u32 = 0,
    width_px: u32 = 0,
    height_px: u32 = 0,
};

/// The client's report of its own standard streams: true means that stream is a terminal
/// (or a terminal-emulator surface, for the browser). `null` on `Context` means the client did
/// not report it, which is different from "all three are pipes".
pub const Tty = struct {
    stdin: bool = false,
    stdout: bool = false,
    stderr: bool = false,
};

pub const ResizeHandler = *const fn (
    context: *Context,
    rows: u32,
    cols: u32,
    width_px: u32,
    height_px: u32,
) void;
pub const CancelHandler = *const fn (context: *Context) void;

pub const Context = struct {
    allocator: std.mem.Allocator,
    io: Io,
    registry: *const Registry,
    /// The bytes after the request line. Reading is the command's business; a command that
    /// ignores stdin leaves it unread and the server closes the connection afterwards.
    stdin: *Io.Reader,
    out: Output,
    cwd: []const u8,
    /// Parse-time environment. Informational: a command opts in by reading it, and the framework
    /// never logs or echoes it.
    env: []const EnvEntry = &.{},
    /// Client-reported stdio shape. Informational, like `env`: a handler opts in, and the
    /// framework never treats it as an authorization decision. `null` when the request carried
    /// no `tty` (or carried `null`).
    tty: ?Tty = null,
    bindings: *const Bindings = undefined,
    /// Binary-session control callbacks. A handler registers them through the setters below;
    /// the control thread reads them under the same mutex.
    on_resize: ?ResizeHandler = null,
    on_cancel: ?CancelHandler = null,
    latest_size: Resize = .{},
    control_mutex: Io.Mutex = .init,

    pub fn setOnResize(self: *Context, callback: ?ResizeHandler) void {
        self.control_mutex.lockUncancelable(self.io);
        defer self.control_mutex.unlock(self.io);
        self.on_resize = callback;
    }

    pub fn setOnCancel(self: *Context, callback: ?CancelHandler) void {
        self.control_mutex.lockUncancelable(self.io);
        defer self.control_mutex.unlock(self.io);
        self.on_cancel = callback;
    }

    pub fn setSize(self: *Context, size: Resize) void {
        self.control_mutex.lockUncancelable(self.io);
        defer self.control_mutex.unlock(self.io);
        self.latest_size = size;
    }

    pub fn latestResize(self: *Context) Resize {
        self.control_mutex.lockUncancelable(self.io);
        defer self.control_mutex.unlock(self.io);
        return self.latest_size;
    }

    /// Store the latest size, then call the registered callback outside the lock. Called by the
    /// binary control path; a v1 session never calls it.
    pub fn invokeResize(self: *Context, size: Resize) void {
        self.control_mutex.lockUncancelable(self.io);
        self.latest_size = size;
        const callback = self.on_resize;
        self.control_mutex.unlock(self.io);
        if (callback) |callback_fn| {
            callback_fn(self, size.rows, size.cols, size.width_px, size.height_px);
        }
    }

    pub fn invokeCancel(self: *Context) void {
        self.control_mutex.lockUncancelable(self.io);
        const callback = self.on_cancel;
        self.control_mutex.unlock(self.io);
        if (callback) |callback_fn| callback_fn(self);
    }

    pub fn values(self: *const Context, name: []const u8) []const Value {
        return self.bindings.values(name);
    }

    pub fn value(self: *const Context, name: []const u8) ?Value {
        return self.bindings.value(name);
    }

    pub fn present(self: *const Context, name: []const u8) bool {
        return self.bindings.present(name);
    }

    pub fn string(self: *const Context, name: []const u8) ?[]const u8 {
        return self.bindings.string(name);
    }

    pub fn int(self: *const Context, name: []const u8) ?i64 {
        return self.bindings.int(name);
    }

    pub fn uint(self: *const Context, name: []const u8) ?u64 {
        return self.bindings.uint(name);
    }

    pub fn boolean(self: *const Context, name: []const u8) ?bool {
        return self.bindings.boolean(name);
    }

    pub fn envGet(self: *const Context, name: []const u8) ?[]const u8 {
        for (self.env) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.value;
        }
        return null;
    }

    pub fn write(self: *Context, bytes: []const u8) !void {
        return self.out.write(bytes);
    }

    pub fn print(self: *Context, comptime fmt: []const u8, args: anytype) !void {
        return self.out.print(fmt, args);
    }

    pub fn flush(self: *Context) !void {
        return self.out.flush();
    }

    /// Resolve a relative path parameter against the request's authoritative `cwd`. The result is
    /// allocated from the request arena.
    pub fn resolvePath(self: *Context, path: []const u8) ![]u8 {
        if (std.fs.path.isAbsolute(path)) return self.allocator.dupe(u8, path);
        return std.fs.path.join(self.allocator, &.{ self.cwd, path });
    }
};

pub const EnvEntry = struct {
    name: []const u8,
    value: []const u8,
};

// --------------------------------------------------------------------------------------------- registry

pub const Registry = struct {
    allocator: std.mem.Allocator,
    daemon_name: []const u8,
    daemon_version: []const u8,
    commands: std.ArrayList(Command) = .empty,

    pub fn init(
        allocator: std.mem.Allocator,
        daemon_name: []const u8,
        daemon_version: []const u8,
    ) !Registry {
        var self = Registry{
            .allocator = allocator,
            .daemon_name = daemon_name,
            .daemon_version = daemon_version,
        };
        errdefer self.deinit();
        try self.commands.append(allocator, .{
            .descriptor = helpDescriptor(),
            .handler = helpHandler,
        });
        return self;
    }

    pub fn deinit(self: *Registry) void {
        self.commands.deinit(self.allocator);
    }

    pub fn add(self: *Registry, descriptor: Descriptor, handler: Handler) !void {
        try validateDescriptor(descriptor);
        if (isReservedName(descriptor.name)) return error.ReservedName;
        for (self.commands.items) |command| {
            if (std.mem.eql(u8, command.descriptor.name, descriptor.name)) {
                return error.DuplicateCommand;
            }
        }
        try self.commands.append(self.allocator, .{ .descriptor = descriptor, .handler = handler });
    }

    pub fn find(self: *const Registry, name: []const u8) ?*const Command {
        for (self.commands.items) |*command| {
            if (std.mem.eql(u8, command.descriptor.name, name)) return command;
        }
        return null;
    }

    /// The commands sorted by name. The caller frees the slice. Used by `sys.help`.
    fn sorted(self: *const Registry) ![]*const Command {
        const list = try self.allocator.alloc(*const Command, self.commands.items.len);
        for (self.commands.items, list) |*command, *slot| slot.* = command;
        std.mem.sort(*const Command, list, {}, lessByName);
        return list;
    }

    /// `sys.help --json`: the complete descriptor envelope.
    pub fn writeHelpJson(self: *const Registry, writer: *Io.Writer) !void {
        try writer.writeAll("{\"schema\":");
        try writer.print("{d}", .{schema_version});
        try writer.writeAll(",\"protocol\":");
        try writer.print("{d}", .{protocol_version});
        try writer.writeAll(",\"daemon\":{\"name\":");
        try writeJsonString(writer, self.daemon_name);
        try writer.writeAll(",\"version\":");
        try writeJsonString(writer, self.daemon_version);
        try writer.writeAll("},\"commands\":[");

        const list = try self.sorted();
        defer self.allocator.free(list);
        for (list, 0..) |command, i| {
            if (i != 0) try writer.writeByte(',');
            try writeCommandJson(writer, command.descriptor);
        }
        try writer.writeAll("]}");
    }

    /// `sys.help --names`: one name per LF line, sorted. Hidden commands are omitted, which is
    /// the recommended daemon choice (TINY-PROTOCOL.md §4).
    pub fn writeNames(self: *const Registry, writer: *Io.Writer) !void {
        const list = try self.sorted();
        defer self.allocator.free(list);
        for (list) |command| {
            if (command.descriptor.hidden) continue;
            try writer.writeAll(command.descriptor.name);
            try writer.writeByte('\n');
        }
    }

    /// `sys.help --info`: `name<TAB>summary` per LF line, sorted. Hidden commands are omitted.
    pub fn writeInfo(self: *const Registry, writer: *Io.Writer) !void {
        const list = try self.sorted();
        defer self.allocator.free(list);
        for (list) |command| {
            if (command.descriptor.hidden) continue;
            try writer.writeAll(command.descriptor.name);
            try writer.writeByte('\t');
            try writer.writeAll(command.descriptor.summary);
            try writer.writeByte('\n');
        }
    }
};

fn lessByName(_: void, a: *const Command, b: *const Command) bool {
    return std.mem.lessThan(u8, a.descriptor.name, b.descriptor.name);
}

fn writeJsonString(writer: *Io.Writer, s: []const u8) !void {
    const hex = "0123456789abcdef";
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x08 => try writer.writeAll("\\b"),
            0x0c => try writer.writeAll("\\f"),
            else => {
                if (c < 0x20) {
                    try writer.writeAll("\\u00");
                    try writer.writeByte(hex[c >> 4]);
                    try writer.writeByte(hex[c & 0xf]);
                } else {
                    try writer.writeByte(c);
                }
            },
        }
    }
    try writer.writeByte('"');
}

fn writeDefault(writer: *Io.Writer, value: Default) !void {
    switch (value) {
        .string => |s| try writeJsonString(writer, s),
        .path => |s| try writeJsonString(writer, s),
        .enumeration => |s| try writeJsonString(writer, s),
        .int => |n| try writer.print("{d}", .{n}),
        .uint => |n| try writer.print("{d}", .{n}),
        .bool => |b| try writer.writeAll(if (b) "true" else "false"),
    }
}

fn writeCommandJson(writer: *Io.Writer, descriptor: Descriptor) !void {
    try writer.writeAll("{\"name\":");
    try writeJsonString(writer, descriptor.name);
    try writer.writeAll(",\"summary\":");
    try writeJsonString(writer, descriptor.summary);
    try writer.writeAll(",\"usage\":");
    try writeJsonString(writer, descriptor.usage);
    if (descriptor.description) |description| {
        try writer.writeAll(",\"description\":");
        try writeJsonString(writer, description);
    }
    try writer.writeAll(",\"params\":[");
    for (descriptor.params, 0..) |param, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.writeAll("{\"name\":");
        try writeJsonString(writer, param.name);
        try writer.writeAll(",\"kind\":");
        try writeJsonString(writer, @tagName(param.kind));
        try writer.writeAll(",\"type\":");
        try writeJsonString(writer, param.type.wireName());
        try writer.writeAll(",\"required\":");
        try writer.writeAll(if (param.required) "true" else "false");
        if (param.default) |value| {
            try writer.writeAll(",\"default\":");
            try writeDefault(writer, value);
        }
        if (param.repeatable) try writer.writeAll(",\"repeatable\":true");
        if (param.variadic) try writer.writeAll(",\"variadic\":true");
        if (param.values.len != 0) {
            try writer.writeAll(",\"values\":[");
            for (param.values, 0..) |value, vi| {
                if (vi != 0) try writer.writeByte(',');
                try writeJsonString(writer, value);
            }
            try writer.writeByte(']');
        }
        if (param.summary) |summary| {
            try writer.writeAll(",\"summary\":");
            try writeJsonString(writer, summary);
        }
        try writer.writeByte('}');
    }
    try writer.writeAll("],\"output\":");
    try writeJsonString(writer, @tagName(descriptor.output));
    try writer.writeAll(",\"streaming\":");
    try writer.writeAll(if (descriptor.streaming) "true" else "false");
    try writer.writeAll(",\"mutating\":");
    try writer.writeAll(if (descriptor.mutating) "true" else "false");
    try writer.writeAll(",\"hidden\":");
    try writer.writeAll(if (descriptor.hidden) "true" else "false");
    try writer.writeAll(",\"deprecated\":");
    try writer.writeAll(if (descriptor.deprecated) "true" else "false");
    try writer.writeByte('}');
}

// --------------------------------------------------------------------------------------------- binding

pub const CallShape = union(enum) {
    args: []const []const u8,
    params: []const NamedParam,
};

pub const BindError = error{
    InvalidParams,
    OutOfMemory,
};

pub const UnknownCommand = error{UnknownCommand};

/// One command resolved and bound. `bindings` lives until `deinit`; the handler is invoked with
/// it through `Context.bindings`.
pub const Prepared = struct {
    command: *const Command,
    bindings: Bindings,

    pub fn deinit(self: *Prepared, allocator: std.mem.Allocator) void {
        self.bindings.deinit(allocator);
    }
};

pub const PrepareError = UnknownCommand || BindError;

/// Resolve `name` and bind `shape` against its descriptor. `diagnostics` receives one human line
/// on rejection; the server turns it into the status-2 error text.
pub fn prepare(
    registry: *const Registry,
    allocator: std.mem.Allocator,
    name: []const u8,
    shape: CallShape,
    diagnostics: *std.ArrayList(u8),
) PrepareError!Prepared {
    if (!isValidName(name)) {
        diagnostics.print(allocator, "invalid command name: {s}\n", .{name}) catch {};
        return error.UnknownCommand;
    }
    const command = registry.find(name) orelse {
        diagnostics.print(allocator, "unknown command: {s}\n", .{name}) catch {};
        return error.UnknownCommand;
    };

    var bindings: Bindings = .{};
    errdefer bindings.deinit(allocator);
    switch (shape) {
        .args => |argv| try bindArgs(command, allocator, argv, &bindings, diagnostics),
        .params => |params| try bindParams(command, allocator, params, &bindings, diagnostics),
    }
    return .{ .command = command, .bindings = bindings };
}

fn fail(
    diagnostics: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    comptime fmt: []const u8,
    args: anytype,
) BindError {
    diagnostics.print(allocator, fmt, args) catch {};
    return error.InvalidParams;
}

/// Call the handler. A handler error is a command failure (status 1), not a protocol error: the
/// request was valid, the command's work was not. `diagnostics` receives the failure text, which
/// a buffered command appends to its stdout; a streaming command has already sent status `0`.
pub fn invoke(prepared: *const Prepared, context: *Context, diagnostics: *std.ArrayList(u8)) i32 {
    context.bindings = &prepared.bindings;
    return prepared.command.handler(context) catch |err| {
        diagnostics.print(context.allocator, "command failed: {s}\n", .{@errorName(err)}) catch {};
        return 1;
    };
}

const Lists = []std.ArrayList(Value);

fn initLists(allocator: std.mem.Allocator, count: usize) !Lists {
    const lists = try allocator.alloc(std.ArrayList(Value), count);
    for (lists) |*list| list.* = .empty;
    return lists;
}

fn deinitLists(lists: Lists, allocator: std.mem.Allocator) void {
    for (lists) |*list| list.deinit(allocator);
    allocator.free(lists);
}

fn paramIndex(descriptor: Descriptor, name: []const u8) ?usize {
    for (descriptor.params, 0..) |param, i| {
        if (std.mem.eql(u8, param.name, name)) return i;
    }
    return null;
}

fn appendScalar(
    param: Param,
    list: *std.ArrayList(Value),
    allocator: std.mem.Allocator,
    text: []const u8,
    diagnostics: *std.ArrayList(u8),
) BindError!void {
    const value = parseArgvScalar(param, text) catch {
        return fail(diagnostics, allocator, "invalid value for {s}: {s}\n", .{ param.name, text });
    };
    list.append(allocator, value) catch return error.OutOfMemory;
}

fn parseArgvScalar(param: Param, text: []const u8) error{InvalidValue}!Value {
    switch (param.type) {
        .string, .path => return .{ .string = text },
        .enumeration => {
            for (param.values) |allowed| {
                if (std.mem.eql(u8, allowed, text)) return .{ .string = text };
            }
            return error.InvalidValue;
        },
        .int => return .{ .int = std.fmt.parseInt(i64, text, 10) catch return error.InvalidValue },
        .uint => return .{ .uint = std.fmt.parseInt(u64, text, 10) catch return error.InvalidValue },
        .bool => {
            if (std.mem.eql(u8, text, "true")) return .{ .boolean = true };
            if (std.mem.eql(u8, text, "false")) return .{ .boolean = false };
            return error.InvalidValue;
        },
    }
}

fn bindArgs(
    command: *const Command,
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    out: *Bindings,
    diagnostics: *std.ArrayList(u8),
) BindError!void {
    const params = command.descriptor.params;
    const lists = initLists(allocator, params.len) catch return error.OutOfMemory;
    defer deinitLists(lists, allocator);

    var positional_cursor: usize = 0;
    var literal = false;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const token = argv[i];

        if (!literal and token.len >= 2 and token[0] == '-' and token[1] == '-') {
            if (token.len == 2) {
                literal = true;
                continue;
            }
            const body = token[2..];
            const eq = std.mem.indexOfScalar(u8, body, '=');
            const name = if (eq) |at| body[0..at] else body;
            const inline_value: ?[]const u8 = if (eq) |at| body[at + 1 ..] else null;

            const index = paramIndex(command.descriptor, name) orelse {
                return fail(diagnostics, allocator, "unknown flag: --{s}\n", .{name});
            };
            const param = params[index];
            if (param.kind != .flag) {
                return fail(diagnostics, allocator, "--{s} is positional, not a flag\n", .{name});
            }
            if (param.type == .bool) {
                try appendScalar(param, &lists[index], allocator, inline_value orelse "true", diagnostics);
            } else {
                var value = inline_value;
                if (value == null) {
                    i += 1;
                    if (i >= argv.len) {
                        return fail(diagnostics, allocator, "--{s} needs a value\n", .{name});
                    }
                    value = argv[i];
                }
                try appendScalar(param, &lists[index], allocator, value.?, diagnostics);
            }
            continue;
        }

        // A positional. The next positional descriptor decides whether it is variadic.
        const index = nextPositional(params, &positional_cursor) orelse {
            return fail(diagnostics, allocator, "unexpected argument: {s}\n", .{token});
        };
        const param = params[index];
        try appendScalar(param, &lists[index], allocator, token, diagnostics);

        if (param.variadic) {
            // The variadic consumes the rest, including tokens that look like flags.
            i += 1;
            while (i < argv.len) : (i += 1) {
                try appendScalar(param, &lists[index], allocator, argv[i], diagnostics);
            }
            break;
        }
    }

    try finishLists(command, allocator, lists, out, diagnostics);
}

fn nextPositional(params: []const Param, cursor: *usize) ?usize {
    var i = cursor.*;
    while (i < params.len) : (i += 1) {
        if (params[i].kind == .positional) {
            cursor.* = i + 1;
            return i;
        }
    }
    return null;
}

fn bindParams(
    command: *const Command,
    allocator: std.mem.Allocator,
    params: []const NamedParam,
    out: *Bindings,
    diagnostics: *std.ArrayList(u8),
) BindError!void {
    const lists = initLists(allocator, command.descriptor.params.len) catch return error.OutOfMemory;
    defer deinitLists(lists, allocator);

    for (params) |named| {
        const index = paramIndex(command.descriptor, named.name) orelse {
            return fail(diagnostics, allocator, "unknown parameter: {s}\n", .{named.name});
        };
        const param = command.descriptor.params[index];
        switch (named.value) {
            .array => |items| {
                if (!param.repeatable and !param.variadic) {
                    return fail(diagnostics, allocator, "{s} takes one value, not an array\n", .{named.name});
                }
                for (items) |item| {
                    try appendInput(param, &lists[index], allocator, item, diagnostics);
                }
            },
            else => {
                if (param.repeatable or param.variadic) {
                    return fail(diagnostics, allocator, "{s} takes an array\n", .{named.name});
                }
                try appendInput(param, &lists[index], allocator, named.value, diagnostics);
            },
        }
    }

    try finishLists(command, allocator, lists, out, diagnostics);
}

fn appendInput(
    param: Param,
    list: *std.ArrayList(Value),
    allocator: std.mem.Allocator,
    input: ParamInput,
    diagnostics: *std.ArrayList(u8),
) BindError!void {
    const value: Value = switch (input) {
        .string => |s| switch (param.type) {
            .string, .path => .{ .string = s },
            .enumeration => blk: {
                for (param.values) |allowed| {
                    if (std.mem.eql(u8, allowed, s)) break :blk .{ .string = s };
                }
                return fail(diagnostics, allocator, "invalid value for {s}: {s}\n", .{ param.name, s });
            },
            else => return fail(diagnostics, allocator, "{s} expects a {s} value\n", .{ param.name, param.type.wireName() }),
        },
        .number => |text| switch (param.type) {
            .int => .{ .int = std.fmt.parseInt(i64, text, 10) catch
                return fail(diagnostics, allocator, "invalid integer for {s}: {s}\n", .{ param.name, text }) },
            .uint => .{ .uint = std.fmt.parseInt(u64, text, 10) catch
                return fail(diagnostics, allocator, "invalid unsigned integer for {s}: {s}\n", .{ param.name, text }) },
            else => return fail(diagnostics, allocator, "{s} expects a {s} value\n", .{ param.name, param.type.wireName() }),
        },
        .boolean => |b| switch (param.type) {
            .bool => .{ .boolean = b },
            else => return fail(diagnostics, allocator, "{s} expects a {s} value\n", .{ param.name, param.type.wireName() }),
        },
        .array, .null => return fail(diagnostics, allocator, "invalid value for {s}\n", .{param.name}),
    };
    list.append(allocator, value) catch return error.OutOfMemory;
}

/// One place where both shapes converge: apply defaults, enforce required, reject a repeated
/// scalar, and move the collected values into the bindings.
fn finishLists(
    command: *const Command,
    allocator: std.mem.Allocator,
    lists: Lists,
    out: *Bindings,
    diagnostics: *std.ArrayList(u8),
) BindError!void {
    for (command.descriptor.params, 0..) |param, i| {
        if (lists[i].items.len == 0) {
            if (param.default) |default| {
                const slice = allocator.alloc(Value, 1) catch return error.OutOfMemory;
                slice[0] = defaultAsValue(default);
                out.map.put(allocator, param.name, slice) catch {
                    allocator.free(slice);
                    return error.OutOfMemory;
                };
            } else if (param.required) {
                return fail(diagnostics, allocator, "missing required parameter: {s}\n", .{param.name});
            }
            continue;
        }

        if (!param.repeatable and !param.variadic and lists[i].items.len > 1) {
            return fail(diagnostics, allocator, "{s} may only be given once\n", .{param.name});
        }

        const slice = lists[i].toOwnedSlice(allocator) catch return error.OutOfMemory;
        out.map.put(allocator, param.name, slice) catch {
            allocator.free(slice);
            return error.OutOfMemory;
        };
    }
}

fn defaultAsValue(default: Default) Value {
    return switch (default) {
        .string => |s| .{ .string = s },
        .path => |s| .{ .string = s },
        .enumeration => |s| .{ .string = s },
        .int => |n| .{ .int = n },
        .uint => |n| .{ .uint = n },
        .bool => |b| .{ .boolean = b },
    };
}

// --------------------------------------------------------------------------------------------- sys.help

fn helpDescriptor() Descriptor {
    return .{
        .name = "sys.help",
        .summary = "Describe the commands this daemon serves",
        .usage = "sys.help [--json|--names|--info]",
        .description =
        \\Without a flag: one "name<TAB>summary" line per command. --names prints names only,
        \\--json prints the full descriptor envelope. At most one flag may be given.
        ,
        .params = &.{
            .{ .name = "json", .kind = .flag, .type = .bool, .summary = "the full descriptor envelope as JSON" },
            .{ .name = "names", .kind = .flag, .type = .bool, .summary = "one command name per line" },
            .{ .name = "info", .kind = .flag, .type = .bool, .summary = "name<TAB>summary per line (the default)" },
        },
        .output = .text,
    };
}

fn helpHandler(context: *Context) anyerror!i32 {
    const json = context.boolean("json") orelse false;
    const names = context.boolean("names") orelse false;
    const info = context.boolean("info") orelse false;

    var modes: usize = 0;
    if (json) modes += 1;
    if (names) modes += 1;
    if (info) modes += 1;
    if (modes > 1) {
        try context.print("sys.help: at most one of --json, --names, --info may be given\n", .{});
        return 2;
    }

    if (json) {
        try context.registry.writeHelpJson(context.out.writer);
    } else if (names) {
        try context.registry.writeNames(context.out.writer);
    } else {
        // `--info` and no flag are the same mode.
        try context.registry.writeInfo(context.out.writer);
    }
    return 0;
}

// --------------------------------------------------------------------------------------------- tests

const test_command = Descriptor{
    .name = "sample",
    .summary = "A sample command",
    .usage = "sample [--limit N] [--tag T]... [--verbose] [path]",
    .params = &.{
        .{ .name = "path", .kind = .positional, .type = .path, .default = .{ .path = "." } },
        .{ .name = "limit", .kind = .flag, .type = .uint, .default = .{ .uint = 0 } },
        .{ .name = "tag", .kind = .flag, .type = .string, .repeatable = true },
        .{ .name = "verbose", .kind = .flag, .type = .bool },
    },
};

fn sampleHandler(_: *Context) anyerror!i32 {
    return 0;
}

fn testRegistry() !Registry {
    var registry = try Registry.init(std.testing.allocator, "test-daemon", "9.9.9");
    errdefer registry.deinit();
    try registry.add(test_command, sampleHandler);
    return registry;
}

fn bindForTest(
    registry: *const Registry,
    shape: CallShape,
) !struct { prepared: Prepared, diagnostics: std.ArrayList(u8) } {
    var diagnostics: std.ArrayList(u8) = .empty;
    errdefer diagnostics.deinit(std.testing.allocator);
    const prepared = try prepare(registry, std.testing.allocator, "sample", shape, &diagnostics);
    return .{ .prepared = prepared, .diagnostics = diagnostics };
}

test "the command grammar is dot-separated identifiers" {
    for ([_][]const u8{ "scan", "git.status", "a.b.c", "A-b.C9", "sys.help" }) |name| {
        try std.testing.expect(isValidName(name));
    }
    for ([_][]const u8{
        "",       "1scan",  "scan.", ".scan", "a..b", "a_b", "a/b", "a\\b", "a b",
        "scan\n", "sys..x",
    }) |name| {
        try std.testing.expect(!isValidName(name));
    }
    var too_long: [65]u8 = undefined;
    @memset(&too_long, 'a');
    try std.testing.expect(!isValidName(&too_long));
    var just_short_enough: [64]u8 = undefined;
    @memset(&just_short_enough, 'a');
    try std.testing.expect(isValidName(&just_short_enough));
    try std.testing.expect(isReservedName("sys"));
    try std.testing.expect(isReservedName("sys.help"));
    try std.testing.expect(!isReservedName("Sys.help"));
}

test "descriptor validation rejects the shapes the binders cannot share" {
    var registry = try testRegistry();
    defer registry.deinit();

    const duplicate = Descriptor{
        .name = "dup",
        .summary = "x",
        .usage = "dup",
        .params = &.{
            .{ .name = "a", .kind = .positional },
            .{ .name = "a", .kind = .flag },
        },
    };
    try std.testing.expectError(error.DuplicateParam, registry.add(duplicate, sampleHandler));

    const optional_then_required = Descriptor{
        .name = "order",
        .summary = "x",
        .usage = "order [a] b",
        .params = &.{
            .{ .name = "a", .kind = .positional },
            .{ .name = "b", .kind = .positional, .required = true },
        },
    };
    try std.testing.expectError(error.InvalidParamOrder, registry.add(optional_then_required, sampleHandler));

    const variadic_not_last = Descriptor{
        .name = "var",
        .summary = "x",
        .usage = "var a... b",
        .params = &.{
            .{ .name = "a", .kind = .positional, .variadic = true },
            .{ .name = "b", .kind = .positional },
        },
    };
    try std.testing.expectError(error.InvalidVariadic, registry.add(variadic_not_last, sampleHandler));

    const bad_enum = Descriptor{
        .name = "enum",
        .summary = "x",
        .usage = "enum --mode M",
        .params = &.{.{ .name = "mode", .kind = .flag, .type = .enumeration }},
    };
    try std.testing.expectError(error.InvalidEnum, registry.add(bad_enum, sampleHandler));

    const reserved = Descriptor{ .name = "sys.extra", .summary = "x", .usage = "sys.extra" };
    try std.testing.expectError(error.ReservedName, registry.add(reserved, sampleHandler));

    try std.testing.expectError(error.InvalidName, registry.add(.{
        .name = "bad_name",
        .summary = "x",
        .usage = "bad_name",
    }, sampleHandler));
}

test "the argv and named binders agree" {
    var registry = try testRegistry();
    defer registry.deinit();

    var args = try bindForTest(&registry, .{ .args = &.{ "--limit", "10", "--tag", "a", "--tag", "b", "--verbose", "." } });
    defer args.prepared.deinit(std.testing.allocator);
    defer args.diagnostics.deinit(std.testing.allocator);

    var params = try bindForTest(&registry, .{ .params = &.{
        .{ .name = "limit", .value = .{ .number = "10" } },
        .{ .name = "tag", .value = .{ .array = &.{ .{ .string = "a" }, .{ .string = "b" } } } },
        .{ .name = "verbose", .value = .{ .boolean = true } },
        .{ .name = "path", .value = .{ .string = "." } },
    } });
    defer params.prepared.deinit(std.testing.allocator);
    defer params.diagnostics.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(".", args.prepared.bindings.string("path").?);
    try std.testing.expectEqual(@as(u64, 10), args.prepared.bindings.uint("limit").?);
    try std.testing.expect(args.prepared.bindings.boolean("verbose").?);
    try std.testing.expectEqual(@as(usize, 2), args.prepared.bindings.values("tag").len);

    try std.testing.expectEqualStrings(".", params.prepared.bindings.string("path").?);
    try std.testing.expectEqual(@as(u64, 10), params.prepared.bindings.uint("limit").?);
    try std.testing.expect(params.prepared.bindings.boolean("verbose").?);
    try std.testing.expectEqual(@as(usize, 2), params.prepared.bindings.values("tag").len);
}

test "both binders apply the same defaults" {
    var registry = try testRegistry();
    defer registry.deinit();

    var args = try bindForTest(&registry, .{ .args = &.{} });
    defer args.prepared.deinit(std.testing.allocator);
    defer args.diagnostics.deinit(std.testing.allocator);

    var params = try bindForTest(&registry, .{ .params = &.{} });
    defer params.prepared.deinit(std.testing.allocator);
    defer params.diagnostics.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(".", args.prepared.bindings.string("path").?);
    try std.testing.expectEqual(@as(u64, 0), args.prepared.bindings.uint("limit").?);
    try std.testing.expect(!args.prepared.bindings.present("tag"));

    try std.testing.expectEqualStrings(".", params.prepared.bindings.string("path").?);
    try std.testing.expectEqual(@as(u64, 0), params.prepared.bindings.uint("limit").?);
    try std.testing.expect(!params.prepared.bindings.present("tag"));
}

test "both binders reject unknown and mistyped values" {
    var registry = try testRegistry();
    defer registry.deinit();

    {
        var diagnostics: std.ArrayList(u8) = .empty;
        defer diagnostics.deinit(std.testing.allocator);
        try std.testing.expectError(
            error.InvalidParams,
            prepare(&registry, std.testing.allocator, "sample", .{ .args = &.{"--nope"} }, &diagnostics),
        );
        try std.testing.expect(std.mem.indexOf(u8, diagnostics.items, "unknown flag") != null);
    }
    {
        var diagnostics: std.ArrayList(u8) = .empty;
        defer diagnostics.deinit(std.testing.allocator);
        try std.testing.expectError(
            error.InvalidParams,
            prepare(&registry, std.testing.allocator, "sample", .{ .args = &.{ "--limit", "ten" } }, &diagnostics),
        );
        try std.testing.expect(std.mem.indexOf(u8, diagnostics.items, "invalid value") != null);
    }
    {
        var diagnostics: std.ArrayList(u8) = .empty;
        defer diagnostics.deinit(std.testing.allocator);
        try std.testing.expectError(
            error.InvalidParams,
            prepare(&registry, std.testing.allocator, "sample", .{ .params = &.{
                .{ .name = "limit", .value = .{ .string = "ten" } },
            } }, &diagnostics),
        );
        try std.testing.expect(std.mem.indexOf(u8, diagnostics.items, "expects a") != null);
    }
    {
        var diagnostics: std.ArrayList(u8) = .empty;
        defer diagnostics.deinit(std.testing.allocator);
        try std.testing.expectError(
            error.InvalidParams,
            prepare(&registry, std.testing.allocator, "sample", .{ .params = &.{
                .{ .name = "nope", .value = .{ .boolean = true } },
            } }, &diagnostics),
        );
        try std.testing.expect(std.mem.indexOf(u8, diagnostics.items, "unknown parameter") != null);
    }
    {
        var diagnostics: std.ArrayList(u8) = .empty;
        defer diagnostics.deinit(std.testing.allocator);
        try std.testing.expectError(
            error.InvalidParams,
            prepare(&registry, std.testing.allocator, "sample", .{ .args = &.{ "a", "b" } }, &diagnostics),
        );
        try std.testing.expect(std.mem.indexOf(u8, diagnostics.items, "unexpected argument") != null);
    }
    {
        var diagnostics: std.ArrayList(u8) = .empty;
        defer diagnostics.deinit(std.testing.allocator);
        try std.testing.expectError(
            error.UnknownCommand,
            prepare(&registry, std.testing.allocator, "nope", .{ .args = &.{} }, &diagnostics),
        );
        try std.testing.expect(std.mem.indexOf(u8, diagnostics.items, "unknown command") != null);
    }
}

test "argv bool flags and literal arguments" {
    var registry = try testRegistry();
    defer registry.deinit();

    var bound = try bindForTest(&registry, .{ .args = &.{ "--verbose=false", "--", "--limit" } });
    defer bound.prepared.deinit(std.testing.allocator);
    defer bound.diagnostics.deinit(std.testing.allocator);

    try std.testing.expect(!bound.prepared.bindings.boolean("verbose").?);
    try std.testing.expectEqualStrings("--limit", bound.prepared.bindings.string("path").?);
}

test "sys.help lists commands sorted and omits hidden ones" {
    var registry = try testRegistry();
    defer registry.deinit();
    try registry.add(.{
        .name = "hidden.thing",
        .summary = "hidden",
        .usage = "hidden.thing",
        .hidden = true,
    }, sampleHandler);

    var output = Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();

    try registry.writeNames(&output.writer);
    try std.testing.expectEqualStrings("sample\nsys.help\n", output.written());

    output.writer.end = 0;
    try registry.writeInfo(&output.writer);
    try std.testing.expectEqualStrings(
        "sample\tA sample command\nsys.help\tDescribe the commands this daemon serves\n",
        output.written(),
    );

    output.writer.end = 0;
    try registry.writeHelpJson(&output.writer);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, output.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("schema").?.integer);
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("protocol").?.integer);
    try std.testing.expectEqualStrings("test-daemon", parsed.value.object.get("daemon").?.object.get("name").?.string);
    const commands = parsed.value.object.get("commands").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), commands.len);
    try std.testing.expectEqualStrings("hidden.thing", commands[0].object.get("name").?.string);
    try std.testing.expect(commands[0].object.get("hidden").?.bool);
    try std.testing.expectEqualStrings("sample", commands[1].object.get("name").?.string);
    try std.testing.expectEqualStrings("sys.help", commands[2].object.get("name").?.string);
}
