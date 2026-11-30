// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
//! Zig runner for the shared command-registry conformance cases.
//!
//! The vectors live in `conformance/command-registry/vectors-v1.json` and are authored from
//! TINY-PROTOCOL.md / REGISTRY.md, not generated from this server. This runner starts the fixed
//! fixture registry over a real `AF_UNIX` listener and feeds every case one connection at a time.
//!
//! A second test compares the fixture's `sys.help --json` with `fixture-v1.json` semantically, so
//! introspection is part of conformance rather than a separate hand-written expectation.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const fixture = @import("fixture.zig");
const reg = @import("registry.zig");
const serve = @import("serve.zig");

const max_vector_bytes: usize = 4 << 20;

// --------------------------------------------------------------------------------------------- harness

const Harness = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    socket_path: []u8,
    listener: serve.Listener,
    thread: ?std.Thread = null,
    connections: usize,
    handled: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn start(commands: *const reg.Registry, connections: usize) !*Harness {
        const io = std.testing.io;
        const allocator = std.testing.allocator;
        const self = try allocator.create(Harness);
        errdefer allocator.destroy(self);

        self.* = .{
            .tmp = std.testing.tmpDir(.{}),
            .root = undefined,
            .socket_path = undefined,
            .listener = undefined,
            .connections = connections,
        };
        errdefer self.tmp.cleanup();

        const relative = try std.fs.path.join(allocator, &.{ ".zig-cache/tmp", &self.tmp.sub_path });
        defer allocator.free(relative);
        const absolute = try Io.Dir.cwd().realPathFileAlloc(io, relative, allocator);
        defer allocator.free(absolute);
        // realPathFileAlloc returns a sentinel slice; dupe to keep the plain []u8 the harness frees.
        self.root = try allocator.dupe(u8, absolute);
        errdefer allocator.free(self.root);
        self.socket_path = try std.fs.path.join(allocator, &.{ self.root, "sock" });
        errdefer allocator.free(self.socket_path);

        self.listener = try serve.listen(io, allocator, self.socket_path, commands);
        errdefer self.listener.deinit();

        self.thread = try std.Thread.spawn(.{}, acceptThread, .{self});
        return self;
    }

    fn stop(self: *Harness) void {
        self.stopping.store(true, .release);
        if (self.handled.load(.acquire) < self.connections) {
            // Wake a blocked accept so a failed case cannot hang the test.
            if (net.UnixAddress.init(self.socket_path)) |address| {
                if (address.connect(self.listener.io)) |wake| wake.close(self.listener.io) else |_| {}
            } else |_| {}
        }
        if (self.thread) |thread| thread.join();
        self.thread = null;
        self.listener.deinit();
        std.testing.allocator.free(self.root);
        std.testing.allocator.free(self.socket_path);
        self.tmp.cleanup();
        std.testing.allocator.destroy(self);
    }
};

fn acceptThread(harness: *Harness) void {
    var i: usize = 0;
    while (i < harness.connections) : (i += 1) {
        if (harness.stopping.load(.acquire)) return;
        const stream = harness.listener.accept() catch return;
        serve.handleConnection(
            harness.listener.io,
            harness.listener.gpa,
            harness.listener.registry,
            stream,
        );
        _ = harness.handled.fetchAdd(1, .release);
        if (harness.stopping.load(.acquire)) return;
    }
}

const Response = struct {
    status: i32,
    errtext: []const u8,
    stdout: []const u8,
};

/// Parse the one-line v1 status format:
///   A. `<exit> <errtext>` (errtext may be empty), or
///   B. `<errtext>` with an assumed exit of 1.
/// The line is everything before the first LF; a missing LF means the whole response is the line.
/// A completely empty response is status 1 with no errtext.
fn parseStatusLine(bytes: []u8) Response {
    if (bytes.len == 0) return .{ .status = 1, .errtext = &.{}, .stdout = &.{} };

    const lf = std.mem.indexOfScalar(u8, bytes, '\n');
    const line = if (lf) |at| bytes[0..at] else bytes;
    const stdout = if (lf) |at| bytes[at + 1 ..] else &.{};

    const space = std.mem.indexOfScalar(u8, line, ' ');
    const token = if (space) |at| line[0..at] else line;
    const parsed = parseStatusToken(token);
    if (parsed == null) {
        return .{ .status = 1, .errtext = line, .stdout = stdout };
    }
    return .{
        .status = parsed.?,
        .errtext = if (space) |at| line[at + 1 ..] else &.{},
        .stdout = stdout,
    };
}

fn parseStatusToken(token: []const u8) ?i32 {
    if (token.len == 0) return null;
    var i: usize = 0;
    if (token[0] == '-') {
        i = 1;
        if (i == token.len) return null;
    }
    for (token[i..]) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    return std.fmt.parseInt(i32, token, 10) catch null;
}

