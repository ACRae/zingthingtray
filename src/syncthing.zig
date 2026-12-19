//! Syncthing REST client and background poller.
//!
//! A dedicated OS thread owns an HTTP connection to Syncthing's REST API: it
//! bootstraps folders/statuses/connections, then long-polls `/rest/events` and
//! refreshes the shared state when relevant events arrive. Failures mark the
//! API offline and retry with exponential backoff.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const state_mod = @import("state.zig");

pub const event_types = "StateChanged,FolderSummary,FolderErrors,ConfigSaved,StartupComplete,DeviceConnected,DeviceDisconnected";
pub const health_path = "/rest/noauth/health";
const max_backoff_ms: i64 = 30_000;
const initial_backoff_ms: i64 = 1_000;

/// Entry point for the poller thread. Never returns (the process exits the
/// thread when the D-Bus loop ends).
pub fn pollerMain(io: Io, gpa: Allocator, cfg: config.Config, shared: *state_mod.Shared) void {
    var s: Syncthing = .{ .io = io, .gpa = gpa, .cfg = cfg, .shared = shared };
    s.run();
}

pub const Syncthing = struct {
    io: Io,
    gpa: Allocator,
    cfg: config.Config,
    shared: *state_mod.Shared,

    pub fn run(self: *Syncthing) void {
        var backoff_ms: i64 = initial_backoff_ms;
        while (true) {
            self.session(&backoff_ms) catch |err| {
                const api_error = isApiError(err);
                const new_state: state_mod.State = if (api_error)
                    .{ .api = .api_error }
                else
                    .{ .api = .offline };
                const before = self.shared.readIconState();
                self.publish(new_state);
                const after = self.shared.readIconState();
                if (after != before) {
                    if (api_error) {
                        std.log.warn("syncthing API error: {t}", .{err});
                    } else {
                        std.log.warn("syncthing unreachable: {t}", .{err});
                    }
                } else {
                    std.log.debug("syncthing retry failed: {t}", .{err});
                }
                self.io.sleep(Io.Duration.fromMilliseconds(backoff_ms), .awake) catch {};
                backoff_ms = @min(backoff_ms * 2, max_backoff_ms);
            };
        }
    }

    /// Replaces the shared snapshot and logs icon-state transitions.
    fn publish(self: *Syncthing, new_state: state_mod.State) void {
        const before = self.shared.readIconState();
        self.shared.replace(new_state);
        const after = self.shared.readIconState();
        if (before != after) std.log.info("syncthing state: {t}", .{after});
    }

    /// One connected session: health, bootstrap, then long-poll events until an
    /// HTTP or parsing error ends the session.
    fn session(self: *Syncthing, backoff_ms: *i64) !void {
        {
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            const health = try self.get(arena_state.allocator(), health_path, false);
            if (health.status != 200) return error.ApiUnavailable;
        }
        if (self.cfg.api_key.len == 0) std.log.warn("no Syncthing API key found (config.xml, --api-key or ZINGTHINGTRAY_API_KEY)", .{});

        const since = try self.latestEventId();
        const boot = try self.fetchState(self.gpa);
        self.publish(boot);
        backoff_ms.* = initial_backoff_ms;

        var last_event_id = since;
        while (true) {
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const path = try arena.print(
                "/rest/events?since={d}&timeout={d}&types={s}",
                .{ last_event_id, self.cfg.event_timeout_s, event_types },
            );
            const resp = try self.get(arena, path, true);
            if (resp.status == 401 or resp.status == 403) return error.ApiUnauthorized;
            if (!isOk(resp.status)) return error.HttpStatus;
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, resp.body, .{}) catch return error.BadResponse;
            const events = switch (parsed) {
                .array => |a| a,
                else => return error.BadResponse,
            };
            if (events.items.len == 0) continue;

            var max_id = last_event_id;
            for (events.items) |ev| {
                const obj = switch (ev) {
                    .object => |o| o,
                    else => continue,
                };
                if (jsonInt(obj, "id")) |id| {
                    if (id > max_id) max_id = id;
                }
            }
            last_event_id = max_id;

            // Any returned event is one of event_types: refresh the snapshot.
            const refreshed = try self.fetchState(self.gpa);
            self.publish(refreshed);
        }
    }

    /// Highest event id currently buffered by Syncthing (filtered to the event
    /// types we care about). Starts long-polling from here.
    fn latestEventId(self: *Syncthing) !i64 {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const path = try arena.print("/rest/events?since=0&timeout=0&types={s}", .{event_types});
        const resp = try self.get(arena, path, true);
        if (resp.status == 401 or resp.status == 403) return error.ApiUnauthorized;
        if (!isOk(resp.status)) return error.HttpStatus;
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, resp.body, .{}) catch return error.BadResponse;
        const events = switch (parsed) {
            .array => |a| a,
            else => return error.BadResponse,
        };
        var max_id: i64 = 0;
        for (events.items) |ev| {
            const obj = switch (ev) {
                .object => |o| o,
                else => continue,
            };
            if (jsonInt(obj, "id")) |id| {
                if (id > max_id) max_id = id;
            }
        }
        return max_id;
    }

    /// Fetches the full snapshot. All allocations belong to `alloc`.
    fn fetchState(self: *Syncthing, alloc: Allocator) !state_mod.State {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const folders_resp = try self.get(arena, "/rest/config/folders", true);
        if (folders_resp.status == 401 or folders_resp.status == 403) return error.ApiUnauthorized;
        if (!isOk(folders_resp.status)) return error.HttpStatus;
        const folders_json = std.json.parseFromSliceLeaky(std.json.Value, arena, folders_resp.body, .{}) catch return error.BadResponse;
        const folders_arr = switch (folders_json) {
            .array => |a| a,
            else => return error.BadResponse,
        };

        var result: state_mod.State = .{ .api = .online };
        errdefer result.deinit(alloc);
        var list: std.ArrayList(state_mod.Folder) = .empty;
        errdefer {
            for (list.items) |*f| f.deinit(alloc);
            list.deinit(alloc);
        }

        for (folders_arr.items) |item| {
            const obj = switch (item) {
                .object => |o| o,
                else => continue,
            };
            const id = jsonString(obj, "id") orelse continue;
            const label = jsonString(obj, "label") orelse id;
            const path = jsonString(obj, "path") orelse "";
            const paused = jsonBool(obj, "paused") orelse false;

            const encoded_id = try urlEncode(arena, id);
            const status_path = try arena.print("/rest/db/status?folder={s}", .{encoded_id});
            const status_resp = try self.get(arena, status_path, true);
            if (status_resp.status == 401 or status_resp.status == 403) return error.ApiUnauthorized;
            if (!isOk(status_resp.status)) return error.HttpStatus;
            const status = std.json.parseFromSliceLeaky(std.json.Value, arena, status_resp.body, .{}) catch return error.BadResponse;
            const st_obj = switch (status) {
                .object => |o| o,
                else => return error.BadResponse,
            };

            const folder = try makeFolder(alloc, .{
                .id = id,
                .label = label,
                .path = path,
                .paused = paused,
                .sync_state = state_mod.FolderSyncState.fromString(jsonString(st_obj, "state") orelse "unknown"),
                .need_bytes = jsonInt(st_obj, "needBytes") orelse 0,
                .need_items = jsonInt(st_obj, "needTotalItems") orelse 0,
                .errors = jsonInt(st_obj, "errors") orelse 0,
                .pull_errors = jsonInt(st_obj, "pullErrors") orelse 0,
                .watch_error = jsonString(st_obj, "watchError") orelse "",
                .error_text = jsonString(st_obj, "error") orelse "",
            });
            errdefer {
                var f = folder;
                f.deinit(alloc);
            }
            try list.append(alloc, folder);
        }
        result.folders = try list.toOwnedSlice(alloc);

        const conns_resp = try self.get(arena, "/rest/system/connections", true);
        if (!isOk(conns_resp.status)) return error.HttpStatus;
        const conns_json = std.json.parseFromSliceLeaky(std.json.Value, arena, conns_resp.body, .{}) catch return error.BadResponse;
        const conns_root = switch (conns_json) {
            .object => |o| o,
            else => return error.BadResponse,
        };
        if (conns_root.get("connections")) |conns_value| {
            var connected: u32 = 0;
            switch (conns_value) {
                .object => |conns| {
                    for (conns.values()) |dev| {
                        const dev_obj = switch (dev) {
                            .object => |o| o,
                            else => continue,
                        };
                        if (jsonBool(dev_obj, "connected") orelse false) connected += 1;
                    }
                    result.devices_total = @intCast(conns.count());
                },
                else => {},
            }
            result.devices_connected = connected;
        }
        return result;
    }

    /// Minimal HTTP(S) GET returning the status code and body (body allocated
    /// in `arena`).
    fn get(self: *Syncthing, arena: Allocator, path: []const u8, auth: bool) !Response {
        const parts = try parseBaseUrl(self.cfg.base_url);
        var header_storage: [1]std.http.Header = undefined;
        const headers: []const std.http.Header = if (auth and self.cfg.api_key.len > 0) blk: {
            header_storage[0] = .{ .name = "X-API-Key", .value = self.cfg.api_key };
            break :blk &header_storage;
        } else &.{};

        var client: std.http.Client = .{ .allocator = self.gpa, .io = self.io };
        defer client.deinit();

        var body: Io.Writer.Allocating = .init(arena);

        if (!parts.tls) {
            const url = try arena.print("{s}{s}", .{ self.cfg.base_url, path });
            const res = try client.fetch(.{
                .location = .{ .url = url },
                .method = .GET,
                .extra_headers = headers,
                .response_writer = &body.writer,
            });
            return .{ .status = @backingInt(res.status), .body = try body.toOwnedSlice() };
        }

        // HTTPS: trust Syncthing's own certificate, verify the hostname it was
        // issued for (usually the machine hostname) while connecting to the
        // configured address (usually 127.0.0.1).
        const now = Io.Timestamp.now(self.io, .real);
        client.now = now; // stops the first TLS request from replacing the CA bundle
        if (self.cfg.cert_path) |cert_path| {
            try client.ca_bundle.addCertsFromFilePath(self.gpa, self.io, now, Io.Dir.cwd(), cert_path);
        }
        const verify_host = self.verifyHostname(arena, parts.host) catch parts.host;
        const conn = try client.connectTcpOptions(.{
            .host = .{ .bytes = parts.host },
            .port = parts.port,
            .protocol = .tls,
            .proxied_host = .{ .bytes = verify_host },
            .timeout = .{ .duration = .{ .raw = Io.Duration.fromMilliseconds(5000), .clock = .awake } },
        });
        const url = try arena.print("https://{s}:{d}{s}", .{ verify_host, parts.port, path });
        var req = try client.request(.GET, try std.Uri.parse(url), .{
            .connection = conn,
            .extra_headers = headers,
        });
        defer req.deinit();
        try req.sendBodiless();
        var redirect_buf: [1024]u8 = undefined;
        var resp = try req.receiveHead(&redirect_buf);
        var transfer_buf: [4096]u8 = undefined;
        var rdr = resp.reader(&transfer_buf);
        _ = try rdr.streamRemaining(&body.writer);
        return .{ .status = @backingInt(resp.head.status), .body = try body.toOwnedSlice() };
    }

    /// Hostname from the certificate's common name, or `fallback` if it cannot
    /// be read/parsed.
    fn verifyHostname(self: *Syncthing, arena: Allocator, fallback: []const u8) ![]const u8 {
        const cert_path = self.cfg.cert_path orelse return fallback;
        const pem = try Io.Dir.cwd().readFileAlloc(self.io, cert_path, arena, .limited(64 * 1024));
        return certCommonName(arena, pem) catch fallback;
    }
};

