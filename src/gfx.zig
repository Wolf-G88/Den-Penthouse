//! Software drawing: anti-aliased shapes and icons into a 0x00RRGGBB buffer.
const std = @import("std");
const text_mod = @import("text.zig");

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub fn has(r: Rect, px: i32, py: i32) bool {
        return px >= r.x and py >= r.y and px < r.x + r.w and py < r.y + r.h;
    }
    pub fn cut(a: Rect, b: Rect) Rect {
        const x = @max(a.x, b.x);
        const y = @max(a.y, b.y);
        return .{ .x = x, .y = y, .w = @max(0, @min(a.x + a.w, b.x + b.w) - x), .h = @max(0, @min(a.y + a.h, b.y + b.h) - y) };
    }
    pub fn inset(r: Rect, d: i32) Rect {
        return .{ .x = r.x + d, .y = r.y + d, .w = r.w - 2 * d, .h = r.h - 2 * d };
    }
};

fn f(v: anytype) f32 {
    return @floatFromInt(v);
}

pub fn mix(a: u32, b: u32, t: u32) u32 {
    // t in 0..256
    const rb = ((a & 0xff00ff) * (256 - t) + (b & 0xff00ff) * t) >> 8;
    const g = ((a & 0x00ff00) * (256 - t) + (b & 0x00ff00) * t) >> 8;
    return (rb & 0xff00ff) | (g & 0x00ff00);
}

