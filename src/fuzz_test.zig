// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
//! Deterministic parser/frame fuzzing. No external fuzzer: fixed seeds and bounded cases keep the
//! normal `zig build test` run reproducible while still exercising the panic-prone edges.

const std = @import("std");
const Io = std.Io;
const serve = @import("serve.zig");
const binary = @import("binary.zig");

const fuzz_capacity_limit = 64 << 20;

test "fuzz: parseRequest and parseHello tolerate random bytes" {
    var prng = std.Random.DefaultPrng.init(0x5c0c0de);
    const random = prng.random();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    // Boundary lengths, including the preamble/hello limits.
    const boundary_lengths = [_]usize{
        0,
        1,
        2,
        3,
        6,
        16,
        64,
        1024,
        4096,
        serve.max_preamble - 1,
        serve.max_preamble,
    };
    for (boundary_lengths, 0..) |len, index| {
        try fuzzOneParserInput(&arena_state, allocator, random, len, index);
    }

    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        const len = switch (i % 5) {
            0 => 0,
            1 => random.uintLessThan(usize, 8),
            2 => random.uintLessThan(usize, 128),
            3 => random.uintLessThan(usize, 4096),
            else => random.uintLessThan(usize, 16 * 1024),
        };
        try fuzzOneParserInput(&arena_state, allocator, random, len, i);
    }

    // Structured seeds prove the fuzz loop is exercising real parses too.
    _ = arena_state.reset(.retain_capacity);
    const request = try serve.parseRequest(allocator,
        \\{"v":1,"command":"args","args":["--limit","10"],"cwd":"/tmp"}
    );
    try std.testing.expectEqualStrings("args", request.command);
    _ = arena_state.reset(.retain_capacity);

    const hello = try serve.parseHello(allocator,
        \\{"v":1,"command":"args","args":[],"cwd":"/tmp","rows":24,"cols":80,"width_px":0,"height_px":0}
    );
    try std.testing.expectEqual(@as(u32, 24), hello.size.rows);
    try std.testing.expectEqual(@as(u32, 80), hello.size.cols);
}

fn fuzzOneParserInput(
    arena_state: *std.heap.ArenaAllocator,
    allocator: std.mem.Allocator,
    random: std.Random,
    len: usize,
    index: usize,
) !void {
    const bytes = try allocator.alloc(u8, len);
    random.bytes(bytes);
    if (bytes.len != 0) {
        // Deliberately include the markers a real parser must reject or tolerate.
        if (index % 7 == 0) bytes[0] = '{';
        if (index % 11 == 0) bytes[0] = 0xff;
        if (bytes.len > 1 and index % 5 == 0) bytes[bytes.len / 2] = 0;
        if (bytes.len > 2 and index % 3 == 0) bytes[bytes.len - 1] = '\n';
    }

    _ = serve.parseRequest(allocator, bytes) catch {};
    _ = serve.parseHello(allocator, bytes) catch {};

    _ = arena_state.reset(.retain_capacity);
    try std.testing.expect(arena_state.queryCapacity() <= fuzz_capacity_limit);
}

test "fuzz: frame headers and payloads stay bounded" {
    var prng = std.Random.DefaultPrng.init(0x0b1e5);
    const random = prng.random();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var i: usize = 0;
    while (i < 3000) : (i += 1) {
        var header_bytes: [6]u8 = undefined;
        random.bytes(&header_bytes);
        if (i % 3 == 0) {
            // Give many cases a reasonably sized payload to exercise readPayload.
            std.mem.writeInt(u32, header_bytes[2..6], random.uintLessThan(u32, 64 * 1024), .little);
        }

        var header_reader = Io.Reader.fixed(&header_bytes);
        const header = binary.readHeader(&header_reader) catch {
            _ = arena_state.reset(.retain_capacity);
            continue;
        };

        if (header.len <= 64 * 1024) {
            const payload = try allocator.alloc(u8, @intCast(header.len));
            random.bytes(payload);
            var payload_reader = Io.Reader.fixed(payload);
            const read = binary.readPayload(
                &payload_reader,
                allocator,
                header.len,
                binary.max_payload,
            ) catch null;
            if (read) |bytes| {
                try std.testing.expectEqual(@as(usize, @intCast(header.len)), bytes.len);
            }
        }

        _ = arena_state.reset(.retain_capacity);
        try std.testing.expect(arena_state.queryCapacity() <= fuzz_capacity_limit);
    }

    // A structured valid frame.
    const payload = "hello\n";
    var valid: [6 + payload.len]u8 = undefined;
    valid[0] = @backingInt(binary.FrameType.stdout);
    valid[1] = 0;
    std.mem.writeInt(u32, valid[2..6], @intCast(payload.len), .little);
    @memcpy(valid[6..], payload);
    var valid_reader = Io.Reader.fixed(&valid);
    const header = try binary.readHeader(&valid_reader);
    const decoded = try binary.readPayload(&valid_reader, allocator, header.len, binary.max_payload);
    try std.testing.expectEqualStrings(payload, decoded);

    // Over-limit and truncated inputs are rejected without allocating their declared size.
    var oversized: [6]u8 = undefined;
    oversized[0] = @backingInt(binary.FrameType.stdout);
    oversized[1] = 0;
    std.mem.writeInt(u32, oversized[2..6], @intCast(binary.max_payload + 1), .little);
    var oversized_reader = Io.Reader.fixed(&oversized);
    const oversized_header = try binary.readHeader(&oversized_reader);
    try std.testing.expectError(
        error.PayloadTooLarge,
        binary.readPayload(&oversized_reader, allocator, oversized_header.len, binary.max_payload),
    );

    var hello_header: [6]u8 = undefined;
    hello_header[0] = @backingInt(binary.FrameType.hello);
    hello_header[1] = 0;
    std.mem.writeInt(u32, hello_header[2..6], @intCast(binary.max_hello_payload + 1), .little);
    var hello_reader = Io.Reader.fixed(&hello_header);
    const hello_frame = try binary.readHeader(&hello_reader);
    try std.testing.expectError(
        error.PayloadTooLarge,
        binary.readPayload(&hello_reader, allocator, hello_frame.len, binary.max_hello_payload),
    );

    var truncated: [6]u8 = undefined;
    truncated[0] = @backingInt(binary.FrameType.stdout);
    truncated[1] = 0;
    std.mem.writeInt(u32, truncated[2..6], 1, .little);
    var truncated_reader = Io.Reader.fixed(&truncated);
    const truncated_header = try binary.readHeader(&truncated_reader);
    try std.testing.expectError(
        error.EndOfStream,
        binary.readPayload(&truncated_reader, allocator, truncated_header.len, binary.max_payload),
    );
}
