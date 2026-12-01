// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
//! socutil — a tiny browser UI for unix-domain sockets.
//!
//! It serves an embedded HTML/JS page, lists unix sockets from configured
//! directories, and relays one to the browser: a WebSocket byte tunnel by
//! default, or a Server-Sent Events tail with commands over a plain POST.
//!
//! This executable is a thin client of the `socutil` library (`lib.zig`): it parses
//! arguments into a `Config` and hands off to `lib.run`, which owns the listener and
//! the per-connection threads. The library is what an embedding package (fs-meta)
//! imports to get the same web part; `socutil-cli` is the shell half.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const lib = @import("lib.zig");
const sockets = lib.sockets;
const version = @import("version.zig").socutil;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    if (args.len > 1 and isVersionArg(args[1])) {
        printVersion(io);
        return;
    }

    // `serve` is the command-registry development mode: one AF_UNIX listener, no HTTP. It is
    // parsed before the HTTP options because the rest of the command line is its own.
    if (args.len > 1 and std.mem.eql(u8, args[1], "serve")) {
        return runServeCommand(io, init.gpa, args[2..]);
    }

    var config: lib.Config = .{};
    var overrides: CliOverrides = .{};
    parseArgs(args, arena, &config, &overrides) catch |err| switch (err) {
        error.HelpRequested => {
            printUsage();
            return;
        },
        error.VersionRequested => {
            printVersion(io);
            return;
        },
        else => {
            std.debug.print("socutil: {s}\n\n", .{@errorName(err)});
            printUsage();
            std.process.exit(2);
        },
    };

    if (overrides.config_path) |config_path| {
        const loaded = lib.http_config.load(io, arena, config_path) catch |err| {
            std.debug.print(
                "socutil: invalid config {s}: {s}\n",
                .{ config_path, configErrorText(err) },
            );
            std.process.exit(2);
        };
        config.host = loaded.host;
        config.port = loaded.port;
        config.static_mounts = loaded.static;
        config.configured_sockets = loaded.sockets;
    }
    if (overrides.host) |host| config.host = host;
    if (overrides.port) |port| config.port = port;

    if (!lib.http_config.isLoopbackHost(config.host)) {
        std.debug.print(
            "socutil: listen host must be loopback (127.0.0.1, ::1 or localhost), got {s}\n",
            .{config.host},
        );
        std.process.exit(2);
    }

    // With a config file, only explicit --dir/positional directories are scanned. Without one,
    // the historical platform defaults still apply when no directory was given.
    if (overrides.config_path == null and config.dirs.items.len == 0) {
        try addDefaultDirs(arena, init, &config);
    }

    try lib.run(io, init.gpa, config);
}

const CliOverrides = struct {
    host: ?[]const u8 = null,
    port: ?u16 = null,
    config_path: ?[]const u8 = null,
};

fn configErrorText(err: anyerror) []const u8 {
    return switch (err) {
        error.ConfigTooLarge => "the file is larger than 1 MiB",
        error.InvalidJson => "the file is not valid JSON",
        error.UnknownField => "unknown key in the config",
        error.DuplicateField => "duplicate key in the config",
        error.MissingField => "a required field is missing",
        error.InvalidProtocol => "protocol must be \"raw\", \"socutil\" or \"binary\"",
        error.InvalidPort => "listen.port must be an integer in 0..65535",
        error.InvalidHost => "listen.host must be loopback (127.0.0.1, ::1 or localhost)",
        error.InvalidStaticUrl => "static[].url must be an absolute path prefix",
        error.ReservedStaticUrl => "static[].url must not be /api or under /api",
        error.DuplicateStaticUrl => "duplicate static[].url",
        error.DuplicateStaticRoot => "only one static entry may use /",
        error.InvalidStaticDir => "static[].dir is not an existing directory",
        error.InvalidSocketName => "sockets[].name must match [A-Za-z0-9._-]+",
        error.DuplicateSocketName => "duplicate sockets[].name",
        error.DuplicateSocketPath => "duplicate sockets[].path",
        error.RelativeSocketPath => "sockets[].path must be absolute",
        error.BinaryCommandRequired => "a binary socket requires command",
        error.InvalidBinaryCommand => "sockets[].command must be non-empty text",
        error.InvalidBinaryArgs => "sockets[].args must be an array of strings",
        error.InvalidBinaryCwd => "sockets[].cwd must be an absolute path",
        error.BinaryFieldsOnNonBinary => "command, args and cwd are only valid for protocol binary",
        error.FileNotFound => "the file does not exist",
        error.AccessDenied, error.PermissionDenied => "the file cannot be read",
        error.OutOfMemory => "out of memory",
        else => @errorName(err),
    };
}