pub const Canvas = struct {
    px: []u32,
    w: i32,
    h: i32,
    clip: Rect,

    pub fn init(px: []u32, w: i32, h: i32) Canvas {
        return .{ .px = px, .w = w, .h = h, .clip = .{ .w = w, .h = h } };
    }

    /// Narrows the clip and returns the old one for restoring.
    pub fn push(c: *Canvas, r: Rect) Rect {
        const old = c.clip;
        c.clip = old.cut(r);
        return old;
    }

    pub fn fill(c: *Canvas, r0: Rect, col: u32) void {
        const r = r0.cut(c.clip);
        if (r.w <= 0) return;
        var y = r.y;
        while (y < r.y + r.h) : (y += 1) {
            const s: usize = @intCast(y * c.w + r.x);
            @memset(c.px[s..][0..@intCast(r.w)], col);
        }
    }

    pub fn shade(c: *Canvas, r0: Rect, col: u32, alpha: u32) void {
        const r = r0.cut(c.clip);
        if (r.w <= 0) return;
        var y = r.y;
        while (y < r.y + r.h) : (y += 1) {
            const s: usize = @intCast(y * c.w + r.x);
            for (c.px[s..][0..@intCast(r.w)]) |*p| p.* = mix(p.*, col, alpha);
        }
    }

    inline fn dot(c: *Canvas, x: i32, y: i32, col: u32, cov: f32) void {
        if (cov <= 0) return;
        const p = &c.px[@intCast(y * c.w + x)];
        p.* = mix(p.*, col, @intFromFloat(@min(cov, 1) * 256));
    }

    pub fn round(c: *Canvas, r: Rect, rad_in: i32, col: u32) void {
        if (r.w <= 0 or r.h <= 0) return;
        const rad = @min(rad_in, @divTrunc(@min(r.w, r.h), 2));
        c.fill(.{ .x = r.x, .y = r.y + rad, .w = r.w, .h = r.h - 2 * rad }, col);
        c.fill(.{ .x = r.x + rad, .y = r.y, .w = r.w - 2 * rad, .h = rad }, col);
        c.fill(.{ .x = r.x + rad, .y = r.y + r.h - rad, .w = r.w - 2 * rad, .h = rad }, col);
        var j: i32 = 0;
        while (j < rad) : (j += 1) {
            var i: i32 = 0;
            while (i < rad) : (i += 1) {
                const dx = f(rad - i) - 0.5;
                const dy = f(rad - j) - 0.5;
                const cov = f(rad) + 0.5 - @sqrt(dx * dx + dy * dy);
                if (cov <= 0) continue;
                for ([4][2]i32{ .{ r.x + i, r.y + j }, .{ r.x + r.w - 1 - i, r.y + j }, .{ r.x + i, r.y + r.h - 1 - j }, .{ r.x + r.w - 1 - i, r.y + r.h - 1 - j } }) |q| {
                    if (c.clip.has(q[0], q[1])) c.dot(q[0], q[1], col, cov);
                }
            }
        }
    }

    pub fn frame(c: *Canvas, r: Rect, rad: i32, border: u32, inner: u32) void {
        c.round(r, rad, border);
        c.round(r.inset(1), rad - 1, inner);
    }

    /// Thick line with round ends.
    pub fn line(c: *Canvas, x0: f32, y0: f32, x1: f32, y1: f32, width: f32, col: u32) void {
        const hw = width / 2;
        const box = (Rect{
            .x = @intFromFloat(@floor(@min(x0, x1) - hw - 1)),
            .y = @intFromFloat(@floor(@min(y0, y1) - hw - 1)),
            .w = @intFromFloat(@ceil(@abs(x1 - x0) + width + 3)),
            .h = @intFromFloat(@ceil(@abs(y1 - y0) + width + 3)),
        }).cut(c.clip);
        const dx = x1 - x0;
        const dy = y1 - y0;
        const len2 = @max(dx * dx + dy * dy, 0.0001);
        var y = box.y;
        while (y < box.y + box.h) : (y += 1) {
            var x = box.x;
            while (x < box.x + box.w) : (x += 1) {
                const px = f(x) + 0.5 - x0;
                const py = f(y) + 0.5 - y0;
                const t = std.math.clamp((px * dx + py * dy) / len2, 0, 1);
                const ex = px - t * dx;
                const ey = py - t * dy;
                c.dot(x, y, col, hw + 0.5 - @sqrt(ex * ex + ey * ey));
            }
        }
    }

    pub fn ring(c: *Canvas, cx: f32, cy: f32, rad: f32, width: f32, col: u32) void {
        const box = (Rect{ .x = @intFromFloat(cx - rad - width - 1), .y = @intFromFloat(cy - rad - width - 1), .w = @intFromFloat(2 * (rad + width) + 3), .h = @intFromFloat(2 * (rad + width) + 3) }).cut(c.clip);
        var y = box.y;
        while (y < box.y + box.h) : (y += 1) {
            var x = box.x;
            while (x < box.x + box.w) : (x += 1) {
                const d = @sqrt((f(x) + 0.5 - cx) * (f(x) + 0.5 - cx) + (f(y) + 0.5 - cy) * (f(y) + 0.5 - cy));
                c.dot(x, y, col, width / 2 + 0.5 - @abs(d - rad));
            }
        }
    }
    pub fn disc(c: *Canvas, cx: f32, cy: f32, rad: f32, col: u32) void {
        c.ring(cx, cy, rad / 2, rad, col);
    }

    /// Draws a w*h image (0xAARRGGBB, straight alpha) at x,y without scaling.
    pub fn image(c: *Canvas, x0: i32, y0: i32, w: i32, h: i32, px: []const u32) void {
        const r = (Rect{ .x = x0, .y = y0, .w = w, .h = h }).cut(c.clip);
        var y = r.y;
        while (y < r.y + r.h) : (y += 1) {
            const s: usize = @intCast((y - y0) * w + (r.x - x0));
            const d: usize = @intCast(y * c.w + r.x);
            for (px[s..][0..@intCast(r.w)], c.px[d..][0..@intCast(r.w)]) |a, *p| {
                const al = a >> 24;
                p.* = if (al == 255) a & 0xffffff else mix(p.*, a & 0xffffff, al + (al >> 7));
            }
        }
    }
};

pub const Icon = enum {
    folder, home, desktop, download, document, music, picture, video, trash, drive, usb, net, phone, star, clock,
    back, forward, up, refresh, search, plus, close, cut, copy, paste, rename, grid, list, details, dual, preview, eye, menu, eject, chevron, down, sun, archive, check, undo, link, code, app,
    save, redo, wrap, book, minus,
};

pub const folder_col: u32 = 0x2f8ef0;

