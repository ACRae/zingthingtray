//! Procedural tray icon rendering. No image assets and no decoder: shapes are
//! rasterized with anti-aliased signed-distance coverage.
//!
//! Pixel format is ARGB32 in network byte order (A, R, G, B) with premultiplied
//! color channels, matching what cairo expects for CAIRO_FORMAT_ARGB32 used by
//! swaybar's tray.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const State = enum {
    ok,
    syncing,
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
        .@"error" => .{ .r = 0xfa, .g = 0x52, .b = 0x52 }, // red
        .offline => .{ .r = 0x86, .g = 0x8e, .b = 0x96 }, // gray
    };
}

/// Renders an anti-aliased filled disc into a square pixmap. The slice is
/// allocated from `gpa`; the caller owns it.
pub fn renderCircle(gpa: Allocator, size: i32, color: Rgba) !Pixmap {
    if (size <= 0 or size > 4096) return error.InvalidSize;
    const n: usize = @intCast(size);
    const bytes = try gpa.alloc(u8, n * n * 4);
    errdefer gpa.free(bytes);

    const fsize: f64 = @floatFromInt(size);
    const center = fsize / 2.0;
    const radius = fsize * 0.42;

    for (0..n) |y| {
        for (0..n) |x| {
            const px: f64 = @as(f64, @floatFromInt(x)) + 0.5;
            const py: f64 = @as(f64, @floatFromInt(y)) + 0.5;
            const dx = px - center;
            const dy = py - center;
            const dist = @sqrt(dx * dx + dy * dy);
            var cov = radius + 0.5 - dist;
            if (cov < 0.0) cov = 0.0;
            if (cov > 1.0) cov = 1.0;

            const alpha: u32 = @round(cov * 255.0);
            const r = (@as(u32, color.r) * alpha) / 255;
            const g = (@as(u32, color.g) * alpha) / 255;
            const b = (@as(u32, color.b) * alpha) / 255;

            const idx = (y * n + x) * 4;
            bytes[idx] = @intCast(alpha);
            bytes[idx + 1] = @intCast(r);
            bytes[idx + 2] = @intCast(g);
            bytes[idx + 3] = @intCast(b);
        }
    }
    return .{ .width = size, .height = size, .argb = bytes };
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

test "renderCircle produces premultiplied ARGB32 disc" {
    const gpa = testing.allocator;
    const color: Rgba = .{ .r = 0x40, .g = 0xc0, .b = 0x57 };
    const pix = try renderCircle(gpa, 16, color);
    defer gpa.free(pix.argb);

    try testing.expectEqual(@as(i32, 16), pix.width);
    try testing.expectEqual(@as(i32, 16), pix.height);
    try testing.expectEqual(@as(usize, 16 * 16 * 4), pix.argb.len);

    // Corner is outside the disc: fully transparent.
    try testing.expectEqual(@as(u8, 0), pix.argb[0]);
    try testing.expectEqual(@as(u8, 0), pix.argb[1]);

    // Center pixel is opaque and equals the color (premultiplied by 255).
    const center_idx = (8 * 16 + 8) * 4;
    try testing.expectEqual(@as(u8, 255), pix.argb[center_idx]);
    try testing.expectEqual(color.r, pix.argb[center_idx + 1]);
    try testing.expectEqual(color.g, pix.argb[center_idx + 2]);
    try testing.expectEqual(color.b, pix.argb[center_idx + 3]);
}

test "renderCircle anti-aliases the edge" {
    const gpa = testing.allocator;
    const pix = try renderCircle(gpa, 32, colorForState(.ok));
    defer gpa.free(pix.argb);

    var saw_partial = false;
    for (0..pix.argb.len / 4) |i| {
        const alpha = pix.argb[i * 4];
        if (alpha > 0 and alpha < 255) {
            saw_partial = true;
            // Premultiplied channels never exceed alpha.
            try testing.expect(pix.argb[i * 4 + 1] <= alpha);
            try testing.expect(pix.argb[i * 4 + 2] <= alpha);
            try testing.expect(pix.argb[i * 4 + 3] <= alpha);
            break;
        }
    }
    try testing.expect(saw_partial);
}

test "state colors are distinct" {
    const states = [_]State{ .ok, .syncing, .@"error", .offline };
    for (states, 0..) |a, i| {
        for (states[i + 1 ..]) |b| {
            const ca = colorForState(a);
            const cb = colorForState(b);
            const same = ca.r == cb.r and ca.g == cb.g and ca.b == cb.b;
            try testing.expect(!same);
        }
    }
}

test "renderCircle rejects invalid sizes" {
    const gpa = testing.allocator;
    try testing.expectError(error.InvalidSize, renderCircle(gpa, 0, colorForState(.ok)));
    try testing.expectError(error.InvalidSize, renderCircle(gpa, -4, colorForState(.ok)));
}