const Response = struct {
    status: u16,
    body: []u8,
};

/// Errors that mean Syncthing is reachable but its REST API is failing
/// (authentication, HTTP status, health check or a malformed response).
/// Everything else (connection refused, timeouts, resets) is "unreachable".
fn isApiError(err: anyerror) bool {
    return err == error.ApiUnauthorized or
        err == error.HttpStatus or
        err == error.ApiUnavailable or
        err == error.BadResponse;
}

fn isOk(status: u16) bool {
    return status >= 200 and status < 300;
}

const FolderSpec = struct {
    id: []const u8,
    label: []const u8,
    path: []const u8,
    paused: bool,
    sync_state: state_mod.FolderSyncState,
    need_bytes: i64,
    need_items: i64,
    errors: i64,
    pull_errors: i64,
    watch_error: []const u8,
    error_text: []const u8,
};

fn makeFolder(alloc: Allocator, spec: FolderSpec) !state_mod.Folder {
    const id = try alloc.dupe(u8, spec.id);
    errdefer alloc.free(id);
    const label = try alloc.dupe(u8, spec.label);
    errdefer alloc.free(label);
    const path = try alloc.dupe(u8, spec.path);
    errdefer alloc.free(path);
    const watch_error = try alloc.dupe(u8, spec.watch_error);
    errdefer alloc.free(watch_error);
    const error_text = try alloc.dupe(u8, spec.error_text);
    errdefer alloc.free(error_text);
    return .{
        .id = id,
        .label = label,
        .path = path,
        .paused = spec.paused,
        .sync_state = spec.sync_state,
        .need_bytes = spec.need_bytes,
        .need_items = spec.need_items,
        .errors = spec.errors,
        .pull_errors = spec.pull_errors,
        .watch_error = watch_error,
        .error_text = error_text,
    };
}

