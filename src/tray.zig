//! StatusNotifierItem tray icon over D-Bus.
//!
//! Owns `org.kde.StatusNotifierItem-<pid>-1`, answers the properties swaybar
//! reads (`Status`, `IconName`, `IconPixmap`, `AttentionIconName`,
//! `AttentionIconPixmap`, `ItemIsMenu`, `Menu`, `IconThemePath`), handles
//! `Activate`/`SecondaryActivate`/`ContextMenu`/`Scroll`, registers with
//! `org.kde.StatusNotifierWatcher` and re-registers when the watcher appears
//! on the bus again.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const conn_mod = @import("dbus/conn.zig");
const wire = @import("dbus/wire.zig");
const icon = @import("icon.zig");

pub const item_path = "/StatusNotifierItem";
pub const item_interface = "org.kde.StatusNotifierItem";
pub const legacy_item_interface = "org.freedesktop.StatusNotifierItem";
pub const properties_interface = "org.freedesktop.DBus.Properties";
pub const kde_watcher_name = "org.kde.StatusNotifierWatcher";
pub const freedesktop_watcher_name = "org.freedesktop.StatusNotifierWatcher";
pub const watcher_path = "/StatusNotifierWatcher";
pub const dbus_name = "org.freedesktop.DBus";
pub const dbus_path = "/org/freedesktop/DBus";
pub const dbus_interface = "org.freedesktop.DBus";
pub const menu_path = "/NO_DBUSMENU";
pub const item_id = "zingthingtray";
pub const item_title = "zingthingtray";
pub const default_gui_url = "http://127.0.0.1:8384";
/// Time between syncing spinner frames (400 ms ≈ 2.5 fps).
pub const sync_frame_interval_ms: i64 = 400;
/// How long to wait after a watcher ownership change before choosing a watcher,
/// so a host that publishes both watchers (swaybar creates the freedesktop one
/// first) is handled without registering twice.
pub const watcher_debounce_ms: i64 = 200;

/// The two StatusNotifierItem protocol namespaces. KDE is preferred when both
/// watchers exist; the freedesktop namespace is the fallback.
pub const Protocol = enum {
    kde,
    freedesktop,

    pub fn watcherName(self: Protocol) []const u8 {
        return switch (self) {
            .kde => kde_watcher_name,
            .freedesktop => freedesktop_watcher_name,
        };
    }

    pub fn watcherInterface(self: Protocol) []const u8 {
        return self.watcherName();
    }

    pub fn itemInterface(self: Protocol) []const u8 {
        return switch (self) {
            .kde => item_interface,
            .freedesktop => legacy_item_interface,
        };
    }

    pub fn servicePrefix(self: Protocol) []const u8 {
        return switch (self) {
            .kde => "org.kde.StatusNotifierItem",
            .freedesktop => "org.freedesktop.StatusNotifierItem",
        };
    }
};

const property_names = [_][]const u8{
    "Category",
    "Id",
    "Title",
    "Status",
    "IconName",
    "IconPixmap",
    "AttentionIconName",
    "AttentionIconPixmap",
    "OverlayIconName",
    "IconThemePath",
    "ItemIsMenu",
    "Menu",
    "WindowId",
};