/// Line icons are lists of segments on a 24 by 24 grid.
fn strokes(i: Icon) []const [4]f32 {
    return switch (i) {
        .home => &.{ .{ 4, 11, 12, 4 }, .{ 12, 4, 20, 11 }, .{ 6, 10, 6, 20 }, .{ 18, 10, 18, 20 }, .{ 6, 20, 18, 20 }, .{ 12, 20, 12, 15 } },
        .desktop => &.{ .{ 3, 5, 21, 5 }, .{ 3, 5, 3, 16 }, .{ 21, 5, 21, 16 }, .{ 3, 16, 21, 16 }, .{ 12, 16, 12, 20 }, .{ 8, 20, 16, 20 } },
        .download => &.{ .{ 12, 4, 12, 15 }, .{ 7, 10, 12, 15 }, .{ 17, 10, 12, 15 }, .{ 4, 20, 20, 20 } },
        .document => &.{ .{ 6, 3, 14, 3 }, .{ 14, 3, 18, 7 }, .{ 18, 7, 18, 21 }, .{ 18, 21, 6, 21 }, .{ 6, 21, 6, 3 }, .{ 9, 11, 15, 11 }, .{ 9, 15, 15, 15 } },
        .music => &.{ .{ 9, 18, 9, 5 }, .{ 9, 5, 19, 3 }, .{ 19, 3, 19, 16 }, .{ 6, 18, 8, 18 }, .{ 16, 16, 18, 16 }, .{ 6, 18.5, 8, 18.5 }, .{ 16, 16.5, 18, 16.5 } },
        .picture => &.{ .{ 3, 5, 21, 5 }, .{ 21, 5, 21, 19 }, .{ 21, 19, 3, 19 }, .{ 3, 19, 3, 5 }, .{ 3, 17, 9, 11 }, .{ 9, 11, 14, 16 }, .{ 14, 16, 17, 13 }, .{ 17, 13, 21, 17 }, .{ 15.5, 9, 16, 9 } },
        .video => &.{ .{ 3, 5, 21, 5 }, .{ 21, 5, 21, 19 }, .{ 21, 19, 3, 19 }, .{ 3, 19, 3, 5 }, .{ 10, 9, 10, 15 }, .{ 10, 9, 15, 12 }, .{ 10, 15, 15, 12 } },
        .trash => &.{ .{ 4, 6, 20, 6 }, .{ 9, 6, 9, 3 }, .{ 9, 3, 15, 3 }, .{ 15, 3, 15, 6 }, .{ 6, 6, 7, 21 }, .{ 7, 21, 17, 21 }, .{ 17, 21, 18, 6 }, .{ 10, 10, 10, 17 }, .{ 14, 10, 14, 17 } },
        .drive => &.{ .{ 3, 13, 21, 13 }, .{ 3, 13, 3, 19 }, .{ 21, 13, 21, 19 }, .{ 3, 19, 21, 19 }, .{ 3, 13, 6, 5 }, .{ 6, 5, 18, 5 }, .{ 18, 5, 21, 13 }, .{ 17, 16, 17.2, 16 } },
        .usb => &.{ .{ 7, 9, 17, 9 }, .{ 7, 9, 7, 21 }, .{ 17, 9, 17, 21 }, .{ 7, 21, 17, 21 }, .{ 9, 9, 9, 3 }, .{ 9, 3, 15, 3 }, .{ 15, 3, 15, 9 } },
        .net => &.{ .{ 9, 3, 15, 3 }, .{ 15, 3, 15, 9 }, .{ 15, 9, 9, 9 }, .{ 9, 9, 9, 3 }, .{ 12, 9, 12, 13 }, .{ 5, 13, 19, 13 }, .{ 5, 13, 5, 17 }, .{ 19, 13, 19, 17 }, .{ 3, 19, 7, 19 }, .{ 17, 19, 21, 19 } },
        .phone => &.{ .{ 7, 3, 17, 3 }, .{ 17, 3, 17, 21 }, .{ 17, 21, 7, 21 }, .{ 7, 21, 7, 3 }, .{ 11, 18, 13, 18 } },
        .star => &.{ .{ 12, 3, 14.6, 9 }, .{ 14.6, 9, 21, 9.6 }, .{ 21, 9.6, 16.2, 14 }, .{ 16.2, 14, 17.6, 20.5 }, .{ 17.6, 20.5, 12, 17 }, .{ 12, 17, 6.4, 20.5 }, .{ 6.4, 20.5, 7.8, 14 }, .{ 7.8, 14, 3, 9.6 }, .{ 3, 9.6, 9.4, 9 }, .{ 9.4, 9, 12, 3 } },
        .clock => &.{ .{ 12, 7, 12, 12 }, .{ 12, 12, 16, 14 } },
        .back => &.{ .{ 4, 12, 20, 12 }, .{ 4, 12, 10, 6 }, .{ 4, 12, 10, 18 } },
        .forward => &.{ .{ 4, 12, 20, 12 }, .{ 20, 12, 14, 6 }, .{ 20, 12, 14, 18 } },
        .up => &.{ .{ 12, 4, 12, 20 }, .{ 12, 4, 6, 10 }, .{ 12, 4, 18, 10 } },
        .refresh => &.{ .{ 19, 12, 17, 7 }, .{ 17, 7, 12, 5 }, .{ 12, 5, 7, 7 }, .{ 7, 7, 5, 12 }, .{ 5, 12, 7, 17 }, .{ 7, 17, 12, 19 }, .{ 12, 19, 17, 17 }, .{ 19, 5, 19, 12 }, .{ 19, 12, 13, 11 } },
        .search => &.{.{ 15, 15, 21, 21 }},
        .plus => &.{ .{ 12, 5, 12, 19 }, .{ 5, 12, 19, 12 } },
        .close => &.{ .{ 6, 6, 18, 18 }, .{ 18, 6, 6, 18 } },
        .cut => &.{ .{ 6, 3, 16, 16 }, .{ 18, 3, 8, 16 } },
        .copy => &.{ .{ 9, 8, 20, 8 }, .{ 20, 8, 20, 21 }, .{ 20, 21, 9, 21 }, .{ 9, 21, 9, 8 }, .{ 15, 4, 4, 4 }, .{ 4, 4, 4, 16 } },
        .paste => &.{ .{ 5, 5, 19, 5 }, .{ 19, 5, 19, 21 }, .{ 19, 21, 5, 21 }, .{ 5, 21, 5, 5 }, .{ 9, 3, 15, 3 }, .{ 9, 7, 15, 7 }, .{ 9, 3, 9, 7 }, .{ 15, 3, 15, 7 } },
        .rename => &.{ .{ 4, 20, 5, 15 }, .{ 5, 15, 16, 4 }, .{ 16, 4, 20, 8 }, .{ 20, 8, 9, 19 }, .{ 9, 19, 4, 20 } },
        .grid => &.{ .{ 4, 4, 10, 4 }, .{ 10, 4, 10, 10 }, .{ 10, 10, 4, 10 }, .{ 4, 10, 4, 4 }, .{ 14, 4, 20, 4 }, .{ 20, 4, 20, 10 }, .{ 20, 10, 14, 10 }, .{ 14, 10, 14, 4 }, .{ 4, 14, 10, 14 }, .{ 10, 14, 10, 20 }, .{ 10, 20, 4, 20 }, .{ 4, 20, 4, 14 }, .{ 14, 14, 20, 14 }, .{ 20, 14, 20, 20 }, .{ 20, 20, 14, 20 }, .{ 14, 20, 14, 14 } },
        .list => &.{ .{ 4, 6, 10, 6 }, .{ 4, 12, 10, 12 }, .{ 4, 18, 10, 18 }, .{ 14, 6, 20, 6 }, .{ 14, 12, 20, 12 }, .{ 14, 18, 20, 18 } },
        .details => &.{ .{ 4, 6, 20, 6 }, .{ 4, 12, 20, 12 }, .{ 4, 18, 20, 18 } },
        .dual => &.{ .{ 3, 4, 21, 4 }, .{ 21, 4, 21, 20 }, .{ 21, 20, 3, 20 }, .{ 3, 20, 3, 4 }, .{ 12, 4, 12, 20 } },
        .preview => &.{ .{ 3, 4, 21, 4 }, .{ 21, 4, 21, 20 }, .{ 21, 20, 3, 20 }, .{ 3, 20, 3, 4 }, .{ 15, 4, 15, 20 }, .{ 17.5, 9, 18.5, 9 }, .{ 17.5, 13, 18.5, 13 } },
        .eye => &.{ .{ 2, 12, 7, 7 }, .{ 7, 7, 12, 5.5 }, .{ 12, 5.5, 17, 7 }, .{ 17, 7, 22, 12 }, .{ 22, 12, 17, 17 }, .{ 17, 17, 12, 18.5 }, .{ 12, 18.5, 7, 17 }, .{ 7, 17, 2, 12 } },
        .menu => &.{ .{ 4, 7, 20, 7 }, .{ 4, 12, 20, 12 }, .{ 4, 17, 20, 17 } },
        .eject => &.{ .{ 5, 14, 12, 6 }, .{ 12, 6, 19, 14 }, .{ 19, 14, 5, 14 }, .{ 5, 19, 19, 19 } },
        .chevron => &.{ .{ 9, 6, 15, 12 }, .{ 15, 12, 9, 18 } },
        .down => &.{ .{ 6, 9, 12, 15 }, .{ 12, 15, 18, 9 } },
        .sun => &.{ .{ 12, 2, 12, 4 }, .{ 12, 20, 12, 22 }, .{ 2, 12, 4, 12 }, .{ 20, 12, 22, 12 }, .{ 5, 5, 6.3, 6.3 }, .{ 17.7, 17.7, 19, 19 }, .{ 5, 19, 6.3, 17.7 }, .{ 17.7, 6.3, 19, 5 } },
        .archive => &.{ .{ 3, 5, 21, 5 }, .{ 21, 5, 21, 9 }, .{ 21, 9, 3, 9 }, .{ 3, 9, 3, 5 }, .{ 5, 9, 5, 20 }, .{ 5, 20, 19, 20 }, .{ 19, 20, 19, 9 }, .{ 10, 13, 14, 13 } },
        .check => &.{ .{ 5, 13, 10, 18 }, .{ 10, 18, 20, 6 } },
        .undo => &.{ .{ 4, 9, 15, 9 }, .{ 4, 9, 9, 4 }, .{ 4, 9, 9, 14 }, .{ 15, 9, 19, 12 }, .{ 19, 12, 19, 16 }, .{ 19, 16, 15, 19 }, .{ 15, 19, 9, 19 } },
        .link => &.{ .{ 7, 17, 17, 7 }, .{ 17, 7, 9, 7 }, .{ 17, 7, 17, 15 } },
        .code => &.{ .{ 8, 7, 3, 12 }, .{ 3, 12, 8, 17 }, .{ 16, 7, 21, 12 }, .{ 21, 12, 16, 17 }, .{ 13.5, 5, 10.5, 19 } },
        .app => &.{ .{ 4, 5, 20, 5 }, .{ 20, 5, 20, 19 }, .{ 20, 19, 4, 19 }, .{ 4, 19, 4, 5 }, .{ 4, 9, 20, 9 } },
        .save => &.{ .{ 4, 4, 16, 4 }, .{ 16, 4, 20, 8 }, .{ 20, 8, 20, 20 }, .{ 20, 20, 4, 20 }, .{ 4, 20, 4, 4 }, .{ 8, 4, 8, 9 }, .{ 8, 9, 15, 9 }, .{ 15, 9, 15, 4 }, .{ 8, 20, 8, 14 }, .{ 8, 14, 16, 14 }, .{ 16, 14, 16, 20 } },
        .redo => &.{ .{ 20, 9, 9, 9 }, .{ 20, 9, 15, 4 }, .{ 20, 9, 15, 14 }, .{ 9, 9, 5, 12 }, .{ 5, 12, 5, 16 }, .{ 5, 16, 9, 19 }, .{ 9, 19, 15, 19 } },
        .wrap => &.{ .{ 4, 5, 20, 5 }, .{ 4, 12, 17, 12 }, .{ 17, 12, 20, 14 }, .{ 20, 14, 20, 16 }, .{ 20, 16, 17, 18 }, .{ 17, 18, 11, 18 }, .{ 11, 18, 14, 15 }, .{ 11, 18, 14, 21 }, .{ 4, 18, 7, 18 } },
        .book => &.{ .{ 12, 6, 9, 4 }, .{ 9, 4, 3, 4 }, .{ 3, 4, 3, 18 }, .{ 3, 18, 9, 18 }, .{ 9, 18, 12, 20 }, .{ 12, 6, 12, 20 }, .{ 12, 6, 15, 4 }, .{ 15, 4, 21, 4 }, .{ 21, 4, 21, 18 }, .{ 21, 18, 15, 18 }, .{ 15, 18, 12, 20 } },
        .minus => &.{.{ 5, 12, 19, 12 }},
        .folder => &.{},
    };
}

