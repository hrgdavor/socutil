// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
//! The optional `--config` file: listener, static mounts and configured sockets.
//!
//! This is deliberately strict. Unknown keys and duplicate keys are errors at every level, socket
//! paths must be absolute, static directories must exist, and the listener must stay on loopback.
//! The config is trusted input; requests are not, and a request still names a socket, never a path.
//!
//! See plans/http-patterns.md for the contract.

const std = @import("std");
const Io = std.Io;

pub const Protocol = enum {
    raw,
    socutil,
    binary,
};

pub const Socket = struct {
    /// The public selector used by `/api/...?name=`.
    name: []const u8,
    /// The exact absolute Unix socket path; never accepted from a request.
    path: []const u8,
    protocol: Protocol = .raw,
    /// Binary mode only: trusted request metadata used to build the browser HELLO.
    command: ?[]const u8 = null,
    args: []const []const u8 = &.{},
    cwd: []const u8 = "/",
};

pub const StaticMount = struct {
    /// Canonical URL prefix: `/` or `/something`, without a trailing slash.
    url: []const u8,
    /// Canonical absolute directory on disk.
    dir: []const u8,
};

pub const Config = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 8765,
    static: []const StaticMount = &.{},
    sockets: []const Socket = &.{},
};

pub const max_config_bytes: usize = 1 << 20;

const RawListen = struct {
    host: ?[]const u8 = null,
    port: ?u16 = null,
};

const RawStatic = struct {
    url: []const u8,
    dir: []const u8,
};

const RawSocket = struct {
    name: []const u8,
    path: []const u8,
    protocol: Protocol = .raw,
    command: ?[]const u8 = null,
    args: ?[]const []const u8 = null,
    cwd: ?[]const u8 = null,
};

const RawConfig = struct {
    listen: ?RawListen = null,
    static: ?[]const RawStatic = null,
    sockets: ?[]const RawSocket = null,
};

/// The loopback-only rule, shared by config and CLI validation.
pub fn isLoopbackHost(host: []const u8) bool {
    return std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "::1") or
        std.ascii.eqlIgnoreCase(host, "localhost");
}

pub fn validSocketName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return false;
    }
    return true;
}

/// Load and validate a config file. The returned slices live in `allocator`.
pub fn load(io: Io, allocator: std.mem.Allocator, path: []const u8) !Config {
    const text = Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_config_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return error.ConfigTooLarge,
        else => return err,
    };

    const raw = std.json.parseFromSliceLeaky(RawConfig, allocator, text, .{}) catch |err| switch (err) {
        error.UnknownField => return error.UnknownField,
        error.DuplicateField => return error.DuplicateField,
        error.MissingField => return error.MissingField,
        error.InvalidEnumTag => return error.InvalidProtocol,
        error.Overflow => return error.InvalidPort,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };

    var config: Config = .{};
    if (raw.listen) |listen| {
        if (listen.host) |host| {
            if (!isLoopbackHost(host)) return error.InvalidHost;
            config.host = host;
        }
        if (listen.port) |port| config.port = port;
    }

    const config_dir = std.fs.path.dirname(path) orelse ".";

    if (raw.static) |entries| {
        const mounts = try allocator.alloc(StaticMount, entries.len);
        var count: usize = 0;
        var has_root = false;
        for (entries) |entry| {
            const url = try canonicalStaticUrl(allocator, entry.url);
            if (std.mem.eql(u8, url, "/")) {
                if (has_root) return error.DuplicateStaticRoot;
                has_root = true;
            }
            for (mounts[0..count]) |existing| {
                if (std.mem.eql(u8, existing.url, url)) return error.DuplicateStaticUrl;
            }

            const dir = try resolveStaticDir(io, allocator, config_dir, entry.dir);
            mounts[count] = .{ .url = url, .dir = dir };
            count += 1;
        }
        config.static = mounts[0..count];
    }

    if (raw.sockets) |entries| {
        const sockets = try allocator.alloc(Socket, entries.len);
        var count: usize = 0;
        for (entries) |entry| {
            if (!validSocketName(entry.name)) return error.InvalidSocketName;
            if (entry.path.len == 0 or !std.fs.path.isAbsolute(entry.path)) return error.RelativeSocketPath;
            if (std.mem.indexOfScalar(u8, entry.path, 0) != null) return error.RelativeSocketPath;
            for (sockets[0..count]) |existing| {
                if (std.mem.eql(u8, existing.name, entry.name)) return error.DuplicateSocketName;
                if (std.mem.eql(u8, existing.path, entry.path)) return error.DuplicateSocketPath;
            }

            var command: ?[]const u8 = null;
            var args: []const []const u8 = &.{};
            var cwd: []const u8 = "/";
            if (entry.protocol == .binary) {
                const binary_command = entry.command orelse return error.BinaryCommandRequired;
                if (binary_command.len == 0 or std.mem.indexOfScalar(u8, binary_command, 0) != null) {
                    return error.InvalidBinaryCommand;
                }
                command = binary_command;
                args = entry.args orelse &.{};
                for (args) |arg| {
                    if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidBinaryArgs;
                }
                cwd = entry.cwd orelse "/";
                if (cwd.len == 0 or !std.fs.path.isAbsolute(cwd) or
                    std.mem.indexOfScalar(u8, cwd, 0) != null)
                {
                    return error.InvalidBinaryCwd;
                }
            } else if (entry.command != null or entry.args != null or entry.cwd != null) {
                return error.BinaryFieldsOnNonBinary;
            }

            sockets[count] = .{
                .name = entry.name,
                .path = entry.path,
                .protocol = entry.protocol,
                .command = command,
                .args = args,
                .cwd = cwd,
            };
            count += 1;
        }
        config.sockets = sockets[0..count];
    }

    return config;
}