fn exchange(allocator: std.mem.Allocator, socket_path: []const u8, request: []const u8, stdin: []const u8) !Response {
    const io = std.testing.io;
    const address = try net.UnixAddress.init(socket_path);
    const stream = try address.connect(io);
    defer stream.close(io);

    var write_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    try writer.interface.writeAll(request);
    if (stdin.len != 0) try writer.interface.writeAll(stdin);
    try writer.interface.flush();
    try stream.shutdown(io, .send);

    var read_buffer: [8192]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const bytes = try reader.interface.allocRemaining(allocator, .unlimited);
    return parseStatusLine(bytes);
}

// --------------------------------------------------------------------------------------------- files

/// Read a conformance file from the repo root, or from one directory up when the test runner's
/// working directory is not the repo root.
fn readConformanceFile(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const io = std.testing.io;
    const candidates = [_][]const u8{
        "conformance/command-registry",
        "../conformance/command-registry",
    };
    var last_error: anyerror = error.FileNotFound;
    for (candidates) |directory| {
        const path = try std.fs.path.join(allocator, &.{ directory, name });
        defer allocator.free(path);
        if (Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_vector_bytes))) |bytes| {
            return bytes;
        } else |err| {
            last_error = err;
        }
    }
    std.debug.print(
        "conformance: cannot read {s}; looked under conformance/command-registry/ and ../conformance/command-registry/ ({s})\n",
        .{ name, @errorName(last_error) },
    );
    return error.ConformanceFileMissing;
}

fn decodeBase64(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const size = try std.base64.standard.Decoder.calcSizeForSlice(text);
    const bytes = try allocator.alloc(u8, size);
    try std.base64.standard.Decoder.decode(bytes, text);
    return bytes;
}

fn substituteRoot(allocator: std.mem.Allocator, text: []const u8, root: []const u8) ![]u8 {
    if (std.mem.indexOf(u8, text, "<ROOT>") == null) return allocator.dupe(u8, text);

    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.indexOf(u8, rest, "<ROOT>")) |at| {
        try out.appendSlice(allocator, rest[0..at]);
        try out.appendSlice(allocator, root);
        rest = rest[at + "<ROOT>".len ..];
    }
    try out.appendSlice(allocator, rest);
    return out.toOwnedSlice(allocator);
}

// --------------------------------------------------------------------------------------------- cases

fn buildCallRequest(allocator: std.mem.Allocator, case: std.json.Value, root: []const u8) ![]u8 {
    const object = case.object;
    const method = object.get("method") orelse return error.MissingMethod;
    const shape = object.get("shape") orelse return error.MissingShape;
    if (method != .string) return error.InvalidMethod;
    if (shape != .string) return error.InvalidShape;

    var out = Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try out.writer.writeAll("{\"v\":1,\"command\":");
    try std.json.Stringify.value(method.string, .{}, &out.writer);

    if (std.mem.eql(u8, shape.string, "args")) {
        try out.writer.writeAll(",\"args\":");
        try std.json.Stringify.value(object.get("args") orelse return error.MissingArgs, .{}, &out.writer);
    } else if (std.mem.eql(u8, shape.string, "params")) {
        try out.writer.writeAll(",\"params\":");
        try std.json.Stringify.value(object.get("params") orelse return error.MissingParams, .{}, &out.writer);
    } else {
        return error.InvalidShape;
    }

    const cwd_value = object.get("cwd") orelse return error.MissingCwd;
    if (cwd_value != .string) return error.InvalidCwd;
    const cwd = try substituteRoot(allocator, cwd_value.string, root);
    try out.writer.writeAll(",\"cwd\":");
    try std.json.Stringify.value(cwd, .{}, &out.writer);

    if (object.get("env")) |env| {
        try out.writer.writeAll(",\"env\":");
        try std.json.Stringify.value(env, .{}, &out.writer);
    }
    try out.writer.writeAll("}\n");
    return out.toOwnedSlice();
}

fn checkExpectation(
    allocator: std.mem.Allocator,
    expect: std.json.Value,
    response: Response,
    root: []const u8,
) !void {
    const object = expect.object;
    const status_value = object.get("status") orelse return error.MissingExpectedStatus;
    if (status_value != .integer) return error.InvalidExpectedStatus;
    try std.testing.expectEqual(@as(i32, @intCast(status_value.integer)), response.status);

    if (object.get("errtext")) |value| {
        if (value != .string) return error.InvalidExpectedErrtext;
        try std.testing.expectEqualStrings(value.string, response.errtext);
    } else if (object.get("errtext_contains")) |value| {
        if (value != .string) return error.InvalidExpectedErrtext;
        try std.testing.expect(std.mem.indexOf(u8, response.errtext, value.string) != null);
    }

    if (object.get("stdout")) |value| {
        if (value != .string) return error.InvalidExpectedStdout;
        const expected = try substituteRoot(allocator, value.string, root);
        try std.testing.expectEqualStrings(expected, response.stdout);
    } else if (object.get("stdout_b64")) |value| {
        if (value != .string) return error.InvalidExpectedStdout;
        const expected = try decodeBase64(allocator, value.string);
        try std.testing.expectEqualStrings(expected, response.stdout);
    } else if (object.get("stdout_contains")) |value| {
        if (value != .string) return error.InvalidExpectedStdout;
        try std.testing.expect(std.mem.indexOf(u8, response.stdout, value.string) != null);
    } else {
        try std.testing.expectEqual(@as(usize, 0), response.stdout.len);
    }

    if (object.get("close")) |value| {
        if (value != .bool) return error.InvalidExpectedClose;
        try std.testing.expect(value.bool);
    }
}