pub const Tray = struct {
    io: Io,
    gpa: Allocator,
    conn: *conn_mod.Connection,
    env: *const std.process.Environ.Map,
    gui_url: []const u8,
    state: icon.State = .offline,
    /// Current animation frame for the syncing spinner (0..sync_frame_count-1).
    frame: u32 = 0,
    /// Protocol we are registered with (valid when `registered` is true).
    protocol: Protocol = .kde,
    registered: bool = false,
    service_name: ?[]u8 = null,
    /// Set on watcher ownership changes; `tick` resolves them after a debounce.
    watcher_dirty: bool = false,
    watcher_changed_at: ?Io.Timestamp = null,

    pub fn init(
        io: Io,
        gpa: Allocator,
        conn: *conn_mod.Connection,
        gui_url: []const u8,
        env: *const std.process.Environ.Map,
    ) Tray {
        return .{ .io = io, .gpa = gpa, .conn = conn, .gui_url = gui_url, .env = env };
    }

    pub fn deinit(self: *Tray) void {
        if (self.service_name) |name| self.gpa.free(name);
        self.service_name = null;
    }

    /// Subscribes to watcher ownership changes and registers immediately with
    /// the preferred watcher that is already on the bus.
    pub fn start(self: *Tray) !void {
        // React to sway start/reload and to either tray host protocol appearing.
        try self.conn.addMatch("type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='org.kde.StatusNotifierWatcher'");
        try self.conn.addMatch("type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='org.freedesktop.StatusNotifierWatcher'");
        self.selectAndRegister();
    }

    pub fn setState(self: *Tray, state: icon.State) !void {
        if (self.state == state) return;
        self.state = state;
        self.frame = 0;
        if (self.registered) try self.emitNewIcon();
    }

    /// Advances the syncing spinner and tells the tray host to re-fetch the
    /// icon. No-op unless the state is syncing; emits NewIcon only when
    /// registered with the watcher.
    pub fn advanceFrame(self: *Tray) !void {
        if (self.state != .syncing) return;
        self.frame = (self.frame + 1) % icon.sync_frame_count;
        if (self.registered) try self.emitNewIcon();
    }

    fn emitNewIcon(self: *Tray) !void {
        try self.conn.emitSignal(item_path, self.protocol.itemInterface(), "NewIcon", &.{});
    }

    /// True when a watcher ownership change is waiting for the debounce timer.
    pub fn hasPendingWatcherChange(self: *const Tray) bool {
        return self.watcher_dirty;
    }

    /// Resolves watcher ownership changes after the debounce delay. Called on
    /// every D-Bus loop tick.
    pub fn tick(self: *Tray) !void {
        if (!self.watcher_dirty) return;
        if (self.watcher_changed_at) |at| {
            const elapsed = at.untilNow(self.io, .awake).toMilliseconds();
            if (elapsed < watcher_debounce_ms) return;
        }
        self.watcher_dirty = false;
        self.watcher_changed_at = null;
        self.selectAndRegister();
    }

    // -- callbacks ----------------------------------------------------------

    /// Handler callback for incoming method calls; returns true if handled.
    pub fn onMethodCall(self: *Tray, msg: wire.Message) bool {
        return self.handleMethodCall(msg) catch |err| {
            std.log.warn("error handling {s}.{s}: {t}", .{ msg.interface orelse "-", msg.member orelse "-", err });
            return false;
        };
    }

    /// Handler callback for signals (watcher owner changes). The actual
    /// re-selection is debounced through `tick` so a host publishing both
    /// watchers (freedesktop first, then kde) never produces two items.
    pub fn onSignal(self: *Tray, msg: wire.Message) void {
        if (!std.mem.eql(u8, msg.interface orelse "", dbus_interface)) return;
        if (!std.mem.eql(u8, msg.member orelse "", "NameOwnerChanged")) return;
        if (msg.body.len != 3) return;
        const name = valueString(msg.body[0]) orelse return;
        const old_owner = valueString(msg.body[1]) orelse return;
        const new_owner = valueString(msg.body[2]) orelse return;
        const proto = watcherProtocol(name) orelse return;

        // Owner vanished or was replaced: our registration with that watcher
        // is gone and must be repeated when a watcher is available again.
        if (self.protocol == proto and (old_owner.len > 0 or new_owner.len == 0)) {
            self.registered = false;
        }
        self.watcher_dirty = true;
        self.watcher_changed_at = Io.Clock.awake.now(self.io);
    }

    // -- registration -------------------------------------------------------

    fn watcherPresent(self: *Tray, proto: Protocol) !bool {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const reply = try self.conn.call(arena_state.allocator(), .{
            .msg_type = .method_call,
            .path = dbus_path,
            .interface = dbus_interface,
            .member = "NameHasOwner",
            .destination = dbus_name,
            .body = &.{.{ .string = proto.watcherName() }},
        }, conn_mod.default_call_timeout_ms);
        if (reply.msg_type != .method_return or reply.body.len != 1) return false;
        return switch (reply.body[0]) {
            .boolean => |b| b,
            else => false,
        };
    }

    /// Picks the preferred available watcher (kde, else freedesktop) and
    /// registers with it, or logs that it is waiting for one.
    fn selectAndRegister(self: *Tray) void {
        const preferred: ?Protocol = blk: {
            if (self.watcherPresent(.kde) catch false) break :blk .kde;
            if (self.watcherPresent(.freedesktop) catch false) break :blk .freedesktop;
            break :blk null;
        };
        const proto = preferred orelse {
            std.log.info("no StatusNotifierWatcher on the bus yet; waiting", .{});
            return;
        };
        if (self.registered and self.protocol == proto) return;
        self.registerWith(proto) catch |err| {
            std.log.warn("{s} registration failed: {t}", .{ proto.watcherName(), err });
        };
    }

    fn registerWith(self: *Tray, proto: Protocol) !void {
        // Release a service name owned for the other protocol so the old
        // watcher unregisters us (avoids duplicate icons when both exist).
        if (self.service_name) |old| {
            if (!std.mem.startsWith(u8, old, proto.servicePrefix())) {
                self.conn.releaseName(old) catch |err| {
                    std.log.debug("ReleaseName {s}: {t}", .{ old, err });
                };
                self.gpa.free(old);
                self.service_name = null;
            }
        }
        if (self.service_name == null) {
            const name = try self.gpa.print("{s}-{d}-1", .{ proto.servicePrefix(), std.os.linux.getpid() });
            self.service_name = name;
            const reply = try self.conn.requestName(name, .{ .do_not_queue = true });
            if (reply != .primary_owner and reply != .already_owner) {
                std.log.warn("could not own {s}: reply {d}", .{ name, @backingInt(reply) });
            }
        }
        const service_name = self.service_name orelse return error.NotStarted;

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const reply = try self.conn.call(arena_state.allocator(), .{
            .msg_type = .method_call,
            .path = watcher_path,
            .interface = proto.watcherInterface(),
            .member = "RegisterStatusNotifierItem",
            .destination = proto.watcherName(),
            .body = &.{.{ .string = service_name }},
        }, conn_mod.default_call_timeout_ms);
        if (reply.msg_type != .method_return) {
            std.log.warn("{s}.RegisterStatusNotifierItem failed: {s}", .{
                proto.watcherName(),
                reply.error_name orelse "error",
            });
            return error.WatcherRejected;
        }
        self.protocol = proto;
        self.registered = true;
        std.log.info("registered {s} with {s}", .{ service_name, proto.watcherName() });
    }

    // -- method dispatch ----------------------------------------------------

    fn handleMethodCall(self: *Tray, msg: wire.Message) !bool {
        const iface = msg.interface orelse "";
        const member = msg.member orelse "";

        if (std.mem.eql(u8, iface, properties_interface)) {
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            if (std.mem.eql(u8, member, "Get")) {
                try self.handleGet(msg, arena);
                return true;
            }
            if (std.mem.eql(u8, member, "GetAll")) {
                try self.handleGetAll(msg, arena);
                return true;
            }
            if (std.mem.eql(u8, member, "Set")) {
                try self.conn.sendError(msg, "org.freedesktop.DBus.Error.PropertyReadOnly", "properties are read-only");
                return true;
            }
            return false;
        }

        if (std.mem.eql(u8, iface, item_interface) or std.mem.eql(u8, iface, legacy_item_interface)) {
            return try self.handleItemMethod(msg, member);
        }
        return false;
    }

    fn handleItemMethod(self: *Tray, msg: wire.Message, member: []const u8) !bool {
        if (std.mem.eql(u8, member, "Activate")) {
            self.openGui();
            try self.conn.sendReturn(msg, &.{});
            return true;
        }
        if (std.mem.eql(u8, member, "SecondaryActivate") or
            std.mem.eql(u8, member, "ContextMenu") or
            std.mem.eql(u8, member, "Scroll"))
        {
            try self.conn.sendReturn(msg, &.{});
            return true;
        }
        return false;
    }

    fn handleGet(self: *Tray, msg: wire.Message, arena: Allocator) !void {
        if (msg.body.len != 2) {
            try self.conn.sendError(msg, "org.freedesktop.DBus.Error.InvalidArgs", "expected (ss)");
            return;
        }
        const iface = valueString(msg.body[0]) orelse {
            try self.conn.sendError(msg, "org.freedesktop.DBus.Error.InvalidArgs", "invalid interface");
            return;
        };
        const prop = valueString(msg.body[1]) orelse {
            try self.conn.sendError(msg, "org.freedesktop.DBus.Error.InvalidArgs", "invalid property");
            return;
        };
        if (!isItemInterface(iface)) {
            try self.conn.sendError(msg, "org.freedesktop.DBus.Error.UnknownInterface", "unknown interface");
            return;
        }
        const value = (try self.buildProperty(arena, prop)) orelse {
            try self.conn.sendError(msg, "org.freedesktop.DBus.Error.UnknownProperty", "unknown property");
            return;
        };
        const body = [_]wire.Value{try wire.makeVariant(arena, value)};
        try self.conn.sendReturn(msg, &body);
    }

    fn handleGetAll(self: *Tray, msg: wire.Message, arena: Allocator) !void {
        if (msg.body.len != 1) {
            try self.conn.sendError(msg, "org.freedesktop.DBus.Error.InvalidArgs", "expected (s)");
            return;
        }
        const iface = valueString(msg.body[0]) orelse {
            try self.conn.sendError(msg, "org.freedesktop.DBus.Error.InvalidArgs", "invalid interface");
            return;
        };
        var entries: std.ArrayList(wire.Value) = .empty;
        if (isItemInterface(iface)) {
            var shared_pixmaps: ?wire.Value = null;
            for (property_names) |name| {
                if (isPixmapProperty(name)) {
                    if (shared_pixmaps == null) {
                        shared_pixmaps = try wire.makeVariant(arena, try self.buildPixmaps(arena));
                    }
                    try entries.append(arena, try wire.makeDictEntry(arena, .{ .string = name }, shared_pixmaps.?));
                } else {
                    const value = simpleProperty(name) orelse continue;
                    try entries.append(arena, try wire.makeDictEntry(arena, .{ .string = name }, try wire.makeVariant(arena, value)));
                }
            }
        }
        const body = [_]wire.Value{.{ .array = .{
            .element_signature = "{sv}",
            .items = try entries.toOwnedSlice(arena),
        } }};
        try self.conn.sendReturn(msg, &body);
    }

    // -- properties ---------------------------------------------------------

    fn buildProperty(self: *Tray, arena: Allocator, name: []const u8) !?wire.Value {
        if (isPixmapProperty(name)) return try self.buildPixmaps(arena);
        return simpleProperty(name);
    }

    /// Builds the `IconPixmap` value `a(iiay)` for the current state.
    fn buildPixmaps(self: *Tray, arena: Allocator) !wire.Value {
        var items: std.ArrayList(wire.Value) = .empty;
        for (icon.sizes) |size| {
            const pix = try icon.renderIcon(arena, size, self.state, self.frame);
            const fields = try arena.dupe(wire.Value, &.{
                .{ .int32 = pix.width },
                .{ .int32 = pix.height },
                .{ .bytes = pix.argb },
            });
            try items.append(arena, .{ .struct_value = .{ .fields = fields } });
        }
        return .{ .array = .{
            .element_signature = "(iiay)",
            .items = try items.toOwnedSlice(arena),
        } };
    }

    // -- actions ------------------------------------------------------------

    fn openGui(self: *Tray) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        self.launchGui(arena_state.allocator()) catch |err| {
            std.log.warn("failed to launch xdg-open: {t}", .{err});
        };
    }

    fn launchGui(self: *Tray, arena: Allocator) !void {
        // systemd user services run with a minimal PATH (no system/user
        // profile), but xdg-open and the browser command from the desktop
        // entry both rely on finding executables through PATH. Give the child
        // the normal desktop PATH and resolve xdg-open before spawning (a
        // failed spawn of a missing executable would leave a zombie child).
        const search_path = try desktopPath(arena, self.env);
        const exe = try resolveOnPath(self.io, arena, search_path, "xdg-open") orelse {
            std.log.warn("failed to launch xdg-open: not found in PATH", .{});
            return;
        };
        var child_env = try self.env.clone(self.gpa);
        defer child_env.deinit();
        try child_env.put("PATH", search_path);
        const child = try std.process.spawn(self.io, .{
            .argv = &.{ exe, self.gui_url },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .environ_map = &child_env,
        });
        const t = std.Thread.spawn(.{}, reapChild, .{ self.io, child }) catch |err| {
            std.log.warn("failed to start child reaper: {t}", .{err});
            return;
        };
        t.detach();
    }
};

