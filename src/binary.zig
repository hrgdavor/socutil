// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
//! Binary framed transport for terminal sessions (plans/control-tui.md).
//!
//! A frame is `[type:u8][flags:u8][payload_len:u32 LE][payload]`. JSON v1 stays on the first-byte
//! `{` path; this module only knows the binary side. The codec is deliberately independent of the
//! registry so it can be unit-tested and reused by a bridge.

const std = @import("std");
const Io = std.Io;
const net = Io.net;

pub const protocol_version: u8 = 1;
pub const header_len: usize = 6;
pub const max_payload: usize = 16 << 20;
pub const max_hello_payload: usize = 1 << 20;

var zero_buffer: [0]u8 = .{};

pub const FrameType = enum(u8) {
    hello = 0x01,
    stdin = 0x02,
    stdout = 0x03,
    resize = 0x04,
    cancel = 0x05,
    exit = 0x06,
    control = 0x07,
    stdin_eof = 0x08,
    _,
};

pub const Header = struct {
    kind: u8,
    flags: u8,
    len: u32,
};

pub const ReadError = error{
    EndOfStream,
    ReadFailed,
    PayloadTooLarge,
    OutOfMemory,
};

pub const Size = struct {
    rows: u32 = 0,
    cols: u32 = 0,
    width_px: u32 = 0,
    height_px: u32 = 0,
};

pub fn readHeader(reader: *Io.Reader) ReadError!Header {
    var bytes: [header_len]u8 = undefined;
    reader.readSliceAll(&bytes) catch |err| switch (err) {
        error.EndOfStream => return error.EndOfStream,
        else => return error.ReadFailed,
    };
    return .{
        .kind = bytes[0],
        .flags = bytes[1],
        .len = std.mem.readInt(u32, bytes[2..6], .little),
    };
}

pub fn readPayload(
    reader: *Io.Reader,
    allocator: std.mem.Allocator,
    len: usize,
    limit: usize,
) ReadError![]u8 {
    if (len > limit or len > max_payload) return error.PayloadTooLarge;
    if (len == 0) return &.{};
    const payload = allocator.alloc(u8, len) catch return error.OutOfMemory;
    reader.readSliceAll(payload) catch |err| switch (err) {
        error.EndOfStream => return error.EndOfStream,
        else => return error.ReadFailed,
    };
    return payload;
}

pub fn writeFrame(writer: *Io.Writer, kind: u8, payload: []const u8) !void {
    if (payload.len > max_payload) return error.PayloadTooLarge;
    var header: [header_len]u8 = undefined;
    header[0] = kind;
    header[1] = 0;
    std.mem.writeInt(u32, header[2..6], @intCast(payload.len), .little);
    try writer.writeAll(&header);
    try writer.writeAll(payload);
}

pub fn writeJsonString(writer: *Io.Writer, text: []const u8) !void {
    try writer.writeByte('"');
    for (text) |byte| switch (byte) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        0...0x1f => try writer.print("\\u{x:0>4}", .{byte}),
        else => try writer.writeByte(byte),
    };
    try writer.writeByte('"');
}

pub fn writeHello(writer: *Io.Writer, session: []const u8, size: Size) !void {
    try writer.print("{{\"v\":{d},\"session\":", .{protocol_version});
    try writeJsonString(writer, session);
    try writer.print(
        ",\"rows\":{d},\"cols\":{d},\"width_px\":{d},\"height_px\":{d}}}",
        .{ size.rows, size.cols, size.width_px, size.height_px },
    );
}

pub fn writeExit(writer: *Io.Writer, status: i32, errtext: []const u8) !void {
    try writer.print("{{\"status\":{d},\"errtext\":", .{status});
    try writeJsonString(writer, errtext);
    try writer.writeByte('}');
}

const RawResize = struct {
    rows: u32,
    cols: u32,
    width_px: ?u32 = null,
    height_px: ?u32 = null,
};

pub fn parseResize(allocator: std.mem.Allocator, payload: []const u8) !Size {
    if (!std.unicode.utf8ValidateSlice(payload)) return error.InvalidResize;
    const raw = std.json.parseFromSliceLeaky(RawResize, allocator, payload, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DuplicateField => return error.DuplicateKey,
        else => return error.InvalidResize,
    };
    return .{
        .rows = raw.rows,
        .cols = raw.cols,
        .width_px = raw.width_px orelse 0,
        .height_px = raw.height_px orelse 0,
    };
}

