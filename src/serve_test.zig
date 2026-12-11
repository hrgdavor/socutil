// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
//! Tests for the v1 command server and the end-to-end wire.
//!
//! These are deliberately an implementation-local test registry: the point is to exercise the
//! framework (framing, both binders, statuses, `sys.help`, disconnect) with commands whose behaviour
//! is obvious from the test. The shared, fixed conformance fixture is separate:
//! `src/conformance_test.zig` + `conformance/command-registry/`.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const registry = @import("registry.zig");
const serve = @import("serve.zig");
const binary = @import("binary.zig");

// --------------------------------------------------------------------------------------------- test registry

const echo_descriptor = registry.Descriptor{
    .name = "echo",
    .summary = "Copy stdin to stdout",
    .usage = "echo",
    .streaming = true,
};

fn echo_handler(context: *registry.Context) anyerror!i32 {
    var buffer: [4096]u8 = undefined;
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

const args_descriptor = registry.Descriptor{
    .name = "args",
    .summary = "Print the bound values, so both shapes can be compared",
    .usage = "args [--limit N] [--tag T]... [--verbose] [path]",
    .params = &.{
        .{ .name = "path", .kind = .positional, .type = .path, .default = .{ .path = "." } },
        .{ .name = "limit", .kind = .flag, .type = .uint, .default = .{ .uint = 0 } },
        .{ .name = "tag", .kind = .flag, .type = .string, .repeatable = true },
        .{ .name = "verbose", .kind = .flag, .type = .bool },
    },
};

fn args_handler(context: *registry.Context) anyerror!i32 {
    try context.print("path={s}\n", .{context.string("path") orelse ""});
    try context.print("limit={d}\n", .{context.uint("limit") orelse 0});
    try context.print("verbose={s}\n", .{if (context.boolean("verbose") orelse false) "true" else "false"});
    try context.print("tags=", .{});
    for (context.values("tag"), 0..) |value, i| {
        if (i != 0) try context.print(",", .{});
        switch (value) {
            .string => |text| try context.print("{s}", .{text}),
            else => {},
        }
    }
    try context.print("\n", .{});
    return 0;
}

const status_descriptor = registry.Descriptor{
    .name = "status",
    .summary = "Exit with the given status",
    .usage = "status [--code N]",
    .params = &.{.{ .name = "code", .kind = .flag, .type = .int, .default = .{ .int = 0 } }},
};

fn status_handler(context: *registry.Context) anyerror!i32 {
    return @intCast(context.int("code") orelse 0);
}

const signal_descriptor = registry.Descriptor{
    .name = "signal",
    .summary = "Return a negative status, meaning -signal",
    .usage = "signal [--sig N]",
    .params = &.{.{ .name = "sig", .kind = .flag, .type = .uint, .default = .{ .uint = 11 } }},
};

fn signal_handler(context: *registry.Context) anyerror!i32 {
    const signal = context.uint("sig") orelse 11;
    return -@as(i32, @intCast(signal));
}

const empty_descriptor = registry.Descriptor{
    .name = "empty",
    .summary = "Succeed with no output",
    .usage = "empty",
};

fn empty_handler(_: *registry.Context) anyerror!i32 {
    return 0;
}

var stream_started = std.atomic.Value(bool).init(false);
var stream_stopped = std.atomic.Value(bool).init(false);

const stream_descriptor = registry.Descriptor{
    .name = "stream",
    .summary = "Tick until the client disconnects",
    .usage = "stream",
    .streaming = true,
};

fn stream_handler(context: *registry.Context) anyerror!i32 {
    stream_started.store(true, .release);
    stream_stopped.store(false, .release);
    var payload: [4096]u8 = undefined;
    @memset(&payload, 'x');
    var i: usize = 0;
    // Bounded so a bug cannot leave the test process hanging forever; a connected client would
    // see several megabytes of ticks and then a clean close.
    while (i < 10_000) : (i += 1) {
        context.write(&payload) catch {
            stream_stopped.store(true, .release);
            return 0;
        };
        context.flush() catch {
            stream_stopped.store(true, .release);
            return 0;
        };
        context.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    return 0;
}

fn testRegistry() !registry.Registry {
    var reg = try registry.Registry.init(std.testing.allocator, "socutil-test", "0.0.0");
    errdefer reg.deinit();
    try reg.add(echo_descriptor, echo_handler);
    try reg.add(args_descriptor, args_handler);
    try reg.add(status_descriptor, status_handler);
    try reg.add(signal_descriptor, signal_handler);
    try reg.add(empty_descriptor, empty_handler);
    try reg.add(stream_descriptor, stream_handler);
    return reg;
}

const bin_echo_descriptor = registry.Descriptor{
    .name = "bin.echo",
    .summary = "Binary test: echo stdin until 0x04",
    .usage = "bin.echo",
    .streaming = true,
};

fn binEchoHandler(context: *registry.Context) anyerror!i32 {
    var buffer: [4096]u8 = undefined;
    while (true) {
        var data = [_][]u8{buffer[0..]};
        const n = context.stdin.readVec(&data) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        if (std.mem.indexOfScalar(u8, buffer[0..n], 0x04)) |at| {
            if (at != 0) try context.write(buffer[0..at]);
            return 0;
        }
        try context.write(buffer[0..n]);
        try context.flush();
    }
    return 0;
}

var resize_rows = std.atomic.Value(u32).init(0);
var resize_cols = std.atomic.Value(u32).init(0);
var cancel_seen = std.atomic.Value(bool).init(false);

fn testResizeCallback(_: *registry.Context, rows: u32, cols: u32, _: u32, _: u32) void {
    resize_rows.store(rows, .release);
    resize_cols.store(cols, .release);
}

fn testCancelCallback(_: *registry.Context) void {
    cancel_seen.store(true, .release);
}

const bin_control_descriptor = registry.Descriptor{
    .name = "bin.control",
    .summary = "Binary test: announce size, then wait for control events",
    .usage = "bin.control",
    .streaming = true,
};

fn binControlHandler(context: *registry.Context) anyerror!i32 {
    context.setOnResize(testResizeCallback);
    context.setOnCancel(testCancelCallback);
    const initial = context.latestResize();
    try context.print("size={d}x{d}\n", .{ initial.rows, initial.cols });

    var buffer: [1024]u8 = undefined;
    while (true) {
        var data = [_][]u8{buffer[0..]};
        _ = context.stdin.readVec(&data) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
    }
    return 0;
}

const bin_fail_descriptor = registry.Descriptor{
    .name = "bin.fail",
    .summary = "Binary test: return a handler error",
    .usage = "bin.fail",
};

fn binFailHandler(_: *registry.Context) anyerror!i32 {
    return error.BinaryFailure;
}

const tty_descriptor = registry.Descriptor{
    .name = "tty",
    .summary = "Report the client-reported stdio shape",
    .usage = "tty",
};

fn ttyText(is_tty: bool) []const u8 {
    return if (is_tty) "tty" else "pipe";
}

fn ttyHandler(context: *registry.Context) anyerror!i32 {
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

fn ttyRegistry() !registry.Registry {
    var reg = try testRegistry();
    errdefer reg.deinit();
    try reg.add(tty_descriptor, ttyHandler);
    return reg;
}

fn binaryRegistry() !registry.Registry {
    var reg = try testRegistry();
    errdefer reg.deinit();
    try reg.add(bin_echo_descriptor, binEchoHandler);
    try reg.add(bin_control_descriptor, binControlHandler);
    try reg.add(bin_fail_descriptor, binFailHandler);
    return reg;
}

// --------------------------------------------------------------------------------------------- server harness

const TestServer = struct {
    tmp: std.testing.TmpDir,
    path: []u8,
    listener: serve.Listener,
    thread: ?std.Thread = null,
    connections: usize,
    handled: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn start(reg: *const registry.Registry, connections: usize) !*TestServer {
        const io = std.testing.io;
        const self = try std.testing.allocator.create(TestServer);
        errdefer std.testing.allocator.destroy(self);

        self.* = .{
            .tmp = std.testing.tmpDir(.{}),
            .path = undefined,
            .listener = undefined,
            .connections = connections,
        };
        errdefer self.tmp.cleanup();

        const rel = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache/tmp", &self.tmp.sub_path });
        defer std.testing.allocator.free(rel);
        const absolute = try Io.Dir.cwd().realPathFileAlloc(io, rel, std.testing.allocator);
        defer std.testing.allocator.free(absolute);
        self.path = try std.fs.path.join(std.testing.allocator, &.{ absolute, "sock" });
        errdefer std.testing.allocator.free(self.path);

        self.listener = try serve.listen(io, std.testing.allocator, self.path, reg);
        errdefer self.listener.deinit();

        self.thread = try std.Thread.spawn(.{}, acceptThread, .{self});
        return self;
    }

    fn stop(self: *TestServer) void {
        // A failed assertion may leave the accept thread blocked with connections outstanding.
        // Wake it with one dummy connection before joining, so a test failure does not hang the
        // suite; on the success path every expected connection was already served.
        self.stopping.store(true, .release);
        if (self.handled.load(.acquire) < self.connections) {
            if (net.UnixAddress.init(self.path)) |address| {
                if (address.connect(self.listener.io)) |wake| wake.close(self.listener.io) else |_| {}
            } else |_| {}
        }
        if (self.thread) |thread| thread.join();
        self.thread = null;
        self.listener.deinit();
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
        std.testing.allocator.destroy(self);
    }
};

fn acceptThread(server: *TestServer) void {
    var i: usize = 0;
    while (i < server.connections) : (i += 1) {
        if (server.stopping.load(.acquire)) return;
        const stream = server.listener.accept() catch return;
        serve.handleConnection(
            server.listener.io,
            server.listener.gpa,
            server.listener.registry,
            stream,
        );
        _ = server.handled.fetchAdd(1, .release);
        if (server.stopping.load(.acquire)) return;
    }
}

const Response = struct {
    status: i32,
    errtext: []const u8,
    stdout: []const u8,
    /// The whole response, so the slices above stay alive.
    bytes: []u8,

    fn parse(bytes: []u8) Response {
        if (bytes.len == 0) {
            return .{ .status = 1, .errtext = "", .stdout = "", .bytes = bytes };
        }
        const lf = std.mem.indexOfScalar(u8, bytes, '\n');
        const line = if (lf) |at| bytes[0..at] else bytes;
        const stdout = if (lf) |at| bytes[at + 1 ..] else &.{};
        const space = std.mem.indexOfScalar(u8, line, ' ');
        const token = if (space) |at| line[0..at] else line;

        var valid = token.len != 0;
        var i: usize = 0;
        if (valid and token[0] == '-') {
            i = 1;
            if (i == token.len) valid = false;
        }
        if (valid) {
            for (token[i..]) |c| {
                if (!std.ascii.isDigit(c)) {
                    valid = false;
                    break;
                }
            }
        }
        const status = if (valid) (std.fmt.parseInt(i32, token, 10) catch null) else null;
        if (status == null) {
            return .{ .status = 1, .errtext = line, .stdout = stdout, .bytes = bytes };
        }
        return .{
            .status = status.?,
            .errtext = if (space) |at| line[at + 1 ..] else &.{},
            .stdout = stdout,
            .bytes = bytes,
        };
    }
};

fn call(
    path: []const u8,
    line: []const u8,
    stdin: []const u8,
) !Response {
    const io = std.testing.io;
    const address = try net.UnixAddress.init(path);
    const stream = try address.connect(io);
    defer stream.close(io);

    var write_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    try writer.interface.writeAll(line);
    if (stdin.len != 0) try writer.interface.writeAll(stdin);
    try writer.interface.flush();
    try stream.shutdown(io, .send);

    var read_buffer: [8192]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const bytes = try reader.interface.allocRemaining(std.testing.allocator, .unlimited);
    return Response.parse(bytes);
}

fn freeResponse(response: Response) void {
    std.testing.allocator.free(response.bytes);
}

// --------------------------------------------------------------------------------------------- request parsing

test "the request parser requires exactly one call shape" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args = try serve.parseRequest(arena,
        \\{"v":1,"command":"args","args":["--limit","10"],"cwd":"/tmp"}
    );
    try std.testing.expectEqualStrings("args", args.command);
    try std.testing.expectEqual(@as(usize, 2), args.args.?.len);
    try std.testing.expect(args.params == null);

    const params = try serve.parseRequest(arena,
        \\{"v":1,"command":"args","params":{"limit":10},"cwd":"/tmp"}
    );
    try std.testing.expectEqual(@as(usize, 1), params.params.?.len);
    try std.testing.expect(params.args == null);

    try std.testing.expectError(error.InvalidParams, serve.parseRequest(arena,
        \\{"v":1,"command":"args","args":[],"params":{},"cwd":"/tmp"}
    ));
    try std.testing.expectError(error.InvalidParams, serve.parseRequest(arena,
        \\{"v":1,"command":"args","cwd":"/tmp"}
    ));
}

test "the request parser rejects malformed envelopes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectError(error.InvalidJson, serve.parseRequest(arena, "{\"v\":1"));
    try std.testing.expectError(error.TrailingData, serve.parseRequest(arena,
        \\{"v":1,"command":"args","args":[],"cwd":"/tmp"} extra
    ));
    try std.testing.expectError(error.DuplicateKey, serve.parseRequest(arena,
        \\{"v":1,"command":"args","args":[],"cwd":"/tmp","cwd":"/"}
    ));
    try std.testing.expectError(error.UnsupportedVersion, serve.parseRequest(arena,
        \\{"v":2,"command":"args","args":[],"cwd":"/tmp"}
    ));
    try std.testing.expectError(error.InvalidCommand, serve.parseRequest(arena,
        \\{"v":1,"command":"a/b","args":[],"cwd":"/tmp"}
    ));
    try std.testing.expectError(error.InvalidCommand, serve.parseRequest(arena,
        \\{"v":1,"command":"a_b","args":[],"cwd":"/tmp"}
    ));
    try std.testing.expectError(error.InvalidCwd, serve.parseRequest(arena,
        \\{"v":1,"command":"args","args":[],"cwd":"relative"}
    ));
    try std.testing.expectError(error.InvalidArgs, serve.parseRequest(arena,
        \\{"v":1,"command":"args","args":[1],"cwd":"/tmp"}
    ));
    try std.testing.expectError(error.NulInString, serve.parseRequest(arena,
        \\{"v":1,"command":"args","args":["a\u0000b"],"cwd":"/tmp"}
    ));
    try std.testing.expectError(error.InvalidEnv, serve.parseRequest(arena,
        \\{"v":1,"command":"args","args":[],"cwd":"/tmp","env":{"A":1}}
    ));
    try std.testing.expectError(error.InvalidParams, serve.parseRequest(arena,
        \\{"v":1,"command":"args","params":{"tag":{"nested":true}},"cwd":"/tmp"}
    ));
    try std.testing.expectError(error.InvalidTty, serve.parseRequest(arena,
        \\{"v":1,"command":"args","args":[],"cwd":"/tmp","tty":true}
    ));
    try std.testing.expectError(error.InvalidTty, serve.parseRequest(arena,
        \\{"v":1,"command":"args","args":[],"cwd":"/tmp","tty":{"stdin":true}}
    ));
    try std.testing.expectError(error.InvalidTty, serve.parseRequest(arena,
        \\{"v":1,"command":"args","args":[],"cwd":"/tmp","tty":{"stdin":true,"stdout":false,"stderr":0}}
    ));
    try std.testing.expectError(error.InvalidTty, serve.parseRequest(arena,
        \\{"v":1,"command":"args","args":[],"cwd":"/tmp","tty":{"stdin":true,"stdout":false,"stderr":false,"extra":true}}
    ));
}

