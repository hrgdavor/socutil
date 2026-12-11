// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
//! The v1 command server: an `AF_UNIX` listener, one call per connection.
//!
//! This is the server half of TINY-PROTOCOL.md. A connection carries exactly one LF-terminated
//! JSON request line followed by raw stdin; the reply is one `<exit> <errtext>` status line
//! followed by raw stdout. There is no separate stderr channel, no frame and no trailer.
//!
//! The implementation is deliberately one request per connection:
//!
//!  * the preamble reader keeps the bytes after the LF in the same `Io.Reader`, so stdin is not
//!    lost when the line and the first stdin bytes arrive in one read (TINY-PROTOCOL.md §3.1);
//!  * a command whose descriptor says `streaming` writes status `0` and then streams, so an
//!    interactive command can answer while stdin is still open;
//!  * a buffered command runs to completion into memory first, so it can report its real status;
//!  * a failed write to the client is the disconnect signal. `Context.out` records it and sets
//!    the context's `canceled` flag, which is the cooperative kill a long-running handler checks.
//!
//! The same-uid peer check follows fs-meta's `socket_security.zig` (read-only reference): Linux
//! reads `SO_PEERCRED`, macOS/BSD call `getpeereid(2)`, and Windows/WASI report `unavailable` —
//! the documented gap, not a silent pass. The socket is narrowed to `0600` on POSIX before the
//! first `accept`; on Windows the containing directory's ACL is the only control, as documented.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = Io.net;
const registry = @import("registry.zig");
const binary = @import("binary.zig");

/// TINY-PROTOCOL.md §9: the maximum preamble line, including its LF.
pub const max_preamble: usize = 1 << 20;
pub const max_args: usize = 4096;
pub const max_env: usize = 4096;
pub const max_params: usize = 4096;
/// A protocol rejection uses the bare errtext form: the server writes no code, and the client
/// assumes this status (TINY-PROTOCOL.md §5).
pub const assumed_error_status: i32 = 1;

pub const EnvEntry = registry.EnvEntry;

pub const Request = struct {
    command: []const u8,
    args: ?[]const []const u8 = null,
    params: ?[]const registry.NamedParam = null,
    cwd: []const u8,
    env: []const EnvEntry = &.{},
    /// Client-reported terminal shape; `null` means the client did not report it.
    tty: ?registry.Tty = null,
};

pub const RequestError = error{
    MissingNewline,
    PreambleTooLong,
    InvalidUtf8,
    InvalidJson,
    DuplicateKey,
    TrailingData,
    NestingTooDeep,
    InvalidRequest,
    UnsupportedVersion,
    InvalidCommand,
    InvalidCwd,
    InvalidArgs,
    InvalidParams,
    InvalidSize,
    TooManyArgs,
    TooManyEnv,
    TooManyParams,
    NulInString,
    InvalidEnv,
    InvalidTty,
    OutOfMemory,
};

// --------------------------------------------------------------------------------------------- listener

pub const Listener = struct {
    io: Io,
    gpa: std.mem.Allocator,
    registry: *const registry.Registry,
    listener: net.Server,
    /// Borrowed; the caller owns the path and keeps it alive for the listener's lifetime.
    socket_path: []const u8,

    pub fn accept(self: *Listener) !net.Stream {
        return self.listener.accept(self.io);
    }

    /// Stop listening and remove the socket file. The file removal is best-effort: a socket that
    /// was already unlinked, or is still in use by an old connection, is not an error here.
    pub fn deinit(self: *Listener) void {
        self.listener.deinit(self.io);
        deleteSocketFile(self.io, self.socket_path);
    }
};

/// `deleteFileAbsolute` only takes an absolute path; a development daemon may be started with a
/// relative socket path (`socutil serve .tmp/dev.sock`), so resolve the two cases explicitly.
fn deleteSocketFile(io: Io, path: []const u8) void {
    if (Io.Dir.path.isAbsolute(path)) {
        Io.Dir.deleteFileAbsolute(io, path) catch {};
    } else {
        Io.Dir.cwd().deleteFile(io, path) catch {};
    }
}

/// Bind `socket_path`, narrow it on POSIX, and return the listener. The first `accept` may start
/// only after the mode is set, which is what makes the owner-only claim honest.
pub fn listen(
    io: Io,
    gpa: std.mem.Allocator,
    socket_path: []const u8,
    reg: *const registry.Registry,
) !Listener {
    const address = net.UnixAddress.init(socket_path) catch return error.SocketPathTooLong;
    var listener = try address.listen(io, .{});
    errdefer listener.deinit(io);
    try restrictSocketFile(io, socket_path);
    return .{
        .io = io,
        .gpa = gpa,
        .registry = reg,
        .listener = listener,
        .socket_path = socket_path,
    };
}

/// Run until the I/O is canceled. Each connection gets its own thread, so one long-running
/// command does not block the next client.
pub fn run(
    io: Io,
    gpa: std.mem.Allocator,
    socket_path: []const u8,
    reg: *const registry.Registry,
) !void {
    var server = try listen(io, gpa, socket_path, reg);
    defer server.deinit();

    // Announce only after the bind and the owner-only mode succeeded; the HTTP `run` prints its
    // bound URL for the same reason.
    var announce_buffer: [1024]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &announce_buffer);
    try stdout.interface.print("socutil serve: listening on unix:{s}\n", .{socket_path});
    try stdout.interface.flush();

    try serverLoop(&server);
}

