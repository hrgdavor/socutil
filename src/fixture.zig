// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
//! The conformance fixture daemon: a fixed, deterministic command registry.
//!
//! This is a test-only executable, installed by `zig build` but not copied into release archives.
//! It exists so Zig, Java and any external implementation can be checked against the same wire
//! cases (`conformance/command-registry/vectors-v1.json`) and the same `sys.help --json` envelope
//! (`fixture-v1.json`). It has no runtime JSON configuration: the registry below is the fixture.
//!
//! Usage: `socutil-fixture <socket-path>`, or `-h`/`--help`.

const std = @import("std");
const Io = std.Io;
const reg = @import("registry.zig");
const serve = @import("serve.zig");
const version = @import("version.zig").socutil;

// --------------------------------------------------------------------------------------------- commands

const echo_descriptor = reg.Descriptor{
    .name = "echo",
    .summary = "Copy stdin to stdout",
    .usage = "echo",
    .output = .text,
    .streaming = true,
};

fn echo_handler(context: *reg.Context) anyerror!i32 {
    var buffer: [8192]u8 = undefined;
    while (true) {
        var data = [_][]u8{buffer[0..]};
        const n = context.stdin.readVec(&data) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        try context.write(buffer[0..n]);
        try context.flush();
    }
    return 0;
}

const args_descriptor = reg.Descriptor{
    .name = "args",
    .summary = "Print the bound argument values",
    .usage = "args [--limit N] [--tag T]... [--verbose] [path]",
    .params = &.{
        .{ .name = "path", .kind = .positional, .type = .path, .default = .{ .path = "." } },
        .{ .name = "limit", .kind = .flag, .type = .uint, .default = .{ .uint = 0 } },
        .{ .name = "tag", .kind = .flag, .type = .string, .repeatable = true },
        .{ .name = "verbose", .kind = .flag, .type = .bool },
    },
    .output = .text,
};

fn args_handler(context: *reg.Context) anyerror!i32 {
    try context.print("path={s}\n", .{context.string("path") orelse "."});
    try context.print("limit={d}\n", .{context.uint("limit") orelse 0});
    try context.print("verbose={s}\n", .{if (context.boolean("verbose") orelse false) "true" else "false"});
    try context.print("tags=", .{});
    for (context.values("tag"), 0..) |value, i| {
        if (i != 0) try context.write(",");
        switch (value) {
            .string => |text| try context.write(text),
            else => {},
        }
    }
    try context.print("\n", .{});
    return 0;
}

const status_descriptor = reg.Descriptor{
    .name = "status",
    .summary = "Exit with the given status code",
    .usage = "status [--code N]",
    .params = &.{.{ .name = "code", .kind = .flag, .type = .int, .default = .{ .int = 0 } }},
    .output = .text,
};

fn status_handler(context: *reg.Context) anyerror!i32 {
    const code = context.int("code") orelse 0;
    if (code < std.math.minInt(i32) or code > std.math.maxInt(i32)) {
        try context.print("status: code does not fit in an int32\n", .{});
        return 2;
    }
    return @intCast(code);
}

const fail_descriptor = reg.Descriptor{
    .name = "fail",
    .summary = "Write a failure message and exit 1",
    .usage = "fail",
    .output = .text,
};

fn fail_handler(context: *reg.Context) anyerror!i32 {
    try context.print("failed\n", .{});
    // A command failure with output: the framework writes the status line
    // `1 command failed: FixtureFailure`, then the buffered stdout. This is the conformance case
    // for the `<code> <errtext>` form.
    return error.FixtureFailure;
}

const signal_descriptor = reg.Descriptor{
    .name = "signal",
    .summary = "Return a negative status for a signal",
    .usage = "signal [--sig N]",
    .params = &.{.{ .name = "sig", .kind = .flag, .type = .uint, .default = .{ .uint = 11 } }},
    .output = .text,
};

fn signal_handler(context: *reg.Context) anyerror!i32 {
    const signal = context.uint("sig") orelse 11;
    if (signal > std.math.maxInt(i32)) {
        try context.print("signal: signal does not fit in an int32\n", .{});
        return 2;
    }
    return -@as(i32, @intCast(signal));
}

const empty_descriptor = reg.Descriptor{
    .name = "empty",
    .summary = "Succeed with no output",
    .usage = "empty",
    .output = .text,
};

fn empty_handler(_: *reg.Context) anyerror!i32 {
    return 0;
}

