//! zingthingtray — minimal Syncthing status icon for the system tray.
//!
//! Targets the org.kde.StatusNotifierItem protocol over D-Bus (what swaybar,
//! waybar and most modern trays speak) and talks to Syncthing's REST API.

const std = @import("std");
const Io = std.Io;
const dbus = @import("dbus/conn.zig");
const wire = @import("dbus/wire.zig");
const tray = @import("tray.zig");
const config = @import("config.zig");
const state_mod = @import("state.zig");
const syncthing = @import("syncthing.zig");

pub const version = "0.2.0";

const usage_text =
    \\Usage: zingthingtray [options]
    \\
    \\Minimal Syncthing status icon for the system tray (StatusNotifierItem over D-Bus).
    \\
    \\Options:
    \\  --config PATH       Syncthing config.xml (default: discovered from $SYNCTHING_HOME,
    \\                      ~/.config/syncthing/config.xml or
    \\                      ~/.local/state/syncthing/config.xml)
    \\  --address URL       Syncthing REST base URL (default: from config.xml, else
    \\                      http://127.0.0.1:8384)
    \\  --api-key KEY       Syncthing API key (default: from config.xml)
    \\  --timeout SECONDS   /rest/events long-poll timeout, 1..3600 (default: 60)
    \\  --log-level LEVEL   err, warn, info or debug (default: warn)
    \\  -h, --help          show this help and exit
    \\  --version           show the version and exit
    \\
    \\Environment:
    \\  ZINGTHINGTRAY_CONFIG, ZINGTHINGTRAY_ADDRESS, ZINGTHINGTRAY_API_KEY,
    \\  ZINGTHINGTRAY_TIMEOUT, ZINGTHINGTRAY_LOG, SYNCTHING_HOME
    \\
;

/// Runtime log filter; set from the configuration before starting the tray.
var log_level_filter: std.atomic.Value(u8) = .init(@backingInt(std.log.Level.warn));

fn logFn(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
    if (@backingInt(level) > log_level_filter.load(.monotonic)) return;
    std.log.defaultLog(level, scope, fmt, args);
}

pub const std_options: std.Options = .{ .logFn = logFn };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try Io.File.stdout().writeStreamingAll(init.io, usage_text);
            return;
        }
        if (std.mem.eql(u8, arg, "--version")) {
            const line = try arena.print("zingthingtray {s}\n", .{version});
            try Io.File.stdout().writeStreamingAll(init.io, line);
            return;
        }
    }

    if (args.len > 1 and std.mem.eql(u8, args[1], "--dbus-test")) {
        return dbusTest(init);
    }
    return runTray(init);
}

fn installSignalHandlers() void {
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);
}

fn runTray(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    installSignalHandlers();
    stop_flag.store(0, .seq_cst);

    const cfg = config.load(io, arena, init.environ_map, args) catch |err| {
        std.log.err("configuration error: {t} (try --help)", .{err});
        std.process.exit(2);
    };
    log_level_filter.store(@backingInt(cfg.log_level), .monotonic);

    var shared = state_mod.Shared.init(io, gpa);
    defer shared.deinit();

    var ctx: TrayContext = .{};
    var conn = try dbus.Connection.connect(io, gpa, init.environ_map, .{
        .ctx = &ctx,
        .on_method_call = onTrayMethodCall,
        .on_signal = onTraySignal,
    });
    defer conn.deinit();

    var t = tray.Tray.init(io, gpa, &conn, cfg.base_url, init.environ_map);
    defer t.deinit();
    ctx.tray = &t;

    try t.start();

    // Syncthing poller runs on its own thread; the D-Bus loop applies icon
    // state changes on its poll tick (single-threaded D-Bus writes).
    const poller = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, syncthing.pollerMain, .{ io, gpa, cfg, &shared });
    poller.detach();

    var last_frame = Io.Clock.awake.now(io);
    while (stop_flag.load(.seq_cst) == 0) {
        // While syncing, wake up in time for the next spinner frame; otherwise
        // a relaxed 250 ms tick is enough to notice state changes.
        var poll_timeout: i32 = 250;
        if (shared.readIconState() == .syncing) {
            const elapsed = last_frame.untilNow(io, .awake).toMilliseconds();
            const remaining = tray.sync_frame_interval_ms - elapsed;
            poll_timeout = if (remaining <= 1) 1 else @intCast(@min(remaining, 250));
        }
        // Wake soon to resolve a debounced watcher change.
        if (t.hasPendingWatcherChange()) poll_timeout = @min(poll_timeout, 50);
        _ = conn.poll(poll_timeout) catch |err| switch (err) {
            error.ConnectionClosed => break,
            else => return err,
        };
        const istate = shared.readIconState();
        const prev_state = t.state;
        t.setState(istate) catch |err| std.log.warn("failed to update tray icon: {t}", .{err});
        t.tick() catch |err| std.log.warn("watcher refresh failed: {t}", .{err});
        if (istate != prev_state) last_frame = Io.Clock.awake.now(io);
        if (istate == .syncing) {
            const elapsed = last_frame.untilNow(io, .awake).toMilliseconds();
            if (elapsed >= tray.sync_frame_interval_ms) {
                last_frame = Io.Clock.awake.now(io);
                t.advanceFrame() catch |err| std.log.warn("failed to advance tray icon frame: {t}", .{err});
            }
        }
    }
    std.log.info("shutting down", .{});
    // The poller thread may be blocked in a long-poll HTTP request (up to
    // event_timeout_s) or in a backoff sleep; the tray has no persistent state
    // to flush, so exit immediately and let the OS reclaim everything.
    std.process.exit(0);
}