/// The accept loop, without the startup line. `run` uses it after announcing; a fixture or an
/// embedding daemon can print its own name and reuse the same loop.
pub fn serverLoop(server: *Listener) !void {
    const io = server.io;
    while (true) {
        const stream = server.accept() catch |err| switch (err) {
            error.Canceled => return,
            else => {
                std.log.err("socutil serve: accept failed: {s}", .{@errorName(err)});
                io.sleep(.fromMilliseconds(20), .awake) catch {};
                continue;
            },
        };
        const thread = std.Thread.spawn(.{}, connectionThread, .{
            server.io,
            server.gpa,
            server.registry,
            stream,
        }) catch |err| {
            std.log.err("socutil serve: cannot start a connection: {s}", .{@errorName(err)});
            stream.close(io);
            continue;
        };
        thread.detach();
    }
}

fn connectionThread(io: Io, gpa: std.mem.Allocator, reg: *const registry.Registry, stream: net.Stream) void {
    handleConnection(io, gpa, reg, stream);
}

// --------------------------------------------------------------------------------------------- dev registry

const echoDescriptor = registry.Descriptor{
    .name = "echo",
    .summary = "Copy stdin to stdout",
    .usage = "echo",
    .output = .text,
    .streaming = true,
};

fn echoHandler(context: *registry.Context) anyerror!i32 {
    var buffer: [8192]u8 = undefined;
    while (true) {
        var data = [_][]u8{buffer[0..]};
        const n = context.stdin.readVec(&data) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        try context.write(buffer[0..n]);
        // An interactive echo must not wait for 8 KiB of input before the first byte is visible.
        try context.flush();
    }
    return 0;
}

const statusDescriptor = registry.Descriptor{
    .name = "status",
    .summary = "Exit with the given status code",
    .usage = "status [--code N]",
    .params = &.{
        .{ .name = "code", .kind = .flag, .type = .int, .default = .{ .int = 0 }, .summary = "the exit code" },
    },
    .output = .text,
};

fn statusHandler(context: *registry.Context) anyerror!i32 {
    const code = context.int("code") orelse 0;
    if (code < std.math.minInt(i32) or code > std.math.maxInt(i32)) {
        try context.print("status: code does not fit in an int32\n", .{});
        return 2;
    }
    return @intCast(code);
}

/// The built-in development registry: enough for `socutil serve` to be useful and for a client
/// to discover the protocol, with no fixture and no HTTP. `sys.help` is added by `Registry.init`.
pub fn devRegistry(allocator: std.mem.Allocator) !registry.Registry {
    var reg = try registry.Registry.init(allocator, "socutil-dev", registry.socutil_version);
    errdefer reg.deinit();
    try reg.add(echoDescriptor, echoHandler);
    try reg.add(statusDescriptor, statusHandler);
    return reg;
}

// --------------------------------------------------------------------------------------------- security

/// Whether this build can set a POSIX mode. Windows and WASI cannot; that is the documented gap,
/// not something to pretend about.
pub const has_posix_modes = builtin.os.tag != .windows and builtin.os.tag != .wasi;

const socket_mode: u32 = 0o600;

/// Narrow an already-bound socket to `0600`, before the first `accept`. A failure is returned,
/// not ignored: on a platform without peer credentials the mode is the only control. Windows has
/// neither POSIX modes nor a peer query, so the containing directory's ACL is the whole boundary
/// there — document it, do not fake it.
fn restrictSocketFile(io: Io, path: []const u8) !void {
    if (comptime !has_posix_modes) return; // documented gap, see the module comment

    const dir_path = std.fs.path.dirname(path) orelse ".";
    const name = std.fs.path.basename(path);
    var dir = if (Io.Dir.path.isAbsolute(dir_path))
        try Io.Dir.openDirAbsolute(io, dir_path, .{})
    else
        try Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);
    try dir.setFilePermissions(io, name, @fromBackingInt(@intCast(socket_mode)), .{});
}

/// One end's kernel-reported identity.
pub const Peer = struct {
    uid: u32,
    gid: u32,
};

/// `unavailable` is not `same_user`: a platform that cannot report credentials leaves the
/// decision to the socket mode, and the caller must be able to say so.
pub const PeerAuthentication = enum {
    same_user,
    other_user,
    unavailable,
};

pub fn sameCredentials(ours: Peer, theirs: Peer) bool {
    // The protocol's rule is same-uid; the gid is part of the identity fs-meta compares, and a
    // peer that shares the uid but runs in another group is still the same file owner here.
    return ours.uid == theirs.uid;
}

/// This process's effective uid/gid, or `null` where the platform has no such notion.
pub fn ownPeer() ?Peer {
    return switch (comptime builtin.os.tag) {
        .linux => .{ .uid = @intCast(std.os.linux.geteuid()), .gid = @intCast(std.os.linux.getegid()) },
        .macos, .freebsd, .netbsd, .openbsd, .dragonfly => .{
            .uid = @intCast(std.c.geteuid()),
            .gid = @intCast(std.c.getegid()),
        },
        else => null,
    };
}

