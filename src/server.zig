//! HTTP server, request routing, and the socket relay sessions.
//!
//! Two transports share the relay:
//!
//!   * `/api/events` is the **tail** transport, for a line-based socket: the
//!     browser sends its handshake command once over `/api/input` and then
//!     follows the output. The socket -> browser direction is Server-Sent
//!     Events (which has no frame format of its own, unlike WebSocket) and a
//!     plain POST carries the command back.
//!   * `/api/ws` is a **full-duplex byte tunnel**: binary frames down and up,
//!     no envelope and no base64, and the payload is passed through untouched.
//!     One frame must fit in `connection_buffer_len` (64 KiB); a protocol that
//!     needs to move more uses its own continuation, because the transport does
//!     not reassemble WebSocket fragments.
//!
//! A request never carries a path. A socket is selected by the name the listing
//! returned (`<dir-name>.<file-name>`), and the server resolves it against a
//! fresh scan of the configured directories; an unknown name is a 404. See
//! README "Names, not paths" for the naming rule.
//!
//! Threading model:
//!   * one accept loop (the main thread) spawns one detached thread per HTTP
//!     connection;
//!   * a relay connection additionally spawns a reader thread which blocks on
//!     the unix socket and queues its output for the connection thread;
//!   * the connection thread polls that queue, writes SSE events or binary
//!     frames, and emits a keepalive every ~15s. A failed keepalive write is
//!     how a vanished browser is detected, which then shuts the socket down;
//!   * a WebSocket connection adds a second thread which reads browser frames
//!     and writes them to the unix socket. Both threads write to the browser,
//!     so every frame write is serialised by `ws_mutex`.

const std = @import("std");
const Io = std.Io;
const http = std.http;
const net = Io.net;

const sockets = @import("sockets.zig");
const http_config = @import("http_config.zig");
const static = @import("static.zig");
const Protocol = http_config.Protocol;

/// How much unread socket output we are willing to buffer per session.
const max_pending_output = 1 << 20;
/// How often the relay connection thread checks the queue and keepalive timer.
const poll_interval = Io.Duration.fromMilliseconds(50);
/// Keeps proxies and dead sockets honest; ~300 * 50ms.
const keepalive_ticks = 300;
/// Read buffer for the unix socket (per relay session reader thread).
const socket_read_buffer_len = 8192;
/// SSE payload chunk per event.
const sse_chunk_len = 4096;
/// Browser-side read buffer per connection, and therefore the largest
/// WebSocket message `readSmallMessage` can accept. It is deliberately not
/// bigger: a message that does not fit is the application protocol's cue to
/// use its own continuation, and the transport reports the limit as close
/// code 1009 instead of growing a buffer to fit whatever the peer sends.
const connection_buffer_len = 64 * 1024;
/// WebSocket payload chunk per binary frame.
const ws_chunk_len = 64 * 1024;

pub const App = struct {
    gpa: std.mem.Allocator,
    io: Io,
    dirs: []const sockets.Dir,
    static_mounts: []const http_config.StaticMount = &.{},
    configured_sockets: []const http_config.Socket = &.{},
    sessions: std.StringHashMapUnmanaged(*Session) = .empty,
    sessions_mutex: Io.Mutex = .init,
};

pub const Session = struct {
    app: *App,
    id: []u8,
    path: []u8,
    protocol: Protocol = .raw,
    stream: net.Stream,
    /// One reference for the HTTP handler, one for the reader thread, plus one
    /// for each in-flight REST call. Guarded by `app.sessions_mutex`.
    refs: usize = 1,
    out_mutex: Io.Mutex = .init,
    out: std.ArrayList(u8) = .empty,
    out_done: bool = false,
    out_reason: []const u8 = "eof",
    /// A `socutil` session's first status line, once the reader has parsed it.
    status_value: ?i32 = null,
    errtext: []u8 = &.{},
    write_mutex: Io.Mutex = .init,
    closed: std.atomic.Value(bool) = .init(false),

    fn release(self: *Session) void {
        const app = self.app;
        app.sessions_mutex.lockUncancelable(app.io);
        const remaining = self.refs - 1;
        self.refs = remaining;
        app.sessions_mutex.unlock(app.io);
        if (remaining != 0) return;

        self.out.deinit(app.gpa);
        if (self.errtext.len != 0) app.gpa.free(self.errtext);
        app.gpa.free(self.id);
        app.gpa.free(self.path);
        app.gpa.destroy(self);
    }

    fn finishOutput(self: *Session, reason: []const u8) void {
        const io = self.app.io;
        self.out_mutex.lockUncancelable(io);
        defer self.out_mutex.unlock(io);
        self.out_done = true;
        self.out_reason = reason;
    }

    fn pushOutput(self: *Session, bytes: []const u8) !void {
        const io = self.app.io;
        self.out_mutex.lockUncancelable(io);
        defer self.out_mutex.unlock(io);

        if (self.out.items.len + bytes.len > max_pending_output) {
            // A binary frame sequence cannot survive dropping bytes: a truncated
            // frame would be misparsed by the page. Report backpressure instead;
            // the caller closes the session with a reason the WebSocket reports.
            if (self.protocol == .binary) return error.BufferOverflow;
            // Keep the newest half: a stalled browser must not make the server
            // grow without bound, and old terminal output is the least useful.
            const keep = max_pending_output / 2;
            if (keep < self.out.items.len) {
                const src = self.out.items.len - keep;
                std.mem.copyForwards(u8, self.out.items[0..keep], self.out.items[src..]);
                self.out.shrinkRetainingCapacity(keep);
            }
        }
        try self.out.appendSlice(self.app.gpa, bytes);
    }

    fn drainOutput(self: *Session, dest: []u8) usize {
        const io = self.app.io;
        self.out_mutex.lockUncancelable(io);
        defer self.out_mutex.unlock(io);

        const n = @min(dest.len, self.out.items.len);
        if (n == 0) return 0;
        @memcpy(dest[0..n], self.out.items[0..n]);

        const remaining = self.out.items.len - n;
        if (remaining != 0) {
            std.mem.copyForwards(u8, self.out.items[0..remaining], self.out.items[n..]);
        }
        self.out.shrinkRetainingCapacity(remaining);
        return n;
    }

    pub const OutputState = struct {
        done: bool,
        reason: []const u8,
        status: ?i32,
        errtext: []const u8,
    };

    fn outputState(self: *Session) OutputState {
        const io = self.app.io;
        self.out_mutex.lockUncancelable(io);
        defer self.out_mutex.unlock(io);
        return .{
            .done = self.out_done,
            .reason = self.out_reason,
            .status = self.status_value,
            .errtext = self.errtext,
        };
    }

    /// Record the status line parsed by the reader. Synchronised by `out_mutex`, and called before
    /// `finishOutput` so a browser that sees `done` also sees the status.
    fn setExit(self: *Session, status: i32, errtext: []const u8) !void {
        // Allocate before touching the old value: a failed allocation must not leave `errtext`
        // pointing at freed memory.
        var copy: []u8 = &.{};
        if (errtext.len != 0) copy = try self.app.gpa.dupe(u8, errtext);
        const io = self.app.io;
        self.out_mutex.lockUncancelable(io);
        defer self.out_mutex.unlock(io);
        if (self.errtext.len != 0) self.app.gpa.free(self.errtext);
        self.errtext = copy;
        self.status_value = status;
    }
};

