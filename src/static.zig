// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
//! Safe static-file resolution and MIME mapping for the HTTP front end.
//!
//! A URL path is percent-decoded and normalized segment by segment; `..` is never resolved. The
//! real path (symlinks followed) must stay under its configured root, so a symlink cannot escape.
//! `/` and directory URLs ending in `/` serve `index.html`; the HTTP layer owns redirects and HEAD.

const std = @import("std");
const Io = std.Io;

/// The largest file this server will put in memory for one response.
pub const max_file_bytes: usize = 16 << 20;

pub const DecodedPath = struct {
    /// A normalized absolute URL path: `/`, `/a`, `/a/b`.
    path: []u8,
    /// Whether the request URL ended in `/` (so a directory is served directly).
    trailing_slash: bool,
};

pub const Kind = enum { file, directory, missing };

pub const Resolved = struct {
    kind: Kind,
    /// The real absolute path, valid only when `kind != .missing`.
    path: []const u8 = "",
};

pub fn decodePath(allocator: std.mem.Allocator, raw: []const u8) !DecodedPath {
    if (raw.len == 0 or raw[0] != '/') return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, raw, 0) != null) return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, raw, '\\') != null) return error.InvalidPath;

    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '%') {
            if (i + 2 >= raw.len or !isHex(raw[i + 1]) or !isHex(raw[i + 2])) {
                return error.InvalidEncoding;
            }
            i += 3;
            continue;
        }
        i += 1;
    }

    const copy = try allocator.dupe(u8, raw);
    const decoded = std.Uri.percentDecodeInPlace(copy);
    if (!std.unicode.utf8ValidateSlice(decoded)) return error.InvalidEncoding;
    if (std.mem.indexOfScalar(u8, decoded, 0) != null) return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, decoded, '\\') != null) return error.InvalidPath;

    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, decoded[1..], '/');
    while (it.next()) |segment| {
        if (segment.len == 0) continue;
        if (std.mem.eql(u8, segment, ".")) continue;
        if (std.mem.eql(u8, segment, "..")) return error.Traversal;
        try out.append(allocator, '/');
        try out.appendSlice(allocator, segment);
    }
    if (out.items.len == 0) try out.append(allocator, '/');

    const is_root = out.items.len == 1 and out.items[0] == '/';
    return .{
        .path = try out.toOwnedSlice(allocator),
        .trailing_slash = is_root or (decoded.len != 0 and decoded[decoded.len - 1] == '/'),
    };
}

fn isHex(c: u8) bool {
    return std.ascii.isDigit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

/// Resolve `relative` (a normalized URL-relative path with no leading slash) under `root` and
/// report whether it is a file, a directory or missing. The returned path is the real path after
/// symlink resolution and is guaranteed to be under `root`.
pub fn resolve(io: Io, allocator: std.mem.Allocator, root: []const u8, relative: []const u8) Resolved {
    if (relative.len == 0) {
        var dir = Io.Dir.openDirAbsolute(io, root, .{}) catch return .{ .kind = .missing };
        dir.close(io);
        const real = allocator.dupe(u8, root) catch return .{ .kind = .missing };
        return .{ .kind = .directory, .path = real };
    }

    const joined = std.fs.path.join(allocator, &.{ root, relative }) catch return .{ .kind = .missing };

    const real_sentinel = Io.Dir.cwd().realPathFileAlloc(io, joined, allocator) catch return .{ .kind = .missing };
    const real = allocator.dupe(u8, real_sentinel) catch return .{ .kind = .missing };

    if (!isUnder(root, real)) return .{ .kind = .missing };

    const parent_path = std.fs.path.dirname(real) orelse return .{ .kind = .missing };
    const base = std.fs.path.basename(real);
    var parent = Io.Dir.openDirAbsolute(io, parent_path, .{}) catch return .{ .kind = .missing };
    defer parent.close(io);
    const stat = parent.statFile(io, base, .{}) catch return .{ .kind = .missing };
    return switch (stat.kind) {
        .file => .{ .kind = .file, .path = real },
        .directory => .{ .kind = .directory, .path = real },
        else => .{ .kind = .missing },
    };
}

fn isUnder(root: []const u8, real: []const u8) bool {
    if (root.len == 0 or real.len < root.len) return false;
    if (!std.mem.eql(u8, real[0..root.len], root)) return false;
    if (real.len == root.len) return true;
    if (std.fs.path.isSep(root[root.len - 1])) return true;
    return std.fs.path.isSep(real[root.len]);
}

/// Read a resolved regular file. Returns null for a non-file or a file over the limit.
pub fn readFile(io: Io, allocator: std.mem.Allocator, real_path: []const u8) !?[]u8 {
    var file = Io.Dir.openFileAbsolute(io, real_path, .{}) catch return null;
    defer file.close(io);
    const stat = file.stat(io) catch return null;
    if (stat.kind != .file) return null;
    if (stat.size > max_file_bytes) return null;

    var read_buffer: [8192]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    return reader.interface.allocRemaining(allocator, .limited(max_file_bytes)) catch |err| switch (err) {
        error.StreamTooLong => null,
        else => err,
    };
}

pub fn contentType(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".html") or std.ascii.eqlIgnoreCase(ext, ".htm")) {
        return "text/html; charset=utf-8";
    }
    if (std.ascii.eqlIgnoreCase(ext, ".css")) return "text/css; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".js") or std.ascii.eqlIgnoreCase(ext, ".mjs")) {
        return "application/javascript; charset=utf-8";
    }
    if (std.ascii.eqlIgnoreCase(ext, ".json")) return "application/json";
    if (std.ascii.eqlIgnoreCase(ext, ".svg")) return "image/svg+xml";
    if (std.ascii.eqlIgnoreCase(ext, ".png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(ext, ".gif")) return "image/gif";
    if (std.ascii.eqlIgnoreCase(ext, ".ico")) return "image/x-icon";
    if (std.ascii.eqlIgnoreCase(ext, ".txt")) return "text/plain; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".wasm")) return "application/wasm";
    return "application/octet-stream";
}

test "percent decoding and traversal rejection" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const root = try decodePath(a, "/");
    try std.testing.expectEqualStrings("/", root.path);
    try std.testing.expect(root.trailing_slash);

    const dot_root = try decodePath(a, "/.");
    try std.testing.expectEqualStrings("/", dot_root.path);
    try std.testing.expect(dot_root.trailing_slash);

    const nested = try decodePath(a, "/assets/app%2Ejs");
    try std.testing.expectEqualStrings("/assets/app.js", nested.path);
    try std.testing.expect(!nested.trailing_slash);

    const slash = try decodePath(a, "/assets/");
    try std.testing.expectEqualStrings("/assets", slash.path);
    try std.testing.expect(slash.trailing_slash);

    const collapsed = try decodePath(a, "//a///b/./c");
    try std.testing.expectEqualStrings("/a/b/c", collapsed.path);

    try std.testing.expectError(error.Traversal, decodePath(a, "/../etc/passwd"));
    try std.testing.expectError(error.Traversal, decodePath(a, "/a/%2e%2e/b"));
    try std.testing.expectError(error.Traversal, decodePath(a, "/%2F..%2Fetc"));
    try std.testing.expectError(error.InvalidEncoding, decodePath(a, "/bad%zz"));
    try std.testing.expectError(error.InvalidPath, decodePath(a, "/a\\b"));
    try std.testing.expectError(error.InvalidPath, decodePath(a, "relative"));
}