/// Ask the kernel who is on the other end of `stream` and compare it with this process. A query
/// that fails is `unavailable`, never `same_user`.
pub fn peerAuthentication(stream: net.Stream) PeerAuthentication {
    const theirs = kernelPeer(stream) orelse return .unavailable;
    const ours = ownPeer() orelse return .unavailable;
    return if (sameCredentials(ours, theirs)) .same_user else .other_user;
}

fn kernelPeer(stream: net.Stream) ?Peer {
    switch (comptime builtin.os.tag) {
        .linux => {
            // The Linux ABI's `struct ucred`: three 32-bit words, no padding at this size.
            const Ucred = extern struct {
                pid: i32,
                uid: u32,
                gid: u32,
            };
            var cred: Ucred = undefined;
            var length: u32 = @sizeOf(Ucred);
            const rc = std.os.linux.getsockopt(
                stream.socket.handle,
                std.os.linux.SOL.SOCKET,
                std.os.linux.SO.PEERCRED,
                @ptrCast(&cred),
                &length,
            );
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => {},
                else => return null,
            }
            if (length < @sizeOf(Ucred)) return null;
            return .{ .uid = cred.uid, .gid = cred.gid };
        },
        .macos, .freebsd, .netbsd, .openbsd, .dragonfly => {
            var uid: std.posix.uid_t = 0;
            var gid: std.posix.gid_t = 0;
            if (getpeereid(stream.socket.handle, &uid, &gid) != 0) return null;
            return .{ .uid = @intCast(uid), .gid = @intCast(gid) };
        },
        else => return null,
    }
}

extern "c" fn getpeereid(sockfd: std.posix.fd_t, euid: *std.posix.uid_t, egid: *std.posix.gid_t) c_int;

pub const peer_refusal = "refused a peer that is not the serving user\n";

// --------------------------------------------------------------------------------------------- request parsing

const max_json_depth = 16;

const JsonField = struct {
    name: []const u8,
    value: JsonValue,
};

/// A tiny JSON tree built from `std.json.Scanner` tokens. Building it here (rather than using
/// `std.json.Value`) gives duplicate-key rejection at every object level and a nesting limit, both
/// of which the request contract requires (TINY-PROTOCOL.md §3.2).
const JsonValue = union(enum) {
    null,
    boolean: bool,
    number: []const u8,
    string: []const u8,
    array: []const JsonValue,
    object: []const JsonField,
};

const JsonError = error{
    InvalidJson,
    DuplicateKey,
    TrailingData,
    NestingTooDeep,
    OutOfMemory,
};

fn jsonError(err: anyerror) JsonError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidJson,
    };
}

fn parseJson(arena: std.mem.Allocator, line: []const u8) JsonError!JsonValue {
    var scanner = std.json.Scanner.initCompleteInput(arena, line);
    defer scanner.deinit();

    var depth: usize = 0;
    const root = try parseJsonValue(arena, &scanner, &depth);

    const tail = scanner.nextAlloc(arena, .alloc_always) catch return error.TrailingData;
    if (tail != .end_of_document) return error.TrailingData;
    return root;
}

fn parseJsonValue(
    arena: std.mem.Allocator,
    scanner: *std.json.Scanner,
    depth: *usize,
) JsonError!JsonValue {
    if (depth.* >= max_json_depth) return error.NestingTooDeep;
    depth.* += 1;
    defer depth.* -= 1;

    const token = scanner.nextAlloc(arena, .alloc_always) catch |err| return jsonError(err);
    switch (token) {
        .null => return .null,
        .true => return .{ .boolean = true },
        .false => return .{ .boolean = false },
        .number, .allocated_number => |text| return .{ .number = text },
        .string, .allocated_string => |text| return .{ .string = text },
        .array_begin => {
            var items: std.ArrayList(JsonValue) = .empty;
            while (true) {
                const next_type = scanner.peekNextTokenType() catch |err| return jsonError(err);
                if (next_type == .array_end) {
                    _ = scanner.nextAlloc(arena, .alloc_always) catch |err| return jsonError(err);
                    break;
                }
                if (next_type == .end_of_document) return error.InvalidJson;
                const item = try parseJsonValue(arena, scanner, depth);
                items.append(arena, item) catch return error.OutOfMemory;
            }
            return .{ .array = items.toOwnedSlice(arena) catch return error.OutOfMemory };
        },
        .object_begin => {
            var fields: std.ArrayList(JsonField) = .empty;
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            while (true) {
                const next_type = scanner.peekNextTokenType() catch |err| return jsonError(err);
                if (next_type == .object_end) {
                    _ = scanner.nextAlloc(arena, .alloc_always) catch |err| return jsonError(err);
                    break;
                }
                if (next_type == .end_of_document) return error.InvalidJson;

                const key_token = scanner.nextAlloc(arena, .alloc_always) catch |err| return jsonError(err);
                const key = switch (key_token) {
                    .string, .allocated_string => |text| text,
                    else => return error.InvalidJson,
                };
                const entry = seen.getOrPut(arena, key) catch return error.OutOfMemory;
                if (entry.found_existing) return error.DuplicateKey;

                const value = try parseJsonValue(arena, scanner, depth);
                fields.append(arena, .{ .name = key, .value = value }) catch return error.OutOfMemory;
            }
            return .{ .object = fields.toOwnedSlice(arena) catch return error.OutOfMemory };
        },
        else => return error.InvalidJson,
    }
}