pub fn connectionThread(app: *App, stream: net.Stream) void {
    handleConnection(app, stream) catch |err| {
        std.log.debug("socutil: connection ended: {s}", .{@errorName(err)});
    };
}

fn handleConnection(app: *App, stream: net.Stream) !void {
    defer stream.close(app.io);

    var read_buf: [connection_buffer_len]u8 = undefined;
    var write_buf: [8192]u8 = undefined;
    var reader = stream.reader(app.io, &read_buf);
    var writer = stream.writer(app.io, &write_buf);
    var server = http.Server.init(&reader.interface, &writer.interface);

    // Every response is sent with `connection: close`, so one request per
    // connection is enough and keeps the lifecycle trivial.
    var request = try server.receiveHead();
    try route(app, &request, stream);
}

fn route(app: *App, req: *http.Server.Request, stream: net.Stream) !void {
    const target = req.head.target;
    const query_pos = std.mem.indexOfScalar(u8, target, '?');
    const path = target[0..(query_pos orelse target.len)];
    const query = if (query_pos) |i| target[i + 1 ..] else "";

    if (std.mem.eql(u8, path, "/api/sockets")) {
        if (!getLike(req)) return methodNotAllowed(req, "GET, HEAD");
        return handleSockets(app, req);
    }
    if (std.mem.eql(u8, path, "/api/events")) {
        if (!getLike(req)) return methodNotAllowed(req, "GET");
        return handleEvents(app, req, query);
    }
    if (std.mem.eql(u8, path, "/api/ws")) {
        if (req.head.method != .GET) return methodNotAllowed(req, "GET");
        return handleWebSocket(app, req, query, stream);
    }
    if (std.mem.eql(u8, path, "/api/input")) {
        if (req.head.method != .POST) return methodNotAllowed(req, "POST");
        return handleInput(app, req, query);
    }
    if (std.mem.eql(u8, path, "/api/close")) {
        if (req.head.method != .POST) return methodNotAllowed(req, "POST");
        return handleClose(app, req, query);
    }
    if (try handleStatic(app, req, path)) return;

    if (std.mem.eql(u8, path, "/favicon.ico")) {
        if (!getLike(req)) return methodNotAllowed(req, "GET, HEAD");
        return req.respond("", .{ .status = .no_content, .keep_alive = false });
    }

    if (assetFor(path)) |asset| {
        if (!getLike(req)) return methodNotAllowed(req, "GET, HEAD");
        return respond(req, .ok, asset.content_type, asset.body);
    }

    return respond(req, .not_found, "text/plain; charset=utf-8", "not found\n");
}

fn findStaticMount(mounts: []const http_config.StaticMount, url_path: []const u8) ?*const http_config.StaticMount {
    var best: ?*const http_config.StaticMount = null;
    for (mounts) |*mount| {
        if (!mountMatches(mount, url_path)) continue;
        if (best == null or mount.url.len > best.?.url.len) best = mount;
    }
    return best;
}

fn mountMatches(mount: *const http_config.StaticMount, url_path: []const u8) bool {
    if (std.mem.eql(u8, mount.url, "/")) return true;
    if (std.mem.eql(u8, mount.url, url_path)) return true;
    if (url_path.len <= mount.url.len) return false;
    return std.mem.startsWith(u8, url_path, mount.url) and url_path[mount.url.len] == '/';
}

/// Serve a configured static mount. Returns false when no mount matches, so the caller can fall
/// back to the embedded UI (only when no `/` root is configured).
fn handleStatic(app: *App, req: *http.Server.Request, path: []const u8) !bool {
    if (app.static_mounts.len == 0) return false;

    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const allocator = arena.allocator();

    const decoded = static.decodePath(allocator, path) catch {
        if (findStaticMount(app.static_mounts, "/") != null) {
            respond(req, .not_found, "text/plain; charset=utf-8", "not found\n") catch {};
            return true;
        }
        return false;
    };

    const mount = findStaticMount(app.static_mounts, decoded.path) orelse return false;
    if (!getLike(req)) {
        try methodNotAllowed(req, "GET, HEAD");
        return true;
    }

    const relative = if (std.mem.eql(u8, mount.url, "/"))
        decoded.path[1..]
    else if (decoded.path.len == mount.url.len)
        ""
    else
        decoded.path[mount.url.len + 1 ..];

    const resolved = static.resolve(app.io, allocator, mount.dir, relative);
    switch (resolved.kind) {
        .missing => {
            try respond(req, .not_found, "text/plain; charset=utf-8", "not found\n");
            return true;
        },
        .directory => {
            if (!decoded.trailing_slash) {
                const location = try std.fmt.allocPrint(allocator, "{s}/", .{decoded.path});
                try req.respond("", .{
                    .status = .moved_permanently,
                    .keep_alive = false,
                    .extra_headers = &.{
                        .{ .name = "location", .value = location },
                        .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
                    },
                });
                return true;
            }

            const index_relative = if (relative.len == 0)
                "index.html"
            else
                try std.fs.path.join(allocator, &.{ relative, "index.html" });
            const index = static.resolve(app.io, allocator, mount.dir, index_relative);
            if (index.kind != .file) {
                try respond(req, .not_found, "text/plain; charset=utf-8", "not found\n");
                return true;
            }
            try serveStaticFile(req, app, allocator, index.path);
            return true;
        },
        .file => {
            if (decoded.trailing_slash) {
                try respond(req, .not_found, "text/plain; charset=utf-8", "not found\n");
                return true;
            }
            try serveStaticFile(req, app, allocator, resolved.path);
            return true;
        },
    }
}

