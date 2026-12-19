//! Procedural tray icon rendering. No image assets and no decoder: shapes are
//! rasterized with anti-aliased signed-distance coverage.
//!
//! The mark follows the Syncthing logo's structure (a disc with an inner ring,
//! four nodes and three spokes) but is drawn from scratch in code; state is
//! shown by the disc color and an emblem bubble (spinner while syncing,
//! exclamation on error). The Syncthing logo itself is MPL-2.0 and
//! syncthingtray's icons are GPL-2.0, so neither is copied.
//!
//! Pixel format is ARGB32 in network byte order (A, R, G, B) with premultiplied
//! color channels, matching what cairo expects for CAIRO_FORMAT_ARGB32 used by
//! swaybar's tray.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const State = enum {
    ok,
    syncing,
    /// At least one folder has issues (out of sync or reporting an error).
    issues,
    /// Syncthing's REST API is reachable but reports a Syncthing-level error.
    @"error",
    offline,
};

pub const Rgba = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,
};

/// Pixmap sizes offered in IconPixmap; the tray host picks the closest to its
/// bar height.
pub const sizes = [_]i32{ 16, 22, 24, 32, 48, 64 };

/// Number of spinner frames per revolution (each step turns 30 degrees).
pub const sync_frame_count: u32 = 12;

pub const Pixmap = struct {
    width: i32,
    height: i32,
    /// width * height * 4 bytes, ARGB32 network byte order, premultiplied.
    argb: []u8,
};

pub fn colorForState(state: State) Rgba {
    return switch (state) {
        .ok => .{ .r = 0x40, .g = 0xc0, .b = 0x57 }, // green
        .syncing => .{ .r = 0x33, .g = 0x9a, .b = 0xf0 }, // blue
        .issues => .{ .r = 0xf5, .g = 0xc2, .b = 0x3a }, // yellow
        .@"error" => .{ .r = 0xfa, .g = 0x52, .b = 0x52 }, // red
        .offline => .{ .r = 0x86, .g = 0x8e, .b = 0x96 }, // gray
    };
}

const ColorF = struct {
    r: f64,
    g: f64,
    b: f64,
};

const Vec2 = struct {
    x: f64,
    y: f64,
};

fn clamp01(x: f64) f64 {
    if (x < 0.0) return 0.0;
    if (x > 1.0) return 1.0;
    return x;
}

/// Coverage of a shape given its signed distance in pixels (negative inside).
fn coverage(sd: f64) f64 {
    return clamp01(0.5 - sd);
}

fn norm(rgba: Rgba) ColorF {
    return .{
        .r = @as(f64, @floatFromInt(rgba.r)) / 255.0,
        .g = @as(f64, @floatFromInt(rgba.g)) / 255.0,
        .b = @as(f64, @floatFromInt(rgba.b)) / 255.0,
    };
}

fn mix(a: ColorF, b: ColorF, t: f64) ColorF {
    return .{
        .r = a.r + (b.r - a.r) * t,
        .g = a.g + (b.g - a.g) * t,
        .b = a.b + (b.b - a.b) * t,
    };
}

fn sdDisc(px: f64, py: f64, c: Vec2, radius: f64) f64 {
    const dx = px - c.x;
    const dy = py - c.y;
    return @sqrt(dx * dx + dy * dy) - radius;
}

fn sdRing(px: f64, py: f64, c: Vec2, radius: f64, half_width: f64) f64 {
    const dx = px - c.x;
    const dy = py - c.y;
    return @abs(@sqrt(dx * dx + dy * dy) - radius) - half_width;
}

/// Distance from (px,py) to the line segment a-b.
fn sdSegmentDist(px: f64, py: f64, a: Vec2, b: Vec2) f64 {
    const abx = b.x - a.x;
    const aby = b.y - a.y;
    const apx = px - a.x;
    const apy = py - a.y;
    const len2 = abx * abx + aby * aby;
    var t: f64 = 0.0;
    if (len2 > 0.0) t = clamp01((apx * abx + apy * aby) / len2);
    const cx = a.x + abx * t;
    const cy = a.y + aby * t;
    const dx = px - cx;
    const dy = py - cy;
    return @sqrt(dx * dx + dy * dy);
}

fn sdCapsule(px: f64, py: f64, a: Vec2, b: Vec2, half_width: f64) f64 {
    return sdSegmentDist(px, py, a, b) - half_width;
}