test "unknown keys are ignored, as v1 requires" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const request = try serve.parseRequest(arena,
        \\{"v":1,"command":"args","args":[],"cwd":"/tmp","future":{"a":[1,2,3]}}
    );
    try std.testing.expectEqualStrings("args", request.command);
    try std.testing.expectEqual(@as(usize, 0), request.env.len);
}

test "tty is optional, may be null, and is read by the binary hello too" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const absent = try serve.parseRequest(arena,
        \\{"v":1,"command":"args","args":[],"cwd":"/tmp"}
    );
    try std.testing.expectEqual(@as(?registry.Tty, null), absent.tty);

    const explicit_null = try serve.parseRequest(arena,
        \\{"v":1,"command":"args","args":[],"cwd":"/tmp","tty":null}
    );
    try std.testing.expectEqual(@as(?registry.Tty, null), explicit_null.tty);

    const request = try serve.parseRequest(arena,
        \\{"v":1,"command":"args","args":[],"cwd":"/tmp","tty":{"stdin":true,"stdout":false,"stderr":true}}
    );
    try std.testing.expectEqual(@as(?registry.Tty, .{
        .stdin = true,
        .stdout = false,
        .stderr = true,
    }), request.tty);

    const named = try serve.parseRequest(arena,
        \\{"v":1,"command":"args","params":{"tag":"a"},"cwd":"/tmp","tty":{"stdin":false,"stdout":true,"stderr":false}}
    );
    try std.testing.expectEqual(@as(?registry.Tty, .{
        .stdin = false,
        .stdout = true,
        .stderr = false,
    }), named.tty);

    const hello = try serve.parseHello(arena,
        \\{"v":1,"command":"args","args":[],"cwd":"/tmp","tty":{"stdin":true,"stdout":true,"stderr":false},"rows":24,"cols":80}
    );
    try std.testing.expectEqual(@as(?registry.Tty, .{
        .stdin = true,
        .stdout = true,
        .stderr = false,
    }), hello.request.tty);
    try std.testing.expectEqual(@as(u32, 24), hello.size.rows);
}