/// Builds the PATH a desktop session would normally have: wrappers, user and
/// system Nix profiles, flatpak exports, then the inherited PATH.
fn desktopPath(arena: Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try appendPathDir(&out, arena, "/run/wrappers/bin");
    if (env.get("HOME")) |home| {
        try appendPathDir(&out, arena, try arena.print("{s}/.local/share/flatpak/exports/bin", .{home}));
    }
    try appendPathDir(&out, arena, "/var/lib/flatpak/exports/bin");
    if (env.get("HOME")) |home| {
        try appendPathDir(&out, arena, try arena.print("{s}/.nix-profile/bin", .{home}));
        try appendPathDir(&out, arena, try arena.print("{s}/.local/state/nix/profile/bin", .{home}));
    }
    try appendPathDir(&out, arena, "/nix/profile/bin");
    if (env.get("USER")) |user| {
        try appendPathDir(&out, arena, try arena.print("/etc/profiles/per-user/{s}/bin", .{user}));
    }
    try appendPathDir(&out, arena, "/nix/var/nix/profiles/default/bin");
    try appendPathDir(&out, arena, "/run/current-system/sw/bin");
    if (env.get("PATH")) |path| try appendPathDir(&out, arena, path);
    return out.toOwnedSlice(arena);
}

fn appendPathDir(out: *std.ArrayList(u8), arena: Allocator, dir: []const u8) !void {
    if (dir.len == 0) return;
    if (out.items.len > 0) try out.append(arena, ':');
    try out.appendSlice(arena, dir);
}