/// Rounded arc of radius `radius`, starting at `start` angle and sweeping
/// `span` radians clockwise (screen coordinates: +y is down).
fn sdArc(px: f64, py: f64, c: Vec2, radius: f64, half_width: f64, start: f64, span: f64) f64 {
    const dx = px - c.x;
    const dy = py - c.y;
    const dist = @sqrt(dx * dx + dy * dy);
    var angle = std.math.atan2(dy, dx) - start;
    const tau = 2.0 * std.math.pi;
    while (angle < 0.0) angle += tau;
    while (angle >= tau) angle -= tau;
    if (angle <= span) {
        return @abs(dist - radius) - half_width;
    }
    const a0 = start;
    const a1 = start + span;
    const p0: Vec2 = .{ .x = c.x + radius * @cos(a0), .y = c.y + radius * @sin(a0) };
    const p1: Vec2 = .{ .x = c.x + radius * @cos(a1), .y = c.y + radius * @sin(a1) };
    return @min(sdDisc(px, py, p0, half_width), sdDisc(px, py, p1, half_width));
}

const Accum = struct {
    r: f64 = 0.0,
    g: f64 = 0.0,
    b: f64 = 0.0,
    a: f64 = 0.0,

    /// Source-over compositing of a straight-alpha layer.
    fn over(self: *Accum, color: ColorF, alpha: f64) void {
        const k = 1.0 - alpha;
        self.r = color.r * alpha + self.r * k;
        self.g = color.g * alpha + self.g * k;
        self.b = color.b * alpha + self.b * k;
        self.a = alpha + self.a * k;
    }
};

const WHITE: ColorF = .{ .r = 1.0, .g = 1.0, .b = 1.0 };
const BUBBLE: ColorF = .{ .r = 0.07, .g = 0.07, .b = 0.09 };

