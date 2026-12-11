// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
//! `socutil-tui` — a thin raw-terminal bridge for the binary frame protocol.
//!
//! It deliberately owns no TUI: no alternate screen, no cursor addressing and no redraw. It puts
//! the terminal in raw mode, sends the client HELLO, relays stdin/stdout, forwards SIGWINCH as
//! RESIZE, turns Ctrl-C into CANCEL, and restores the terminal on every exit path.
//!
//! Linux-only; the daemon command owns the screen. See plans/control-tui.md.
//!
//! This is a transport bridge, not terminal magic. The daemon command owns the screen, escape
//! sequences and redraw policy, so the same command can be tested in its own TUI harness without
//! this executable. The bridge exists to prove the socket/terminal integration.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const posix = std.posix;

const AF_UNIX: u32 = 1;
const SOCK_STREAM: u32 = 1;
const STDIN: i32 = 0;
const STDOUT: i32 = 1;
const STDERR_FILENO: i32 = 2;

const version = "0.6.0";
const max_hello = 1 << 20;
const max_frame = 16 << 20;
const chunk = 1 << 14;
const max_args = 4096;
const max_path = 4096;
const max_env = 4096;

const Tty = struct {
    stdin: bool,
    stdout: bool,
    stderr: bool,
};

const FrameType = struct {
    const hello: u8 = 0x01;
    const stdin: u8 = 0x02;
    const stdout: u8 = 0x03;
    const resize: u8 = 0x04;
    const cancel: u8 = 0x05;
    const exit: u8 = 0x06;
    const control: u8 = 0x07;
    const stdin_eof: u8 = 0x08;
};

const SockaddrUn = extern struct {
    family: u16,
    path: [108]u8,
};

var winch_pending = std.atomic.Value(bool).init(false);

fn onWinch(_: posix.SIG) callconv(.c) void {
    winch_pending.store(true, .release);
}

fn failed(result: usize) bool {
    return @as(isize, @bitCast(result)) < 0;
}

fn writeAll(fd: i32, bytes: []const u8) bool {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const written = linux.write(fd, bytes.ptr + offset, bytes.len - offset);
        if (failed(written)) {
            if (linux.errno(written) == .INTR) continue;
            return false;
        }
        if (written == 0) return false;
        offset += written;
    }
    return true;
}

fn complain(message: []const u8) void {
    _ = writeAll(STDERR_FILENO, message);
}

fn usage() void {
    complain(
        \\socutil-tui: raw terminal bridge for the socutil binary protocol
        \\
        \\Usage:
        \\  socutil-tui --socket <path> <command> [args...]
        \\  socutil-tui <socket> <command> [args...]
        \\  TUI_SOCKET=<path> socutil-tui <command> [args...]
        \\
        \\  -h, --help       this text
        \\  -V, --version    print the version
        \\
        \\This is a transport bridge only; the daemon command owns the screen (alternate
        \\screen, cursor, colors, redraw). The command is testable without this executable.
        \\
    );
}

fn connectTo(path: []const u8) ?i32 {
    var address = std.mem.zeroes(SockaddrUn);
    address.family = AF_UNIX;
    if (path.len >= address.path.len) {
        complain("socutil-tui: socket path too long\n");
        return null;
    }
    @memcpy(address.path[0..path.len], path);

    const created = linux.socket(AF_UNIX, SOCK_STREAM, 0);
    if (failed(created)) {
        complain("socutil-tui: cannot create socket\n");
        return null;
    }
    const fd: i32 = @intCast(created);
    if (failed(linux.connect(fd, @ptrCast(&address), @sizeOf(SockaddrUn)))) {
        complain("socutil-tui: cannot connect\n");
        _ = linux.close(fd);
        return null;
    }
    return fd;
}

fn readSome(fd: i32, buffer: []u8) ?usize {
    const n = posix.read(fd, buffer) catch return null;
    return n;
}

fn readExact(fd: i32, buffer: []u8) bool {
    var offset: usize = 0;
    while (offset < buffer.len) {
        const n = readSome(fd, buffer[offset..]) orelse return false;
        if (n == 0) return false;
        offset += n;
    }
    return true;
}