fn jsonString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn jsonInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |i| i,
        else => null,
    };
}

fn jsonBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

pub const UrlParts = struct {
    host: []const u8,
    port: u16,
    tls: bool,
};

/// Parses "http(s)://host[:port][/path]" into its host, port and scheme.
pub fn parseBaseUrl(base_url: []const u8) !UrlParts {
    var rest = base_url;
    var tls = false;
    if (std.mem.startsWith(u8, rest, "http://")) {
        rest = rest["http://".len..];
    } else if (std.mem.startsWith(u8, rest, "https://")) {
        tls = true;
        rest = rest["https://".len..];
    } else {
        return error.InvalidAddress;
    }
    if (std.mem.findScalar(u8, rest, '/')) |idx| rest = rest[0..idx];

    var host: []const u8 = rest;
    var port: u16 = if (tls) 443 else 80;
    if (rest.len > 0 and rest[0] == '[') {
        const close = std.mem.findScalar(u8, rest, ']') orelse return error.InvalidAddress;
        host = rest[1..close];
        if (close + 1 < rest.len) {
            if (rest[close + 1] != ':') return error.InvalidAddress;
            port = try std.fmt.parseInt(u16, rest[close + 2 ..], 10);
        }
    } else if (std.mem.findScalar(u8, rest, ':')) |colon| {
        host = rest[0..colon];
        port = try std.fmt.parseInt(u16, rest[colon + 1 ..], 10);
    }
    if (host.len == 0) return error.InvalidAddress;
    return .{ .host = host, .port = port, .tls = tls };
}