fn serveStaticFile(
    req: *http.Server.Request,
    app: *App,
    allocator: std.mem.Allocator,
    real_path: []const u8,
) !void {
    const body = static.readFile(app.io, allocator, real_path) catch |err| {
        std.log.err("socutil: cannot read static file {s}: {s}", .{ real_path, @errorName(err) });
        return respond(req, .internal_server_error, "text/plain; charset=utf-8", "cannot read file\n");
    };
    const bytes = body orelse {
        return respond(req, .not_found, "text/plain; charset=utf-8", "not found\n");
    };
    return respond(req, .ok, static.contentType(real_path), bytes);
}

fn getLike(req: *const http.Server.Request) bool {
    return req.head.method == .GET or req.head.method == .HEAD;
}

fn handleSockets(app: *App, req: *http.Server.Request) !void {
    var scan = sockets.scan(app.gpa, app.io, app.dirs) catch |err| {
        std.log.err("socutil: socket scan failed: {s}", .{@errorName(err)});
        return respondError(req, .internal_server_error, "scan failed");
    };
    defer scan.deinit();

    var aw: Io.Writer.Allocating = .init(app.gpa);
    defer aw.deinit();
    const w = &aw.writer;

    try w.writeAll("{\"dirs\":[");
    for (app.dirs, 0..) |dir, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeJsonString(w, dir.name);
        try w.writeAll(",\"path\":");
        try writeJsonString(w, dir.path);
        try w.writeByte('}');
    }
    try w.writeAll("],\"sockets\":[");
    var first = true;
    for (app.configured_sockets) |entry| {
        if (!first) try w.writeByte(',');
        first = false;
        try w.writeAll("{\"name\":");
        try writeJsonString(w, entry.name);
        try w.writeAll(",\"file\":");
        try writeJsonString(w, std.fs.path.basename(entry.path));
        try w.writeAll(",\"dir\":");
        try writeJsonString(w, std.fs.path.dirname(entry.path) orelse "");
        try w.writeAll(",\"path\":");
        try writeJsonString(w, entry.path);
        try w.writeAll(",\"protocol\":");
        try writeJsonString(w, @tagName(entry.protocol));
        if (entry.protocol == .binary) {
            try w.writeAll(",\"command\":");
            try writeJsonString(w, entry.command orelse "");
            try w.writeAll(",\"args\":[");
            for (entry.args, 0..) |arg, i| {
                if (i != 0) try w.writeByte(',');
                try writeJsonString(w, arg);
            }
            try w.writeAll("],\"cwd\":");
            try writeJsonString(w, entry.cwd);
        }
        try w.writeByte('}');
    }
    for (scan.entries.items) |entry| {
        if (!first) try w.writeByte(',');
        first = false;
        try w.writeAll("{\"name\":");
        try writeJsonString(w, entry.name);
        try w.writeAll(",\"file\":");
        try writeJsonString(w, entry.file_name);
        try w.writeAll(",\"dirName\":");
        try writeJsonString(w, entry.dir_name);
        try w.writeAll(",\"dir\":");
        try writeJsonString(w, entry.dir);
        try w.writeAll(",\"path\":");
        try writeJsonString(w, entry.path);
        try w.writeAll(",\"protocol\":\"raw\"");
        try w.writeByte('}');
    }
    try w.writeAll("]}");

    return respond(req, .ok, "application/json", w.buffered());
}