test "the binary hello parser reads size and ignores unknown fields" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const hello = try serve.parseHello(arena,
        \\{"v":1,"command":"args","args":[],"cwd":"/tmp","rows":24,"cols":80,"width_px":640,"height_px":480,"future":{"a":1}}
    );
    try std.testing.expectEqualStrings("args", hello.request.command);
    try std.testing.expectEqual(@as(u32, 24), hello.size.rows);
    try std.testing.expectEqual(@as(u32, 80), hello.size.cols);
    try std.testing.expectEqual(@as(u32, 640), hello.size.width_px);
    try std.testing.expectEqual(@as(u32, 480), hello.size.height_px);

    try std.testing.expectError(error.InvalidSize, serve.parseHello(arena,
        \\{"v":1,"command":"args","args":[],"cwd":"/tmp","rows":-1}
    ));
}

// --------------------------------------------------------------------------------------------- end to end

test "argv and named params produce the same result over the socket" {
    var reg = try testRegistry();
    defer reg.deinit();
    const server = try TestServer.start(&reg, 2);
    defer server.stop();

    const expected = "path=.\nlimit=10\nverbose=true\ntags=a,b\n";

    const from_args = try call(
        server.path,
        "{\"v\":1,\"command\":\"args\",\"args\":[\"--limit\",\"10\",\"--tag\",\"a\",\"--tag\",\"b\",\"--verbose\",\".\"],\"cwd\":\"/tmp\"}\n",
        "",
    );
    defer freeResponse(from_args);
    try std.testing.expectEqual(@as(i32, 0), from_args.status);
    try std.testing.expectEqualStrings(expected, from_args.stdout);

    const from_params = try call(
        server.path,
        "{\"v\":1,\"command\":\"args\",\"params\":{\"limit\":10,\"tag\":[\"a\",\"b\"],\"verbose\":true,\"path\":\".\"},\"cwd\":\"/tmp\"}\n",
        "",
    );
    defer freeResponse(from_params);
    try std.testing.expectEqual(@as(i32, 0), from_params.status);
    try std.testing.expectEqualStrings(expected, from_params.stdout);
}