test "resolve stays under the root and finds files and directories" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const relative = try std.fs.path.join(allocator, &.{ ".zig-cache/tmp", &tmp.sub_path });
    defer allocator.free(relative);
    const root = try Io.Dir.cwd().realPathFileAlloc(io, relative, allocator);
    defer allocator.free(root);

    const public = try std.fs.path.join(allocator, &.{ root, "public" });
    defer allocator.free(public);
    var dir = try Io.Dir.openDirAbsolute(io, root, .{});
    try dir.createDir(io, "public", @fromBackingInt(@intCast(0o755)));
    dir.close(io);

    const file_path = try std.fs.path.join(allocator, &.{ public, "index.html" });
    defer allocator.free(file_path);
    var file = try Io.Dir.createFileAbsolute(io, file_path, .{});
    {
        var buf: [64]u8 = undefined;
        var writer = file.writer(io, &buf);
        try writer.interface.writeAll("hello");
        try writer.interface.flush();
    }
    file.close(io);

    const resolved_file = resolve(io, a, public, "index.html");
    try std.testing.expectEqual(Kind.file, resolved_file.kind);
    try std.testing.expectEqualStrings("hello", (try readFile(io, a, resolved_file.path)).?);

    const resolved_dir = resolve(io, a, public, "");
    try std.testing.expectEqual(Kind.directory, resolved_dir.kind);
    try std.testing.expectEqual(Kind.missing, resolve(io, a, public, "nope").kind);
}

test "a symlink that escapes the root is refused" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const relative = try std.fs.path.join(allocator, &.{ ".zig-cache/tmp", &tmp.sub_path });
    defer allocator.free(relative);
    const root = try Io.Dir.cwd().realPathFileAlloc(io, relative, allocator);
    defer allocator.free(root);

    const public = try std.fs.path.join(allocator, &.{ root, "public" });
    defer allocator.free(public);
    var dir = try Io.Dir.openDirAbsolute(io, root, .{});
    try dir.createDir(io, "public", @fromBackingInt(@intCast(0o755)));
    dir.close(io);

    const outside = try std.fs.path.join(allocator, &.{ root, "outside.txt" });
    defer allocator.free(outside);
    var file = try Io.Dir.createFileAbsolute(io, outside, .{});
    file.close(io);

    const link = try std.fs.path.join(allocator, &.{ public, "escape.txt" });
    defer allocator.free(link);
    Io.Dir.cwd().symLink(io, outside, link, .{}) catch return error.SkipZigTest;

    try std.testing.expectEqual(Kind.missing, resolve(io, a, public, "escape.txt").kind);
}

test "content types" {
    try std.testing.expectEqualStrings("text/html; charset=utf-8", contentType("index.html"));
    try std.testing.expectEqualStrings("text/css; charset=utf-8", contentType("a.CSS"));
    try std.testing.expectEqualStrings("application/javascript; charset=utf-8", contentType("a.mjs"));
    try std.testing.expectEqualStrings("application/json", contentType("a.json"));
    try std.testing.expectEqualStrings("image/svg+xml", contentType("a.svg"));
    try std.testing.expectEqualStrings("image/jpeg", contentType("a.jpeg"));
    try std.testing.expectEqualStrings("application/wasm", contentType("a.wasm"));
    try std.testing.expectEqualStrings("application/octet-stream", contentType("a.bin"));
}