fn handleEvents(app: *App, req: *http.Server.Request, query: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const q = try parseQuery(a, query);
    const id = q.id orelse return respondError(req, .bad_request, "missing id");
    if (!validSessionId(id)) return respondError(req, .bad_request, "invalid id");
    const name = q.name orelse return respondError(req, .bad_request, "missing name");

    // Only a socket we just discovered may be connected to, and only by its
    // name: the request never carries a path, so there is nothing to join.
    var scan = sockets.scan(app.gpa, app.io, app.dirs) catch |err| {
        std.log.err("socutil: socket scan failed: {s}", .{@errorName(err)});
        return respondError(req, .internal_server_error, "scan failed");
    };
    defer scan.deinit();

    const selected = selectSocket(app, name, &scan) orelse
        return respondError(req, .not_found, "socket not found");
    if (selected.protocol == .binary) {
        return respondError(req, .bad_request, "binary sockets require /api/ws");
    }
    const socket_path = selected.path;

    const session = createSession(app, id, socket_path, selected.protocol) catch |err| {
        std.log.warn("socutil: cannot connect to {s}: {s}", .{ socket_path, @errorName(err) });
        return respondError(req, .bad_gateway, "cannot connect to socket");
    };

    registerSession(app, session) catch |err| {
        session.stream.close(app.io);
        session.release();
        return switch (err) {
            error.SessionAlreadyExists => respondError(req, .conflict, "session id in use"),
            else => respondError(req, .internal_server_error, "cannot register session"),
        };
    };

    const reader_thread = std.Thread.spawn(.{}, readerMain, .{session}) catch |err| {
        std.log.err("socutil: cannot spawn socket reader: {s}", .{@errorName(err)});
        unregisterSession(app, session);
        dropReaderRef(app, session);
        session.stream.close(app.io);
        session.release();
        return respondError(req, .internal_server_error, "cannot start reader");
    };

    var body_buf: [1024]u8 = undefined;
    var body = req.respondStreaming(&body_buf, .{ .respond_options = .{
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/event-stream; charset=utf-8" },
            .{ .name = "cache-control", .value = "no-cache, no-transform" },
            .{ .name = "x-accel-buffering", .value = "no" },
        },
    } }) catch |err| {
        cleanupSession(app, session, reader_thread);
        return err;
    };

    {
        var aw: Io.Writer.Allocating = .init(app.gpa);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("event: ready\ndata: {\"id\":");
        try writeJsonString(w, id);
        try w.writeAll(",\"path\":");
        try writeJsonString(w, socket_path);
        try w.writeAll("}\n\n");
        sseSend(&body, w.buffered()) catch {
            cleanupSession(app, session, reader_thread);
            return;
        };
    }

    var chunk: [sse_chunk_len]u8 = undefined;
    var b64_buf: [std.base64.standard.Encoder.calcSize(sse_chunk_len)]u8 = undefined;
    var idle_ticks: u32 = 0;

    while (true) {
        const n = session.drainOutput(&chunk);
        if (n != 0) {
            const encoded = std.base64.standard.Encoder.encode(&b64_buf, chunk[0..n]);
            sseSendOutput(&body, encoded) catch break;
            idle_ticks = 0;
            continue;
        }

        const state = session.outputState();
        if (state.done) {
            var aw: Io.Writer.Allocating = .init(app.gpa);
            defer aw.deinit();
            const w = &aw.writer;
            w.writeAll("event: exit\ndata: {\"reason\":") catch break;
            writeJsonString(w, state.reason) catch break;
            if (state.status) |status| {
                w.print(",\"status\":{d},\"errtext\":", .{status}) catch break;
                writeJsonString(w, state.errtext) catch break;
            }
            w.writeAll("}\n\n") catch break;
            sseSend(&body, w.buffered()) catch {};
            break;
        }

        app.io.sleep(poll_interval, .awake) catch break;
        idle_ticks += 1;
        if (idle_ticks >= keepalive_ticks) {
            sseSend(&body, ": keepalive\n\n") catch break;
            idle_ticks = 0;
        }
    }

    body.end() catch {};
    cleanupSession(app, session, reader_thread);
}

fn sseSend(body: *http.BodyWriter, bytes: []const u8) !void {
    try body.writer.writeAll(bytes);
    try body.writer.flush();
    try body.flush();
}

fn sseSendOutput(body: *http.BodyWriter, encoded: []const u8) !void {
    try body.writer.print("event: out\ndata: {{\"b\":\"{s}\"}}\n\n", .{encoded});
    try body.writer.flush();
    try body.flush();
}

fn cleanupSession(app: *App, session: *Session, reader_thread: std.Thread) void {
    unregisterSession(app, session);
    closeSession(app, session);
    reader_thread.join();
    session.stream.close(app.io);
    session.release();
}

/// `/api/ws?<id>&<path>`: upgrade, then relay the unix socket byte for byte.
///
/// The frames are opaque here. A binary frame down is one read from the unix
/// socket; a text or binary frame up is written to it unchanged. The transport
/// does not interpret, frame or reassemble anything, and it does not append a
/// newline: the protocol on top owns its own framing and continuation.
fn handleWebSocket(
    app: *App,
    req: *http.Server.Request,
    query: []const u8,
    stream: net.Stream,
) !void {
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const q = try parseQuery(a, query);
    const id = q.id orelse return respondError(req, .bad_request, "missing id");
    if (!validSessionId(id)) return respondError(req, .bad_request, "invalid id");
    const name = q.name orelse return respondError(req, .bad_request, "missing name");

    const key: []const u8 = switch (req.upgradeRequested()) {
        .websocket => |maybe_key| maybe_key orelse
            return respondError(req, .bad_request, "missing sec-websocket-key"),
        else => return respondError(req, .upgrade_required, "websocket upgrade required"),
    };

    // std accepts the upgrade without looking at the advertised version; RFC
    // 6455 says 13, and a client that asks for anything else is refused before
    // the 101 is written.
    var version: ?[]const u8 = null;
    var headers = req.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "sec-websocket-version")) version = header.value;
    }
    if (version == null or !std.mem.eql(u8, version.?, "13")) {
        return respondError(req, .bad_request, "unsupported websocket version");
    }

    // Only a socket a fresh scan just returned may be connected to, and only by
    // the name it was listed under: the request never carries a path.
    var scan = sockets.scan(app.gpa, app.io, app.dirs) catch |err| {
        std.log.err("socutil: socket scan failed: {s}", .{@errorName(err)});
        return respondError(req, .internal_server_error, "scan failed");
    };
    defer scan.deinit();

    const selected = selectSocket(app, name, &scan) orelse
        return respondError(req, .not_found, "socket not found");
    const socket_path = selected.path;

    const session = createSession(app, id, socket_path, selected.protocol) catch |err| {
        std.log.warn("socutil: cannot connect to {s}: {s}", .{ socket_path, @errorName(err) });
        return respondError(req, .bad_gateway, "cannot connect to socket");
    };

    registerSession(app, session) catch |err| {
        session.stream.close(app.io);
        session.release();
        return switch (err) {
            error.SessionAlreadyExists => respondError(req, .conflict, "session id in use"),
            else => respondError(req, .internal_server_error, "cannot register session"),
        };
    };

    const reader_thread = std.Thread.spawn(.{}, readerMain, .{session}) catch |err| {
        std.log.err("socutil: cannot spawn socket reader: {s}", .{@errorName(err)});
        unregisterSession(app, session);
        dropReaderRef(app, session);
        session.stream.close(app.io);
        session.release();
        return respondError(req, .internal_server_error, "cannot start reader");
    };

    var ws = req.respondWebSocket(.{ .key = key }) catch |err| {
        cleanupSession(app, session, reader_thread);
        return err;
    };
    // The 101 sits in the buffered writer until this flush.
    ws.flush() catch |err| {
        cleanupSession(app, session, reader_thread);
        return err;
    };

    var ws_mutex: Io.Mutex = .init;
    const input_thread = std.Thread.spawn(.{}, wsInputMain, .{ app, session, &ws, &ws_mutex }) catch |err| {
        std.log.err("socutil: cannot spawn websocket reader: {s}", .{@errorName(err)});
        wsWriteClose(app, &ws, &ws_mutex, 1011, "cannot start reader");
        cleanupSession(app, session, reader_thread);
        return err;
    };

    wsWriterLoop(app, session, &ws, &ws_mutex);

    // Order matters: shutdown the unix socket first (the writer may be in its
    // poll sleep), then the browser stream so the frame reader stops blocking
    // on a read, then join both. The close frame, if one was sent, is already
    // flushed and queued ahead of the shutdown.
    unregisterSession(app, session);
    closeSession(app, session);
    stream.shutdown(app.io, .both) catch {};
    input_thread.join();
    reader_thread.join();
    session.stream.close(app.io);
    session.release();
}