fn mapJsonError(err: JsonError) RequestError {
    return switch (err) {
        error.DuplicateKey => error.DuplicateKey,
        error.TrailingData => error.TrailingData,
        error.NestingTooDeep => error.NestingTooDeep,
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidJson => error.InvalidJson,
    };
}

fn hasNul(text: []const u8) bool {
    return std.mem.indexOfScalar(u8, text, 0) != null;
}

fn asString(value: JsonValue) RequestError![]const u8 {
    return switch (value) {
        .string => |text| text,
        else => error.InvalidRequest,
    };
}

fn asInteger(value: JsonValue) RequestError!i64 {
    return switch (value) {
        .number => |text| std.fmt.parseInt(i64, text, 10) catch error.InvalidRequest,
        else => error.InvalidRequest,
    };
}

/// Parse and validate one v1 request line. The line is not modified; every returned slice lives
/// in `arena`. Framing (the LF) is the caller's business.
pub fn parseRequest(arena: std.mem.Allocator, line: []const u8) RequestError!Request {
    const root = try parseJsonLine(arena, line);
    return parseRequestObject(arena, root, null);
}

pub const Hello = struct {
    request: Request,
    size: binary.Size,
};

/// The binary hello is the v1 request object plus the initial terminal size. Unknown keys are
/// ignored exactly as in v1, so the hello can gain fields while the protocol stabilizes.
pub fn parseHello(arena: std.mem.Allocator, line: []const u8) RequestError!Hello {
    const root = try parseJsonLine(arena, line);
    var size: binary.Size = .{};
    const request = try parseRequestObject(arena, root, &size);
    return .{ .request = request, .size = size };
}

fn parseJsonLine(arena: std.mem.Allocator, line: []const u8) RequestError!JsonValue {
    if (line.len == 0) return error.InvalidRequest;
    if (!std.unicode.utf8ValidateSlice(line)) return error.InvalidUtf8;
    return parseJson(arena, line) catch |err| return mapJsonError(err);
}

fn parseRequestObject(
    arena: std.mem.Allocator,
    root: JsonValue,
    size_out: ?*binary.Size,
) RequestError!Request {
    if (root != .object) return error.InvalidRequest;

    var version: ?i64 = null;
    var command: ?[]const u8 = null;
    var args: ?[]const []const u8 = null;
    var params: ?[]const registry.NamedParam = null;
    var cwd: ?[]const u8 = null;
    var env: []const EnvEntry = &.{};
    var tty: ?registry.Tty = null;

    for (root.object) |field| {
        if (std.mem.eql(u8, field.name, "v")) {
            version = try asInteger(field.value);
        } else if (std.mem.eql(u8, field.name, "command")) {
            command = try asString(field.value);
        } else if (std.mem.eql(u8, field.name, "args")) {
            args = try parseArgs(arena, field.value);
        } else if (std.mem.eql(u8, field.name, "params")) {
            params = try parseParams(arena, field.value);
        } else if (std.mem.eql(u8, field.name, "cwd")) {
            cwd = try asString(field.value);
        } else if (std.mem.eql(u8, field.name, "env")) {
            env = try parseEnv(arena, field.value);
        } else if (std.mem.eql(u8, field.name, "tty")) {
            tty = try parseTty(field.value);
        } else if (size_out) |size| {
            if (std.mem.eql(u8, field.name, "rows")) {
                size.rows = try parseSizeValue(field.value);
            } else if (std.mem.eql(u8, field.name, "cols")) {
                size.cols = try parseSizeValue(field.value);
            } else if (std.mem.eql(u8, field.name, "width_px")) {
                size.width_px = try parseSizeValue(field.value);
            } else if (std.mem.eql(u8, field.name, "height_px")) {
                size.height_px = try parseSizeValue(field.value);
            }
        }
        // Unknown keys are ignored on purpose: that is how a v1 server accepts an additive field.
    }

    if (version == null or version.? != 1) return error.UnsupportedVersion;

    const name = command orelse return error.InvalidRequest;
    if (name.len == 0 or hasNul(name)) return error.InvalidCommand;
    registry.validateName(name) catch return error.InvalidCommand;

    if ((args == null) == (params == null)) return error.InvalidParams;

    const working_dir = cwd orelse return error.InvalidRequest;
    if (working_dir.len == 0 or hasNul(working_dir)) return error.InvalidCwd;
    if (!std.fs.path.isAbsolute(working_dir)) return error.InvalidCwd;

    return .{
        .command = name,
        .args = args,
        .params = params,
        .cwd = working_dir,
        .env = env,
        .tty = tty,
    };
}

fn parseSizeValue(value: JsonValue) RequestError!u32 {
    const number = switch (value) {
        .number => |text| std.fmt.parseInt(i64, text, 10) catch return error.InvalidSize,
        else => return error.InvalidSize,
    };
    if (number < 0 or number > std.math.maxInt(u32)) return error.InvalidSize;
    return @intCast(number);
}