/// Percent-encodes a query value (folder ids may contain arbitrary characters).
pub fn urlEncode(arena: Allocator, input: []const u8) ![]const u8 {
    const hex = "0123456789ABCDEF";
    var out: std.ArrayList(u8) = .empty;
    for (input) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try out.append(arena, c);
        } else {
            try out.append(arena, '%');
            try out.append(arena, hex[c >> 4]);
            try out.append(arena, hex[c & 0x0f]);
        }
    }
    return out.toOwnedSlice(arena);
}

/// Extracts the common name from the first certificate in a PEM buffer.
/// The returned slice lives in `arena`.
pub fn certCommonName(arena: Allocator, pem: []const u8) ![]const u8 {
    const begin_marker = "-----BEGIN CERTIFICATE-----";
    const end_marker = "-----END CERTIFICATE-----";
    const b = std.mem.findPos(u8, pem, 0, begin_marker) orelse return error.InvalidCert;
    const body_start = b + begin_marker.len;
    const e = std.mem.findPos(u8, pem, body_start, end_marker) orelse return error.InvalidCert;

    var clean: std.ArrayList(u8) = .empty;
    for (pem[body_start..e]) |c| {
        if (!std.ascii.isWhitespace(c)) try clean.append(arena, c);
    }
    const der_len = try std.base64.standard.Decoder.calcSizeForSlice(clean.items);
    const der = try arena.alloc(u8, der_len);
    try std.base64.standard.Decoder.decode(der, clean.items);
    const parsed = try std.crypto.Certificate.parse(.{ .buffer = der, .index = 0 });
    const cn = parsed.commonName();
    if (cn.len == 0) return error.InvalidCert;
    return cn;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn expectUrl(expected_host: []const u8, expected_port: u16, expected_tls: bool, base_url: []const u8) !void {
    const parts = try parseBaseUrl(base_url);
    try testing.expectEqualStrings(expected_host, parts.host);
    try testing.expectEqual(expected_port, parts.port);
    try testing.expectEqual(expected_tls, parts.tls);
}

test "parseBaseUrl" {
    try expectUrl("127.0.0.1", 8384, false, "http://127.0.0.1:8384");
    try expectUrl("syncthing.lan", 443, true, "https://syncthing.lan");
    try expectUrl("example.com", 9000, true, "https://example.com:9000/api");
    try expectUrl("::1", 8384, false, "http://[::1]:8384");
    try testing.expectError(error.InvalidAddress, parseBaseUrl("127.0.0.1:8384"));
    try testing.expectError(error.InvalidAddress, parseBaseUrl("ftp://example.com"));
}

test "urlEncode escapes query characters" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("DOCUMENTS", try urlEncode(arena, "DOCUMENTS"));
    try testing.expectEqualStrings("a%20b%2Fc%26d", try urlEncode(arena, "a b/c&d"));
    try testing.expectEqualStrings("A-Z_a.z~0", try urlEncode(arena, "A-Z_a.z~0"));
}