fn canonicalStaticUrl(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (raw.len == 0 or raw[0] != '/') return error.InvalidStaticUrl;
    for (raw) |c| {
        if (c == 0 or c == '\\' or c == '?' or c == '#' or c < 0x20) return error.InvalidStaticUrl;
    }
    if (std.mem.eql(u8, raw, "/api") or std.mem.startsWith(u8, raw, "/api/")) {
        return error.ReservedStaticUrl;
    }

    var end = raw.len;
    while (end > 1 and raw[end - 1] == '/') end -= 1;
    const url = raw[0..end];
    if (std.mem.eql(u8, url, "/")) return allocator.dupe(u8, "/");

    // Reject empty and dot segments in the configured prefix; a request is normalized separately.
    var it = std.mem.splitScalar(u8, url[1..], '/');
    while (it.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) {
            return error.InvalidStaticUrl;
        }
    }

    return allocator.dupe(u8, url);
}

fn resolveStaticDir(
    io: Io,
    allocator: std.mem.Allocator,
    config_dir: []const u8,
    raw_dir: []const u8,
) ![]const u8 {
    if (raw_dir.len == 0) return error.InvalidStaticDir;
    if (std.mem.indexOfScalar(u8, raw_dir, 0) != null) return error.InvalidStaticDir;

    const joined = if (std.fs.path.isAbsolute(raw_dir))
        try allocator.dupe(u8, raw_dir)
    else
        try std.fs.path.join(allocator, &.{ config_dir, raw_dir });

    const absolute = Io.Dir.cwd().realPathFileAlloc(io, joined, allocator) catch return error.InvalidStaticDir;
    // realPathFileAlloc returns a sentinel slice; the config keeps a plain slice.
    const canonical = try allocator.dupe(u8, absolute);

    var dir = Io.Dir.openDirAbsolute(io, canonical, .{}) catch return error.InvalidStaticDir;
    dir.close(io);
    return canonical;
}

test "a valid binary socket carries command, args and cwd" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const relative = try std.fs.path.join(a, &.{ ".zig-cache/tmp", &tmp.sub_path });
    const root = try Io.Dir.cwd().realPathFileAlloc(io, relative, a);
    const socket_path = try std.fs.path.join(a, &.{ root, "bin.sock" });

    const Good = struct {
        sockets: []const struct {
            name: []const u8,
            path: []const u8,
            protocol: []const u8,
            command: []const u8,
            args: []const []const u8,
            cwd: []const u8,
        },
    };
    const text = try std.json.Stringify.valueAlloc(a, Good{
        .sockets = &.{.{
            .name = "bin",
            .path = socket_path,
            .protocol = "binary",
            .command = "app.tui",
            .args = &.{ "--plain", "x" },
            .cwd = "/tmp",
        }},
    }, .{});
    const config_path = try writeConfigFile(io, a, root, "binary.json", text);

    const loaded = try load(io, a, config_path);
    try std.testing.expectEqual(@as(usize, 1), loaded.sockets.len);
    const entry = loaded.sockets[0];
    try std.testing.expectEqual(Protocol.binary, entry.protocol);
    try std.testing.expectEqualStrings("app.tui", entry.command.?);
    try std.testing.expectEqual(@as(usize, 2), entry.args.len);
    try std.testing.expectEqualStrings("--plain", entry.args[0]);
    try std.testing.expectEqualStrings("x", entry.args[1]);
    try std.testing.expectEqualStrings("/tmp", entry.cwd);
}

