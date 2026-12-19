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
// TODO: fall back to org.freedesktop.StatusNotifierWatcher (and the
// org.freedesktop.StatusNotifierItem interface) on hosts that do not implement
// the org.kde watcher. swaybar implements both, so the kde watcher is enough here.
pub const watcher_name = "org.kde.StatusNotifierWatcher";
pub const watcher_path = "/StatusNotifierWatcher";
pub const watcher_interface = "org.kde.StatusNotifierWatcher";
pub const dbus_name = "org.freedesktop.DBus";
pub const dbus_path = "/org/freedesktop/DBus";
pub const dbus_interface = "org.freedesktop.DBus";
pub const menu_path = "/NO_DBUSMENU";
pub const item_id = "zingthingtray";
pub const item_title = "zingthingtray";
pub const default_gui_url = "http://127.0.0.1:8384";
/// Time between syncing spinner frames (400 ms ≈ 2.5 fps).
pub const sync_frame_interval_ms: i64 = 400;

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
    gui_url: []const u8,
    state: icon.State = .offline,
    /// Current animation frame for the syncing spinner (0..sync_frame_count-1).
    frame: u32 = 0,
    registered: bool = false,
    service_name: ?[]u8 = null,

    pub fn init(io: Io, gpa: Allocator, conn: *conn_mod.Connection, gui_url: []const u8) Tray {
        return .{ .io = io, .gpa = gpa, .conn = conn, .gui_url = gui_url };
    }

    pub fn deinit(self: *Tray) void {
        if (self.service_name) |name| self.gpa.free(name);
        self.service_name = null;
    }

    /// Owns the SNI bus name, subscribes to watcher changes and registers
    /// with the watcher if it is already on the bus.
    pub fn start(self: *Tray) !void {
        const name = try self.gpa.print("org.kde.StatusNotifierItem-{d}-1", .{std.os.linux.getpid()});
        self.service_name = name;
        const reply = try self.conn.requestName(name, .{ .do_not_queue = true });
        if (reply != .primary_owner and reply != .already_owner) {
            std.log.warn("could not own {s}: reply {d}", .{ name, @backingInt(reply) });
        }

        // React to sway start/reload: the watcher name appearing means a new
        // tray host is ready to accept items.
        try self.conn.addMatch("type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='org.kde.StatusNotifierWatcher'");

        if (try self.watcherPresent()) {
            self.registerWithWatcher() catch |err| {
                std.log.warn("watcher registration failed: {t}", .{err});
            };
        } else {
            std.log.info("no {s} on the bus yet; waiting", .{watcher_name});
        }
    }

    pub fn setState(self: *Tray, state: icon.State) !void {
        if (self.state == state) return;
        self.state = state;
        self.frame = 0;
        try self.conn.emitSignal(item_path, item_interface, "NewIcon", &.{});
    }

    /// Advances the syncing spinner and tells the tray host to re-fetch the
    /// icon. No-op unless the state is syncing; emits NewIcon only when
    /// registered with the watcher.
    pub fn advanceFrame(self: *Tray) !void {
        if (self.state != .syncing) return;
        self.frame = (self.frame + 1) % icon.sync_frame_count;
        if (self.registered) {
            try self.conn.emitSignal(item_path, item_interface, "NewIcon", &.{});
        }
    }

    // -- callbacks ----------------------------------------------------------

    /// Handler callback for incoming method calls; returns true if handled.
    pub fn onMethodCall(self: *Tray, msg: wire.Message) bool {
        return self.handleMethodCall(msg) catch |err| {
            std.log.warn("error handling {s}.{s}: {t}", .{ msg.interface orelse "-", msg.member orelse "-", err });
            return false;
        };
    }

    /// Handler callback for signals (watcher owner changes).
    pub fn onSignal(self: *Tray, msg: wire.Message) void {
        if (!std.mem.eql(u8, msg.interface orelse "", dbus_interface)) return;
        if (!std.mem.eql(u8, msg.member orelse "", "NameOwnerChanged")) return;
        if (msg.body.len != 3) return;
        const name = valueString(msg.body[0]) orelse return;
        const new_owner = valueString(msg.body[2]) orelse return;
        if (!std.mem.eql(u8, name, watcher_name)) return;
        if (new_owner.len == 0) {
            self.registered = false;
            return;
        }
        self.registerWithWatcher() catch |err| {
            std.log.warn("watcher registration failed: {t}", .{err});
        };
    }

    // -- registration -------------------------------------------------------

    fn watcherPresent(self: *Tray) !bool {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const reply = try self.conn.call(arena_state.allocator(), .{
            .msg_type = .method_call,
            .path = dbus_path,
            .interface = dbus_interface,
            .member = "NameHasOwner",
            .destination = dbus_name,
            .body = &.{.{ .string = watcher_name }},
        }, conn_mod.default_call_timeout_ms);
        if (reply.msg_type != .method_return or reply.body.len != 1) return false;
        return switch (reply.body[0]) {
            .boolean => |b| b,
            else => false,
        };
    }

    fn registerWithWatcher(self: *Tray) !void {
        const service_name = self.service_name orelse return error.NotStarted;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const reply = try self.conn.call(arena_state.allocator(), .{
            .msg_type = .method_call,
            .path = watcher_path,
            .interface = watcher_interface,
            .member = "RegisterStatusNotifierItem",
            .destination = watcher_name,
            .body = &.{.{ .string = service_name }},
        }, conn_mod.default_call_timeout_ms);
        if (reply.msg_type != .method_return) {
            std.log.warn("{s}.RegisterStatusNotifierItem failed: {s}", .{
                watcher_interface,
                reply.error_name orelse "error",
            });
            return error.WatcherRejected;
        }
        self.registered = true;
        std.log.info("registered {s} with {s}", .{ service_name, watcher_name });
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
        const child = std.process.spawn(self.io, .{
            .argv = &.{ "xdg-open", self.gui_url },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch |err| {
            std.log.warn("failed to launch xdg-open: {t}", .{err});
            return;
        };
        const t = std.Thread.spawn(.{}, reapChild, .{ self.io, child }) catch |err| {
            std.log.warn("failed to start child reaper: {t}", .{err});
            return;
        };
        t.detach();
    }
};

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
