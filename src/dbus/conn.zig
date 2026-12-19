//! D-Bus session bus connection: address resolution, SASL EXTERNAL
//! authentication, Hello, message framing over a unix socket, synchronous
//! method calls and dispatch of incoming messages.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const wire = @import("wire.zig");

pub const max_message_bytes: usize = 64 * 1024 * 1024;
pub const default_call_timeout_ms: i32 = 5000;
/// Upper bound for the SASL handshake (a socket that accepts but never speaks
/// must not hang startup).
pub const auth_timeout_ms: i32 = 5000;

pub const RequestNameFlags = struct {
    allow_replacement: bool = false,
    replace_existing: bool = false,
    do_not_queue: bool = false,

    pub fn bits(self: RequestNameFlags) u32 {
        var f: u32 = 0;
        if (self.allow_replacement) f |= 1;
        if (self.replace_existing) f |= 2;
        if (self.do_not_queue) f |= 4;
        return f;
    }
};

pub const RequestNameReply = enum(u32) {
    primary_owner = 1,
    in_queue = 2,
    exists = 3,
    already_owner = 4,
    _,
};

/// Callbacks for messages the connection does not handle itself.
/// The `msg` slices are only valid for the duration of the callback.
pub const Handler = struct {
    ctx: ?*anyopaque = null,
    /// Called for incoming method calls not handled automatically (Peer.Ping,
    /// Peer.GetMachineId). Return true if the call was handled (the handler
    /// sent a reply or none was requested); return false to let the connection
    /// reply with UnknownMethod.
    on_method_call: ?*const fn (ctx: ?*anyopaque, conn: *Connection, msg: wire.Message) bool = null,
    /// Called for matching signals (see `addMatch`).
    on_signal: ?*const fn (ctx: ?*anyopaque, conn: *Connection, msg: wire.Message) void = null,
    /// Called for method returns / errors that are not the reply to a
    /// synchronous `call` in progress.
    on_reply: ?*const fn (ctx: ?*anyopaque, conn: *Connection, msg: wire.Message) void = null,
};

