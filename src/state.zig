//! Syncthing state model shared between the D-Bus loop and the HTTP poller.
//!
//! `State` is a snapshot (API health, folders, device counts) used to derive
//! the tray icon state. `Shared` guards the current snapshot with a mutex and
//! takes ownership of snapshots handed to it.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const icon = @import("icon.zig");

pub const ApiState = enum {
    online,
    offline,
};

pub const FolderSyncState = enum {
    idle,
    scanning,
    scan_waiting,
    sync_preparing,
    syncing,
    sync_waiting,
    paused,
    @"error",
    unknown,

    pub fn fromString(s: []const u8) FolderSyncState {
        if (std.mem.eql(u8, s, "idle")) return .idle;
        if (std.mem.eql(u8, s, "scanning")) return .scanning;
        if (std.mem.eql(u8, s, "scan-waiting")) return .scan_waiting;
        if (std.mem.eql(u8, s, "sync-preparing")) return .sync_preparing;
        if (std.mem.eql(u8, s, "syncing")) return .syncing;
        if (std.mem.eql(u8, s, "sync-waiting")) return .sync_waiting;
        if (std.mem.eql(u8, s, "paused")) return .paused;
        if (std.mem.eql(u8, s, "error")) return .@"error";
        return .unknown;
    }

    pub fn isSyncing(self: FolderSyncState) bool {
        return switch (self) {
            .scanning, .scan_waiting, .sync_preparing, .syncing, .sync_waiting => true,
            else => false,
        };
    }

    pub fn isError(self: FolderSyncState) bool {
        return self == .@"error";
    }
};

pub const Folder = struct {
    id: []u8,
    label: []u8,
    path: []u8,
    paused: bool = false,
    sync_state: FolderSyncState = .unknown,
    need_bytes: i64 = 0,
    errors: i64 = 0,
    pull_errors: i64 = 0,
    watch_error: []u8,
    error_text: []u8,

    pub fn deinit(self: *Folder, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.label);
        gpa.free(self.path);
        gpa.free(self.watch_error);
        gpa.free(self.error_text);
        self.* = undefined;
    }

    pub fn hasError(self: Folder) bool {
        return self.sync_state.isError() or self.errors > 0 or self.pull_errors > 0 or
            self.watch_error.len > 0 or self.error_text.len > 0;
    }
};

pub const State = struct {
    api: ApiState = .offline,
    folders: []Folder = &.{},
    devices_total: u32 = 0,
    devices_connected: u32 = 0,

    pub fn deinit(self: *State, gpa: Allocator) void {
        for (self.folders) |*f| f.deinit(gpa);
        if (self.folders.len > 0) gpa.free(self.folders);
        self.* = .{};
    }

    /// Aggregated icon state: offline > error > syncing > ok.
    pub fn iconState(self: State) icon.State {
        if (self.api == .offline) return .offline;
        var syncing = false;
        for (self.folders) |f| {
            if (f.hasError()) return .@"error";
            if (f.sync_state.isSyncing()) syncing = true;
        }
        return if (syncing) .syncing else .ok;
    }
};

/// Thread-safe holder of the latest `State`. `replace` takes ownership of the
/// new snapshot and frees the previous one.
pub const Shared = struct {
    io: Io,
    gpa: Allocator,
    mutex: Io.Mutex = .init,
    state: State = .{},
    version: u64 = 0,

    pub fn init(io: Io, gpa: Allocator) Shared {
        return .{ .io = io, .gpa = gpa };
    }

    pub fn deinit(self: *Shared) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.state.deinit(self.gpa);
        self.state = .{};
    }

    /// Replaces the snapshot with `new_state`, freeing the old one.
    pub fn replace(self: *Shared, new_state: State) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.state.deinit(self.gpa);
        self.state = new_state;
        self.version +%= 1;
    }

    pub fn readIconState(self: *Shared) icon.State {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.state.iconState();
    }

    pub fn getVersion(self: *Shared) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.version;
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn testFolder(gpa: Allocator, id: []const u8, sync_state: FolderSyncState, errors: i64) !Folder {
    return .{
        .id = try gpa.dupe(u8, id),
        .label = try gpa.dupe(u8, id),
        .path = try gpa.dupe(u8, "/tmp"),
        .sync_state = sync_state,
        .errors = errors,
        .watch_error = try gpa.dupe(u8, ""),
        .error_text = try gpa.dupe(u8, ""),
    };
}