test "tty reaches a v1 handler and absence or null is unknown" {
    var reg = try ttyRegistry();
    defer reg.deinit();
    const server = try TestServer.start(&reg, 3);
    defer server.stop();

    const known = try call(
        server.path,
        "{\"v\":1,\"command\":\"tty\",\"args\":[],\"cwd\":\"/tmp\",\"tty\":{\"stdin\":true,\"stdout\":false,\"stderr\":true}}\n",
        "",
    );
    defer freeResponse(known);
    try std.testing.expectEqual(@as(i32, 0), known.status);
    try std.testing.expectEqualStrings("stdin=tty stdout=pipe stderr=tty\n", known.stdout);

    const missing = try call(
        server.path,
        "{\"v\":1,\"command\":\"tty\",\"args\":[],\"cwd\":\"/tmp\"}\n",
        "",
    );
    defer freeResponse(missing);
    try std.testing.expectEqualStrings("tty=unknown\n", missing.stdout);

    const explicit_null = try call(
        server.path,
        "{\"v\":1,\"command\":\"tty\",\"args\":[],\"cwd\":\"/tmp\",\"tty\":null}\n",
        "",
    );
    defer freeResponse(explicit_null);
    try std.testing.expectEqualStrings("tty=unknown\n", explicit_null.stdout);
}

test "the status line carries success, exit codes and -signal" {
    var reg = try testRegistry();
    defer reg.deinit();
    const server = try TestServer.start(&reg, 3);
    defer server.stop();

    const empty = try call(server.path, "{\"v\":1,\"command\":\"empty\",\"args\":[],\"cwd\":\"/tmp\"}\n", "");
    defer freeResponse(empty);
    try std.testing.expectEqual(@as(i32, 0), empty.status);
    try std.testing.expectEqualStrings("", empty.errtext);
    try std.testing.expectEqualStrings("", empty.stdout);

    const failed = try call(server.path, "{\"v\":1,\"command\":\"status\",\"args\":[\"--code\",\"7\"],\"cwd\":\"/tmp\"}\n", "");
    defer freeResponse(failed);
    try std.testing.expectEqual(@as(i32, 7), failed.status);
    try std.testing.expectEqualStrings("", failed.errtext);

    const killed = try call(server.path, "{\"v\":1,\"command\":\"signal\",\"args\":[\"--sig\",\"11\"],\"cwd\":\"/tmp\"}\n", "");
    defer freeResponse(killed);
    try std.testing.expectEqual(@as(i32, -11), killed.status);
    try std.testing.expectEqualStrings("", killed.errtext);
}