pub const Connection = struct {
    io: Io,
    gpa: Allocator,
    stream: Io.net.Stream,
    next_serial: u32 = 1,
    rx: std.ArrayList(u8) = .empty,
    unique_name: []u8 = &.{},
    handler: Handler = .{},

    /// Connects to the session bus described by `env`, authenticates, and
    /// calls Hello. On success `unique_name` holds the assigned bus name.
    pub fn connect(io: Io, gpa: Allocator, env: *const std.process.Environ.Map, handler: Handler) !Connection {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const path = try resolveBusPath(arena, env);
        const address = try Io.net.UnixAddress.init(path);
        const stream = try address.connect(io);

        var conn: Connection = .{
            .io = io,
            .gpa = gpa,
            .stream = stream,
            .handler = handler,
        };
        errdefer conn.deinit();

        try conn.authenticate();
        conn.unique_name = try conn.hello();
        return conn;
    }

    pub fn deinit(self: *Connection) void {
        self.stream.close(self.io);
        self.rx.deinit(self.gpa);
        if (self.unique_name.len > 0) self.gpa.free(self.unique_name);
        self.unique_name = &.{};
    }

    pub fn uniqueName(self: *const Connection) []const u8 {
        return self.unique_name;
    }

    /// Sends a message, assigning the next serial. Returns the serial used.
    pub fn send(self: *Connection, msg: wire.Message) !u32 {
        const serial = self.next_serial;
        self.next_serial = if (serial == std.math.maxInt(u32)) 1 else serial + 1;
        var m = msg;
        m.serial = serial;
        const bytes = try wire.encode(self.gpa, m);
        defer self.gpa.free(bytes);
        try self.writeAll(bytes);
        return serial;
    }

    /// Sends a method call and waits for its reply, dispatching other incoming
    /// messages to the handler meanwhile. The returned message and its body
    /// live in `arena`.
    pub fn call(self: *Connection, arena: Allocator, msg: wire.Message, timeout_ms: i32) !wire.Message {
        const serial = try self.send(msg);
        const deadline: ?Io.Timestamp = if (timeout_ms >= 0) Io.Clock.awake.now(self.io) else null;
        while (true) {
            const remaining: i32 = if (deadline) |d| blk: {
                const elapsed = d.untilNow(self.io, .awake).toMilliseconds();
                const rem = @as(i64, timeout_ms) - elapsed;
                if (rem <= 0) return error.Timeout;
                break :blk @intCast(@min(rem, std.math.maxInt(i32)));
            } else -1;
            const maybe = try self.readMessage(arena, remaining);
            const reply = maybe orelse return error.Timeout;
            if ((reply.msg_type == .method_return or reply.msg_type == .@"error") and
                reply.reply_serial != null and reply.reply_serial.? == serial)
            {
                return reply;
            }
            try self.dispatch(reply);
        }
    }

    /// Registers an AddMatch rule with the bus daemon (for signals).
    pub fn addMatch(self: *Connection, rule: []const u8) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const reply = try self.call(arena_state.allocator(), .{
            .msg_type = .method_call,
            .path = "/org/freedesktop/DBus",
            .interface = "org.freedesktop.DBus",
            .member = "AddMatch",
            .destination = "org.freedesktop.DBus",
            .body = &.{.{ .string = rule }},
        }, default_call_timeout_ms);
        if (reply.msg_type != .method_return) return error.DBusCallFailed;
    }

    /// Requests a well-known bus name from the daemon.
    pub fn requestName(self: *Connection, name: []const u8, flags: RequestNameFlags) !RequestNameReply {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const reply = try self.call(arena_state.allocator(), .{
            .msg_type = .method_call,
            .path = "/org/freedesktop/DBus",
            .interface = "org.freedesktop.DBus",
            .member = "RequestName",
            .destination = "org.freedesktop.DBus",
            .body = &.{
                .{ .string = name },
                .{ .uint32 = flags.bits() },
            },
        }, default_call_timeout_ms);
        if (reply.msg_type != .method_return or reply.body.len != 1) return error.DBusCallFailed;
        return switch (reply.body[0]) {
            .uint32 => |v| @fromBackingInt(v),
            else => error.DBusCallFailed,
        };
    }

    /// Releases a well-known bus name previously obtained with RequestName.
    pub fn releaseName(self: *Connection, name: []const u8) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const reply = try self.call(arena_state.allocator(), .{
            .msg_type = .method_call,
            .path = "/org/freedesktop/DBus",
            .interface = "org.freedesktop.DBus",
            .member = "ReleaseName",
            .destination = "org.freedesktop.DBus",
            .body = &.{.{ .string = name }},
        }, default_call_timeout_ms);
        if (reply.msg_type != .method_return) return error.DBusCallFailed;
    }

    /// Sends a method return for `call_msg` with the given body.
    pub fn sendReturn(self: *Connection, call_msg: wire.Message, body: []const wire.Value) !void {
        if (call_msg.flags.no_reply_expected) return;
        _ = try self.send(.{
            .msg_type = .method_return,
            .reply_serial = call_msg.serial,
            .destination = call_msg.sender,
            .body = body,
        });
    }

    /// Sends an error reply for `call_msg`.
    pub fn sendError(self: *Connection, call_msg: wire.Message, error_name: []const u8, text: []const u8) !void {
        if (call_msg.flags.no_reply_expected) return;
        const body = [_]wire.Value{.{ .string = text }};
        _ = try self.send(.{
            .msg_type = .@"error",
            .reply_serial = call_msg.serial,
            .destination = call_msg.sender,
            .error_name = error_name,
            .body = &body,
        });
    }

    /// Emits a signal from this connection.
    pub fn emitSignal(
        self: *Connection,
        path: []const u8,
        interface: []const u8,
        member: []const u8,
        body: []const wire.Value,
    ) !void {
        _ = try self.send(.{
            .msg_type = .signal,
            .path = path,
            .interface = interface,
            .member = member,
            .body = body,
        });
    }

    /// Reads and dispatches at most one message, waiting up to `timeout_ms`
    /// (`-1` waits forever, `0` polls). Returns true if a message was handled.
    pub fn poll(self: *Connection, timeout_ms: i32) !bool {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const maybe = try self.readMessage(arena_state.allocator(), timeout_ms);
        if (maybe) |msg| {
            try self.dispatch(msg);
            return true;
        }
        return false;
    }

    // -- internals ----------------------------------------------------------

    fn writeAll(self: *Connection, bytes: []const u8) !void {
        var wbuf: [4096]u8 = undefined;
        var sw = self.stream.writer(self.io, &wbuf);
        try sw.interface.writeAll(bytes);
        try sw.interface.flush();
    }

    fn readRaw(self: *Connection, buf: []u8) !usize {
        var bufs = [_][]u8{buf};
        return try self.stream.read(self.io, &bufs);
    }

    fn authenticate(self: *Connection) !void {
        const uid = std.os.linux.getuid();
        var uid_buf: [16]u8 = undefined;
        const uid_str = try std.mem.print(&uid_buf, "{d}", .{uid});
        const hex_chars = "0123456789abcdef";
        var hex: [32]u8 = undefined;
        var hex_len: usize = 0;
        for (uid_str) |c| {
            hex[hex_len] = hex_chars[c >> 4];
            hex_len += 1;
            hex[hex_len] = hex_chars[c & 0x0f];
            hex_len += 1;
        }

        var msg_buf: [128]u8 = undefined;
        msg_buf[0] = 0;
        const auth = try std.mem.print(msg_buf[1..], "AUTH EXTERNAL {s}\r\n", .{hex[0..hex_len]});
        try self.writeAll(msg_buf[0 .. 1 + auth.len]);

        var line_buf: [512]u8 = undefined;
        const line = try self.readLine(&line_buf);
        if (!std.mem.startsWith(u8, line, "OK ")) return error.AuthFailed;
        try self.writeAll("BEGIN\r\n");
    }

    /// Reads one CRLF-terminated line, returning it without the CR/LF.
    /// Gives up with `error.AuthTimeout` after `auth_timeout_ms`.
    fn readLine(self: *Connection, out: []u8) ![]const u8 {
        const start = Io.Clock.awake.now(self.io);
        var len: usize = 0;
        var byte: [1]u8 = undefined;
        while (true) {
            const elapsed = start.untilNow(self.io, .awake).toMilliseconds();
            const remaining = @as(i64, auth_timeout_ms) - elapsed;
            if (remaining <= 0) return error.AuthTimeout;
            if (!try self.pollReadable(@intCast(@min(remaining, std.math.maxInt(i32))))) return error.AuthTimeout;
            const n = try self.readRaw(&byte);
            if (n == 0) return error.ConnectionClosed;
            if (byte[0] == '\n') break;
            if (len >= out.len) return error.LineTooLong;
            out[len] = byte[0];
            len += 1;
        }
        if (len > 0 and out[len - 1] == '\r') len -= 1;
        return out[0..len];
    }

    fn hello(self: *Connection) ![]u8 {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const reply = try self.call(arena_state.allocator(), .{
            .msg_type = .method_call,
            .path = "/org/freedesktop/DBus",
            .interface = "org.freedesktop.DBus",
            .member = "Hello",
            .destination = "org.freedesktop.DBus",
        }, default_call_timeout_ms);
        if (reply.msg_type != .method_return or reply.body.len != 1) return error.HelloFailed;
        const name = switch (reply.body[0]) {
            .string => |s| s,
            else => return error.HelloFailed,
        };
        return try self.gpa.dupe(u8, name);
    }

    fn pollReadable(self: *Connection, timeout_ms: i32) !bool {
        var fds = [_]std.posix.pollfd{.{
            .fd = self.stream.socket.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const n = try std.posix.poll(&fds, timeout_ms);
        if (n == 0) return false;
        return (fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0;
    }

    fn fill(self: *Connection) !void {
        var tmp: [8192]u8 = undefined;
        const n = try self.readRaw(&tmp);
        if (n == 0) return error.ConnectionClosed;
        if (self.rx.items.len + n > max_message_bytes) return error.MessageTooLarge;
        try self.rx.appendSlice(self.gpa, tmp[0..n]);
    }

    /// Reads one complete message into `arena`. Returns null on timeout.
    /// A partial message may have been read from the socket on timeout.
    fn readMessage(self: *Connection, arena: Allocator, timeout_ms: i32) !?wire.Message {
        const deadline: ?Io.Timestamp = if (timeout_ms >= 0) Io.Clock.awake.now(self.io) else null;
        while (true) {
            if (try self.extractFrame(arena)) |msg| return msg;
            const poll_timeout: i32 = if (deadline) |d| blk: {
                const elapsed = d.untilNow(self.io, .awake).toMilliseconds();
                const rem = @as(i64, timeout_ms) - elapsed;
                if (rem <= 0) return null;
                break :blk @intCast(@min(rem, std.math.maxInt(i32)));
            } else -1;
            if (!try self.pollReadable(poll_timeout)) return null;
            try self.fill();
        }
    }

    fn extractFrame(self: *Connection, arena: Allocator) !?wire.Message {
        const bytes = self.rx.items;
        const maybe_total = try frameLength(bytes);
        const total = maybe_total orelse return null;
        if (bytes.len < total) return null;

        // Decoded strings reference the message bytes, so keep a copy in the
        // caller's arena before compacting the receive buffer.
        const copy = try arena.dupe(u8, bytes[0..total]);
        const remaining = bytes.len - total;
        if (remaining > 0) std.mem.copyForwards(u8, self.rx.items[0..remaining], self.rx.items[total..]);
        self.rx.items.len = remaining;

        return try wire.decode(arena, copy);
    }

    fn dispatch(self: *Connection, msg: wire.Message) !void {
        switch (msg.msg_type) {
            .method_call => try self.dispatchMethodCall(msg),
            .signal => if (self.handler.on_signal) |f| f(self.handler.ctx, self, msg),
            .method_return, .@"error" => if (self.handler.on_reply) |f| f(self.handler.ctx, self, msg),
        }
    }

    fn dispatchMethodCall(self: *Connection, msg: wire.Message) !void {
        const iface = msg.interface orelse "";
        const member = msg.member orelse "";

        if (std.mem.eql(u8, iface, "org.freedesktop.DBus.Peer")) {
            if (std.mem.eql(u8, member, "Ping")) {
                if (!msg.flags.no_reply_expected) try self.sendReturn(msg, &.{});
                return;
            }
            if (std.mem.eql(u8, member, "GetMachineId")) {
                const machine_id = std.Io.Dir.cwd().readFileAlloc(
                    self.io,
                    "/etc/machine-id",
                    self.gpa,
                    .limited(256),
                ) catch {
                    try self.sendError(msg, "org.freedesktop.DBus.Error.Failed", "cannot read /etc/machine-id");
                    return;
                };
                defer self.gpa.free(machine_id);
                const trimmed = std.mem.trim(u8, machine_id, " \t\r\n");
                const body = [_]wire.Value{.{ .string = trimmed }};
                if (!msg.flags.no_reply_expected) try self.sendReturn(msg, &body);
                return;
            }
        }

        if (self.handler.on_method_call) |f| {
            if (f(self.handler.ctx, self, msg)) return;
        }
        try self.sendError(msg, "org.freedesktop.DBus.Error.UnknownMethod", "unknown method");
    }
};

/// Computes the total byte length of the leading message in `bytes`, or null
/// if more bytes are needed. The fixed header is 16 bytes including the
/// length of the header-fields array.
fn frameLength(bytes: []const u8) !?usize {
    if (bytes.len < 16) return null;
    if (bytes[0] != 'l') return error.UnsupportedEndian;
    if (bytes[3] != 1) return error.UnsupportedVersion;
    const body_len: usize = std.mem.readInt(u32, bytes[4..][0..4], .little);
    const fields_len: usize = std.mem.readInt(u32, bytes[12..][0..4], .little);
    const fields_end = 16 + fields_len;
    const body_start = std.mem.alignForward(usize, fields_end, 8);
    if (body_len > max_message_bytes or body_start > max_message_bytes - body_len) return error.MessageTooLarge;
    const total = body_start + body_len;
    if (bytes.len < total) return null;
    return total;
}

/// Resolves the session bus unix socket path from the environment:
/// `DBUS_SESSION_BUS_ADDRESS`, falling back to `$XDG_RUNTIME_DIR/bus`.
/// The result is allocated in `arena`.
pub fn resolveBusPath(arena: Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    if (env.get("DBUS_SESSION_BUS_ADDRESS")) |addr| return try parseBusAddress(arena, addr);
    if (env.get("XDG_RUNTIME_DIR")) |dir| return try arena.print("{s}/bus", .{dir});
    return error.MissingBusAddress;
}

/// Parses a D-Bus address list and returns the first unix `path=` socket path,
/// percent-decoded, allocated in `arena`.
pub fn parseBusAddress(arena: Allocator, addr: []const u8) ![]const u8 {
    var entries = std.mem.splitScalar(u8, addr, ';');
    while (entries.next()) |entry| {
        if (!std.mem.startsWith(u8, entry, "unix:")) continue;
        var params = std.mem.splitScalar(u8, entry["unix:".len..], ',');
        while (params.next()) |param| {
            const eq = std.mem.findScalar(u8, param, '=') orelse continue;
            const key = param[0..eq];
            const val = param[eq + 1 ..];
            if (std.mem.eql(u8, key, "path")) return try percentDecode(arena, val);
        }
    }
    return error.UnsupportedBusAddress;
}

fn percentDecode(arena: Allocator, input: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '%') {
            if (i + 2 >= input.len) return error.InvalidBusAddress;
            const hi = hexDigit(input[i + 1]) orelse return error.InvalidBusAddress;
            const lo = hexDigit(input[i + 2]) orelse return error.InvalidBusAddress;
            try out.append(arena, (hi << 4) | lo);
            i += 3;
        } else {
            try out.append(arena, input[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(arena);
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

test "parse unix bus address" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("/run/user/1000/bus", try parseBusAddress(arena, "unix:path=/run/user/1000/bus"));
    try testing.expectEqualStrings("/run/user/1000/bus", try parseBusAddress(arena, "unix:path=/run/user/1000/bus,guid=abc"));
    try testing.expectEqualStrings("/tmp/a b", try parseBusAddress(arena, "unix:path=/tmp/a%20b"));
    try testing.expectEqualStrings("/run/user/1000/bus", try parseBusAddress(arena, "tcp:host=localhost,port=1;unix:guid=x,path=/run/user/1000/bus"));
    try testing.expectError(error.UnsupportedBusAddress, parseBusAddress(arena, "tcp:host=localhost,port=1"));
    try testing.expectError(error.InvalidBusAddress, parseBusAddress(arena, "unix:path=/tmp/%zz"));
    try testing.expectError(error.InvalidBusAddress, parseBusAddress(arena, "unix:path=/tmp/%2"));
}

test "resolve bus path falls back to XDG_RUNTIME_DIR" {
    const gpa = testing.allocator;
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectError(error.MissingBusAddress, resolveBusPath(arena, &env_map));

    try env_map.put("XDG_RUNTIME_DIR", "/run/user/42");
    try testing.expectEqualStrings("/run/user/42/bus", try resolveBusPath(arena, &env_map));

    try env_map.put("DBUS_SESSION_BUS_ADDRESS", "unix:path=/tmp/custom-bus");
    try testing.expectEqualStrings("/tmp/custom-bus", try resolveBusPath(arena, &env_map));
}

test "frameLength computes header and body bounds" {
    // A header-only method call: 12 fixed + 4 array length + 0 fields, body 0.
    var buf: [32]u8 = @splat(0);
    buf[0] = 'l';
    buf[1] = 1;
    buf[3] = 1;
    try testing.expectEqual(@as(?usize, 16), try frameLength(&buf));
    try testing.expectEqual(@as(?usize, null), try frameLength(buf[0..15]));

    // Header fields length must be padded to 8 before the body: 16 + 4 = 20
    // -> body starts at 24.
    std.mem.writeInt(u32, buf[12..][0..4], 4, .little);
    std.mem.writeInt(u32, buf[4..][0..4], 8, .little);
    try testing.expectEqual(@as(?usize, 32), try frameLength(&buf));

    buf[0] = 'B';
    try testing.expectError(error.UnsupportedEndian, frameLength(&buf));
    buf[0] = 'l';
    buf[3] = 2;
    try testing.expectError(error.UnsupportedVersion, frameLength(&buf));
}