/// Generate a daemon-assigned opaque session id. The buffer is 32 lowercase hex characters.
pub fn makeSessionId(io: Io, buffer: *[32]u8) []const u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    const hex = "0123456789abcdef";
    for (bytes, 0..) |byte, i| {
        buffer[i * 2] = hex[byte >> 4];
        buffer[i * 2 + 1] = hex[byte & 0x0f];
    }
    return buffer;
}

// --------------------------------------------------------------------------------------------- stdin
/// A bounded in-memory queue exposed as an `Io.Reader`. The control thread appends STDIN payloads;
/// the handler reads them from its own thread. Closing the input wakes a blocked reader with EOF.
pub const StdinQueue = struct {
    allocator: std.mem.Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    condition: Io.Condition = .init,
    bytes: std.ArrayList(u8) = .empty,
    head: usize = 0,
    eof: bool = false,
    reader: Io.Reader,

    pub fn init(allocator: std.mem.Allocator, io: Io) StdinQueue {
        return .{
            .allocator = allocator,
            .io = io,
            .reader = .{ .vtable = &vtable, .buffer = zero_buffer[0..], .seek = 0, .end = 0 },
        };
    }

    pub fn deinit(self: *StdinQueue) void {
        self.bytes.deinit(self.allocator);
    }

    pub fn push(self: *StdinQueue, data: []const u8) !void {
        if (data.len == 0) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.eof) return error.Closed;
        if (self.bytes.items.len - self.head + data.len > max_payload) return error.QueueFull;
        self.bytes.appendSlice(self.allocator, data) catch return error.OutOfMemory;
        self.condition.signal(self.io);
    }

    pub fn closeInput(self: *StdinQueue) void {
        self.mutex.lockUncancelable(self.io);
        self.eof = true;
        self.condition.broadcast(self.io);
        self.mutex.unlock(self.io);
    }

    fn stream(reader: *Io.Reader, writer: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *StdinQueue = @fieldParentPtr("reader", reader);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        while (self.head == self.bytes.items.len and !self.eof) {
            self.condition.waitUncancelable(self.io, &self.mutex);
        }
        if (self.head == self.bytes.items.len) return error.EndOfStream;

        const available = self.bytes.items.len - self.head;
        const count = limit.minInt(available);
        writer.writeAll(self.bytes.items[self.head .. self.head + count]) catch return error.WriteFailed;
        self.head += count;
        if (self.head == self.bytes.items.len) {
            self.bytes.clearRetainingCapacity();
            self.head = 0;
        }
        return count;
    }

    const vtable: Io.Reader.VTable = .{ .stream = stream };
};