pub fn icon(c: *Canvas, i: Icon, x: i32, y: i32, size: i32, col: u32) void {
    const s = f(size) / 24;
    const ox = f(x);
    const oy = f(y);
    if (i == .folder) {
        const u = struct {
            fn r(px: i32, py: i32, k: f32, a: f32, b: f32, w: f32, h: f32) Rect {
                const x0: i32 = @intFromFloat(@round(a * k));
                const y0: i32 = @intFromFloat(@round(b * k));
                return .{ .x = px + x0, .y = py + y0, .w = @as(i32, @intFromFloat(@round((a + w) * k))) - x0, .h = @as(i32, @intFromFloat(@round((b + h) * k))) - y0 };
            }
        }.r;
        const rad: i32 = @intFromFloat(@max(1, 2 * s));
        c.round(u(x, y, s, 2, 4, 10, 8), rad, mix(col, 0, 60));
        c.round(u(x, y, s, 2, 6, 20, 14), rad, mix(col, 0, 40));
        c.round(u(x, y, s, 2, 8.5, 20, 11.5), rad, col);
        if (size >= 40) paw(c, ox + 12 * s, oy + 14.6 * s, s, mix(col, 0xffffff, 150));
        return;
    }
    const w = @max(1.2, 1.7 * s);
    for (strokes(i)) |l| c.line(ox + l[0] * s, oy + l[1] * s, ox + l[2] * s, oy + l[3] * s, w, col);
    switch (i) {
        .search => c.ring(ox + 10 * s, oy + 10 * s, 6 * s, w, col),
        .clock => c.ring(ox + 12 * s, oy + 12 * s, 9 * s, w, col),
        .eye => c.ring(ox + 12 * s, oy + 12 * s, 3 * s, w, col),
        .sun => c.ring(ox + 12 * s, oy + 12 * s, 4.5 * s, w, col),
        .cut => {
            c.ring(ox + 6.5 * s, oy + 18.5 * s, 2.5 * s, w, col);
            c.ring(ox + 17.5 * s, oy + 18.5 * s, 2.5 * s, w, col);
        },
        else => {},
    }
}