fn runCase(allocator: std.mem.Allocator, harness: *Harness, case: std.json.Value) !void {
    const object = case.object;
    const kind_value = object.get("kind") orelse return error.MissingKind;
    if (kind_value != .string) return error.InvalidKind;
    const expect = object.get("expect") orelse return error.MissingExpectation;

    if (std.mem.eql(u8, kind_value.string, "call")) {
        const request = try buildCallRequest(allocator, case, harness.root);
        const stdin = if (object.get("stdin_b64")) |value| blk: {
            if (value != .string) return error.InvalidStdinBase64;
            break :blk try decodeBase64(allocator, value.string);
        } else &.{};
        const response = try exchange(allocator, harness.socket_path, request, stdin);
        try checkExpectation(allocator, expect, response, harness.root);
        return;
    }

    if (std.mem.eql(u8, kind_value.string, "wire")) {
        const encoded = object.get("request_b64") orelse return error.MissingRequestBase64;
        if (encoded != .string) return error.InvalidRequestBase64;
        const request = try decodeBase64(allocator, encoded.string);
        const response = try exchange(allocator, harness.socket_path, request, &.{});
        try checkExpectation(allocator, expect, response, harness.root);
        return;
    }

    return error.UnknownCaseKind;
}

// --------------------------------------------------------------------------------------------- semantic JSON

fn jsonEqual(a: std.json.Value, b: std.json.Value) bool {
    return switch (a) {
        .null => std.meta.activeTag(b) == .null,
        .bool => |x| switch (b) {
            .bool => |y| x == y,
            else => false,
        },
        .integer => |x| switch (b) {
            .integer => |y| x == y,
            else => false,
        },
        .float => |x| switch (b) {
            .float => |y| x == y,
            else => false,
        },
        .number_string => |x| switch (b) {
            .number_string => |y| std.mem.eql(u8, x, y),
            else => false,
        },
        .string => |x| switch (b) {
            .string => |y| std.mem.eql(u8, x, y),
            else => false,
        },
        .array => |x| switch (b) {
            .array => |y| blk: {
                if (x.items.len != y.items.len) break :blk false;
                for (x.items, y.items) |left, right| {
                    if (!jsonEqual(left, right)) break :blk false;
                }
                break :blk true;
            },
            else => false,
        },
        .object => |x| switch (b) {
            .object => |y| blk: {
                if (x.count() != y.count()) break :blk false;
                var iterator = x.iterator();
                while (iterator.next()) |entry| {
                    const other = y.get(entry.key_ptr.*) orelse break :blk false;
                    if (!jsonEqual(entry.value_ptr.*, other)) break :blk false;
                }
                break :blk true;
            },
            else => false,
        },
    };
}

// --------------------------------------------------------------------------------------------- tests

test "conformance: the command-registry vectors pass" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const vector_bytes = try readConformanceFile(arena, "vectors-v1.json");
    var vectors = try std.json.parseFromSlice(std.json.Value, arena, vector_bytes, .{});
    defer vectors.deinit();

    try std.testing.expectEqualStrings("command-registry", vectors.value.object.get("suite").?.string);
    try std.testing.expectEqual(@as(i64, 1), vectors.value.object.get("version").?.integer);
    const cases = vectors.value.object.get("cases").?.array.items;
    try std.testing.expect(cases.len != 0);

    var commands = try fixture.registry(allocator);
    defer commands.deinit();

    const harness = try Harness.start(&commands, cases.len);
    defer harness.stop();

    for (cases) |case| {
        const name = case.object.get("name") orelse return error.InvalidCaseName;
        if (name != .string) return error.InvalidCaseName;
        runCase(arena, harness, case) catch |err| {
            std.debug.print("conformance case '{s}' failed: {s}\n", .{ name.string, @errorName(err) });
            return err;
        };
    }
}

test "conformance: the fixture sys.help --json matches fixture-v1.json" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const expected_bytes = try readConformanceFile(arena, "fixture-v1.json");
    var expected = try std.json.parseFromSlice(std.json.Value, arena, expected_bytes, .{});
    defer expected.deinit();

    var commands = try fixture.registry(allocator);
    defer commands.deinit();

    const harness = try Harness.start(&commands, 1);
    defer harness.stop();

    const response = try exchange(
        arena,
        harness.socket_path,
        "{\"v\":1,\"command\":\"sys.help\",\"args\":[\"--json\"],\"cwd\":\"/\"}\n",
        &.{},
    );
    try std.testing.expectEqual(@as(i32, 0), response.status);

    var actual = try std.json.parseFromSlice(std.json.Value, arena, response.stdout, .{});
    defer actual.deinit();

    if (!jsonEqual(expected.value, actual.value)) {
        std.debug.print("fixture-v1.json does not match sys.help --json\nactual: {s}\n", .{response.stdout});
        return error.FixtureHelpMismatch;
    }
}