/// Searches the colon-separated `search_path` for an accessible executable
/// named `name` and returns its full path (allocated in `arena`).
fn resolveOnPath(io: Io, arena: Allocator, search_path: []const u8, name: []const u8) !?[]const u8 {
    var dirs = std.mem.splitScalar(u8, search_path, ':');
    while (dirs.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = try arena.print("{s}/{s}", .{ dir, name });
        std.Io.Dir.cwd().access(io, candidate, .{}) catch continue;
        return candidate;
    }
    return null;
}

fn reapChild(io: Io, child_val: std.process.Child) void {
    var child = child_val;
    _ = child.wait(io) catch {};
}

fn isItemInterface(iface: []const u8) bool {
    return std.mem.eql(u8, iface, item_interface) or std.mem.eql(u8, iface, legacy_item_interface);
}

fn isPixmapProperty(name: []const u8) bool {
    return std.mem.eql(u8, name, "IconPixmap") or std.mem.eql(u8, name, "AttentionIconPixmap");
}

/// Properties that do not need rendering.
fn simpleProperty(name: []const u8) ?wire.Value {
    if (std.mem.eql(u8, name, "Category")) return .{ .string = "SystemServices" };
    if (std.mem.eql(u8, name, "Id")) return .{ .string = item_id };
    if (std.mem.eql(u8, name, "Title")) return .{ .string = item_title };
    if (std.mem.eql(u8, name, "Status")) return .{ .string = "Active" };
    if (std.mem.eql(u8, name, "IconName")) return .{ .string = "" };
    if (std.mem.eql(u8, name, "AttentionIconName")) return .{ .string = "" };
    if (std.mem.eql(u8, name, "OverlayIconName")) return .{ .string = "" };
    if (std.mem.eql(u8, name, "IconThemePath")) return .{ .string = "" };
    if (std.mem.eql(u8, name, "ItemIsMenu")) return .{ .boolean = false };
    if (std.mem.eql(u8, name, "Menu")) return .{ .object_path = menu_path };
    if (std.mem.eql(u8, name, "WindowId")) return .{ .int32 = 0 };
    return null;
}