// --------------------------------------------------------------------------------------------- stdout
/// A writer that emits each drain as one or more `STDOUT` frames. Writes, HELLO and EXIT share one
/// mutex, so a resize/cancel callback and the handler cannot interleave frame bytes. Once EXIT is
/// sent, subsequent output is refused rather than appearing after the close.
pub const FrameWriter = struct {
    gpa: std.mem.Allocator,
    io: Io,
    stream: net.Stream,
    mutex: *Io.Mutex,
    exit_sent: *std.atomic.Value(bool),
    failed: bool = false,
    writer: Io.Writer,

    pub fn init(
        gpa: std.mem.Allocator,
        io: Io,
        stream: net.Stream,
        mutex: *Io.Mutex,
        exit_sent: *std.atomic.Value(bool),
    ) FrameWriter {
        return .{
            .gpa = gpa,
            .io = io,
            .stream = stream,
            .mutex = mutex,
            .exit_sent = exit_sent,
            .writer = .{ .vtable = &vtable, .buffer = zero_buffer[0..] },
        };
    }

    pub fn sendHello(self: *FrameWriter, session: []const u8, size: Size) !void {
        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        try writeHello(&aw.writer, session, size);
        try self.sendFrame(@backingInt(FrameType.hello), aw.writer.buffered());
    }

    pub fn sendExit(self: *FrameWriter, status: i32, errtext: []const u8) void {
        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        writeExit(&aw.writer, status, errtext) catch {
            self.setFailed();
            return;
        };

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.exit_sent.load(.acquire) or self.failed) return;
        self.exit_sent.store(true, .release);
        self.sendFrameLocked(@backingInt(FrameType.exit), aw.writer.buffered()) catch self.setFailedLocked();
    }

    fn sendFrame(self: *FrameWriter, kind: u8, payload: []const u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.failed or self.exit_sent.load(.acquire)) return error.WriteFailed;
        self.sendFrameLocked(kind, payload) catch |err| {
            self.setFailedLocked();
            return err;
        };
    }

    fn sendFrameLocked(self: *FrameWriter, kind: u8, payload: []const u8) !void {
        var offset: usize = 0;
        while (offset < payload.len) {
            const end = @min(payload.len, offset + max_payload);
            var buffer: [8192]u8 = undefined;
            var writer = self.stream.writer(self.io, &buffer);
            try writeFrame(&writer.interface, kind, payload[offset..end]);
            try writer.interface.flush();
            offset = end;
        }
        if (payload.len == 0) {
            var buffer: [64]u8 = undefined;
            var writer = self.stream.writer(self.io, &buffer);
            try writeFrame(&writer.interface, kind, "");
            try writer.interface.flush();
        }
    }

    fn setFailed(self: *FrameWriter) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.failed = true;
    }

    fn setFailedLocked(self: *FrameWriter) void {
        self.failed = true;
    }

    fn drain(writer: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *FrameWriter = @fieldParentPtr("writer", writer);
        if (data.len == 0) return 0;
        var total: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            if (slice.len == 0) continue;
            self.sendFrame(@backingInt(FrameType.stdout), slice) catch return error.WriteFailed;
            total += slice.len;
        }
        const last = data[data.len - 1];
        var i: usize = 0;
        while (i < splat) : (i += 1) {
            if (last.len == 0) continue;
            self.sendFrame(@backingInt(FrameType.stdout), last) catch return error.WriteFailed;
            total += last.len;
        }
        return total;
    }

    const vtable: Io.Writer.VTable = .{ .drain = drain };
};

test "frame header round trip" {
    var bytes: [64]u8 = undefined;
    var writer = Io.Writer.fixed(&bytes);
    try writeFrame(&writer, @backingInt(FrameType.hello), "abc");
    try writer.flush();
    const encoded = writer.buffered();
    try std.testing.expectEqual(@as(u8, 0x01), encoded[0]);
    try std.testing.expectEqual(@as(u8, 0), encoded[1]);
    try std.testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, encoded[2..6], .little));
    try std.testing.expectEqualStrings("abc", encoded[6..9]);

    var reader = Io.Reader.fixed(encoded);
    const header = try readHeader(&reader);
    try std.testing.expectEqual(@as(u8, 0x01), header.kind);
    try std.testing.expectEqual(@as(u8, 0), header.flags);
    try std.testing.expectEqual(@as(u32, 3), header.len);
    const payload = try readPayload(&reader, std.testing.allocator, header.len, max_payload);
    defer std.testing.allocator.free(payload);
    try std.testing.expectEqualStrings("abc", payload);
}

test "resize JSON defaults and validation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const size = try parseResize(a, "{\"rows\":24,\"cols\":80}");
    try std.testing.expectEqual(@as(u32, 24), size.rows);
    try std.testing.expectEqual(@as(u32, 80), size.cols);
    try std.testing.expectEqual(@as(u32, 0), size.width_px);

    const full = try parseResize(a, "{\"rows\":1,\"cols\":2,\"width_px\":3,\"height_px\":4,\"future\":true}");
    try std.testing.expectEqual(@as(u32, 3), full.width_px);
    try std.testing.expectEqual(@as(u32, 4), full.height_px);

    try std.testing.expectError(error.InvalidResize, parseResize(a, "{\"rows\":1}"));
    try std.testing.expectError(error.InvalidResize, parseResize(a, "{\"rows\":-1,\"cols\":2}"));
    try std.testing.expectError(error.InvalidResize, parseResize(a, "not json"));
}

test "session ids are 32 hex characters" {
    var buffer: [32]u8 = undefined;
    const id = makeSessionId(std.testing.io, &buffer);
    try std.testing.expectEqual(@as(usize, 32), id.len);
    for (id) |c| try std.testing.expect(std.ascii.isHex(c));
}