test "loopback and socket names" {
    try std.testing.expect(isLoopbackHost("127.0.0.1"));
    try std.testing.expect(isLoopbackHost("::1"));
    try std.testing.expect(isLoopbackHost("localhost"));
    try std.testing.expect(isLoopbackHost("LOCALHOST"));
    try std.testing.expect(!isLoopbackHost("0.0.0.0"));
    try std.testing.expect(!isLoopbackHost("127.0.0.2"));
    try std.testing.expect(!isLoopbackHost("example.com"));

    try std.testing.expect(validSocketName("db"));
    try std.testing.expect(validSocketName("fs-meta_1.prod"));
    try std.testing.expect(!validSocketName(""));
    try std.testing.expect(!validSocketName("a/b"));
    try std.testing.expect(!validSocketName("a b"));
    try std.testing.expect(!validSocketName("a\\b"));
}

fn writeConfigFile(
    io: Io,
    allocator: std.mem.Allocator,
    directory: []const u8,
    name: []const u8,
    contents: []const u8,
) ![]const u8 {
    const path = try std.fs.path.join(allocator, &.{ directory, name });
    var file = try Io.Dir.createFileAbsolute(io, path, .{});
    {
        var buffer: [1024]u8 = undefined;
        var writer = file.writer(io, &buffer);
        try writer.interface.writeAll(contents);
        try writer.interface.flush();
    }
    file.close(io);
    return path;
}

test "a valid config resolves dirs and sockets" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const relative = try std.fs.path.join(a, &.{ ".zig-cache/tmp", &tmp.sub_path });
    const root = try Io.Dir.cwd().realPathFileAlloc(io, relative, a);

    var root_dir = try Io.Dir.openDirAbsolute(io, root, .{});
    try root_dir.createDir(io, "ui", @fromBackingInt(@intCast(0o755)));
    root_dir.close(io);

    const socket_path = try std.fs.path.join(a, &.{ root, "db.sock" });
    const Good = struct {
        listen: struct { host: []const u8, port: u16 },
        static: []const struct { url: []const u8, dir: []const u8 },
        sockets: []const struct { name: []const u8, path: []const u8, protocol: []const u8 },
    };
    const text = try std.json.Stringify.valueAlloc(a, Good{
        .listen = .{ .host = "localhost", .port = 0 },
        .static = &.{.{ .url = "/", .dir = "./ui" }},
        .sockets = &.{.{ .name = "db", .path = socket_path, .protocol = "socutil" }},
    }, .{});
    const config_path = try writeConfigFile(io, a, root, "config.json", text);

    const loaded = try load(io, a, config_path);
    try std.testing.expectEqualStrings("localhost", loaded.host);
    try std.testing.expectEqual(@as(u16, 0), loaded.port);
    try std.testing.expectEqual(@as(usize, 1), loaded.static.len);
    try std.testing.expectEqualStrings("/", loaded.static[0].url);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ root, "ui" }), loaded.static[0].dir);
    try std.testing.expectEqual(@as(usize, 1), loaded.sockets.len);
    try std.testing.expectEqualStrings("db", loaded.sockets[0].name);
    try std.testing.expectEqualStrings(socket_path, loaded.sockets[0].path);
    try std.testing.expectEqual(Protocol.socutil, loaded.sockets[0].protocol);
}

