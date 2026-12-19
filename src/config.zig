//! Configuration: command-line flags, environment variables and discovery
//! from Syncthing's config.xml.
//!
//! Precedence: flags > environment > discovered values > defaults.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const default_address = "http://127.0.0.1:8384";
pub const default_timeout_s: u32 = 60;

pub const Config = struct {
    /// REST base URL without trailing slash, e.g. "http://127.0.0.1:8384".
    base_url: []const u8 = default_address,
    /// Syncthing API key; empty if none was found (Syncthing will reject calls).
    api_key: []const u8 = "",
    /// PEM certificate to trust for https base URLs (Syncthing's https-cert.pem).
    cert_path: ?[]const u8 = null,
    /// config.xml that was used, if any.
    config_path: ?[]const u8 = null,
    /// Long-poll timeout for /rest/events, seconds.
    event_timeout_s: u32 = default_timeout_s,
    /// Minimum severity that is logged.
    log_level: std.log.Level = .warn,
};

pub const Error = error{
    UnknownArgument,
    MissingValue,
    InvalidTimeout,
    InvalidLogLevel,
    MissingApiKey,
};

const Overrides = struct {
    config_path: ?[]const u8 = null,
    address: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    timeout_s: ?u32 = null,
    log_level: ?std.log.Level = null,
};

/// Loads the configuration from flags, environment and Syncthing's config.xml.
/// Returned strings are allocated in `arena`.
pub fn load(io: Io, arena: Allocator, env: *const std.process.Environ.Map, argv: []const [:0]const u8) !Config {
    var ov: Overrides = .{};
    var i: usize = 1; // skip program name
    while (i < argv.len) : (i += 1) {
        const arg: []const u8 = argv[i];
        if (std.mem.eql(u8, arg, "--config")) {
            i += 1;
            if (i >= argv.len) return error.MissingValue;
            ov.config_path = argv[i];
        } else if (std.mem.cutPrefix(u8, arg, "--config=")) |v| {
            ov.config_path = v;
        } else if (std.mem.eql(u8, arg, "--address")) {
            i += 1;
            if (i >= argv.len) return error.MissingValue;
            ov.address = argv[i];
        } else if (std.mem.cutPrefix(u8, arg, "--address=")) |v| {
            ov.address = v;
        } else if (std.mem.eql(u8, arg, "--api-key")) {
            i += 1;
            if (i >= argv.len) return error.MissingValue;
            ov.api_key = argv[i];
        } else if (std.mem.cutPrefix(u8, arg, "--api-key=")) |v| {
            ov.api_key = v;
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            i += 1;
            if (i >= argv.len) return error.MissingValue;
            ov.timeout_s = try parseTimeout(argv[i]);
        } else if (std.mem.cutPrefix(u8, arg, "--timeout=")) |v| {
            ov.timeout_s = try parseTimeout(v);
        } else if (std.mem.eql(u8, arg, "--log-level")) {
            i += 1;
            if (i >= argv.len) return error.MissingValue;
            ov.log_level = try parseLogLevel(argv[i]);
        } else if (std.mem.cutPrefix(u8, arg, "--log-level=")) |v| {
            ov.log_level = try parseLogLevel(v);
        } else {
            return error.UnknownArgument;
        }
    }

    var timeout_s: u32 = default_timeout_s;
    if (env.get("ZINGTHINGTRAY_TIMEOUT")) |s| timeout_s = try parseTimeout(s);
    if (ov.timeout_s) |t| timeout_s = t;

    const log_level = ov.log_level orelse
        (if (env.get("ZINGTHINGTRAY_LOG")) |s| try parseLogLevel(s) else std.log.Level.warn);

    const config_override = ov.config_path orelse env.get("ZINGTHINGTRAY_CONFIG");

    var xml: ?[]const u8 = null;
    var config_path: ?[]const u8 = null;
    if (config_override) |p| {
        xml = try readFile(io, arena, p) orelse return error.FileNotFound;
        config_path = p;
    } else if (env.get("SYNCTHING_HOME")) |home| {
        const p = try arena.print("{s}/config.xml", .{home});
        if (try readFile(io, arena, p)) |content| {
            xml = content;
            config_path = p;
        }
    }
    if (xml == null) {
        if (env.get("HOME")) |home| {
            const candidates = [_][]const u8{
                try arena.print("{s}/.config/syncthing/config.xml", .{home}),
                try arena.print("{s}/.local/state/syncthing/config.xml", .{home}),
            };
            for (candidates) |p| {
                if (try readFile(io, arena, p)) |content| {
                    xml = content;
                    config_path = p;
                    break;
                }
            }
        }
    }

    var gui: GuiConfig = .{};
    if (xml) |content| gui = parseGuiConfig(content);

    const raw_address = ov.address orelse env.get("ZINGTHINGTRAY_ADDRESS") orelse
        gui.address orelse "127.0.0.1:8384";
    const base_url = try normalizeAddress(arena, raw_address, gui.tls);
    const uses_tls = std.mem.startsWith(u8, base_url, "https://");

    var cert_path: ?[]const u8 = null;
    if (uses_tls) {
        if (config_path) |p| cert_path = try arena.print("{s}/https-cert.pem", .{dirName(p)});
    }

    const api_key = ov.api_key orelse env.get("ZINGTHINGTRAY_API_KEY") orelse
        gui.api_key orelse "";

    return .{
        .base_url = base_url,
        .api_key = api_key,
        .cert_path = cert_path,
        .config_path = config_path,
        .event_timeout_s = timeout_s,
        .log_level = log_level,
    };
}