/// Browser -> unix socket: text and binary frames are written verbatim, pings
/// are answered with a pong, and anything the transport cannot accept is
/// reported as a close code before the session is shut down.
fn wsInputMain(app: *App, session: *Session, ws: *http.Server.WebSocket, ws_mutex: *Io.Mutex) void {
    while (true) {
        const message = ws.readSmallMessage() catch |err| {
            switch (err) {
                error.ConnectionClose => wsWriteClose(app, ws, ws_mutex, 1000, "closed"),
                error.MessageOversize => wsWriteClose(app, ws, ws_mutex, 1009, "message too big"),
                error.UnexpectedOpCode => wsWriteClose(app, ws, ws_mutex, 1003, "unsupported frame"),
                error.MissingMaskBit => wsWriteClose(app, ws, ws_mutex, 1002, "unmasked frame"),
                else => {},
            }
            closeSession(app, session);
            return;
        };

        if (message.opcode == .ping) {
            ws_mutex.lockUncancelable(app.io);
            const sent = ws.writeMessage(message.data, .pong);
            ws_mutex.unlock(app.io);
            sent catch {
                closeSession(app, session);
                return;
            };
            continue;
        }

        if (session.closed.load(.acquire)) return;

        session.write_mutex.lockUncancelable(app.io);
        const wrote: bool = blk: {
            var write_buf: [1024]u8 = undefined;
            var writer = session.stream.writer(app.io, &write_buf);
            writer.interface.writeAll(message.data) catch break :blk false;
            writer.interface.flush() catch break :blk false;
            break :blk true;
        };
        session.write_mutex.unlock(app.io);

        if (!wrote) {
            closeSession(app, session);
            return;
        }
    }
}

/// Unix socket -> browser: drain the session queue into binary frames, keep
/// the connection alive with pings, and close with the reason the reader
/// reported when the socket ends.
fn wsWriterLoop(app: *App, session: *Session, ws: *http.Server.WebSocket, ws_mutex: *Io.Mutex) void {
    var chunk: [ws_chunk_len]u8 = undefined;
    var idle_ticks: u32 = 0;

    while (true) {
        if (session.closed.load(.acquire)) return;

        const n = session.drainOutput(&chunk);
        if (n != 0) {
            // The frame reader may have sent a close frame and set this while
            // the queue was being drained; nothing may follow a close frame.
            if (session.closed.load(.acquire)) return;
            ws_mutex.lockUncancelable(app.io);
            const sent = ws.writeMessage(chunk[0..n], .binary);
            ws_mutex.unlock(app.io);
            sent catch return;
            idle_ticks = 0;
            continue;
        }

        const state = session.outputState();
        if (state.done) {
            var reason_buf: [160]u8 = undefined;
            const code: u16 = if (session.protocol == .binary and
                std.mem.eql(u8, state.reason, "buffer overflow")) 1011 else 1000;
            wsWriteClose(app, ws, ws_mutex, code, closeReason(&reason_buf, state));
            return;
        }

        app.io.sleep(poll_interval, .awake) catch return;
        idle_ticks += 1;
        if (idle_ticks >= keepalive_ticks) {
            ws_mutex.lockUncancelable(app.io);
            const sent = ws.writeMessage("socutil", .ping);
            ws_mutex.unlock(app.io);
            sent catch return;
            idle_ticks = 0;
        }
    }
}

fn closeReason(buffer: []u8, state: Session.OutputState) []const u8 {
    if (state.status) |status| {
        const prefix = std.fmt.bufPrint(buffer, "exit {d}", .{status}) catch return "exit";
        if (state.errtext.len == 0) return prefix;
        var used = prefix.len;
        if (used + 2 >= buffer.len) return prefix;
        buffer[used] = ':';
        buffer[used + 1] = ' ';
        used += 2;
        const take = @min(state.errtext.len, buffer.len - used);
        @memcpy(buffer[used..][0..take], state.errtext[0..take]);
        return buffer[0 .. used + take];
    }
    return state.reason;
}

/// A close frame's payload is a 2-byte code followed by up to 123 bytes of
/// UTF-8 reason (RFC 6455 §5.5.1). Best effort: the connection may already be
/// gone, which is why the result is discarded.
fn wsWriteClose(app: *App, ws: *http.Server.WebSocket, ws_mutex: *Io.Mutex, code: u16, reason: []const u8) void {
    var payload: [125]u8 = undefined;
    std.mem.writeInt(u16, payload[0..2], code, .big);
    const reason_len = @min(reason.len, payload.len - 2);
    @memcpy(payload[2..][0..reason_len], reason[0..reason_len]);

    ws_mutex.lockUncancelable(app.io);
    defer ws_mutex.unlock(app.io);
    ws.writeMessage(payload[0 .. 2 + reason_len], .connection_close) catch {};
}

fn readerMain(session: *Session) void {
    defer session.release();

    if (session.protocol == .socutil) {
        readerSocutil(session);
    } else {
        readerRaw(session);
    }
}