test "stdin bytes after the request line are preserved" {
    var reg = try testRegistry();
    defer reg.deinit();
    const server = try TestServer.start(&reg, 1);
    defer server.stop();

    const body = "hello\x00binary\n";
    const response = try call(
        server.path,
        "{\"v\":1,\"command\":\"echo\",\"args\":[],\"cwd\":\"/tmp\"}\n",
        body,
    );
    defer freeResponse(response);
    try std.testing.expectEqual(@as(i32, 0), response.status);
    try std.testing.expectEqualStrings(body, response.stdout);
}

test "sys.help has --names, --info, --json and a default" {
    var reg = try testRegistry();
    defer reg.deinit();
    const server = try TestServer.start(&reg, 4);
    defer server.stop();

    const names = try call(server.path, "{\"v\":1,\"command\":\"sys.help\",\"args\":[\"--names\"],\"cwd\":\"/tmp\"}\n", "");
    defer freeResponse(names);
    try std.testing.expectEqualStrings(
        "args\necho\nempty\nsignal\nstatus\nstream\nsys.help\n",
        names.stdout,
    );

    const info = try call(server.path, "{\"v\":1,\"command\":\"sys.help\",\"args\":[\"--info\"],\"cwd\":\"/tmp\"}\n", "");
    defer freeResponse(info);
    try std.testing.expect(std.mem.startsWith(u8, info.stdout, "args\tPrint the bound values"));
    try std.testing.expect(std.mem.endsWith(u8, info.stdout, "sys.help\tDescribe the commands this daemon serves\n"));

    const default_mode = try call(server.path, "{\"v\":1,\"command\":\"sys.help\",\"args\":[],\"cwd\":\"/tmp\"}\n", "");
    defer freeResponse(default_mode);
    try std.testing.expectEqualStrings(info.stdout, default_mode.stdout);

    const json = try call(server.path, "{\"v\":1,\"command\":\"sys.help\",\"args\":[\"--json\"],\"cwd\":\"/tmp\"}\n", "");
    defer freeResponse(json);
    try std.testing.expectEqual(@as(i32, 0), json.status);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json.stdout, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("schema").?.integer);
    try std.testing.expectEqualStrings("socutil-test", parsed.value.object.get("daemon").?.object.get("name").?.string);
    const commands = parsed.value.object.get("commands").?.array.items;
    try std.testing.expectEqual(@as(usize, 7), commands.len);
    try std.testing.expectEqualStrings("sys.help", commands[6].object.get("name").?.string);
    const sys_help_params = commands[6].object.get("params").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), sys_help_params.len);
}

test "a malformed or unknown request is an errtext line with assumed status 1" {
    var reg = try testRegistry();
    defer reg.deinit();
    const server = try TestServer.start(&reg, 5);
    defer server.stop();

    const both = try call(
        server.path,
        "{\"v\":1,\"command\":\"args\",\"args\":[],\"params\":{},\"cwd\":\"/tmp\"}\n",
        "",
    );
    defer freeResponse(both);
    try std.testing.expectEqual(@as(i32, 1), both.status);
    try std.testing.expect(std.mem.indexOf(u8, both.errtext, "exactly one") != null);
    try std.testing.expectEqualStrings("", both.stdout);

    const unknown = try call(server.path, "{\"v\":1,\"command\":\"nope\",\"args\":[],\"cwd\":\"/tmp\"}\n", "");
    defer freeResponse(unknown);
    try std.testing.expectEqual(@as(i32, 1), unknown.status);
    try std.testing.expect(std.mem.indexOf(u8, unknown.errtext, "unknown command") != null);
    try std.testing.expectEqualStrings("", unknown.stdout);

    const bad_name = try call(server.path, "{\"v\":1,\"command\":\"a/b\",\"args\":[],\"cwd\":\"/tmp\"}\n", "");
    defer freeResponse(bad_name);
    try std.testing.expectEqual(@as(i32, 1), bad_name.status);
    try std.testing.expect(std.mem.indexOf(u8, bad_name.errtext, "command name") != null);
    try std.testing.expectEqualStrings("", bad_name.stdout);

    const bad_json = try call(server.path, "{\"v\":1,\n", "");
    defer freeResponse(bad_json);
    try std.testing.expectEqual(@as(i32, 1), bad_json.status);
    try std.testing.expect(std.mem.indexOf(u8, bad_json.errtext, "malformed JSON") != null);
    try std.testing.expectEqualStrings("", bad_json.stdout);

    const bad_flag = try call(server.path, "{\"v\":1,\"command\":\"args\",\"args\":[\"--nope\"],\"cwd\":\"/tmp\"}\n", "");
    defer freeResponse(bad_flag);
    try std.testing.expectEqual(@as(i32, 1), bad_flag.status);
    try std.testing.expect(std.mem.indexOf(u8, bad_flag.errtext, "unknown flag") != null);
    try std.testing.expectEqualStrings("", bad_flag.stdout);
}

test "sys.help rejects a conflicting mode flag" {
    var reg = try testRegistry();
    defer reg.deinit();
    const server = try TestServer.start(&reg, 1);
    defer server.stop();

    const response = try call(
        server.path,
        "{\"v\":1,\"command\":\"sys.help\",\"args\":[\"--json\",\"--names\"],\"cwd\":\"/tmp\"}\n",
        "",
    );
    defer freeResponse(response);
    try std.testing.expectEqual(@as(i32, 2), response.status);
    try std.testing.expectEqualStrings("", response.errtext);
    try std.testing.expect(std.mem.indexOf(u8, response.stdout, "at most one") != null);
}