fn parseTimeout(s: []const u8) !u32 {
    const t = std.fmt.parseInt(u32, std.mem.trim(u8, s, " \t"), 10) catch return error.InvalidTimeout;
    if (t == 0 or t > 3600) return error.InvalidTimeout;
    return t;
}

fn parseLogLevel(s: []const u8) !std.log.Level {
    const v = std.mem.trim(u8, s, " \t");
    if (std.mem.eql(u8, v, "err") or std.mem.eql(u8, v, "error")) return .err;
    if (std.mem.eql(u8, v, "warn") or std.mem.eql(u8, v, "warning")) return .warn;
    if (std.mem.eql(u8, v, "info")) return .info;
    if (std.mem.eql(u8, v, "debug")) return .debug;
    return error.InvalidLogLevel;
}

fn readFile(io: Io, arena: Allocator, path: []const u8) !?[]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(8 * 1024 * 1024)) catch return null;
}

pub const GuiConfig = struct {
    address: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    tls: bool = false,
};

/// Minimal scan of Syncthing's config.xml: finds the `<gui ...>` element and
/// extracts its `tls` attribute and `<address>` / `<apikey>` children.
/// Unknown/malformed content is ignored rather than rejected.
pub fn parseGuiConfig(xml: []const u8) GuiConfig {
    var out: GuiConfig = .{};
    const open = std.mem.findPos(u8, xml, 0, "<gui") orelse return out;
    const open_end = std.mem.findScalarPos(u8, xml, open, '>') orelse return out;
    const open_tag = xml[open .. open_end + 1];
    const close = std.mem.findPos(u8, xml, open_end + 1, "</gui>") orelse return out;
    const block = xml[open_end + 1 .. close];

    out.tls = boolAttribute(open_tag, "tls") orelse
        (if (extractTag(block, "tls")) |v| std.mem.eql(u8, v, "true") else false);
    out.address = extractTag(block, "address");
    out.api_key = extractTag(block, "apikey");
    return out;
}

/// Extracts the trimmed contents of `<name>...</name>` from `block`.
pub fn extractTag(block: []const u8, name: []const u8) ?[]const u8 {
    var open_buf: [64]u8 = undefined;
    var close_buf: [64]u8 = undefined;
    if (name.len + 2 > open_buf.len or name.len + 3 > close_buf.len) return null;
    const open = std.mem.print(&open_buf, "<{s}>", .{name}) catch return null;
    const close = std.mem.print(&close_buf, "</{s}>", .{name}) catch return null;
    const s = std.mem.findPos(u8, block, 0, open) orelse return null;
    const content_start = s + open.len;
    const e = std.mem.findPos(u8, block, content_start, close) orelse return null;
    return std.mem.trim(u8, block[content_start..e], " \t\r\n");
}