/// Renders the Syncthing-style state icon into a square pixmap. `frame`
/// rotates the syncing spinner (ignored for other states). The slice is
/// allocated from `gpa`; the caller owns it.
pub fn renderIcon(gpa: Allocator, size: i32, state: State, frame: u32) !Pixmap {
    if (size <= 0 or size > 4096) return error.InvalidSize;
    const n: usize = @intCast(size);
    const bytes = try gpa.alloc(u8, n * n * 4);
    errdefer gpa.free(bytes);

    const s: f64 = @floatFromInt(size);
    const center: Vec2 = .{ .x = s / 2.0, .y = s / 2.0 };
    const disc_radius = 0.48 * s;
    const ring_radius = 0.372 * s;
    // Slightly bolder than the official mark so the ring, spokes and nodes
    // stay legible when swaybar scales the pixmap down to a ~13 px tray icon.
    const stroke_hw = 0.040 * s;
    const node_radius = 0.095 * s;

    // Node positions from the familiar four-node Syncthing mark, normalized
    // to the icon square.
    const node_center: Vec2 = .{ .x = 0.5750 * s, .y = 0.5486 * s };
    const node_left: Vec2 = .{ .x = 0.1414 * s, .y = 0.5886 * s };
    const node_tr: Vec2 = .{ .x = 0.8314 * s, .y = 0.3356 * s };
    const node_br: Vec2 = .{ .x = 0.7368 * s, .y = 0.7819 * s };

    const bubble_center: Vec2 = .{ .x = 0.735 * s, .y = 0.735 * s };
    const bubble_radius = 0.25 * s;

    const base = norm(colorForState(state));
    const top = mix(base, WHITE, 0.14);
    const bottom = mix(base, .{ .r = 0.0, .g = 0.0, .b = 0.0 }, 0.12);

    const has_bubble = state == .syncing or state == .issues or state == .@"error";
    const spinner_start = -std.math.pi / 2.0 +
        @as(f64, @floatFromInt(frame % sync_frame_count)) * (2.0 * std.math.pi / @as(f64, @floatFromInt(sync_frame_count)));
    const spinner_span = 4.0; // radians, ~229 degrees

    for (0..n) |y| {
        for (0..n) |x| {
            const px: f64 = @as(f64, @floatFromInt(x)) + 0.5;
            const py: f64 = @as(f64, @floatFromInt(y)) + 0.5;

            var acc: Accum = .{};

            // Disc background with a subtle vertical gradient.
            const disc_sd = sdDisc(px, py, center, disc_radius);
            const cb = coverage(disc_sd);
            if (cb > 0.0) {
                const t = clamp01((py - (center.y - disc_radius)) / (2.0 * disc_radius));
                acc.over(mix(top, bottom, t), cb);
            }

            // White Syncthing-style mark: ring, three spokes and four nodes.
            if (cb > 0.0) {
                var sd_logo = sdRing(px, py, center, ring_radius, stroke_hw);
                sd_logo = @min(sd_logo, sdCapsule(px, py, node_center, node_left, stroke_hw));
                sd_logo = @min(sd_logo, sdCapsule(px, py, node_center, node_tr, stroke_hw));
                sd_logo = @min(sd_logo, sdCapsule(px, py, node_center, node_br, stroke_hw));
                sd_logo = @min(sd_logo, sdDisc(px, py, node_center, node_radius));
                sd_logo = @min(sd_logo, sdDisc(px, py, node_left, node_radius));
                sd_logo = @min(sd_logo, sdDisc(px, py, node_tr, node_radius));
                sd_logo = @min(sd_logo, sdDisc(px, py, node_br, node_radius));
                const cw = coverage(sd_logo);
                if (cw > 0.0) acc.over(WHITE, cw);
            }

            if (has_bubble) {
                const cbul = coverage(sdDisc(px, py, bubble_center, bubble_radius));
                if (cbul > 0.0) {
                    acc.over(BUBBLE, cbul);
                    const glyph_sd: f64 = if (state == .syncing)
                        sdArc(px, py, bubble_center, 0.115 * s, 0.045 * s, spinner_start, spinner_span)
                    else
                        @min(
                            sdCapsule(
                                px,
                                py,
                                .{ .x = bubble_center.x, .y = bubble_center.y - 0.115 * s },
                                .{ .x = bubble_center.x, .y = bubble_center.y + 0.015 * s },
                                0.040 * s,
                            ),
                            sdDisc(
                                px,
                                py,
                                .{ .x = bubble_center.x, .y = bubble_center.y + 0.10 * s },
                                0.045 * s,
                            ),
                        );
                    const cg = coverage(glyph_sd) * cbul;
                    if (cg > 0.0) acc.over(WHITE, cg);
                }
            }

            const a8: u8 = @round(clamp01(acc.a) * 255.0);
            const r8: u8 = @round(clamp01(acc.r) * 255.0);
            const g8: u8 = @round(clamp01(acc.g) * 255.0);
            const b8: u8 = @round(clamp01(acc.b) * 255.0);

            const idx = (y * n + x) * 4;
            bytes[idx] = a8;
            bytes[idx + 1] = @min(r8, a8);
            bytes[idx + 2] = @min(g8, a8);
            bytes[idx + 3] = @min(b8, a8);
        }
    }
    return .{ .width = size, .height = size, .argb = bytes };
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn pixel(pix: Pixmap, x: usize, y: usize) [4]u8 {
    const idx = (y * @as(usize, @intCast(pix.width)) + x) * 4;
    return .{ pix.argb[idx], pix.argb[idx + 1], pix.argb[idx + 2], pix.argb[idx + 3] };
}

test "renderIcon draws disc, ring mark and nodes" {
    const gpa = testing.allocator;
    const pix = try renderIcon(gpa, 32, .ok, 0);
    defer gpa.free(pix.argb);

    try testing.expectEqual(@as(i32, 32), pix.width);
    try testing.expectEqual(@as(i32, 32), pix.height);
    try testing.expectEqual(@as(usize, 32 * 32 * 4), pix.argb.len);

    // Corner is outside the disc: fully transparent.
    const corner = pixel(pix, 0, 0);
    try testing.expectEqual(@as(u8, 0), corner[0]);

    // Center node is white and opaque.
    const center = pixel(pix, 18, 18);
    try testing.expectEqual(@as(u8, 255), center[0]);
    try testing.expect(center[1] > 240 and center[2] > 240 and center[3] > 240);

    // A point inside the disc but away from the mark shows the green disc
    // color (slightly lightened toward the top).
    const bg = pixel(pix, 5, 6);
    try testing.expectEqual(@as(u8, 255), bg[0]);
    try testing.expect(bg[2] > bg[1] and bg[2] > bg[3]); // g > r and g > b
}

test "renderIcon anti-aliases edges and stays premultiplied" {
    const gpa = testing.allocator;
    const pix = try renderIcon(gpa, 32, .ok, 0);
    defer gpa.free(pix.argb);

    var saw_partial = false;
    var i: usize = 0;
    while (i < pix.argb.len) : (i += 4) {
        const a = pix.argb[i];
        if (a > 0 and a < 255) saw_partial = true;
        try testing.expect(pix.argb[i + 1] <= a);
        try testing.expect(pix.argb[i + 2] <= a);
        try testing.expect(pix.argb[i + 3] <= a);
    }
    try testing.expect(saw_partial);
}

test "syncing spinner rotates with the frame" {
    const gpa = testing.allocator;
    const f0 = try renderIcon(gpa, 32, .syncing, 0);
    defer gpa.free(f0.argb);
    const f3 = try renderIcon(gpa, 32, .syncing, 3);
    defer gpa.free(f3.argb);
    try testing.expect(!std.mem.eql(u8, f0.argb, f3.argb));

    // Same frame is deterministic.
    const f0b = try renderIcon(gpa, 32, .syncing, 0);
    defer gpa.free(f0b.argb);
    try testing.expectEqualSlices(u8, f0.argb, f0b.argb);
}

test "error and ok icons differ" {
    const gpa = testing.allocator;
    const ok = try renderIcon(gpa, 24, .ok, 0);
    defer gpa.free(ok.argb);
    const err = try renderIcon(gpa, 24, .@"error", 0);
    defer gpa.free(err.argb);
    try testing.expect(!std.mem.eql(u8, ok.argb, err.argb));
}

test "state colors are distinct" {
    const states = [_]State{ .ok, .syncing, .issues, .@"error", .offline };
    for (states, 0..) |a, i| {
        for (states[i + 1 ..]) |b| {
            const ca = colorForState(a);
            const cb = colorForState(b);
            const same = ca.r == cb.r and ca.g == cb.g and ca.b == cb.b;
            try testing.expect(!same);
        }
    }
}

test "renderIcon rejects invalid sizes" {
    const gpa = testing.allocator;
    try testing.expectError(error.InvalidSize, renderIcon(gpa, 0, .ok, 0));
    try testing.expectError(error.InvalidSize, renderIcon(gpa, -4, .ok, 0));
}

test "issues and error draw the exclamation bubble at the spinner position" {
    const gpa = testing.allocator;
    const size: i32 = 32;
    const ok = try renderIcon(gpa, size, .ok, 0);
    defer gpa.free(ok.argb);
    const issues = try renderIcon(gpa, size, .issues, 0);
    defer gpa.free(issues.argb);
    const err = try renderIcon(gpa, size, .@"error", 0);
    defer gpa.free(err.argb);
    const sync = try renderIcon(gpa, size, .syncing, 0);
    defer gpa.free(sync.argb);

    // Bubble centre is (0.735, 0.735); a point inside the bubble but away
    // from the exclamation bar is the dark bubble background for both
    // issues and error, and not dark in the ok icon.
    const bx: usize = 18;
    const by: usize = 18;
    const ok_px = pixel(ok, bx, by);
    const issues_px = pixel(issues, bx, by);
    const err_px = pixel(err, bx, by);
    const sync_px = pixel(sync, bx, by);

    try testing.expect(issues_px[0] == 255 and issues_px[1] < 60 and issues_px[2] < 60 and issues_px[3] < 60);
    try testing.expect(err_px[0] == 255 and err_px[1] < 60 and err_px[2] < 60 and err_px[3] < 60);
    // Spinner bubble is dark at the same spot too.
    try testing.expect(sync_px[0] == 255 and sync_px[1] < 60 and sync_px[2] < 60 and sync_px[3] < 60);
    // The ok icon has the white node from the Syncthing mark there instead.
    try testing.expect(ok_px[1] > 150 or ok_px[2] > 80);

    // Issue and error icons differ only by the disc color (yellow vs red).
    try testing.expect(!std.mem.eql(u8, issues.argb, err.argb));
    const issues_center = pixel(issues, 16, 8);
    const err_center = pixel(err, 16, 8);
    try testing.expect(issues_center[1] > issues_center[3]); // yellow: g > b
    try testing.expect(err_center[1] > err_center[2] + 100); // red: r > g
}