test "a client disconnect stops a streaming handler" {
    stream_started.store(false, .release);
    stream_stopped.store(false, .release);

    var reg = try testRegistry();
    defer reg.deinit();
    const server = try TestServer.start(&reg, 1);
    defer server.stop();

    const io = std.testing.io;
    const address = try net.UnixAddress.init(server.path);
    const stream = try address.connect(io);
    var stream_closed = false;
    defer if (!stream_closed) stream.close(io);

    var write_buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    try writer.interface.writeAll("{\"v\":1,\"command\":\"stream\",\"args\":[],\"cwd\":\"/tmp\"}\n");
    try writer.interface.flush();

    var read_buffer: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const status_line = try reader.interface.takeDelimiterInclusive('\n');
    try std.testing.expectEqualStrings("0 \n", status_line);
    _ = try reader.interface.take(1);

    // Close without reading the rest: the server's next write/flush fails, which is the
    // cooperative kill a long-running handler sees through `Context.out`.
    stream.close(io);
    stream_closed = true;

    var waited_ms: usize = 0;
    while (!stream_stopped.load(.acquire) and waited_ms < 5000) : (waited_ms += 10) {
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(stream_started.load(.acquire));
    try std.testing.expect(stream_stopped.load(.acquire));
}

test "the listener socket is owner-only on POSIX" {
    if (!serve.has_posix_modes) return error.SkipZigTest;

    var reg = try testRegistry();
    defer reg.deinit();
    const server = try TestServer.start(&reg, 0);
    defer server.stop();

    const io = std.testing.io;
    const dir_path = std.fs.path.dirname(server.path).?;
    const name = std.fs.path.basename(server.path);
    var dir = try Io.Dir.openDirAbsolute(io, dir_path, .{});
    defer dir.close(io);
    const stat = try dir.statFile(io, name, .{});
    try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
}

// --------------------------------------------------------------------------------------------- binary wire

const BinaryFrame = struct {
    kind: u8,
    payload: []u8,
};

fn writeFrame(writer: *Io.Writer, kind: u8, payload: []const u8) !void {
    try binary.writeFrame(writer, kind, payload);
    try writer.flush();
}

fn writeRawFrameHeader(writer: *Io.Writer, kind: u8, flags: u8, length: u32) !void {
    var header: [6]u8 = undefined;
    header[0] = kind;
    header[1] = flags;
    std.mem.writeInt(u32, header[2..6], length, .little);
    try writer.writeAll(&header);
    try writer.flush();
}

fn readFrame(reader: *Io.Reader, allocator: std.mem.Allocator) !BinaryFrame {
    const header = try binary.readHeader(reader);
    try std.testing.expectEqual(@as(u8, 0), header.flags);
    if (header.len > binary.max_payload) return error.PayloadTooLarge;
    const payload = try binary.readPayload(reader, allocator, header.len, binary.max_payload);
    return .{ .kind = header.kind, .payload = payload };
}

fn freeFrame(frame: BinaryFrame) void {
    if (frame.payload.len != 0) std.testing.allocator.free(frame.payload);
}

fn helloPayload(allocator: std.mem.Allocator, command: []const u8, extra: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{{\"v\":1,\"command\":\"{s}\",\"args\":[],\"cwd\":\"/tmp\",\"rows\":24,\"cols\":80{s}}}",
        .{ command, extra },
    );
}

fn jsonStatus(payload: []const u8) i32 {
    const key = "\"status\":";
    const at = std.mem.indexOf(u8, payload, key) orelse return -999;
    const rest = payload[at + key.len ..];
    var end: usize = 0;
    while (end < rest.len and (rest[end] == '-' or std.ascii.isDigit(rest[end]))) end += 1;
    return std.fmt.parseInt(i32, rest[0..end], 10) catch -999;
}

fn binaryConnect(path: []const u8) !net.Stream {
    const address = try net.UnixAddress.init(path);
    return address.connect(std.testing.io);
}

test "binary hello, session, stdin and stdout" {
    var reg = try binaryRegistry();
    defer reg.deinit();
    const server = try TestServer.start(&reg, 1);
    defer server.stop();

    const io = std.testing.io;
    const stream = try binaryConnect(server.path);
    defer stream.close(io);

    var write_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    const hello = try helloPayload(std.testing.allocator, "bin.echo", "");
    defer std.testing.allocator.free(hello);
    try writeFrame(&writer.interface, @backingInt(binary.FrameType.hello), hello);

    var read_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);

    const server_hello = try readFrame(&reader.interface, std.testing.allocator);
    defer freeFrame(server_hello);
    try std.testing.expectEqual(@as(u8, @backingInt(binary.FrameType.hello)), server_hello.kind);
    try std.testing.expect(std.mem.indexOf(u8, server_hello.payload, "\"v\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, server_hello.payload, "\"session\":\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, server_hello.payload, "\"rows\":24") != null);

    try writeFrame(&writer.interface, @backingInt(binary.FrameType.stdin), "hello");
    const output = try readFrame(&reader.interface, std.testing.allocator);
    defer freeFrame(output);
    try std.testing.expectEqual(@as(u8, @backingInt(binary.FrameType.stdout)), output.kind);
    try std.testing.expectEqualStrings("hello", output.payload);

    try writeFrame(&writer.interface, @backingInt(binary.FrameType.stdin), "\x04");
    const exit = try readFrame(&reader.interface, std.testing.allocator);
    defer freeFrame(exit);
    try std.testing.expectEqual(@as(u8, @backingInt(binary.FrameType.exit)), exit.kind);
    try std.testing.expectEqual(@as(i32, 0), jsonStatus(exit.payload));
}

test "binary hello carries tty metadata" {
    var reg = try ttyRegistry();
    defer reg.deinit();
    const server = try TestServer.start(&reg, 1);
    defer server.stop();

    const io = std.testing.io;
    const stream = try binaryConnect(server.path);
    defer stream.close(io);

    var write_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    const hello = try helloPayload(
        std.testing.allocator,
        "tty",
        ",\"tty\":{\"stdin\":true,\"stdout\":true,\"stderr\":false}",
    );
    defer std.testing.allocator.free(hello);
    try writeFrame(&writer.interface, @backingInt(binary.FrameType.hello), hello);

    var read_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const server_hello = try readFrame(&reader.interface, std.testing.allocator);
    defer freeFrame(server_hello);
    try std.testing.expectEqual(@as(u8, @backingInt(binary.FrameType.hello)), server_hello.kind);

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);
    while (true) {
        const frame = try readFrame(&reader.interface, std.testing.allocator);
        if (frame.kind == @backingInt(binary.FrameType.stdout)) {
            try output.appendSlice(std.testing.allocator, frame.payload);
            freeFrame(frame);
            continue;
        }
        if (frame.kind == @backingInt(binary.FrameType.exit)) {
            try std.testing.expectEqual(@as(i32, 0), jsonStatus(frame.payload));
            freeFrame(frame);
            break;
        }
        freeFrame(frame);
    }
    try std.testing.expectEqualStrings("stdin=tty stdout=tty stderr=pipe\n", output.items);
}