fn boolAttribute(tag: []const u8, name: []const u8) ?bool {
    var i: usize = 0;
    while (std.mem.findPos(u8, tag, i, name)) |pos| {
        i = pos + name.len;
        if (pos == 0 or !std.ascii.isWhitespace(tag[pos - 1])) continue;
        if (i >= tag.len or tag[i] != '=') continue;
        if (i + 1 >= tag.len) return null;
        const quote = tag[i + 1];
        if (quote != '"' and quote != '\'') continue;
        const val_start = i + 2;
        const val_end = std.mem.findScalarPos(u8, tag, val_start, quote) orelse return null;
        const val = tag[val_start..val_end];
        return std.mem.eql(u8, val, "true") or std.mem.eql(u8, val, "1");
    }
    return null;
}

/// Normalizes a Syncthing GUI address into a base URL with scheme and without
/// trailing slash. A wildcard bind address (0.0.0.0, [::]) becomes 127.0.0.1.
pub fn normalizeAddress(arena: Allocator, raw_in: []const u8, tls: bool) ![]const u8 {
    var raw = std.mem.trim(u8, raw_in, " \t\r\n");
    while (raw.len > 0 and raw[raw.len - 1] == '/') raw = raw[0 .. raw.len - 1];

    var with_scheme: []const u8 = raw;
    var is_tls = tls;
    if (std.mem.startsWith(u8, raw, "http://")) {
        is_tls = false;
    } else if (std.mem.startsWith(u8, raw, "https://")) {
        is_tls = true;
    } else {
        with_scheme = try arena.print("{s}://{s}", .{ if (is_tls) "https" else "http", raw });
    }

    const scheme_len: usize = if (std.mem.startsWith(u8, with_scheme, "https://")) "https://".len else "http://".len;
    const rest = with_scheme[scheme_len..];
    if (std.mem.startsWith(u8, rest, "0.0.0.0:")) {
        return try arena.print("{s}127.0.0.1:{s}", .{ with_scheme[0..scheme_len], rest["0.0.0.0:".len..] });
    }
    if (std.mem.startsWith(u8, rest, "[::]:")) {
        return try arena.print("{s}127.0.0.1:{s}", .{ with_scheme[0..scheme_len], rest["[::]:".len..] });
    }
    return with_scheme;
}

fn dirName(path: []const u8) []const u8 {
    if (std.mem.findScalarLast(u8, path, '/')) |i| {
        if (i == 0) return "/";
        return path[0..i];
    }
    return ".";
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

test "parseGuiConfig extracts gui values" {
    const xml =
        \\<?xml version="1.0"?>
        \\<configuration version="52">
        \\  <gui enabled="true" tls="true" sendBasicAuthPrompt="false">
        \\    <address>0.0.0.0:8384</address>
        \\    <apikey>secret123</apikey>
        \\    <theme>dark</theme>
        \\  </gui>
        \\  <folder id="A"></folder>
        \\</configuration>
    ;
    const gui = parseGuiConfig(xml);
    try testing.expectEqual(true, gui.tls);
    try testing.expectEqualStrings("0.0.0.0:8384", gui.address.?);
    try testing.expectEqualStrings("secret123", gui.api_key.?);
}

test "parseGuiConfig defaults and missing gui" {
    const gui = parseGuiConfig("<configuration></configuration>");
    try testing.expectEqual(false, gui.tls);
    try testing.expect(gui.address == null);
    try testing.expect(gui.api_key == null);

    const xml = "<gui tls='false'><address>127.0.0.1:8385</address></gui>";
    const gui2 = parseGuiConfig(xml);
    try testing.expectEqual(false, gui2.tls);
    try testing.expectEqualStrings("127.0.0.1:8385", gui2.address.?);
    try testing.expect(gui2.api_key == null);
}

test "normalizeAddress adds scheme, strips slash, maps wildcard" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("http://127.0.0.1:8384", try normalizeAddress(arena, "127.0.0.1:8384", false));
    try testing.expectEqualStrings("https://127.0.0.1:8384", try normalizeAddress(arena, "127.0.0.1:8384/", true));
    try testing.expectEqualStrings("http://127.0.0.1:8384", try normalizeAddress(arena, "0.0.0.0:8384", false));
    try testing.expectEqualStrings("http://127.0.0.1:8384", try normalizeAddress(arena, "[::]:8384", false));
    try testing.expectEqualStrings("https://example.com:8384", try normalizeAddress(arena, "https://example.com:8384/", false));
    try testing.expectEqualStrings("http://example.com", try normalizeAddress(arena, "http://example.com/", true));
}

