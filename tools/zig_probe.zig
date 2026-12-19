//! Hermetic probe of the Zig 0.17 APIs zingthingtray uses.
//!
//! Run with `zig test tools/zig_probe.zig`. Every test here runs on the local
//! machine without external services; network-dependent checks (TLS with a
//! Syncthing certificate, the real D-Bus session bus) are documented in
//! doc/zig-0.17.md.

const std = @import("std");
const Io = std.Io;

var log_level: std.log.Level = .info;

fn logFn(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
    if (@backingInt(level) > @backingInt(log_level)) return;
    std.log.defaultLog(level, scope, fmt, args);
}

pub const std_options: std.Options = .{ .logFn = logFn };

// --- signals ----------------------------------------------------------------------

var got_term = false;

fn onTerm(_: std.posix.SIG) callconv(.c) void {
    got_term = true;
}

test "sigaction installs a handler" {
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onTerm },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);
    _ = got_term;
}

test "linux getuid and getpid" {
    const uid = std.os.linux.getuid();
    const pid = std.os.linux.getpid();
    var buf: [32]u8 = undefined;
    const s = try std.mem.print(&buf, "{d}:{d}", .{ uid, pid });
    try std.testing.expect(s.len > 0);
}

// --- threads, mutex, clocks -------------------------------------------------------

var worker_seen: u32 = 0;

fn worker(x: u32) void {
    worker_seen = x;
}