test "config rejects unknown, duplicate and invalid values" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const relative = try std.fs.path.join(a, &.{ ".zig-cache/tmp", &tmp.sub_path });
    const root = try Io.Dir.cwd().realPathFileAlloc(io, relative, a);

    const cases = [_]struct { name: []const u8, text: []const u8, expected: anyerror }{
        .{ .name = "unknown.json", .text = "{\"unknown\":1}", .expected = error.UnknownField },
        .{ .name = "unknownlisten.json", .text = "{\"listen\":{\"nope\":1}}", .expected = error.UnknownField },
        .{ .name = "unknownstatic.json", .text = "{\"static\":[{\"url\":\"/\",\"dir\":\".\",\"nope\":1}]}", .expected = error.UnknownField },
        .{ .name = "unknownsocket.json", .text = "{\"sockets\":[{\"name\":\"a\",\"path\":\"/x\",\"nope\":1}]}", .expected = error.UnknownField },
        .{ .name = "dupkey.json", .text = "{\"listen\":{\"host\":\"127.0.0.1\",\"host\":\"127.0.0.1\"}}", .expected = error.DuplicateField },
        .{ .name = "syntax.json", .text = "{", .expected = error.InvalidJson },
        .{ .name = "host.json", .text = "{\"listen\":{\"host\":\"0.0.0.0\"}}", .expected = error.InvalidHost },
        .{ .name = "port.json", .text = "{\"listen\":{\"port\":70000}}", .expected = error.InvalidPort },
        .{ .name = "protocol.json", .text = "{\"sockets\":[{\"name\":\"db\",\"path\":\"/x\",\"protocol\":\"other\"}]}", .expected = error.InvalidProtocol },
        .{ .name = "binarycommand.json", .text = "{\"sockets\":[{\"name\":\"db\",\"path\":\"/x\",\"protocol\":\"binary\"}]}", .expected = error.BinaryCommandRequired },
        .{ .name = "emptybinarycommand.json", .text = "{\"sockets\":[{\"name\":\"db\",\"path\":\"/x\",\"protocol\":\"binary\",\"command\":\"\"}]}", .expected = error.InvalidBinaryCommand },
        .{ .name = "binarycwd.json", .text = "{\"sockets\":[{\"name\":\"db\",\"path\":\"/x\",\"protocol\":\"binary\",\"command\":\"app\",\"cwd\":\"relative\"}]}", .expected = error.InvalidBinaryCwd },
        .{ .name = "binaryargs.json", .text = "{\"sockets\":[{\"name\":\"db\",\"path\":\"/x\",\"protocol\":\"binary\",\"command\":\"app\",\"args\":\"nope\"}]}", .expected = error.InvalidJson },
        .{ .name = "binaryargnul.json", .text = "{\"sockets\":[{\"name\":\"db\",\"path\":\"/x\",\"protocol\":\"binary\",\"command\":\"app\",\"args\":[\"a\\u0000b\"]}]}", .expected = error.InvalidBinaryArgs },
        .{ .name = "binaryfieldraw.json", .text = "{\"sockets\":[{\"name\":\"db\",\"path\":\"/x\",\"protocol\":\"raw\",\"command\":\"app\"}]}", .expected = error.BinaryFieldsOnNonBinary },
        .{ .name = "binaryfieldssocutil.json", .text = "{\"sockets\":[{\"name\":\"db\",\"path\":\"/x\",\"protocol\":\"socutil\",\"args\":[]}]}", .expected = error.BinaryFieldsOnNonBinary },
        .{ .name = "badname.json", .text = "{\"sockets\":[{\"name\":\"bad name\",\"path\":\"/x\"}]}", .expected = error.InvalidSocketName },
        .{ .name = "relpath.json", .text = "{\"sockets\":[{\"name\":\"db\",\"path\":\"db.sock\"}]}", .expected = error.RelativeSocketPath },
        .{ .name = "dupname.json", .text = "{\"sockets\":[{\"name\":\"db\",\"path\":\"/x\"},{\"name\":\"db\",\"path\":\"/y\"}]}", .expected = error.DuplicateSocketName },
        .{ .name = "duppath.json", .text = "{\"sockets\":[{\"name\":\"a\",\"path\":\"/x\"},{\"name\":\"b\",\"path\":\"/x\"}]}", .expected = error.DuplicateSocketPath },
        .{ .name = "reserved.json", .text = "{\"static\":[{\"url\":\"/api\",\"dir\":\".\"}]}", .expected = error.ReservedStaticUrl },
        .{ .name = "reservedchild.json", .text = "{\"static\":[{\"url\":\"/api/x\",\"dir\":\".\"}]}", .expected = error.ReservedStaticUrl },
        .{ .name = "relativeurl.json", .text = "{\"static\":[{\"url\":\"assets\",\"dir\":\".\"}]}", .expected = error.InvalidStaticUrl },
        .{ .name = "dupurl.json", .text = "{\"static\":[{\"url\":\"/x\",\"dir\":\".\"},{\"url\":\"/x/\",\"dir\":\".\"}]}", .expected = error.DuplicateStaticUrl },
        .{ .name = "root.json", .text = "{\"static\":[{\"url\":\"/\",\"dir\":\".\"},{\"url\":\"/\",\"dir\":\".\"}]}", .expected = error.DuplicateStaticRoot },
        .{ .name = "baddir.json", .text = "{\"static\":[{\"url\":\"/x\",\"dir\":\"./does-not-exist\"}]}", .expected = error.InvalidStaticDir },
        .{ .name = "missing.json", .text = "{\"static\":[{\"url\":\"/x\"}]}", .expected = error.MissingField },
    };

    for (cases) |case| {
        const path = try writeConfigFile(io, a, root, case.name, case.text);
        try std.testing.expectError(case.expected, load(io, a, path));
    }
}