test "load uses flags, env and config file with correct precedence" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Write a temporary config.xml with a placeholder path.
    const pid = std.os.linux.getpid();
    const tmp_dir = try arena.print("/tmp/zingthingtray-cfg-{d}", .{pid});
    try std.Io.Dir.cwd().createDir(io, tmp_dir, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    const cfg_path = try arena.print("{s}/config.xml", .{tmp_dir});
    const xml =
        \\<configuration><gui tls="true"><address>0.0.0.0:8384</address><apikey>fromxml</apikey></gui></configuration>
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = xml });

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();

    // Flags only (config path given explicitly).
    {
        const cfg_z = try arena.dupeSentinel(u8, cfg_path, 0);
        const argv = [_][:0]const u8{ "zingthingtray", "--config", cfg_z };
        const cfg = try load(io, arena, &env_map, &argv);
        try testing.expectEqualStrings("https://127.0.0.1:8384", cfg.base_url);
        try testing.expectEqualStrings("fromxml", cfg.api_key);
        try testing.expectEqualStrings(cfg_path, cfg.config_path.?);
        const expected_cert = try arena.print("{s}/https-cert.pem", .{tmp_dir});
        try testing.expectEqualStrings(expected_cert, cfg.cert_path.?);
        try testing.expectEqual(@as(u32, 60), cfg.event_timeout_s);
    }

    // Environment overrides config file; flags override environment.
    try env_map.put("ZINGTHINGTRAY_CONFIG", cfg_path);
    try env_map.put("ZINGTHINGTRAY_ADDRESS", "http://10.0.0.5:9000");
    try env_map.put("ZINGTHINGTRAY_API_KEY", "fromenv");
    try env_map.put("ZINGTHINGTRAY_TIMEOUT", "12");
    try env_map.put("ZINGTHINGTRAY_LOG", "info");
    {
        const argv = [_][:0]const u8{"zingthingtray"};
        const cfg = try load(io, arena, &env_map, &argv);
        try testing.expectEqualStrings("http://10.0.0.5:9000", cfg.base_url);
        try testing.expectEqualStrings("fromenv", cfg.api_key);
        try testing.expectEqual(@as(u32, 12), cfg.event_timeout_s);
        try testing.expectEqual(std.log.Level.info, cfg.log_level);
        try testing.expect(cfg.cert_path == null); // http
    }
    {
        const argv = [_][:0]const u8{ "zingthingtray", "--address=http://127.0.0.1:7777", "--api-key", "fromflag", "--timeout=5", "--log-level", "debug" };
        const cfg = try load(io, arena, &env_map, &argv);
        try testing.expectEqualStrings("http://127.0.0.1:7777", cfg.base_url);
        try testing.expectEqualStrings("fromflag", cfg.api_key);
        try testing.expectEqual(@as(u32, 5), cfg.event_timeout_s);
        try testing.expectEqual(std.log.Level.debug, cfg.log_level);
    }
}

test "load rejects bad arguments and timeouts" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();

    const argv_unknown = [_][:0]const u8{ "zingthingtray", "--nope" };
    try testing.expectError(error.UnknownArgument, load(io, arena, &env_map, &argv_unknown));

    const argv_missing = [_][:0]const u8{ "zingthingtray", "--config" };
    try testing.expectError(error.MissingValue, load(io, arena, &env_map, &argv_missing));

    const argv_timeout = [_][:0]const u8{ "zingthingtray", "--timeout", "abc" };
    try testing.expectError(error.InvalidTimeout, load(io, arena, &env_map, &argv_timeout));

    const argv_big = [_][:0]const u8{ "zingthingtray", "--timeout", "99999" };
    try testing.expectError(error.InvalidTimeout, load(io, arena, &env_map, &argv_big));

    const argv_log = [_][:0]const u8{ "zingthingtray", "--log-level", "verbose" };
    try testing.expectError(error.InvalidLogLevel, load(io, arena, &env_map, &argv_log));

    const argv_log_missing = [_][:0]const u8{ "zingthingtray", "--log-level" };
    try testing.expectError(error.MissingValue, load(io, arena, &env_map, &argv_log_missing));

    // Default log level is warn.
    {
        const argv = [_][:0]const u8{"zingthingtray"};
        const cfg = try load(io, arena, &env_map, &argv);
        try testing.expectEqual(std.log.Level.warn, cfg.log_level);
    }
}