fn sendFrame(fd: i32, kind: u8, payload: []const u8) bool {
    if (payload.len > max_frame) return false;
    var header: [6]u8 = undefined;
    header[0] = kind;
    header[1] = 0;
    std.mem.writeInt(u32, header[2..6], @intCast(payload.len), .little);
    if (!writeAll(fd, &header)) return false;
    return writeAll(fd, payload);
}

/// POSIX `isatty`: `tcgetattr` succeeds exactly on a terminal.
fn isTty(fd: i32) bool {
    _ = posix.tcgetattr(fd) catch return false;
    return true;
}

fn winsizeOf(fd: i32) ?std.posix.winsize {
    var size: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const rc = linux.ioctl(fd, linux.T.IOCGWINSZ, @intFromPtr(&size));
    if (failed(rc)) return null;
    return size;
}

/// The first standard stream that is a terminal supplies the size. stdin is the usual answer,
/// but `cmd | socutil-tui` still has a terminal on stdout, and the command needs its size.
fn terminalSize() std.posix.winsize {
    for ([_]i32{ STDIN, STDOUT, STDERR_FILENO }) |fd| {
        if (winsizeOf(fd)) |size| return size;
    }
    return .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
}

fn sendResize(fd: i32) bool {
    const size = terminalSize();
    var buffer: [160]u8 = undefined;
    const payload = std.fmt.bufPrint(
        &buffer,
        "{{\"rows\":{d},\"cols\":{d},\"width_px\":{d},\"height_px\":{d}}}",
        .{ size.row, size.col, size.xpixel, size.ypixel },
    ) catch return false;
    return sendFrame(fd, FrameType.resize, payload);
}