/// `raw`: every socket byte is terminal output.
fn readerRaw(session: *Session) void {
    var buf: [socket_read_buffer_len]u8 = undefined;
    while (true) {
        var data = [1][]u8{&buf};
        const result = session.app.io.operate(.{ .net_read = .{
            .socket_handle = session.stream.socket.handle,
            .data = &data,
        } }) catch |err| {
            session.finishOutput(if (err == error.Canceled) "canceled" else "io error");
            return;
        };
        const read_result = result.net_read catch |err| {
            session.finishOutput(readErrorReason(err));
            return;
        };
        if (read_result.data_len == 0) {
            session.finishOutput("eof");
            return;
        }
        session.pushOutput(buf[0..read_result.data_len]) catch {
            session.finishOutput("buffer overflow");
            return;
        };
    }
}

/// `socutil`: the first LF-terminated line is the status line. Hide it from terminal output, parse
/// it, and relay only the bytes after it. A line too long or not valid UTF-8 is a status-1 failure
/// with no stdout relayed.
fn readerSocutil(session: *Session) void {
    const max_line = 1 << 20;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(session.app.gpa);

    var in_line = true;
    var buf: [socket_read_buffer_len]u8 = undefined;
    while (true) {
        var data = [1][]u8{&buf};
        const result = session.app.io.operate(.{ .net_read = .{
            .socket_handle = session.stream.socket.handle,
            .data = &data,
        } }) catch |err| {
            session.finishOutput(if (err == error.Canceled) "canceled" else "io error");
            return;
        };
        const read_result = result.net_read catch |err| {
            session.finishOutput(readErrorReason(err));
            return;
        };
        const n = read_result.data_len;
        if (n == 0) {
            if (in_line) {
                if (!setSessionExit(session, parseStatusLine(line.items))) return;
            }
            session.finishOutput("eof");
            return;
        }

        var offset: usize = 0;
        if (in_line) {
            if (std.mem.indexOfScalar(u8, buf[0..n], '\n')) |lf| {
                line.appendSlice(session.app.gpa, buf[0..lf]) catch {
                    session.finishOutput("out of memory");
                    return;
                };
                if (line.items.len > max_line) {
                    session.setExit(1, "status line too long") catch {};
                    session.finishOutput("eof");
                    return;
                }
                const parsed = parseStatusLine(line.items);
                if (!setSessionExit(session, parsed)) return;
                in_line = false;
                offset = lf + 1;
                if (!parsed.relay) {
                    session.finishOutput("invalid status line");
                    return;
                }
            } else {
                line.appendSlice(session.app.gpa, buf[0..n]) catch {
                    session.finishOutput("out of memory");
                    return;
                };
                if (line.items.len > max_line) {
                    session.setExit(1, "status line too long") catch {};
                    session.finishOutput("eof");
                    return;
                }
                continue;
            }
        }

        if (offset < n) {
            session.pushOutput(buf[offset..n]) catch {
                session.finishOutput("buffer overflow");
                return;
            };
        }
    }
}

fn readErrorReason(err: anyerror) []const u8 {
    return switch (err) {
        error.ConnectionResetByPeer => "reset",
        error.SocketUnconnected => "closed",
        error.ConnectionTimedOut => "timeout",
        else => "io error",
    };
}

const ParsedStatus = struct {
    status: i32,
    errtext: []const u8,
    relay: bool,
};