test "iconState priority: offline > error > syncing > ok" {
    const gpa = testing.allocator;

    try testing.expectEqual(icon.State.offline, (State{}).iconState());

    const folders = try gpa.alloc(Folder, 1);
    folders[0] = try testFolder(gpa, "a", .idle, 0);
    defer {
        for (folders) |*f| f.deinit(gpa);
        gpa.free(folders);
    }
    var state: State = .{ .api = .online, .folders = folders };
    try testing.expectEqual(icon.State.ok, state.iconState());

    folders[0].sync_state = .syncing;
    try testing.expectEqual(icon.State.syncing, state.iconState());
    folders[0].sync_state = .scanning;
    try testing.expectEqual(icon.State.syncing, state.iconState());

    folders[0].pull_errors = 1;
    try testing.expectEqual(icon.State.@"error", state.iconState());
    folders[0].pull_errors = 0;
    folders[0].sync_state = .@"error";
    try testing.expectEqual(icon.State.@"error", state.iconState());

    folders[0].sync_state = .idle;
    state.api = .offline;
    try testing.expectEqual(icon.State.offline, state.iconState());
}

test "iconState reacts to error fields" {
    const gpa = testing.allocator;
    const folders = try gpa.alloc(Folder, 1);
    folders[0] = try testFolder(gpa, "a", .idle, 0);
    defer {
        for (folders) |*f| f.deinit(gpa);
        gpa.free(folders);
    }
    const state: State = .{ .api = .online, .folders = folders };

    folders[0].errors = 2;
    try testing.expectEqual(icon.State.@"error", state.iconState());
    folders[0].errors = 0;
    try testing.expectEqual(icon.State.ok, state.iconState());

    gpa.free(folders[0].watch_error);
    folders[0].watch_error = try gpa.dupe(u8, "permission denied");
    try testing.expectEqual(icon.State.@"error", state.iconState());
    gpa.free(folders[0].watch_error);
    folders[0].watch_error = try gpa.dupe(u8, "");
    try testing.expectEqual(icon.State.ok, state.iconState());

    gpa.free(folders[0].error_text);
    folders[0].error_text = try gpa.dupe(u8, "boom");
    try testing.expectEqual(icon.State.@"error", state.iconState());
}

test "Shared.replace frees the previous snapshot" {
    const gpa = testing.allocator;
    const io = testing.io;
    var shared = Shared.init(io, gpa);
    defer shared.deinit();

    var first_folders = [_]Folder{try testFolder(gpa, "a", .idle, 0)};
    shared.replace(.{ .api = .online, .folders = try gpa.dupe(Folder, &first_folders) });
    try testing.expectEqual(icon.State.ok, shared.readIconState());
    try testing.expectEqual(@as(u64, 1), shared.getVersion());

    var second_folders = [_]Folder{try testFolder(gpa, "b", .syncing, 0)};
    shared.replace(.{ .api = .online, .folders = try gpa.dupe(Folder, &second_folders) });
    try testing.expectEqual(icon.State.syncing, shared.readIconState());
    try testing.expectEqual(@as(u64, 2), shared.getVersion());

    shared.replace(.{ .api = .offline });
    try testing.expectEqual(icon.State.offline, shared.readIconState());
}

test "FolderSyncState parsing" {
    try testing.expectEqual(FolderSyncState.idle, FolderSyncState.fromString("idle"));
    try testing.expectEqual(FolderSyncState.syncing, FolderSyncState.fromString("syncing"));
    try testing.expectEqual(FolderSyncState.sync_preparing, FolderSyncState.fromString("sync-preparing"));
    try testing.expectEqual(FolderSyncState.paused, FolderSyncState.fromString("paused"));
    try testing.expectEqual(FolderSyncState.@"error", FolderSyncState.fromString("error"));
    try testing.expectEqual(FolderSyncState.unknown, FolderSyncState.fromString("something-new"));
    try testing.expect(FolderSyncState.syncing.isSyncing());
    try testing.expect(!FolderSyncState.paused.isSyncing());
}