fn valueString(v: wire.Value) ?[]const u8 {
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn watcherProtocol(name: []const u8) ?Protocol {
    if (std.mem.eql(u8, name, kde_watcher_name)) return .kde;
    if (std.mem.eql(u8, name, freedesktop_watcher_name)) return .freedesktop;
    return null;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

test "simple properties cover the documented keys" {
    try testing.expect(simpleProperty("Category") != null);
    const cat = simpleProperty("Category").?;
    try testing.expectEqualStrings("SystemServices", cat.string);
    const menu = simpleProperty("Menu").?;
    try testing.expectEqualStrings(menu_path, menu.object_path);
    try testing.expect(simpleProperty("IconPixmap") == null);
    try testing.expect(simpleProperty("Nope") == null);
}

test "protocol names and fallback mapping" {
    try testing.expectEqualStrings("org.kde.StatusNotifierWatcher", Protocol.kde.watcherName());
    try testing.expectEqualStrings("org.freedesktop.StatusNotifierWatcher", Protocol.freedesktop.watcherName());
    try testing.expectEqualStrings("org.kde.StatusNotifierItem", Protocol.kde.itemInterface());
    try testing.expectEqualStrings("org.freedesktop.StatusNotifierItem", Protocol.freedesktop.itemInterface());
    try testing.expectEqual(Protocol.kde, watcherProtocol("org.kde.StatusNotifierWatcher").?);
    try testing.expectEqual(Protocol.freedesktop, watcherProtocol("org.freedesktop.StatusNotifierWatcher").?);
    try testing.expect(watcherProtocol("org.example.StatusNotifierWatcher") == null);
}

test "desktopPath puts profile dirs before the inherited PATH" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env_map: std.process.Environ.Map = .init(testing.allocator);
    defer env_map.deinit();
    try env_map.put("USER", "alice");
    try env_map.put("HOME", "/home/alice");
    try env_map.put("PATH", "/usr/bin:/bin");

    const path = try desktopPath(arena, &env_map);
    try testing.expect(std.mem.startsWith(u8, path, "/run/wrappers/bin:"));
    try testing.expect(std.mem.endsWith(u8, path, ":/usr/bin:/bin"));
    const profile_idx = std.mem.findPos(u8, path, 0, "/home/alice/.nix-profile/bin").?;
    const system_idx = std.mem.findPos(u8, path, 0, "/run/current-system/sw/bin").?;
    try testing.expect(profile_idx < system_idx);
    try testing.expect(std.mem.findPos(u8, path, 0, "/etc/profiles/per-user/alice/bin") != null);

    // Without optional variables the standard dirs and inherited PATH remain.
    var empty: std.process.Environ.Map = .init(testing.allocator);
    defer empty.deinit();
    const path2 = try desktopPath(arena, &empty);
    try testing.expect(std.mem.findPos(u8, path2, 0, "/run/current-system/sw/bin") != null);
}

test "resolveOnPath finds an executable and reports misses" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dir = try arena.print("/tmp/zingthingtray-path-test-{d}", .{std.os.linux.getpid()});
    try std.Io.Dir.cwd().createDirPath(io, dir);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const fake = try arena.print("{s}/xdg-open", .{dir});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fake, .data = "#!/bin/sh\n" });

    const search = try arena.print("/nonexistent-dir:{s}:/run/current-system/sw/bin", .{dir});
    const found = try resolveOnPath(io, arena, search, "xdg-open");
    try testing.expectEqualStrings(fake, found.?);
    try testing.expect((try resolveOnPath(io, arena, dir, "does-not-exist")) == null);
}