/// `tty` is optional; `null` (or an absent key) means the client did not report its stdio.
/// A present object must carry exactly the three booleans: a partial report is not meaningful.
fn parseTty(value: JsonValue) RequestError!?registry.Tty {
    switch (value) {
        .null => return null,
        .object => |fields| {
            if (fields.len != 3) return error.InvalidTty;
            var tty: registry.Tty = .{};
            var seen: u3 = 0;
            for (fields) |field| {
                if (std.mem.eql(u8, field.name, "stdin")) {
                    tty.stdin = try asBool(field.value);
                    seen |= 0b001;
                } else if (std.mem.eql(u8, field.name, "stdout")) {
                    tty.stdout = try asBool(field.value);
                    seen |= 0b010;
                } else if (std.mem.eql(u8, field.name, "stderr")) {
                    tty.stderr = try asBool(field.value);
                    seen |= 0b100;
                } else {
                    return error.InvalidTty;
                }
            }
            if (seen != 0b111) return error.InvalidTty;
            return tty;
        },
        else => return error.InvalidTty,
    }
}

fn asBool(value: JsonValue) RequestError!bool {
    return switch (value) {
        .boolean => |flag| flag,
        else => error.InvalidTty,
    };
}

fn parseArgs(arena: std.mem.Allocator, value: JsonValue) RequestError![]const []const u8 {
    const items = switch (value) {
        .array => |items| items,
        else => return error.InvalidArgs,
    };
    if (items.len > max_args) return error.TooManyArgs;

    const args = arena.alloc([]const u8, items.len) catch return error.OutOfMemory;
    for (items, args) |item, *dest| {
        const text = switch (item) {
            .string => |s| s,
            else => return error.InvalidArgs,
        };
        // Empty strings are legal argv elements; a NUL is not.
        if (hasNul(text)) return error.NulInString;
        dest.* = text;
    }
    return args;
}

fn parseParams(arena: std.mem.Allocator, value: JsonValue) RequestError![]const registry.NamedParam {
    const fields = switch (value) {
        .object => |fields| fields,
        else => return error.InvalidParams,
    };
    if (fields.len > max_params) return error.TooManyParams;

    const params = arena.alloc(registry.NamedParam, fields.len) catch return error.OutOfMemory;
    for (fields, params) |field, *dest| {
        if (field.name.len == 0 or hasNul(field.name)) return error.InvalidParams;
        dest.* = .{ .name = field.name, .value = try parseParamInput(arena, field.value) };
    }
    return params;
}

fn parseParamInput(arena: std.mem.Allocator, value: JsonValue) RequestError!registry.ParamInput {
    return switch (value) {
        .string => |text| if (hasNul(text)) error.NulInString else .{ .string = text },
        .number => |text| .{ .number = text },
        .boolean => |b| .{ .boolean = b },
        .null => .null,
        .array => |items| blk: {
            if (items.len > max_args) return error.TooManyParams;
            const values = arena.alloc(registry.ParamInput, items.len) catch return error.OutOfMemory;
            for (items, values) |item, *dest| {
                dest.* = switch (item) {
                    .string => |text| if (hasNul(text)) return error.NulInString else registry.ParamInput{ .string = text },
                    .number => |text| .{ .number = text },
                    .boolean => |b| .{ .boolean = b },
                    // Nested structures are not a parameter; a nested object belongs in stdin or
                    // in a file path, not in a flat named-params object.
                    else => return error.InvalidParams,
                };
            }
            break :blk .{ .array = values };
        },
        .object => error.InvalidParams,
    };
}

fn parseEnv(arena: std.mem.Allocator, value: JsonValue) RequestError![]const EnvEntry {
    const fields = switch (value) {
        .object => |fields| fields,
        else => return error.InvalidEnv,
    };
    if (fields.len > max_env) return error.TooManyEnv;

    const entries = arena.alloc(EnvEntry, fields.len) catch return error.OutOfMemory;
    for (fields, entries) |field, *dest| {
        if (field.name.len == 0) return error.InvalidEnv;
        if (std.mem.indexOfScalar(u8, field.name, '=') != null) return error.InvalidEnv;
        if (hasNul(field.name)) return error.NulInString;
        const text = switch (field.value) {
            .string => |s| s,
            else => return error.InvalidEnv,
        };
        if (hasNul(text)) return error.NulInString;
        dest.* = .{ .name = field.name, .value = text };
    }
    return entries;
}

/// One-line reason for a request rejection. Stable enough for a user, not a machine code: v1 has
/// no error-code field.
pub fn requestErrorText(err: anyerror) []const u8 {
    return switch (err) {
        error.MissingNewline => "invalid request: the preamble must end with LF\n",
        error.PreambleTooLong => "invalid request: the preamble exceeds 1 MiB\n",
        error.InvalidUtf8 => "invalid request: the preamble is not valid UTF-8\n",
        error.InvalidJson => "invalid request: malformed JSON\n",
        error.DuplicateKey => "invalid request: duplicate JSON key\n",
        error.TrailingData => "invalid request: data after the JSON value\n",
        error.NestingTooDeep => "invalid request: JSON nesting is too deep\n",
        error.UnsupportedVersion => "invalid request: unsupported v (expected 1)\n",
        error.InvalidCommand => "invalid request: command is not a valid command name\n",
        error.InvalidCwd => "invalid request: cwd must be an absolute path\n",
        error.InvalidArgs => "invalid request: args must be an array of strings\n",
        error.InvalidParams => "invalid request: exactly one of args or params is required\n",
        error.InvalidSize => "invalid request: rows, cols, width_px and height_px must be non-negative integers\n",
        error.TooManyArgs => "invalid request: too many args\n",
        error.TooManyEnv => "invalid request: too many env entries\n",
        error.TooManyParams => "invalid request: too many params\n",
        error.NulInString => "invalid request: a string contains NUL\n",
        error.InvalidEnv => "invalid request: env must be an object of strings\n",
        error.InvalidTty => "invalid request: tty must be null or an object with boolean stdin, stdout and stderr\n",
        error.OutOfMemory => "server error: out of memory\n",
        else => "invalid request\n",
    };
}