const Terminal = struct {
    original: ?posix.termios = null,
    old_winch: posix.Sigaction = undefined,
    raw: bool = false,
    signals: bool = false,

    fn enter() Terminal {
        var self: Terminal = .{};
        if (posix.tcgetattr(STDIN)) |original| {
            var raw = original;
            raw.iflag = .{};
            raw.oflag = .{};
            raw.lflag = .{};
            raw.cflag = .{ .CSIZE = .CS8, .CREAD = true };
            raw.cc[@backingInt(posix.V.MIN)] = 1;
            raw.cc[@backingInt(posix.V.TIME)] = 0;
            posix.tcsetattr(STDIN, .NOW, raw) catch {
                self.original = original;
                return self;
            };
            self.original = original;
            self.raw = true;
        } else |_| {}

        const action: posix.Sigaction = .{
            .handler = .{ .handler = onWinch },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(.WINCH, &action, &self.old_winch);
        self.signals = true;
        return self;
    }

    fn restore(self: *Terminal) void {
        if (self.raw) {
            if (self.original) |original| posix.tcsetattr(STDIN, .NOW, original) catch {};
            _ = writeAll(STDOUT, "\x1b[?25h");
            self.raw = false;
        }
        if (self.signals) {
            posix.sigaction(.WINCH, &self.old_winch, null);
            self.signals = false;
        }
    }
};

const JsonBuilder = struct {
    buffer: []u8,
    len: usize = 0,
    failed: bool = false,

    fn put(self: *JsonBuilder, text: []const u8) void {
        if (self.failed) return;
        if (self.len + text.len > self.buffer.len) {
            self.failed = true;
            return;
        }
        @memcpy(self.buffer[self.len .. self.len + text.len], text);
        self.len += text.len;
    }

    fn putByte(self: *JsonBuilder, byte: u8) void {
        if (self.failed) return;
        if (self.len == self.buffer.len) {
            self.failed = true;
            return;
        }
        self.buffer[self.len] = byte;
        self.len += 1;
    }

    fn putInt(self: *JsonBuilder, value: u32) void {
        var text: [16]u8 = undefined;
        const slice = std.fmt.bufPrint(&text, "{d}", .{value}) catch {
            self.failed = true;
            return;
        };
        self.put(slice);
    }

    fn putString(self: *JsonBuilder, text: []const u8) void {
        self.putByte('"');
        for (text) |byte| switch (byte) {
            '"' => self.put("\\\""),
            '\\' => self.put("\\\\"),
            0...0x1f => {
                var escaped: [6]u8 = undefined;
                const slice = std.fmt.bufPrint(&escaped, "\\u{x:0>4}", .{byte}) catch {
                    self.failed = true;
                    return;
                };
                self.put(slice);
            },
            else => self.putByte(byte),
        };
        self.putByte('"');
    }
};

fn buildHello(
    buffer: []u8,
    command: []const u8,
    args: []const []const u8,
    cwd: []const u8,
    env_keys: []const []const u8,
    env_values: []const []const u8,
    tty: Tty,
) ?[]const u8 {
    const size = terminalSize();
    var json: JsonBuilder = .{ .buffer = buffer };
    json.put("{\"v\":1,\"command\":");
    json.putString(command);
    json.put(",\"args\":[");
    for (args, 0..) |arg, i| {
        if (i != 0) json.putByte(',');
        json.putString(arg);
    }
    json.put("],\"cwd\":");
    json.putString(cwd);
    json.put(",\"tty\":{\"stdin\":");
    json.put(if (tty.stdin) "true" else "false");
    json.put(",\"stdout\":");
    json.put(if (tty.stdout) "true" else "false");
    json.put(",\"stderr\":");
    json.put(if (tty.stderr) "true" else "false");
    json.putByte('}');
    json.put(",\"env\":{");
    for (env_keys, env_values, 0..) |key, value, i| {
        if (i != 0) json.putByte(',');
        json.putString(key);
        json.putByte(':');
        json.putString(value);
    }
    json.put("},\"rows\":");
    json.putInt(size.row);
    json.put(",\"cols\":");
    json.putInt(size.col);
    json.put(",\"width_px\":");
    json.putInt(size.xpixel);
    json.put(",\"height_px\":");
    json.putInt(size.ypixel);
    json.putByte('}');
    if (json.failed or json.len > max_hello) return null;
    return buffer[0..json.len];
}

const ExitInfo = struct {
    status: i32,
    errtext: [512]u8 = undefined,
    errtext_len: usize = 0,

    fn text(self: *const ExitInfo) []const u8 {
        return self.errtext[0..self.errtext_len];
    }
};

fn jsonInt(payload: []const u8, key: []const u8) ?i32 {
    const quoted = std.mem.indexOf(u8, payload, key) orelse return null;
    var i = quoted + key.len;
    while (i < payload.len and (payload[i] == ' ' or payload[i] == ':')) i += 1;
    const start = i;
    if (i < payload.len and payload[i] == '-') i += 1;
    while (i < payload.len and std.ascii.isDigit(payload[i])) i += 1;
    if (i == start) return null;
    return std.fmt.parseInt(i32, payload[start..i], 10) catch null;
}

fn jsonString(payload: []const u8, key: []const u8, output: []u8) usize {
    const quoted = std.mem.indexOf(u8, payload, key) orelse return 0;
    var i = quoted + key.len;
    while (i < payload.len and (payload[i] == ' ' or payload[i] == ':')) i += 1;
    if (i >= payload.len or payload[i] != '"') return 0;
    i += 1;
    var out: usize = 0;
    while (i < payload.len and payload[i] != '"') {
        var byte = payload[i];
        if (byte == '\\' and i + 1 < payload.len) {
            i += 1;
            byte = switch (payload[i]) {
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'b' => 8,
                'f' => 12,
                else => payload[i],
            };
        }
        if (out < output.len) {
            output[out] = byte;
            out += 1;
        }
        i += 1;
    }
    return out;
}

fn discardPayload(fd: i32, length: u32) bool {
    var buffer: [chunk]u8 = undefined;
    var remaining: usize = length;
    while (remaining != 0) {
        const take = @min(remaining, buffer.len);
        if (!readExact(fd, buffer[0..take])) return false;
        remaining -= take;
    }
    return true;
}

const FrameOutcome = union(enum) {
    more,
    exit: ExitInfo,
    fail,
};

fn readServerFrame(fd: i32) FrameOutcome {
    var header: [6]u8 = undefined;
    if (!readExact(fd, &header)) return .fail;
    if (header[1] != 0) return .fail;
    const kind = header[0];
    const length = std.mem.readInt(u32, header[2..6], .little);
    if (length > max_frame) return .fail;

    switch (kind) {
        FrameType.stdout => {
            var buffer: [chunk]u8 = undefined;
            var remaining: usize = length;
            while (remaining != 0) {
                const take = @min(remaining, buffer.len);
                if (!readExact(fd, buffer[0..take])) return .fail;
                if (!writeAll(STDOUT, buffer[0..take])) return .fail;
                remaining -= take;
            }
        },
        FrameType.hello, FrameType.control => {
            if (!discardPayload(fd, length)) return .fail;
        },
        FrameType.exit => {
            if (length > 64 * 1024) return .fail;
            var payload: [64 * 1024]u8 = undefined;
            if (!readExact(fd, payload[0..length])) return .fail;
            var info: ExitInfo = .{ .status = jsonInt(payload[0..length], "\"status\"") orelse 1 };
            info.errtext_len = jsonString(payload[0..length], "\"errtext\"", &info.errtext);
            return .{ .exit = info };
        },
        else => return .fail,
    }
    return .more;
}

fn statusToExit(status: i32) u8 {
    if (status < 0) {
        const signal: i32 = -status;
        return @intCast(@min(128 + signal, 255));
    }
    return @intCast(@min(status, 255));
}

pub fn main(init: std.process.Init) u8 {
    if (comptime builtin.os.tag != .linux) {
        complain("socutil-tui: Linux only\n");
        return 1;
    }

    var args = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch return 2;
    defer args.deinit();
    _ = args.next(); // argv[0]

    var endpoint: ?[]const u8 = null;
    if (init.environ_map.get("TUI_SOCKET")) |value| {
        if (value.len != 0) endpoint = value;
    }

    var positionals: [max_args + 1][]const u8 = undefined;
    var positional_count: usize = 0;
    var parsing = true;
    while (args.next()) |arg| {
        if (parsing) {
            if (std.mem.eql(u8, arg, "--")) {
                parsing = false;
                continue;
            }
            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                usage();
                return 0;
            }
            if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
                _ = writeAll(STDOUT, "socutil-tui " ++ version ++ "\n");
                return 0;
            }
            if (std.mem.eql(u8, arg, "--socket")) {
                const value = args.next() orelse {
                    complain("socutil-tui: --socket needs a path\n");
                    return 2;
                };
                endpoint = value;
                continue;
            }
            if (std.mem.startsWith(u8, arg, "--socket=")) {
                endpoint = arg["--socket=".len..];
                continue;
            }
            if (arg.len != 0 and arg[0] == '-') {
                complain("socutil-tui: unknown option\n");
                return 2;
            }
            parsing = false;
        }
        if (positional_count == positionals.len) {
            complain("socutil-tui: too many arguments\n");
            return 2;
        }
        positionals[positional_count] = arg;
        positional_count += 1;
    }

    var socket_path: []const u8 = undefined;
    var command: []const u8 = undefined;
    var command_args: []const []const u8 = undefined;
    if (endpoint) |socket| {
        if (positional_count == 0) {
            complain("socutil-tui: missing command\n");
            return 2;
        }
        socket_path = socket;
        command = positionals[0];
        command_args = positionals[1..positional_count];
    } else {
        if (positional_count < 2) {
            complain("socutil-tui: usage: socutil-tui <socket> <command> [args...]\n");
            return 2;
        }
        socket_path = positionals[0];
        command = positionals[1];
        command_args = positionals[2..positional_count];
    }
    if (socket_path.len == 0 or command.len == 0) {
        complain("socutil-tui: socket path and command must not be empty\n");
        return 2;
    }
    if (command_args.len > max_args) {
        complain("socutil-tui: too many arguments\n");
        return 2;
    }

    var cwd_buffer: [max_path]u8 = undefined;
    if (failed(linux.getcwd(cwd_buffer[0..].ptr, cwd_buffer.len))) {
        complain("socutil-tui: cannot get current directory\n");
        return 1;
    }
    const cwd_len = std.mem.indexOfScalar(u8, &cwd_buffer, 0) orelse {
        complain("socutil-tui: current directory is too long\n");
        return 1;
    };
    const cwd = cwd_buffer[0..cwd_len];
    if (!std.unicode.utf8ValidateSlice(cwd)) {
        complain("socutil-tui: current directory is not valid UTF-8\n");
        return 2;
    }

    const env_keys = init.environ_map.keys();
    const env_values = init.environ_map.values();
    if (env_keys.len > max_env) {
        complain("socutil-tui: too many environment variables\n");
        return 2;
    }

    const hello_buffer = std.heap.page_allocator.alloc(u8, max_hello) catch {
        complain("socutil-tui: cannot allocate the hello buffer\n");
        return 1;
    };
    defer std.heap.page_allocator.free(hello_buffer);
    const tty = Tty{
        .stdin = isTty(STDIN),
        .stdout = isTty(STDOUT),
        .stderr = isTty(STDERR_FILENO),
    };
    const hello = buildHello(hello_buffer, command, command_args, cwd, env_keys, env_values, tty) orelse {
        complain("socutil-tui: hello is too large\n");
        return 2;
    };

    const fd = connectTo(socket_path) orelse return 1;
    defer _ = linux.close(fd);

    var terminal = Terminal.enter();
    defer terminal.restore();

    if (!sendFrame(fd, FrameType.hello, hello)) {
        complain("socutil-tui: cannot send hello\n");
        return 1;
    }

    var stdin_open = true;
    var cancel_sent = false;
    while (true) {
        if (winch_pending.swap(false, .acquire)) {
            if (!sendResize(fd)) return 1;
        }

        var fds = [2]posix.pollfd{
            .{ .fd = STDIN, .events = if (stdin_open) posix.POLL.IN else 0, .revents = 0 },
            .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 },
        };
        _ = posix.poll(&fds, 100) catch return 1;

        if (fds[1].revents != 0) {
            const outcome = readServerFrame(fd);
            switch (outcome) {
                .more => {},
                .fail => return 1,
                .exit => |info| {
                    terminal.restore();
                    if (info.text().len != 0 and !(cancel_sent and info.status == 130)) {
                        complain("socutil-tui: ");
                        complain(info.text());
                        complain("\n");
                    }
                    return statusToExit(info.status);
                },
            }
        }

        if (stdin_open and fds[0].revents != 0) {
            var buffer: [chunk]u8 = undefined;
            const n = readSome(STDIN, &buffer) orelse return 1;
            if (n == 0) {
                stdin_open = false;
                if (!sendFrame(fd, FrameType.stdin_eof, "")) return 1;
            } else {
                var pending: [chunk]u8 = undefined;
                var pending_len: usize = 0;
                for (buffer[0..n]) |byte| {
                    if (byte == 0x03) {
                        if (pending_len != 0) {
                            if (!sendFrame(fd, FrameType.stdin, pending[0..pending_len])) return 1;
                            pending_len = 0;
                        }
                        if (cancel_sent) {
                            terminal.restore();
                            return 130;
                        }
                        if (!sendFrame(fd, FrameType.cancel, "")) return 1;
                        cancel_sent = true;
                        continue;
                    }
                    pending[pending_len] = byte;
                    pending_len += 1;
                    if (pending_len == pending.len) {
                        if (!sendFrame(fd, FrameType.stdin, pending[0..pending_len])) return 1;
                        pending_len = 0;
                    }
                }
                if (pending_len != 0) {
                    if (!sendFrame(fd, FrameType.stdin, pending[0..pending_len])) return 1;
                }
            }
        }
    }
}