/// The den's paw print, on folders big enough to show it.
fn paw(c: *Canvas, x: f32, y: f32, s: f32, col: u32) void {
    c.disc(x, y + 0.9 * s, 1.55 * s, col);
    c.disc(x - 1.0 * s, y + 1.7 * s, 1.0 * s, col);
    c.disc(x + 1.0 * s, y + 1.7 * s, 1.0 * s, col);
    for ([_][2]f32{ .{ -2.6, -0.4 }, .{ -0.95, -1.9 }, .{ 0.95, -1.9 }, .{ 2.6, -0.4 } }) |t|
        c.line(x + t[0] * s, y + (t[1] - 0.35) * s, x + t[0] * s * 0.94, y + (t[1] + 0.35) * s, 1.4 * s, col);
}

/// A page in the file type's colour with the matching symbol on it.
pub fn fileIcon(c: *Canvas, sym: Icon, x: i32, y: i32, size: i32, col: u32, paper: u32) void {
    if (size < 28) {
        icon(c, if (sym == .document) .document else sym, x, y, size, col);
        return;
    }
    const k = f(size) / 24;
    const x0: i32 = x + @as(i32, @intFromFloat(4 * k));
    const w: i32 = @intFromFloat(16 * k);
    const h: i32 = @intFromFloat(20 * k);
    const y0: i32 = y + @as(i32, @intFromFloat(2 * k));
    c.frame(.{ .x = x0, .y = y0, .w = w, .h = h }, @intFromFloat(2 * k), mix(col, paper, 90), mix(paper, col, 28));
    const s2: i32 = @intFromFloat(9 * k);
    icon(c, sym, x0 + @divTrunc(w - s2, 2), y0 + @divTrunc(h - s2, 2), s2, col);
}

test {
    _ = text_mod;
}