const TrayContext = struct {
    tray: ?*tray.Tray = null,
};

fn onTrayMethodCall(ctx: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) bool {
    _ = conn;
    const c: *TrayContext = @ptrCast(@alignCast(ctx.?));
    const t = c.tray orelse return false;
    return t.onMethodCall(msg);
}

fn onTraySignal(ctx: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) void {
    _ = conn;
    const c: *TrayContext = @ptrCast(@alignCast(ctx.?));
    const t = c.tray orelse return;
    t.onSignal(msg);
}

/// Debug mode for M1: connect to the session bus, own a well-known name and
/// dispatch incoming messages until SIGINT/SIGTERM. `busctl --user list`
/// shows the owned name and `busctl --user call` can reach our Peer methods.
fn dbusTest(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var out_buf: [1024]u8 = undefined;
    var fw = Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &fw.interface;

    var ctx: DebugCtx = .{ .out = out };
    var conn = try dbus.Connection.connect(io, gpa, init.environ_map, .{
        .ctx = &ctx,
        .on_method_call = onDebugMethodCall,
        .on_signal = onDebugSignal,
    });
    defer conn.deinit();

    try out.print("unique name: {s}\n", .{conn.uniqueName()});
    const name = "org.zingthingtray.Debug";
    const reply = try conn.requestName(name, .{ .do_not_queue = true });
    try out.print("name {s}: reply {d}\n", .{ name, @backingInt(reply) });
    try conn.addMatch("type='signal',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='org.kde.StatusNotifierWatcher'");
    try out.flush();

    installSignalHandlers();
    while (stop_flag.load(.seq_cst) == 0) {
        _ = conn.poll(500) catch |err| switch (err) {
            error.ConnectionClosed => break,
            else => return err,
        };
    }
    try out.print("bye\n", .{});
    try out.flush();
}

const DebugCtx = struct {
    out: *Io.Writer,
};

fn onDebugMethodCall(ctx: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) bool {
    _ = conn;
    const c: *DebugCtx = @ptrCast(@alignCast(ctx.?));
    c.out.print("method call: {s}.{s}\n", .{ msg.interface orelse "-", msg.member orelse "-" }) catch {};
    c.out.flush() catch {};
    return false;
}

fn onDebugSignal(ctx: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) void {
    _ = conn;
    const c: *DebugCtx = @ptrCast(@alignCast(ctx.?));
    c.out.print("signal: {s}.{s}\n", .{ msg.interface orelse "-", msg.member orelse "-" }) catch {};
    c.out.flush() catch {};
}

var stop_flag: std.atomic.Value(u32) = .init(0);

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    stop_flag.store(1, .seq_cst);
}

test "version string is semver" {
    var it = std.mem.splitScalar(u8, version, '.');
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    try std.testing.expectEqual(@as(usize, 3), n);
}

test {
    _ = @import("dbus/wire.zig");
    _ = @import("dbus/conn.zig");
    _ = @import("icon.zig");
    _ = @import("tray.zig");
    _ = @import("config.zig");
    _ = @import("state.zig");
    _ = @import("syncthing.zig");
}