test "binary stdin_eof ends input without cancel" {
    var reg = try binaryRegistry();
    defer reg.deinit();
    const server = try TestServer.start(&reg, 1);
    defer server.stop();

    const io = std.testing.io;
    const stream = try binaryConnect(server.path);
    defer stream.close(io);

    var write_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    const hello = try helloPayload(std.testing.allocator, "bin.echo", "");
    defer std.testing.allocator.free(hello);
    try writeFrame(&writer.interface, @backingInt(binary.FrameType.hello), hello);

    var read_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const server_hello = try readFrame(&reader.interface, std.testing.allocator);
    defer freeFrame(server_hello);
    try std.testing.expectEqual(@as(u8, @backingInt(binary.FrameType.hello)), server_hello.kind);

    try writeFrame(&writer.interface, @backingInt(binary.FrameType.stdin), "abc");
    try writeFrame(&writer.interface, @backingInt(binary.FrameType.stdin_eof), "");

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);
    while (true) {
        const frame = try readFrame(&reader.interface, std.testing.allocator);
        if (frame.kind == @backingInt(binary.FrameType.stdout)) {
            try output.appendSlice(std.testing.allocator, frame.payload);
            freeFrame(frame);
            continue;
        }
        if (frame.kind == @backingInt(binary.FrameType.exit)) {
            try std.testing.expectEqual(@as(i32, 0), jsonStatus(frame.payload));
            freeFrame(frame);
            break;
        }
        freeFrame(frame);
    }
    try std.testing.expectEqualStrings("abc", output.items);
}

test "binary handler failure sends EXIT with status 1" {
    var reg = try binaryRegistry();
    defer reg.deinit();
    const server = try TestServer.start(&reg, 1);
    defer server.stop();

    const io = std.testing.io;
    const stream = try binaryConnect(server.path);
    defer stream.close(io);

    var write_buffer: [2048]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    const hello = try helloPayload(std.testing.allocator, "bin.fail", "");
    defer std.testing.allocator.free(hello);
    try writeFrame(&writer.interface, @backingInt(binary.FrameType.hello), hello);

    var read_buffer: [2048]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const server_hello = try readFrame(&reader.interface, std.testing.allocator);
    defer freeFrame(server_hello);
    try std.testing.expectEqual(@as(u8, @backingInt(binary.FrameType.hello)), server_hello.kind);

    const exit = try readFrame(&reader.interface, std.testing.allocator);
    defer freeFrame(exit);
    try std.testing.expectEqual(@as(u8, @backingInt(binary.FrameType.exit)), exit.kind);
    try std.testing.expectEqual(@as(i32, 1), jsonStatus(exit.payload));
    try std.testing.expect(std.mem.indexOf(u8, exit.payload, "BinaryFailure") != null);
}