// --------------------------------------------------------------------------------------------- connection

/// Read exactly one LF-terminated line, leaving every byte after the LF in the same reader. The
/// returned slice points into the reader's buffer and is valid until the next read, which is why
/// the request is parsed before any stdin byte is consumed.
fn readPreamble(reader: *Io.Reader) RequestError![]u8 {
    const inclusive = reader.peekDelimiterInclusive('\n') catch |err| switch (err) {
        error.EndOfStream => return error.MissingNewline,
        error.StreamTooLong => return error.PreambleTooLong,
        else => return error.InvalidRequest,
    };
    const line = inclusive[0 .. inclusive.len - 1];
    reader.toss(inclusive.len);
    // The framing is one LF; CRLF is not part of v1.
    if (std.mem.indexOfScalar(u8, line, '\r') != null) return error.InvalidRequest;
    return line;
}

/// Drop trailing line terminators and NULs, then replace LF, CR and NUL with spaces. The status
/// line must stay one line; spaces inside (and trailing spaces the caller wrote) are preserved.
fn writeSanitized(writer: *Io.Writer, text: []const u8) !void {
    var end = text.len;
    while (end > 0) {
        const c = text[end - 1];
        if (c == '\n' or c == '\r') {
            end -= 1;
        } else {
            break;
        }
    }
    for (text[0..end]) |c| {
        try writer.writeByte(if (c == '\n' or c == '\r' or c == 0) ' ' else c);
    }
}

/// Write the v1 status line: `<status> <sanitized errtext>\n`. Even an empty errtext keeps the
/// trailing space (`0 \n`), so the line always has the two accepted forms.
pub fn writeStatusLine(writer: *Io.Writer, status: i32, errtext: []const u8) !void {
    try writer.print("{d} ", .{status});
    try writeSanitized(writer, errtext);
    try writer.writeByte('\n');
}

/// A protocol rejection is the bare errtext form, with no code; a client assumes status 1.
pub fn writeErrorLine(writer: *Io.Writer, errtext: []const u8) !void {
    try writeSanitized(writer, errtext);
    try writer.writeByte('\n');
}

/// A rejection before there is a writer to keep around.
fn respondError(io: Io, stream: net.Stream, text: []const u8) void {
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    writeErrorLine(&writer.interface, text) catch {};
    writer.interface.flush() catch {};
}

pub fn handleConnection(
    io: Io,
    gpa: std.mem.Allocator,
    reg: *const registry.Registry,
    stream: net.Stream,
) void {
    defer stream.close(io);
    handleConnectionInner(io, gpa, reg, stream) catch |err| {
        std.log.debug("socutil serve: connection ended: {s}", .{@errorName(err)});
    };
}