test "raw thread, detached reaper, mutex and clocks" {
    const io = std.testing.io;

    const t = try std.Thread.spawn(.{}, worker, .{@as(u32, 7)});
    t.join();
    try std.testing.expectEqual(@as(u32, 7), worker_seen);

    var m: Io.Mutex = .init;
    m.lockUncancelable(io);
    m.unlock(io);

    const t0 = Io.Clock.awake.now(io);
    try io.sleep(.fromMilliseconds(2), .awake);
    try std.testing.expect(t0.untilNow(io, .awake).toNanoseconds() > 0);
    const wall_ms = Io.Clock.real.now(io).toMilliseconds();
    try std.testing.expect(wall_ms > 0);

    // Spawn a child and reap it on a detached thread, without blocking the caller.
    const child = try std.process.spawn(io, .{
        .argv = &.{"true"},
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const reaper = try std.Thread.spawn(.{}, reap, .{ io, child });
    reaper.detach();
    try io.sleep(.fromMilliseconds(50), .awake);
}

fn reap(io: Io, child_val: std.process.Child) void {
    var child = child_val;
    _ = child.wait(io) catch {};
}

// --- formatting, allocators, containers -------------------------------------------

const State = enum(u8) { idle = 0, syncing = 1 };

const Point = struct {
    x: i32,
    y: i32,
    pub fn format(p: Point, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("({d},{d})", .{ p.x, p.y });
    }
};

test "formatting, allocators and containers" {
    const gpa = std.testing.allocator;

    var buf: [64]u8 = undefined;
    const s = try std.mem.print(&buf, "{s} {d} {t} {x}", .{ "a", 7, State.syncing, @as(u8, 255) });
    try std.testing.expectEqualStrings("a 7 syncing ff", s);

    var fw = Io.Writer.fixed(&buf);
    try fw.print("{f}", .{Point{ .x = 1, .y = 2 }});
    try std.testing.expectEqualStrings("(1,2)", fw.buffered());

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try out.writer.print("{d}", .{42});
    try std.testing.expectEqualStrings("42", out.written());

    const owned = try gpa.print("{d}", .{42});
    defer gpa.free(owned);
    const z = try gpa.dupeSentinel(u8, "hi", 0);
    defer gpa.free(z);

    try std.testing.expectEqual(@as(u8, 1), @backingInt(State.syncing));
    const st: State = @fromBackingInt(0);
    try std.testing.expectEqual(State.idle, st);
    const zeros: [4]u8 = @splat(0);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &zeros);

    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.print(gpa, "{d}", .{5});
    try list.append(gpa, '!');
    try std.testing.expectEqualStrings("5!", list.items);
    try std.testing.expectEqual(@as(?u8, '!'), list.last());

    var map: std.StringHashMapUnmanaged(u32) = .empty;
    defer map.deinit(gpa);
    try map.put(gpa, "k", 1);
    try std.testing.expectEqual(@as(?u32, 1), map.get("k"));

    const k, const v = std.mem.cutScalar(u8, "key=value", '=').?;
    try std.testing.expectEqualStrings("value", v);
    _ = k;
}

// --- JSON -------------------------------------------------------------------------

const FolderCfg = struct { id: []const u8, label: []const u8 = "", paused: bool = false };

test "json typed and dynamic" {
    const gpa = std.testing.allocator;

    const parsed = try std.json.parseFromSlice([]FolderCfg, gpa, "[{\"id\":\"A\",\"x\":1}]", .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.len);
    try std.testing.expectEqualStrings("A", parsed.value[0].id);

    const dyn = try std.json.parseFromSlice(std.json.Value, gpa, "{\"a\":1,\"s\":\"x\",\"n\":null,\"b\":true,\"arr\":[1,2]}", .{});
    defer dyn.deinit();
    const obj = dyn.value.object;
    try std.testing.expectEqual(@as(i64, 1), obj.get("a").?.integer);
    try std.testing.expectEqualStrings("x", obj.get("s").?.string);
    try std.testing.expect(obj.get("n").? == .null);
    try std.testing.expectEqual(@as(usize, 2), obj.get("arr").?.array.items.len);
}

// --- env map shape ----------------------------------------------------------------

test "environ map" {
    var m: std.process.Environ.Map = .init(std.testing.allocator);
    defer m.deinit();
    try m.put("DBUS_SESSION_BUS_ADDRESS", "unix:path=/x");
    try std.testing.expectEqualStrings("unix:path=/x", m.get("DBUS_SESSION_BUS_ADDRESS").?);
}

// --- unix socket: listen, connect, reader/writer, poll ------------------------------

test "unix socket round trip and poll" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const sock_path = try gpa.print("/tmp/zingthingtray-probe-{d}.sock", .{std.os.linux.getpid()});
    defer gpa.free(sock_path);
    defer std.Io.Dir.cwd().deleteFile(io, sock_path) catch {};

    const ua = try Io.net.UnixAddress.init(sock_path);
    var server = try ua.listen(io, .{});
    defer server.deinit(io);

    const client_thread = try std.Thread.spawn(.{}, probeClient, .{ io, sock_path });
    var conn = try server.accept(io);
    defer conn.close(io);

    var rbuf: [64]u8 = undefined;
    var sr = conn.reader(io, &rbuf);
    const got = try sr.interface.takeArray(4);
    try std.testing.expectEqualStrings("ping", got);

    var wbuf: [64]u8 = undefined;
    var sw = conn.writer(io, &wbuf);
    try sw.interface.writeAll("pong");
    try sw.interface.flush();

    var fds = [_]std.posix.pollfd{.{ .fd = conn.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    _ = try std.posix.poll(&fds, 10);

    client_thread.join();
}

fn probeClient(io: Io, sock_path: []const u8) void {
    const ua = Io.net.UnixAddress.init(sock_path) catch return;
    var s = ua.connect(io) catch return;
    defer s.close(io);

    var wbuf: [64]u8 = undefined;
    var sw = s.writer(io, &wbuf);
    sw.interface.writeAll("ping") catch return;
    sw.interface.flush() catch return;

    var rbuf: [64]u8 = undefined;
    var sr = s.reader(io, &rbuf);
    const got = sr.interface.takeArray(4) catch return;
    std.debug.assert(std.mem.eql(u8, got, "pong"));
}

// --- HTTP client construction (no request is made) ----------------------------------

test "http client construction and header shape" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var body: Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    const headers = [_]std.http.Header{.{ .name = "X-API-Key", .value = "test" }};
    try std.testing.expectEqualStrings("X-API-Key", headers[0].name);
    _ = &client;
    _ = &body;
}