test "binary resize callback and cancel -> 130" {
    resize_rows.store(0, .release);
    resize_cols.store(0, .release);
    cancel_seen.store(false, .release);

    var reg = try binaryRegistry();
    defer reg.deinit();
    const server = try TestServer.start(&reg, 1);
    defer server.stop();

    const io = std.testing.io;
    const stream = try binaryConnect(server.path);
    defer stream.close(io);

    var write_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    const hello = try helloPayload(std.testing.allocator, "bin.control", "");
    defer std.testing.allocator.free(hello);
    try writeFrame(&writer.interface, @backingInt(binary.FrameType.hello), hello);

    var read_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const server_hello = try readFrame(&reader.interface, std.testing.allocator);
    defer freeFrame(server_hello);
    try std.testing.expectEqual(@as(u8, @backingInt(binary.FrameType.hello)), server_hello.kind);

    const initial = try readFrame(&reader.interface, std.testing.allocator);
    var initial_text: std.ArrayList(u8) = .empty;
    defer initial_text.deinit(std.testing.allocator);
    var first_frame = initial;
    while (true) {
        try std.testing.expectEqual(@as(u8, @backingInt(binary.FrameType.stdout)), first_frame.kind);
        try initial_text.appendSlice(std.testing.allocator, first_frame.payload);
        freeFrame(first_frame);
        if (std.mem.eql(u8, initial_text.items, "size=24x80\n")) break;
        first_frame = try readFrame(&reader.interface, std.testing.allocator);
    }
    try std.testing.expectEqualStrings("size=24x80\n", initial_text.items);

    try writeFrame(&writer.interface, @backingInt(binary.FrameType.resize), "{\"rows\":30,\"cols\":100,\"width_px\":640,\"height_px\":480}");
    var waited_ms: usize = 0;
    while (resize_rows.load(.acquire) == 0 and waited_ms < 2000) : (waited_ms += 10) {
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expectEqual(@as(u32, 30), resize_rows.load(.acquire));
    try std.testing.expectEqual(@as(u32, 100), resize_cols.load(.acquire));

    try writeFrame(&writer.interface, @backingInt(binary.FrameType.cancel), "");
    const exit = try readFrame(&reader.interface, std.testing.allocator);
    defer freeFrame(exit);
    try std.testing.expectEqual(@as(u8, @backingInt(binary.FrameType.exit)), exit.kind);
    try std.testing.expectEqual(@as(i32, 130), jsonStatus(exit.payload));
    try std.testing.expect(cancel_seen.load(.acquire));
}

test "binary invalid hello and invalid frames close with EXIT" {
    var reg = try binaryRegistry();
    defer reg.deinit();
    const server = try TestServer.start(&reg, 5);
    defer server.stop();

    const io = std.testing.io;

    {
        const stream = try binaryConnect(server.path);
        defer stream.close(io);
        var write_buffer: [1024]u8 = undefined;
        var writer = stream.writer(io, &write_buffer);
        try writeFrame(&writer.interface, @backingInt(binary.FrameType.hello), "{");
        var read_buffer: [1024]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        const exit = try readFrame(&reader.interface, std.testing.allocator);
        defer freeFrame(exit);
        try std.testing.expectEqual(@as(u8, @backingInt(binary.FrameType.exit)), exit.kind);
        try std.testing.expectEqual(@as(i32, 1), jsonStatus(exit.payload));
        try std.testing.expect(std.mem.indexOf(u8, exit.payload, "invalid request") != null);
    }

    {
        const stream = try binaryConnect(server.path);
        defer stream.close(io);
        var write_buffer: [1024]u8 = undefined;
        var writer = stream.writer(io, &write_buffer);
        try writeFrame(&writer.interface, @backingInt(binary.FrameType.hello), "{\"v\":1,\"command\":\"bin.echo\",\"args\":[],\"cwd\":\"/tmp\"}");
        var read_buffer: [1024]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        const hello = try readFrame(&reader.interface, std.testing.allocator);
        defer freeFrame(hello);
        try std.testing.expectEqual(@as(u8, @backingInt(binary.FrameType.hello)), hello.kind);

        try writeRawFrameHeader(&writer.interface, @backingInt(binary.FrameType.stdin), 1, 0);
        const exit = try readFrame(&reader.interface, std.testing.allocator);
        defer freeFrame(exit);
        try std.testing.expectEqual(@as(u8, @backingInt(binary.FrameType.exit)), exit.kind);
        try std.testing.expectEqual(@as(i32, 1), jsonStatus(exit.payload));
        try std.testing.expect(std.mem.indexOf(u8, exit.payload, "flags") != null);
    }

    {
        const stream = try binaryConnect(server.path);
        defer stream.close(io);
        var write_buffer: [1024]u8 = undefined;
        var writer = stream.writer(io, &write_buffer);
        try writeFrame(&writer.interface, @backingInt(binary.FrameType.hello), "{\"v\":1,\"command\":\"bin.echo\",\"args\":[],\"cwd\":\"/tmp\"}");
        var read_buffer: [1024]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        const hello = try readFrame(&reader.interface, std.testing.allocator);
        defer freeFrame(hello);

        try writeRawFrameHeader(&writer.interface, @backingInt(binary.FrameType.stdin), 0, @intCast(binary.max_payload + 1));
        const exit = try readFrame(&reader.interface, std.testing.allocator);
        defer freeFrame(exit);
        try std.testing.expectEqual(@as(u8, @backingInt(binary.FrameType.exit)), exit.kind);
        try std.testing.expect(std.mem.indexOf(u8, exit.payload, "exceeds 16 MiB") != null);
    }

    {
        const stream = try binaryConnect(server.path);
        defer stream.close(io);
        var write_buffer: [1024]u8 = undefined;
        var writer = stream.writer(io, &write_buffer);
        // A non-HELLO first frame closes silently.
        try writeFrame(&writer.interface, @backingInt(binary.FrameType.stdin), "x");
        var read_buffer: [1024]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        const bytes = try reader.interface.allocRemaining(std.testing.allocator, .limited(1024));
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqual(@as(usize, 0), bytes.len);
    }

    {
        const stream = try binaryConnect(server.path);
        defer stream.close(io);
        var write_buffer: [1024]u8 = undefined;
        var writer = stream.writer(io, &write_buffer);
        try writer.interface.writeAll("x");
        try writer.interface.flush();
        try stream.shutdown(io, .send);
        var read_buffer: [1024]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        const bytes = try reader.interface.allocRemaining(std.testing.allocator, .limited(1024));
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqual(@as(usize, 0), bytes.len);
    }
}