fn isVersionArg(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version");
}

fn printVersion(io: Io) void {
    var buffer: [64]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &buffer);
    stdout.interface.print("socutil {s}\n", .{version}) catch {};
    stdout.interface.flush() catch {};
}

fn runServeCommand(io: Io, gpa: std.mem.Allocator, args: []const [:0]const u8) !void {
    var socket_path: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (isVersionArg(arg)) {
            printVersion(io);
            return;
        }
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            printServeUsage();
            return;
        } else if (std.mem.eql(u8, arg, "--socket")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("socutil serve: --socket needs a path\n", .{});
                std.process.exit(2);
            }
            socket_path = args[i];
        } else if (std.mem.startsWith(u8, arg, "--socket=")) {
            socket_path = arg["--socket=".len..];
        } else if (arg.len != 0 and arg[0] == '-') {
            std.debug.print("socutil serve: unknown option {s}\n\n", .{arg});
            printServeUsage();
            std.process.exit(2);
        } else if (socket_path == null) {
            socket_path = arg;
        } else {
            std.debug.print("socutil serve: unexpected argument {s}\n\n", .{arg});
            printServeUsage();
            std.process.exit(2);
        }
    }

    const path = socket_path orelse {
        std.debug.print("socutil serve: no socket path given\n\n", .{});
        printServeUsage();
        std.process.exit(2);
    };
    if (path.len == 0) {
        std.debug.print("socutil serve: the socket path is empty\n", .{});
        std.process.exit(2);
    }

    lib.runServe(io, gpa, path) catch |err| {
        std.debug.print("socutil serve: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn printServeUsage() void {
    std.debug.print(
        \\usage: socutil serve [--socket] <socket-path>
        \\
        \\Serves the v1 command protocol on a unix-domain socket: one LF-terminated
        \\JSON request line, then raw stdin; one `<exit> <errtext>` status line, then raw stdout.
        \\This is the dev/test daemon, not the HTTP UI. Its registry is the built-in
        \\development one: `echo`, `status` and `sys.help`.
        \\
        \\options:
        \\  --socket <path>     the socket path (also accepted as the only positional)
        \\  -h, --help          show this help
        \\  -V, --version       print the socutil version
        \\
        \\examples:
        \\  socutil serve /tmp/socutil-dev.sock
        \\  tiny --socket /tmp/socutil-dev.sock sys.help --json
        \\  printf 'hi\n' | tiny --socket /tmp/socutil-dev.sock echo
        \\
    , .{});
}

fn parseArgs(
    args: []const [:0]const u8,
    arena: std.mem.Allocator,
    config: *lib.Config,
    overrides: *CliOverrides,
) !void {
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (isVersionArg(arg)) return error.VersionRequested;
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            return error.HelpRequested;
        } else if (std.mem.eql(u8, arg, "--config")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            overrides.config_path = args[i];
        } else if (std.mem.startsWith(u8, arg, "--config=")) {
            overrides.config_path = arg["--config=".len..];
        } else if (std.mem.eql(u8, arg, "--listen") or std.mem.eql(u8, arg, "--host")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            overrides.host = args[i];
        } else if (std.mem.eql(u8, arg, "--port")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            overrides.port = std.fmt.parseInt(u16, args[i], 10) catch return error.InvalidPort;
        } else if (std.mem.eql(u8, arg, "--dir")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            try addDirOption(arena, config, args[i]);
        } else if (arg.len != 0 and arg[0] == '-') {
            return error.UnknownOption;
        } else {
            try addDir(arena, config, arg, null);
        }
    }
}

/// `--dir [name=]<path>`. The name is what clients see and send; it defaults to
/// the directory's basename. A value whose part before `=` contains a path
/// separator is a path that happens to contain `=`, not a name.
fn addDirOption(arena: std.mem.Allocator, config: *lib.Config, value: []const u8) !void {
    if (std.mem.indexOfScalar(u8, value, '=')) |eq| {
        const prefix = value[0..eq];
        const suffix = value[eq + 1 ..];
        if (validDirName(prefix)) return addDir(arena, config, suffix, prefix);
        if (std.mem.indexOfAny(u8, prefix, "/\\") == null) return error.InvalidDirName;
    }
    try addDir(arena, config, value, null);
}

fn addDir(
    arena: std.mem.Allocator,
    config: *lib.Config,
    path: []const u8,
    explicit_name: ?[]const u8,
) !void {
    if (path.len == 0) return error.EmptyDirPath;
    for (config.dirs.items) |existing| {
        if (std.mem.eql(u8, existing.path, path)) return;
    }

    const base = explicit_name orelse try derivedDirName(arena, path, config.dirs.items.len);
    var name = base;
    var suffix: usize = 2;
    while (dirNameTaken(config, name)) {
        if (explicit_name != null) return error.DuplicateDirName;
        name = try std.fmt.allocPrint(arena, "{s}-{d}", .{ base, suffix });
        suffix += 1;
    }

    try config.dirs.append(arena, .{ .name = name, .path = path });
}