/// The same line grammar as tiny: `<exit> <errtext>`, or a bare errtext line assumed to be status 1.
fn parseStatusLine(line: []const u8) ParsedStatus {
    if (!std.unicode.utf8ValidateSlice(line)) {
        return .{ .status = 1, .errtext = "invalid status line", .relay = false };
    }
    if (line.len == 0) return .{ .status = 1, .errtext = "", .relay = true };

    const space = std.mem.indexOfScalar(u8, line, ' ');
    const token = if (space) |at| line[0..at] else line;
    if (parseStatusToken(token)) |status| {
        return .{
            .status = status,
            .errtext = if (space) |at| line[at + 1 ..] else "",
            .relay = true,
        };
    }
    return .{ .status = 1, .errtext = line, .relay = true };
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

fn setSessionExit(session: *Session, parsed: ParsedStatus) bool {
    session.setExit(parsed.status, parsed.errtext) catch {
        session.finishOutput("out of memory");
        return false;
    };
    return true;
}

fn handleInput(app: *App, req: *http.Server.Request, query: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const q = try parseQuery(a, query);
    const id = q.id orelse return respondError(req, .bad_request, "missing id");

    const session = acquireSession(app, id) orelse return respondError(req, .not_found, "unknown session");
    defer session.release();
    if (session.protocol == .binary) {
        return respondError(req, .bad_request, "binary sockets require /api/ws");
    }

    var reader_buf: [1024]u8 = undefined;
    const body_reader = req.readerExpectContinue(&reader_buf) catch {
        return respondError(req, .bad_request, "cannot read request body");
    };

    var body: [64 * 1024]u8 = undefined;
    var total: usize = 0;
    while (total < body.len) {
        const n = body_reader.readSliceShort(body[total..]) catch {
            return respondError(req, .bad_request, "cannot read request body");
        };
        if (n == 0) break;
        total += n;
    }
    if (total == body.len) return respondError(req, .payload_too_large, "input too large");

    if (session.closed.load(.acquire)) return respondError(req, .gone, "session closed");

    session.write_mutex.lockUncancelable(app.io);
    defer session.write_mutex.unlock(app.io);
    if (session.closed.load(.acquire)) return respondError(req, .gone, "session closed");

    var write_buf: [1024]u8 = undefined;
    var writer = session.stream.writer(app.io, &write_buf);
    writer.interface.writeAll(body[0..total]) catch |err| {
        std.log.warn("socutil: socket write failed: {s}", .{@errorName(err)});
        closeSession(app, session);
        return respondError(req, .bad_gateway, "write to socket failed");
    };
    writer.interface.flush() catch |err| {
        std.log.warn("socutil: socket flush failed: {s}", .{@errorName(err)});
        closeSession(app, session);
        return respondError(req, .bad_gateway, "write to socket failed");
    };

    var resp_buf: [96]u8 = undefined;
    const resp = std.fmt.bufPrint(&resp_buf, "{{\"ok\":true,\"written\":{d}}}\n", .{total}) catch
        "{\"ok\":true}\n";
    return respond(req, .ok, "application/json", resp);
}

fn handleClose(app: *App, req: *http.Server.Request, query: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const q = try parseQuery(a, query);
    const id = q.id orelse return respondError(req, .bad_request, "missing id");

    const session = acquireSession(app, id) orelse return respondError(req, .not_found, "unknown session");
    defer session.release();

    closeSession(app, session);
    return respond(req, .ok, "application/json", "{\"ok\":true}\n");
}

const SelectedSocket = struct {
    path: []const u8,
    protocol: Protocol,
};

/// Configured sockets win over freshly scanned names. A request only has the public name; this is
/// the one place a name becomes a path.
fn selectSocket(app: *App, name: []const u8, scan: *const sockets.Scan) ?SelectedSocket {
    for (app.configured_sockets) |entry| {
        if (std.mem.eql(u8, entry.name, name)) {
            return .{ .path = entry.path, .protocol = entry.protocol };
        }
    }
    const entry = scan.find(name) orelse return null;
    return .{ .path = entry.path, .protocol = .raw };
}

fn createSession(app: *App, id: []const u8, path: []const u8, protocol: Protocol) !*Session {
    const session = try app.gpa.create(Session);
    errdefer app.gpa.destroy(session);

    session.* = .{
        .app = app,
        .id = try app.gpa.dupe(u8, id),
        .path = try app.gpa.dupe(u8, path),
        .protocol = protocol,
        .stream = undefined,
    };
    errdefer app.gpa.free(session.id);

    const address = try net.UnixAddress.init(session.path);
    session.stream = try address.connect(app.io);
    return session;
}

fn unregisterSession(app: *App, session: *Session) void {
    app.sessions_mutex.lockUncancelable(app.io);
    defer app.sessions_mutex.unlock(app.io);
    if (app.sessions.get(session.id)) |current| {
        if (current == session) _ = app.sessions.remove(session.id);
    }
}

fn registerSession(app: *App, session: *Session) !void {
    app.sessions_mutex.lockUncancelable(app.io);
    defer app.sessions_mutex.unlock(app.io);
    if (app.sessions.contains(session.id)) return error.SessionAlreadyExists;
    try app.sessions.put(app.gpa, session.id, session);
    // The reader thread receives its own reference.
    session.refs += 1;
}

fn dropReaderRef(app: *App, session: *Session) void {
    app.sessions_mutex.lockUncancelable(app.io);
    defer app.sessions_mutex.unlock(app.io);
    session.refs -= 1;
}

fn acquireSession(app: *App, id: []const u8) ?*Session {
    app.sessions_mutex.lockUncancelable(app.io);
    defer app.sessions_mutex.unlock(app.io);
    const session = app.sessions.get(id) orelse return null;
    session.refs += 1;
    return session;
}

fn closeSession(app: *App, session: *Session) void {
    if (session.closed.swap(true, .acq_rel)) return;
    session.stream.shutdown(app.io, .both) catch {};
}

const Asset = struct {
    body: []const u8,
    content_type: []const u8,
};

fn assetFor(path: []const u8) ?Asset {
    if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html")) {
        return .{ .body = @embedFile("ui/index.html"), .content_type = "text/html; charset=utf-8" };
    }
    if (std.mem.eql(u8, path, "/app.js")) {
        return .{ .body = @embedFile("ui/app.js"), .content_type = "application/javascript; charset=utf-8" };
    }
    if (std.mem.eql(u8, path, "/style.css")) {
        return .{ .body = @embedFile("ui/style.css"), .content_type = "text/css; charset=utf-8" };
    }
    if (std.mem.eql(u8, path, "/xterm") or std.mem.eql(u8, path, "/xterm.html")) {
        return .{ .body = @embedFile("ui/xterm.html"), .content_type = "text/html; charset=utf-8" };
    }
    if (std.mem.eql(u8, path, "/xterm.js")) {
        return .{ .body = @embedFile("ui/xterm.js"), .content_type = "application/javascript; charset=utf-8" };
    }
    if (std.mem.eql(u8, path, "/vendor/xterm.css")) {
        return .{ .body = @embedFile("ui/vendor/xterm.css"), .content_type = "text/css; charset=utf-8" };
    }
    if (std.mem.eql(u8, path, "/vendor/xterm.mjs")) {
        return .{ .body = @embedFile("ui/vendor/xterm.mjs"), .content_type = "application/javascript; charset=utf-8" };
    }
    if (std.mem.eql(u8, path, "/vendor/addon-fit.mjs")) {
        return .{ .body = @embedFile("ui/vendor/addon-fit.mjs"), .content_type = "application/javascript; charset=utf-8" };
    }
    if (std.mem.eql(u8, path, "/vendor/jsx6.mjs")) {
        return .{ .body = @embedFile("ui/vendor/jsx6.mjs"), .content_type = "application/javascript; charset=utf-8" };
    }
    if (std.mem.eql(u8, path, "/vendor/NOTICE.md")) {
        return .{ .body = @embedFile("ui/vendor/NOTICE.md"), .content_type = "text/plain; charset=utf-8" };
    }
    if (std.mem.eql(u8, path, "/vendor/LICENSE.xterm")) {
        return .{ .body = @embedFile("ui/vendor/LICENSE.xterm"), .content_type = "text/plain; charset=utf-8" };
    }
    if (std.mem.eql(u8, path, "/vendor/LICENSE.jsx6")) {
        return .{ .body = @embedFile("ui/vendor/LICENSE.jsx6"), .content_type = "text/plain; charset=utf-8" };
    }
    return null;
}

fn respond(
    req: *http.Server.Request,
    status: http.Status,
    content_type: []const u8,
    body: []const u8,
) !void {
    try req.respond(body, .{
        .status = status,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "content-type", .value = content_type }},
    });
}

fn methodNotAllowed(req: *http.Server.Request, allow: []const u8) !void {
    try req.respond("method not allowed\n", .{
        .status = .method_not_allowed,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
            .{ .name = "allow", .value = allow },
        },
    });
}