fn handleConnectionInner(
    io: Io,
    gpa: std.mem.Allocator,
    reg: *const registry.Registry,
    stream: net.Stream,
) !void {
    // The socket mode is the first control; this is the peer-identity control that still holds
    // when the socket lives in a directory we do not own (TINY-PROTOCOL.md §10).
    switch (peerAuthentication(stream)) {
        .other_user => {
            respondError(io, stream, peer_refusal);
            return;
        },
        .same_user, .unavailable => {},
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    // One buffer for the whole connection: the v1 preamble reader keeps the bytes after the LF as
    // stdin, which is the property a separate line buffer would lose.
    const read_buffer = try allocator.alloc(u8, max_preamble);
    var reader = stream.reader(io, read_buffer);

    const first = reader.interface.peekByte() catch |err| switch (err) {
        // An empty connection is not speaking a known framing either, but v1 has always answered
        // it with the missing-preamble rejection; preserve that byte-for-byte regression.
        error.EndOfStream => return handleJsonConnection(io, reg, stream, allocator, &reader.interface),
        else => return,
    };
    if (first == '{') {
        return handleJsonConnection(io, reg, stream, allocator, &reader.interface);
    }
    if (first == 0x01) {
        return handleBinaryConnection(io, gpa, reg, stream, allocator, &reader.interface);
    }
    // A bare LF was an empty v1 preamble, and the shared conformance vectors still require its
    // v1 rejection. Keep that one compatibility byte on the JSON path; other unknown first bytes
    // close silently, because there is no framing to answer with.
    if (first == '\n') {
        return handleJsonConnection(io, reg, stream, allocator, &reader.interface);
    }
    // The first byte is neither JSON v1 nor a binary HELLO. There is no framing to reply with,
    // so close silently (plans/control-tui.md §2).
}

fn handleJsonConnection(
    io: Io,
    reg: *const registry.Registry,
    stream: net.Stream,
    allocator: std.mem.Allocator,
    reader: *Io.Reader,
) !void {
    const line = readPreamble(reader) catch |err| {
        respondError(io, stream, requestErrorText(err));
        return;
    };
    const request = parseRequest(allocator, line) catch |err| {
        respondError(io, stream, requestErrorText(err));
        return;
    };

    var write_buffer: [8192]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    var canceled = std.atomic.Value(bool).init(false);

    var diagnostics: std.ArrayList(u8) = .empty;
    defer diagnostics.deinit(allocator);

    const shape: registry.CallShape = if (request.args) |args|
        .{ .args = args }
    else
        .{ .params = request.params.? };

    var prepared = registry.prepare(reg, allocator, request.command, shape, &diagnostics) catch |err| {
        const text = if (diagnostics.items.len != 0)
            diagnostics.items
        else
            requestErrorText(if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidRequest);
        writeErrorLine(&writer.interface, text) catch {};
        writer.interface.flush() catch {};
        return;
    };
    defer prepared.deinit(allocator);

    var context: registry.Context = .{
        .allocator = allocator,
        .io = io,
        .registry = reg,
        .stdin = reader,
        .out = .{ .writer = &writer.interface, .canceled = &canceled },
        .cwd = request.cwd,
        .env = request.env,
        .tty = request.tty,
        .bindings = &prepared.bindings,
    };

    if (prepared.command.descriptor.streaming) {
        // A streaming command cannot report a later failure in the status line: `0 \n` is written
        // before the first output byte (TINY-PROTOCOL.md §5). The daemon made this choice in
        // the descriptor; a caller that needs the real code asks for a buffered command.
        writeStatusLine(&writer.interface, 0, "") catch return;
        writer.interface.flush() catch return;
        _ = registry.invoke(&prepared, &context, &diagnostics);
        // The handler may have left its last chunk in the writer's buffer; the response ends
        // with this close, so flush before it.
        writer.interface.flush() catch {};
        return;
    }

    var buffered = Io.Writer.Allocating.init(allocator);
    defer buffered.deinit();
    context.out = .{ .writer = &buffered.writer, .canceled = &canceled };

    const status = registry.invoke(&prepared, &context, &diagnostics);

    // The status line is the only error channel. A buffered handler's diagnostics go there, never
    // into stdout; stdout stays exactly what the handler wrote.
    writeStatusLine(&writer.interface, status, diagnostics.items) catch return;
    writer.interface.writeAll(buffered.written()) catch return;
    writer.interface.flush() catch return;
}

// --------------------------------------------------------------------------------------------- binary session

fn trimLine(text: []const u8) []const u8 {
    return std.mem.trimEnd(u8, text, "\r\n");
}

const BinaryControl = struct {
    gpa: std.mem.Allocator,
    io: Io,
    stream: net.Stream,
    reader: *Io.Reader,
    out: *binary.FrameWriter,
    queue: *binary.StdinQueue,
    context: *registry.Context,
    canceled: *std.atomic.Value(bool),
    done: *std.atomic.Value(bool),

    fn fail(self: *BinaryControl, message: []const u8) void {
        // Send EXIT before closing stdin: the handler may otherwise return first and the main
        // thread would send its own (normal/cancel) EXIT before this protocol error.
        self.out.sendExit(1, message);
        self.canceled.store(true, .release);
        self.queue.closeInput();
        self.context.invokeCancel();
        self.stream.shutdown(self.io, .both) catch {};
    }

    fn peerClosed(self: *BinaryControl) void {
        self.canceled.store(true, .release);
        self.queue.closeInput();
        self.context.invokeCancel();
    }
};

fn binaryControlMain(control: *BinaryControl) void {
    var stdin_ended = false;
    while (!control.done.load(.acquire)) {
        const header = binary.readHeader(control.reader) catch {
            if (!control.done.load(.acquire)) control.peerClosed();
            return;
        };
        if (control.done.load(.acquire)) return;
        if (header.flags != 0) {
            control.fail("invalid binary frame: flags must be 0");
            return;
        }
        if (header.len > binary.max_payload) {
            control.fail("invalid binary frame: payload exceeds 16 MiB");
            return;
        }
        const payload = binary.readPayload(control.reader, control.gpa, header.len, binary.max_payload) catch |err| {
            if (control.done.load(.acquire)) return;
            switch (err) {
                error.EndOfStream, error.ReadFailed => control.peerClosed(),
                error.PayloadTooLarge => control.fail("invalid binary frame: payload too large"),
                error.OutOfMemory => control.fail("server error: out of memory"),
            }
            return;
        };
        defer control.gpa.free(payload);
        if (control.done.load(.acquire)) return;

        switch (header.kind) {
            @backingInt(binary.FrameType.stdin) => {
                if (stdin_ended) {
                    control.fail("invalid binary frame: stdin after stdin_eof");
                    return;
                }
                control.queue.push(payload) catch |err| {
                    switch (err) {
                        error.Closed => return,
                        error.QueueFull => control.fail("invalid binary frame: stdin queue is full"),
                        error.OutOfMemory => control.fail("server error: out of memory"),
                    }
                    return;
                };
            },
            @backingInt(binary.FrameType.stdin_eof) => {
                if (payload.len != 0) {
                    control.fail("invalid stdin_eof frame: payload must be empty");
                    return;
                }
                if (stdin_ended) {
                    control.fail("invalid binary frame: stdin_eof repeated");
                    return;
                }
                stdin_ended = true;
                control.queue.closeInput();
            },
            @backingInt(binary.FrameType.resize) => {
                var resize_arena = std.heap.ArenaAllocator.init(control.gpa);
                defer resize_arena.deinit();
                const size = binary.parseResize(resize_arena.allocator(), payload) catch |err| {
                    control.fail(switch (err) {
                        error.DuplicateKey => "invalid resize: duplicate key",
                        error.OutOfMemory => "server error: out of memory",
                        else => "invalid resize: rows and cols are required non-negative integers",
                    });
                    return;
                };
                control.context.invokeResize(.{
                    .rows = size.rows,
                    .cols = size.cols,
                    .width_px = size.width_px,
                    .height_px = size.height_px,
                });
            },
            @backingInt(binary.FrameType.cancel) => {
                if (payload.len != 0) {
                    control.fail("invalid cancel frame: payload must be empty");
                    return;
                }
                control.canceled.store(true, .release);
                control.queue.closeInput();
                control.context.invokeCancel();
                // Wait for the handler: the main thread sends EXIT 130 when it returns.
                return;
            },
            @backingInt(binary.FrameType.control) => {
                // Reserved for future metadata; ignored in binary v1.
            },
            else => {
                control.fail("invalid binary frame type");
                return;
            },
        }
    }
}

fn handleBinaryConnection(
    io: Io,
    gpa: std.mem.Allocator,
    reg: *const registry.Registry,
    stream: net.Stream,
    allocator: std.mem.Allocator,
    reader: *Io.Reader,
) !void {
    const first = binary.readHeader(reader) catch return;
    if (first.kind != @backingInt(binary.FrameType.hello) or first.flags != 0) return;
    if (first.len > binary.max_hello_payload) {
        var mutex: Io.Mutex = .init;
        var exit_sent = std.atomic.Value(bool).init(false);
        var out = binary.FrameWriter.init(gpa, io, stream, &mutex, &exit_sent);
        out.sendExit(1, "invalid hello: payload exceeds 1 MiB");
        return;
    }

    const hello_payload = binary.readPayload(reader, allocator, first.len, binary.max_hello_payload) catch return;
    var mutex: Io.Mutex = .init;
    var exit_sent = std.atomic.Value(bool).init(false);
    var out = binary.FrameWriter.init(gpa, io, stream, &mutex, &exit_sent);

    const hello = parseHello(allocator, hello_payload) catch |err| {
        out.sendExit(1, trimLine(requestErrorText(err)));
        return;
    };

    var session_buffer: [32]u8 = undefined;
    const session = binary.makeSessionId(io, &session_buffer);
    out.sendHello(session, hello.size) catch return;

    var diagnostics: std.ArrayList(u8) = .empty;
    defer diagnostics.deinit(allocator);
    const shape: registry.CallShape = if (hello.request.args) |args|
        .{ .args = args }
    else
        .{ .params = hello.request.params.? };

    var prepared = registry.prepare(reg, allocator, hello.request.command, shape, &diagnostics) catch |err| {
        const text = if (diagnostics.items.len != 0)
            diagnostics.items
        else
            requestErrorText(if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidRequest);
        out.sendExit(1, trimLine(text));
        return;
    };
    defer prepared.deinit(allocator);

    var queue = binary.StdinQueue.init(gpa, io);
    defer queue.deinit();
    var canceled = std.atomic.Value(bool).init(false);
    var done = std.atomic.Value(bool).init(false);

    var context: registry.Context = .{
        .allocator = allocator,
        .io = io,
        .registry = reg,
        .stdin = &queue.reader,
        .out = .{ .writer = &out.writer, .canceled = &canceled },
        .cwd = hello.request.cwd,
        .env = hello.request.env,
        .tty = hello.request.tty,
        .bindings = &prepared.bindings,
    };
    context.setSize(.{
        .rows = hello.size.rows,
        .cols = hello.size.cols,
        .width_px = hello.size.width_px,
        .height_px = hello.size.height_px,
    });

    var control = BinaryControl{
        .gpa = gpa,
        .io = io,
        .stream = stream,
        .reader = reader,
        .out = &out,
        .queue = &queue,
        .context = &context,
        .canceled = &canceled,
        .done = &done,
    };
    const control_thread = std.Thread.spawn(.{}, binaryControlMain, .{&control}) catch {
        out.sendExit(1, "server error: cannot start control thread");
        return;
    };

    const status = registry.invoke(&prepared, &context, &diagnostics);

    done.store(true, .release);
    if (!exit_sent.load(.acquire)) {
        const final_status: i32 = if (canceled.load(.acquire)) 130 else status;
        const text = if (final_status == 130) "canceled" else trimLine(diagnostics.items);
        out.sendExit(final_status, text);
    }
    // Close both directions only after EXIT is flushed. This also wakes a control thread blocked
    // in a read; shutting down only the read side does not reliably interrupt it on Windows.
    stream.shutdown(io, .both) catch {};
    queue.closeInput();
    control_thread.join();
}