fn dirNameTaken(config: *const lib.Config, name: []const u8) bool {
    for (config.dirs.items) |existing| {
        if (std.mem.eql(u8, existing.name, name)) return true;
    }
    return false;
}

/// A configured name has no path separator and no dot, so `<dir>.<file>` is
/// unambiguous and can never be mistaken for a path.
fn validDirName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    }
    return true;
}

fn derivedDirName(arena: std.mem.Allocator, path: []const u8, index: usize) ![]const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/\\");
    const base = if (trimmed.len == 0) "" else std.fs.path.basename(trimmed);
    if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) {
        return std.fmt.allocPrint(arena, "d{d}", .{index});
    }

    const out = try arena.alloc(u8, @min(base.len, 32));
    for (base[0..out.len], out) |c, *dest| {
        dest.* = if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_') c else '_';
    }
    return out;
}

fn addDefaultDirs(arena: std.mem.Allocator, init: std.process.Init, config: *lib.Config) !void {
    if (init.environ_map.get("XDG_RUNTIME_DIR")) |path| try addDir(arena, config, path, null);
    if (builtin.os.tag == .windows) {
        if (init.environ_map.get("TEMP")) |path| try addDir(arena, config, path, null);
        if (init.environ_map.get("TMP")) |path| try addDir(arena, config, path, null);
    } else {
        try addDir(arena, config, "/tmp", null);
        try addDir(arena, config, "/var/run", null);
        try addDir(arena, config, "/run", null);
    }
    try addDir(arena, config, ".", null);
}

fn printUsage() void {
    std.debug.print(
        \\usage: socutil [options] [directory...]
        \\       socutil serve [--socket] <socket-path>
        \\
        \\Serves a small browser UI that lists unix-domain sockets found in the
        \\given directories and relays one of them, over a WebSocket byte tunnel
        \\or a Server-Sent Events tail with commands sent by POST.
        \\
        \\`socutil serve` is a different mode: a development daemon for the v1
        \\command protocol on one unix-domain socket, with no HTTP.
        \\
        \\options:
        \\  --config <path>     JSON config: listener, static roots, sockets
        \\  --listen <host>     loopback address to bind (default 127.0.0.1)
        \\  --port <port>       TCP port to bind (default 8765, 0 = any free port)
        \\  --dir [name=]<path> directory to scan; may be repeated; the name
        \\                      defaults to the directory's basename
        \\  -h, --help          show this help
        \\  -V, --version       print the socutil version
        \\
        \\The listener is loopback-only: 127.0.0.1, ::1 or localhost.
        \\A socket is selected by name, never by path: configured sockets use their
        \\public name; scanned sockets use "<directory-name>.<file-name>".
        \\
        \\Without --config, platform default scan directories are used when no
        \\directory argument is given:
        \\  POSIX:   $XDG_RUNTIME_DIR, /tmp, /var/run, /run, .
        \\  Windows: %TEMP%, %TMP%, .
        \\
        \\This is the HTTP half of socutil. The shell half is `socutil-cli`, a socat
        \\alternative that talks to one socket from the command line; see SHELL.md for
        \\how to call compatible unix sockets from a shell, and how to skip the fork
        \\where a shell allows it.
        \\
    , .{});
}

test "directory names are configuration, not paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var config: lib.Config = .{};
    try addDir(a, &config, "/run", null);
    try addDir(a, &config, "/var/run", null); // same basename: run -> run-2
    try addDirOption(a, &config, "db=/tmp"); // explicit name
    try addDirOption(a, &config, "/tmp/db=prod"); // '=' with separators is a path

    try std.testing.expectEqualStrings("run", config.dirs.items[0].name);
    try std.testing.expectEqualStrings("run-2", config.dirs.items[1].name);
    try std.testing.expectEqualStrings("db", config.dirs.items[2].name);
    try std.testing.expectEqualStrings("/tmp/db=prod", config.dirs.items[3].path);

    for (config.dirs.items) |dir| {
        try std.testing.expect(std.mem.indexOfAny(u8, dir.name, "/\\.") == null);
    }

    try std.testing.expectError(error.InvalidDirName, addDirOption(a, &config, "bad name=/tmp"));
    try std.testing.expectError(error.DuplicateDirName, addDirOption(a, &config, "db=/var/tmp"));
}

test {
    _ = @import("lib.zig");
}