fn respondError(req: *http.Server.Request, status: http.Status, message: []const u8) !void {
    var buf: [256]u8 = undefined;
    const body = std.fmt.bufPrint(&buf, "{{\"error\":\"{s}\"}}\n", .{message}) catch
        "{\"error\":\"error\"}\n";
    return respond(req, status, "application/json", body);
}

const Query = struct {
    id: ?[]const u8 = null,
    /// The socket to open, by the name `/api/sockets` listed. There is no path
    /// field: a path is never read from a request.
    name: ?[]const u8 = null,
};

fn parseQuery(allocator: std.mem.Allocator, raw: []const u8) !Query {
    var query: Query = .{};
    var it = std.mem.splitScalar(u8, raw, '&');
    while (it.next()) |part| {
        if (part.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, part, '=');
        const key = if (eq) |i| part[0..i] else part;
        const value = if (eq) |i| part[i + 1 ..] else "";
        if (std.mem.eql(u8, key, "id")) {
            query.id = try decodeQueryValue(allocator, value);
        } else if (std.mem.eql(u8, key, "name")) {
            query.name = try decodeQueryValue(allocator, value);
        }
    }
    return query;
}

fn decodeQueryValue(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    const decoded = try allocator.dupe(u8, value);
    for (decoded) |*c| {
        if (c.* == '+') c.* = ' ';
    }
    return std.Uri.percentDecodeInPlace(decoded);
}

fn validSessionId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    }
    return true;
}

fn writeJsonString(w: *Io.Writer, text: []const u8) !void {
    try w.writeByte('"');
    for (text) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        0...0x1f => try w.print("\\u{x:0>4}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

test "valid session ids" {
    try std.testing.expect(validSessionId("abc-123_XYZ"));
    try std.testing.expect(validSessionId("0b9f4d3a-7f31-4e2e-9a5a-8b2a1c3d4e5f"));
    try std.testing.expect(!validSessionId(""));
    try std.testing.expect(!validSessionId("has space"));
    try std.testing.expect(!validSessionId("slash/inside"));
    const too_long: [65]u8 = @splat('x');
    try std.testing.expect(!validSessionId(&too_long));
}

test "query decoding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const q = try parseQuery(a, "id=abc%2D123&name=run.app.sock&other=ignored");
    try std.testing.expectEqualStrings("abc-123", q.id.?);
    try std.testing.expectEqualStrings("run.app.sock", q.name.?);

    // A path in the query is not a field at all: it is ignored, so a request
    // cannot select a socket by path even if it tries.
    const path_attempt = try parseQuery(a, "id=abc&path=%2Ftmp%2Fmy+socket.sock");
    try std.testing.expect(path_attempt.name == null);

    const empty = try parseQuery(a, "");
    try std.testing.expect(empty.id == null);
    try std.testing.expect(empty.name == null);
}

test "json string escaping" {
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    try writeJsonString(&aw.writer, "a\"b\\c\n");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\u000a\"", aw.writer.buffered());
}

test "status line parsing" {
    const success = parseStatusLine("0 ");
    try std.testing.expectEqual(@as(i32, 0), success.status);
    try std.testing.expectEqualStrings("", success.errtext);
    try std.testing.expect(success.relay);

    const numeric = parseStatusLine("7 boom");
    try std.testing.expectEqual(@as(i32, 7), numeric.status);
    try std.testing.expectEqualStrings("boom", numeric.errtext);
    try std.testing.expect(numeric.relay);

    const spaced = parseStatusLine("1 a b  c");
    try std.testing.expectEqualStrings("a b  c", spaced.errtext);

    const signal = parseStatusLine("-11");
    try std.testing.expectEqual(@as(i32, -11), signal.status);
    try std.testing.expectEqualStrings("", signal.errtext);

    const bare = parseStatusLine("command failed");
    try std.testing.expectEqual(@as(i32, 1), bare.status);
    try std.testing.expectEqualStrings("command failed", bare.errtext);
    try std.testing.expect(bare.relay);

    const empty = parseStatusLine("");
    try std.testing.expectEqual(@as(i32, 1), empty.status);
    try std.testing.expectEqualStrings("", empty.errtext);

    const overflow = parseStatusLine("99999999999 x");
    try std.testing.expectEqual(@as(i32, 1), overflow.status);
    try std.testing.expectEqualStrings("99999999999 x", overflow.errtext);

    const invalid_utf8 = parseStatusLine(&.{ 0xff, ' ', 'x' });
    try std.testing.expectEqual(@as(i32, 1), invalid_utf8.status);
    try std.testing.expect(!invalid_utf8.relay);
}

test "static mount matching is boundary-aware and longest wins" {
    const mounts = [_]http_config.StaticMount{
        .{ .url = "/", .dir = "/tmp" },
        .{ .url = "/assets", .dir = "/tmp/assets" },
        .{ .url = "/assets/deep", .dir = "/tmp/deep" },
    };
    try std.testing.expectEqualStrings("/", findStaticMount(&mounts, "/x").?.url);
    try std.testing.expectEqualStrings("/assets", findStaticMount(&mounts, "/assets").?.url);
    try std.testing.expectEqualStrings("/assets/deep", findStaticMount(&mounts, "/assets/deep/x").?.url);
    try std.testing.expectEqualStrings("/", findStaticMount(&mounts, "/assetsx").?.url);

    const only_assets = [_]http_config.StaticMount{
        .{ .url = "/assets", .dir = "/tmp/assets" },
    };
    try std.testing.expect(findStaticMount(&only_assets, "/assetsx") == null);
    try std.testing.expect(findStaticMount(&only_assets, "/assets/x") != null);
}

test "embedded xterm demo assets are served" {
    try std.testing.expect(assetFor("/xterm") != null);
    try std.testing.expect(assetFor("/xterm.html") != null);
    try std.testing.expect(assetFor("/xterm.js") != null);
    try std.testing.expect(assetFor("/vendor/xterm.mjs") != null);
    try std.testing.expect(assetFor("/vendor/xterm.css") != null);
    try std.testing.expect(assetFor("/vendor/addon-fit.mjs") != null);
    try std.testing.expect(assetFor("/vendor/jsx6.mjs") != null);
}