test "certCommonName parses a PEM certificate" {
    // Self-signed test certificate generated for this test (CN=testhost).
    const pem =
        \\-----BEGIN CERTIFICATE-----
        \\MIIBejCCASGgAwIBAgIUKzDEDAweGlfPvGIqwAoKoJoWitQwCgYIKoZIzj0EAwIw
        \\EzERMA8GA1UEAwwIdGVzdGhvc3QwHhcNMjYxMjE5MTAyMDM3WhcNMzYxMjE2MTAy
        \\MDM3WjATMREwDwYDVQQDDAh0ZXN0aG9zdDBZMBMGByqGSM49AgEGCCqGSM49AwEH
        \\A0IABIPI+uUUcim6zuBneKZteXXRc8SdaKdqRCoHTI6M1IMCGKeLr3JUITeBIOBZ
        \\0oSASkcDhpovy7XZuSuVquWAo16jUzBRMB0GA1UdDgQWBBT/ILerUxBpI5swMJJE
        \\sA6Pnwn7djAfBgNVHSMEGDAWgBT/ILerUxBpI5swMJJEsA6Pnwn7djAPBgNVHRMB
        \\Af8EBTADAQH/MAoGCCqGSM49BAMCA0cAMEQCIBge0WoWmjTqh/hSDP1L+S1tQfK2
        \\MPnn5UhpdbohxkznAiA0Q0ICYup4r3+esEFxPux1pi8IUX7QZOBtEiNq11/i+Q==
        \\-----END CERTIFICATE-----
    ;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("testhost", try certCommonName(arena, pem));
    try testing.expectError(error.InvalidCert, certCommonName(arena, "not a pem"));
}