const stream_descriptor = reg.Descriptor{
    .name = "stream",
    .summary = "Write two lines and succeed",
    .usage = "stream",
    .output = .text,
    .streaming = true,
};

fn stream_handler(context: *reg.Context) anyerror!i32 {
    try context.print("a\nb\n", .{});
    try context.flush();
    return 0;
}

const env_descriptor = reg.Descriptor{
    .name = "env",
    .summary = "Print an environment value or unset",
    .usage = "env --name NAME",
    .params = &.{.{ .name = "name", .kind = .flag, .type = .string, .required = true }},
    .output = .text,
};

fn env_handler(context: *reg.Context) anyerror!i32 {
    const name = context.string("name") orelse return 2;
    try context.print("{s}\n", .{context.envGet(name) orelse "unset"});
    return 0;
}

const cwd_descriptor = reg.Descriptor{
    .name = "cwd",
    .summary = "Print the request cwd",
    .usage = "cwd",
    .output = .text,
};

fn cwd_handler(context: *reg.Context) anyerror!i32 {
    try context.print("{s}\n", .{context.cwd});
    return 0;
}

const tty_descriptor = reg.Descriptor{
    .name = "tty",
    .summary = "Report the client tty flags",
    .usage = "tty",
    .output = .text,
};

fn ttyText(is_tty: bool) []const u8 {
    return if (is_tty) "tty" else "pipe";
}

fn tty_handler(context: *reg.Context) anyerror!i32 {
    if (context.tty) |tty| {
        try context.print("stdin={s} stdout={s} stderr={s}\n", .{
            ttyText(tty.stdin),
            ttyText(tty.stdout),
            ttyText(tty.stderr),
        });
    } else {
        try context.print("tty=unknown\n", .{});
    }
    return 0;
}

/// The fixed fixture registry. `sys.help` is added automatically by `Registry.init`.
pub fn registry(allocator: std.mem.Allocator) !reg.Registry {
    var commands = try reg.Registry.init(allocator, "socutil-fixture", "1.0.0");
    errdefer commands.deinit();
    try commands.add(echo_descriptor, echo_handler);
    try commands.add(args_descriptor, args_handler);
    try commands.add(status_descriptor, status_handler);
    try commands.add(fail_descriptor, fail_handler);
    try commands.add(signal_descriptor, signal_handler);
    try commands.add(empty_descriptor, empty_handler);
    try commands.add(stream_descriptor, stream_handler);
    try commands.add(env_descriptor, env_handler);
    try commands.add(cwd_descriptor, cwd_handler);
    try commands.add(tty_descriptor, tty_handler);
    return commands;
}

// --------------------------------------------------------------------------------------------- main

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var socket_path: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
            printVersion(io);
            return;
        }
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            printUsage();
            return;
        }
        if (arg.len != 0 and arg[0] == '-') {
            std.debug.print("socutil-fixture: unknown option {s}\n\n", .{arg});
            printUsage();
            std.process.exit(2);
        }
        if (socket_path != null) {
            std.debug.print("socutil-fixture: unexpected argument {s}\n\n", .{arg});
            printUsage();
            std.process.exit(2);
        }
        socket_path = arg;
    }

    const path = socket_path orelse {
        std.debug.print("socutil-fixture: no socket path given\n\n", .{});
        printUsage();
        std.process.exit(2);
    };

    var commands = try registry(init.gpa);
    defer commands.deinit();
    var server = try serve.listen(io, init.gpa, path, &commands);
    defer server.deinit();

    var buffer: [1024]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &buffer);
    try stdout.interface.print("socutil-fixture: listening on unix:{s}\n", .{path});
    try stdout.interface.flush();

    try serve.serverLoop(&server);
}

fn printVersion(io: Io) void {
    var buffer: [64]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &buffer);
    stdout.interface.print("socutil-fixture {s}\n", .{version}) catch {};
    stdout.interface.flush() catch {};
}

fn printUsage() void {
    std.debug.print(
        \\usage: socutil-fixture <socket-path>
        \\
        \\The fixed command-registry conformance fixture. It listens on one unix-domain
        \\socket and serves `echo`, `args`, `status`, `fail`, `signal`, `empty`,
        \\`stream`, `env`, `cwd` and `sys.help`; the registry is compiled in, there is
        \\no runtime JSON configuration.
        \\
        \\  -h, --help          show this help
        \\  -V, --version       print the socutil-fixture version
        \\
    , .{});
}
