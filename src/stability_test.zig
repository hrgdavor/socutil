// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
//! Stability pins for the protocol and the vendored browser demo. These tests are deliberately
//! boring: they fail when a value that other implementations depend on changes without a deliberate
//! spec/test update.

const std = @import("std");
const registry = @import("registry.zig");
const binary = @import("binary.zig");
const http_config = @import("http_config.zig");

fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

test "protocol and frame constants are pinned" {
    try std.testing.expectEqual(@as(u8, 1), registry.protocol_version);
    try std.testing.expectEqual(@as(u8, 1), registry.schema_version);
    try std.testing.expectEqual(@as(u8, 1), binary.protocol_version);
    try std.testing.expectEqual(@as(usize, 6), binary.header_len);
    try std.testing.expectEqual(@as(usize, 16 << 20), binary.max_payload);
    try std.testing.expectEqual(@as(usize, 1 << 20), binary.max_hello_payload);

    try std.testing.expectEqual(@as(u8, 0x01), @backingInt(binary.FrameType.hello));
    try std.testing.expectEqual(@as(u8, 0x02), @backingInt(binary.FrameType.stdin));
    try std.testing.expectEqual(@as(u8, 0x03), @backingInt(binary.FrameType.stdout));
    try std.testing.expectEqual(@as(u8, 0x04), @backingInt(binary.FrameType.resize));
    try std.testing.expectEqual(@as(u8, 0x05), @backingInt(binary.FrameType.cancel));
    try std.testing.expectEqual(@as(u8, 0x06), @backingInt(binary.FrameType.exit));
    try std.testing.expectEqual(@as(u8, 0x07), @backingInt(binary.FrameType.control));
    try std.testing.expectEqual(@as(u8, 0x08), @backingInt(binary.FrameType.stdin_eof));
}

test "HTTP protocol names and boundary are pinned" {
    try std.testing.expectEqualStrings("raw", @tagName(http_config.Protocol.raw));
    try std.testing.expectEqualStrings("socutil", @tagName(http_config.Protocol.socutil));
    try std.testing.expectEqualStrings("binary", @tagName(http_config.Protocol.binary));
    try std.testing.expect(http_config.isLoopbackHost("127.0.0.1"));
    try std.testing.expect(http_config.isLoopbackHost("::1"));
    try std.testing.expect(http_config.isLoopbackHost("localhost"));
    try std.testing.expect(!http_config.isLoopbackHost("0.0.0.0"));
    try std.testing.expect(!http_config.isLoopbackHost("192.168.1.1"));
}

test "vendored browser assets are pinned by SHA-256" {
    const pins = [_]struct {
        name: []const u8,
        bytes: []const u8,
        sha256: []const u8,
    }{
        .{
            .name = "xterm.mjs",
            .bytes = @embedFile("ui/vendor/xterm.mjs"),
            .sha256 = "b336ec65a086c056d4804b3d4c2347da5663d3f23c3f25be866467bd8857ad59",
        },
        .{
            .name = "xterm.css",
            .bytes = @embedFile("ui/vendor/xterm.css"),
            .sha256 = "854a7c0fb70e8b1a083c16797ab827299fb18744f5ad34f227b48337e33293c6",
        },
        .{
            .name = "addon-fit.mjs",
            .bytes = @embedFile("ui/vendor/addon-fit.mjs"),
            .sha256 = "2d87e1bddc73be9111de8beee5370c3bb7aac9c94e18e6f245f02ca741ef1769",
        },
        .{
            .name = "jsx6.mjs",
            .bytes = @embedFile("ui/vendor/jsx6.mjs"),
            .sha256 = "db3dfbe291d45c1f96e903dc81cbff0cb8c31f369d0d1b7818483a4bd90b9676",
        },
    };
    for (pins) |pin| {
        const actual = sha256Hex(pin.bytes);
        try std.testing.expectEqualStrings(pin.sha256, &actual);
    }
}
