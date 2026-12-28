//! Draws the whole window each frame and records what can be clicked.
//! Only visible rows are touched, so folder size does not matter here.
const std = @import("std");
const gfx = @import("gfx.zig");
const text = @import("text.zig");
const fsx = @import("fsx.zig");
const ops = @import("ops.zig");
const scan = @import("scan.zig");
const cfg = @import("config.zig");
const thumbs = @import("thumbs.zig");
const app = @import("app.zig");
const chooser = @import("chooser.zig");
const setup = @import("setup.zig");
const Rect = gfx.Rect;
const Icon = gfx.Icon;
const Cmd = app.Cmd;

pub const Act = enum {
    none, tab, tab_close, tab_new, crumb, address, search, search_go, search_clear, cmd, place, trash, recent, pin, drive, eject, header, item, bg, scroll,
    split_side, split_preview, menu_item, pick, overlay, dismiss, field, yes, no, answer, answer_all, mode, hash, toggle, accent, slider, scale, undo, cancel_job, rename, connect, batch, status_slider, copy_hash, name, accept, refuse, types, type_pick, choice, default_app, restart, always,
};
pub const Hit = struct { r: Rect, act: Act, i: usize = 0, pane: usize = 0 };
pub var hits: std.ArrayList(Hit) = .empty;
pub var mx: i32 = -1;
pub var my: i32 = -1;
pub var c: gfx.Canvas = undefined;
pub var scale: f32 = 1;
/// Rubber band in content coordinates of the active pane, or null.
pub var band: ?Rect = null;
/// Folder a drag would drop into, highlighted while dragging.
pub var drop_path: []const u8 = "";
pub var drag_label: []const u8 = "";
pub var answer_all = false;
pub var blink = true;
/// Mouse hover is ignored under an open overlay.
var modal = false;

pub fn S(v: i32) i32 {
    return @intFromFloat(@round(@as(f32, @floatFromInt(v)) * scale));
}

const Theme = struct { bg: u32, panel: u32, raised: u32, line: u32, fg: u32, dim: u32, hover: u32, field: u32 };
const dark: Theme = .{ .bg = 0x0f131b, .panel = 0x151a24, .raised = 0x1e2532, .line = 0x283142, .fg = 0xe4e9f2, .dim = 0x8c98ab, .hover = 0x202938, .field = 0x0b0f16 };
const light: Theme = .{ .bg = 0xffffff, .panel = 0xf3f4f6, .raised = 0xffffff, .line = 0xd9dce1, .fg = 0x1d2026, .dim = 0x626975, .hover = 0xe9ebef, .field = 0xffffff };
var th: Theme = dark;
var accent: u32 = 0;
var sel_col: u32 = 0;
var fs: i32 = 13;

fn hit(r: Rect, act: Act, i: usize, side: usize) void {
    const v = r.cut(c.clip);
    if (v.w > 0 and v.h > 0) hits.append(app.gpa, .{ .r = v, .act = act, .i = i, .pane = side }) catch {};
}
fn hot(r: Rect) bool {
    return !modal and r.cut(c.clip).has(mx, my);
}
pub fn hitAt(px: i32, py: i32) ?Hit {
    var i = hits.items.len;
    while (i > 0) {
        i -= 1;
        if (hits.items[i].r.has(px, py)) return hits.items[i];
    }
    return null;
}
fn label(x: i32, y: i32, h: i32, s: []const u8, col: u32, max: i32) i32 {
    return text.draw(&c, x, y, h, s, fs, col, false, max);
}
fn strong(x: i32, y: i32, h: i32, s: []const u8, col: u32, max: i32) i32 {
    return text.draw(&c, x, y, h, s, fs, col, true, max);
}
fn small(x: i32, y: i32, h: i32, s: []const u8, col: u32, max: i32) i32 {
    return text.draw(&c, x, y, h, s, fs - S(2), col, false, max);
}
fn centered(r: Rect, s: []const u8, col: u32, b: bool) void {
    const w = @min(text.width(s, fs, b), r.w);
    _ = text.draw(&c, r.x + @divTrunc(r.w - w, 2), r.y, r.h, s, fs, col, b, r.w);
}
fn onAccent() u32 {
    const a = accent;
    const l = (a >> 16) * 3 + ((a >> 8) & 255) * 6 + (a & 255);
    return if (l > 1400) 0x17191e else 0xffffff;
}

fn button(r: Rect, s: []const u8, primary: bool, act: Act, i: usize) void {
    const h = hot(r);
    c.frame(r, S(5), if (primary) accent else th.line, if (primary) gfx.mix(accent, th.fg, if (h) 30 else 0) else if (h) th.hover else th.raised);
    centered(r, s, if (primary) onAccent() else th.fg, primary);
    hit(r, act, i, 0);
}
fn iconButton(r: Rect, ic: Icon, cmd: Cmd, on: bool) void {
    const ok = app.can(cmd);
    if (on) c.round(r, S(5), gfx.mix(th.panel, accent, 60)) else if (hot(r) and ok) c.round(r, S(5), th.hover);
    const z = S(17);
    gfx.icon(&c, ic, r.x + @divTrunc(r.w - z, 2), r.y + @divTrunc(r.h - z, 2), z, if (!ok) gfx.mix(th.panel, th.dim, 90) else if (on) accent else th.fg);
    explainCmd(r, cmd);
    hit(r, .cmd, @intFromEnum(cmd), 0);
}

/// One text field. Scrolls sideways so the cursor stays visible.
fn field(r: Rect, e: *app.Edit, focused: bool, placeholder: []const u8, secret: bool, act: Act, i: usize) void {
    c.frame(r, S(5), if (focused) accent else th.line, th.field);
    edit(r.inset(1), e, focused, placeholder, secret);
    hit(r, act, i, 0);
}
pub var edit_x: i32 = 0; // text origin of the focused field, for clicks
fn edit(r: Rect, e: *app.Edit, focused: bool, placeholder: []const u8, secret: bool) void {
    const old = c.push(.{ .x = r.x + S(4), .y = r.y, .w = r.w - S(8), .h = r.h });
    defer c.clip = old;
    const t = if (secret) blk: {
        const b = app.frame.allocator().alloc(u8, e.text().len) catch return;
        @memset(b, '*');
        break :blk b;
    } else e.text();
    const pad = S(8);
    const cw = text.width(t[0..e.cur], fs, false);
    const off = @max(0, cw - (r.w - 2 * pad));
    const x0 = r.x + pad - off;
    if (focused) edit_x = x0;
    if (t.len == 0) _ = label(x0, r.y, r.h, placeholder, th.dim, r.w - 2 * pad);
    if (focused) {
        const g = e.range();
        if (g[0] != g[1]) {
            const a = text.width(t[0..g[0]], fs, false);
            const b = text.width(t[0..g[1]], fs, false);
            c.fill(.{ .x = x0 + a, .y = r.y + S(4), .w = b - a, .h = r.h - S(8) }, gfx.mix(th.field, accent, 110));
        }
    }
    _ = label(x0, r.y, r.h, t, th.fg, 1 << 20);
    if (focused and blink) c.fill(.{ .x = x0 + cw, .y = r.y + S(5), .w = @max(1, S(1)), .h = r.h - S(10) }, th.fg);
}

// ---------------------------------------------------------------- frame

pub fn draw(px: []u32, w: i32, h: i32) void {
    c = .init(px, w, h);
    hits.clearRetainingCapacity();
    tip_now = null;
    thumbs.begin();
    const s = &cfg.s;
    th = if (s.dark) dark else light;
    accent = s.accent;
    sel_col = gfx.mix(th.bg, accent, if (s.dark) 62 else 70);
    fs = S(13);
    const question = ops.pending();
    modal = app.overlay != .none or question != null;
    c.fill(c.clip, th.bg);

    const top = S(46) + S(38);
    toolbar(.{ .w = w, .h = S(46) });
    commandBar(.{ .y = S(46), .w = w, .h = S(38) });
    c.fill(.{ .y = top - 1, .w = w, .h = 1 }, th.line);
    const bar = if (chooser.on) S(if (chooser.choices.items.len > 0) 94 else 54) else 0;
    const foot = S(28) + bar;
    const body: Rect = .{ .y = top, .w = w, .h = h - top - foot };
    var left: i32 = 0;
    var right: i32 = w;
    if (s.sidebar and w > S(560)) {
        left = @min(S(s.sidebar_width), @divTrunc(w, 3));
        sidebar(.{ .x = 0, .y = body.y, .w = left, .h = body.h });
        c.fill(.{ .x = left, .y = body.y, .w = 1, .h = body.h }, th.line);
        hit(.{ .x = left - S(3), .y = body.y, .w = S(7), .h = body.h }, .split_side, 0, 0);
        left += 1;
    }
    if (s.preview and w > S(640)) {
        right = w - @min(S(s.preview_width), @divTrunc(w, 2));
        preview(.{ .x = right, .y = body.y, .w = w - right, .h = body.h });
        c.fill(.{ .x = right - 1, .y = body.y, .w = 1, .h = body.h }, th.line);
        hit(.{ .x = right - S(4), .y = body.y, .w = S(7), .h = body.h }, .split_preview, 0, 0);
        right -= 1;
    }
    if (s.dual) {
        const half = @divTrunc(right - left, 2);
        pane(0, .{ .x = left, .y = body.y, .w = half, .h = body.h });
        c.fill(.{ .x = left + half, .y = body.y, .w = 1, .h = body.h }, th.line);
        pane(1, .{ .x = left + half + 1, .y = body.y, .w = right - left - half - 1, .h = body.h });
    } else pane(0, .{ .x = left, .y = body.y, .w = right - left, .h = body.h });
    status(.{ .y = h - foot, .w = w, .h = S(28) });
    if (chooser.on) chooserBar(.{ .y = h - bar, .w = w, .h = bar });
    if (tip_now) |i| if (i & bubble_bit == 0) driveTip(h - foot);
    drawToast(w, h - foot);

    if (question) |q| {
        modal = false;
        conflict(q);
    } else if (app.overlay != .none) {
        modal = false;
        switch (app.overlay) {
            .none => {},
            .menu => menu(),
            .picker => picker(),
            .confirm => confirmBox(),
            .props => propsBox(),
            .batch => batchBox(),
            .settings => settingsBox(),
            .connect => connectBox(),
            .about => aboutBox(),
            .types => typesBox(),
        }
    }
    if (drag_label.len > 0) {
        const lw = text.width(drag_label, fs, false) + S(20);
        const r: Rect = .{ .x = @min(mx + S(14), w - lw), .y = my + S(10), .w = lw, .h = S(26) };
        c.round(r, S(5), accent);
        centered(r, drag_label, onAccent(), false);
    }
    if (tip_now != tip) {
        tip = tip_now;
        tip_since = app.now;
        tip_off = null;
        tip_x = mx;
    }
    bubble();
    thumbs.end();
}

fn toolbar(r: Rect) void {
    c.fill(r, th.panel);
    const t = app.cur();
    const y = r.y + S(7);
    const bh = S(32);
    var x = S(8);
    for ([_]struct { Icon, Cmd }{ .{ .back, .back }, .{ .forward, .forward }, .{ .up, .up }, .{ .refresh, .refresh } }) |b| {
        iconButton(.{ .x = x, .y = y, .w = S(32), .h = bh }, b[0], b[1], false);
        x += S(34);
    }
    x += S(4);
    const sw = std.math.clamp(@divTrunc(r.w, 4), S(110), S(280));
    const a: Rect = .{ .x = x, .y = y, .w = r.w - x - sw - S(if (chooser.on) 16 else 56), .h = bh };
    if (app.focus == .address) field(a, &app.address, true, "", false, .address, 0) else {
        c.frame(a, S(5), th.line, th.field);
        hit(a, .address, 0, 0);
        explainCmd(a, .address);
        const old = c.push(a.inset(1));
        breadcrumbs(a, t);
        c.clip = old;
    }
    const q: Rect = .{ .x = a.x + a.w + S(8), .y = y, .w = sw, .h = bh };
    c.frame(q, S(5), if (app.focus == .search) accent else th.line, th.field);
    gfx.icon(&c, .search, q.x + S(8), q.y + S(8), S(16), th.dim);
    hit(q, .search, 0, 0);
    if (app.focus != .search) explain(q, "Filter this folder as you type. Press Enter to search subfolders too. Also understands *.jpg, ext:pdf, >10mb and text:word", "Ctrl+F");
    const has = t.filter.buf.items.len > 0;
    edit(.{ .x = q.x + S(22), .y = q.y + 1, .w = q.w - S(if (has) 50 else 24), .h = q.h - 2 }, &t.filter, app.focus == .search, "Filter, Enter for subfolders", false);
    if (has) {
        const cr: Rect = .{ .x = q.x + q.w - S(28), .y = q.y, .w = S(28), .h = q.h };
        gfx.icon(&c, .close, cr.x + S(7), cr.y + S(9), S(14), if (hot(cr)) th.fg else th.dim);
        hit(cr, .search_clear, 0, 0);
        explain(cr, "Clear the filter", "Esc");
    }
    if (!chooser.on) iconButton(.{ .x = r.w - S(40), .y = y, .w = S(32), .h = bh }, .menu, .palette, false);
}

fn breadcrumbs(a: Rect, t: *app.Tab) void {
    const z = S(16);
    if (t.kind != .dir) {
        gfx.icon(&c, switch (t.kind) {
            .trash => .trash,
            .recent => .clock,
            else => .search,
        }, a.x + S(9), a.y + S(8), z, accent);
        const s = if (t.kind == .search) app.tmp("{s} in {s}", .{ t.title(), t.path }) else t.title();
        _ = label(a.x + S(32), a.y, a.h, s, th.fg, a.w - S(40));
        return;
    }
    // Parts from the right until the space is used up; the start is dropped.
    const at_home = fsx.under(t.path, app.home) and app.home.len > 1;
    const root = if (at_home) app.home else "/";
    var ends: [64]usize = undefined;
    var n: usize = 0;
    var i = root.len;
    while (i < t.path.len and n < ends.len) {
        if (t.path[i] == '/') i += 1;
        const e = std.mem.indexOfScalarPos(u8, t.path, i, '/') orelse t.path.len;
        if (e > i) {
            ends[n] = e;
            n += 1;
        }
        i = e;
    }
    var first: usize = n;
    var used: i32 = S(40);
    while (first > 0) {
        const nm = fsx.base(t.path[0..ends[first - 1]]);
        used += @min(text.width(nm, fs, false), S(200)) + S(28);
        if (used > a.w and first < n) break;
        first -= 1;
    }
    var x = a.x + S(3);
    const hr: Rect = .{ .x = x, .y = a.y + S(3), .w = S(28), .h = a.h - S(6) };
    if (hot(hr)) c.round(hr, S(4), th.hover);
    gfx.icon(&c, if (at_home) .home else .drive, hr.x + S(6), a.y + S(8), z, if (first == n and n == 0) accent else th.dim);
    hit(hr, .crumb, root.len, 0);
    explain(hr, app.tmp("Go to {s}", .{root}), "");
    x += S(28);
    if (n == 0) _ = strong(x + S(4), a.y, a.h, if (at_home) "Home" else "System", th.fg, S(100));
    for (first..n) |k| {
        gfx.icon(&c, .chevron, x, a.y + S(11), S(11), th.dim);
        x += S(12);
        const nm = fsx.base(t.path[0..ends[k]]);
        const nw = @min(text.width(nm, fs, k + 1 == n), S(200));
        const br: Rect = .{ .x = x, .y = a.y + S(3), .w = nw + S(12), .h = a.h - S(6) };
        if (hot(br) or dropping(t.path[0..ends[k]])) c.round(br, S(4), th.hover);
        _ = text.draw(&c, x + S(6), a.y, a.h, nm, fs, th.fg, k + 1 == n, nw + 1);
        hit(br, .crumb, ends[k], 0);
        explain(br, app.tmp("Go to {s}", .{t.path[0..ends[k]]}), "");
        x += br.w;
    }
}
fn dropping(p: []const u8) bool {
    return drop_path.len > 0 and std.mem.eql(u8, drop_path, p);
}

fn commandBar(r: Rect) void {
    c.fill(r, th.panel);
    const s = &cfg.s;
    const t = app.cur();
    const y = r.y + S(1);
    const b = S(30);
    var x = S(8);
    const left = [_]?struct { Icon, Cmd }{ .{ .folder, .new_folder }, .{ .document, .new_file }, null, .{ .cut, .cut }, .{ .copy, .copy }, .{ .paste, .paste }, .{ .rename, .rename }, .{ .trash, .trash }, null, .{ .undo, .undo }, .{ .code, .terminal } };
    for (left) |o| {
        // The picker only shows what works in it.
        if (chooser.on) if (o == null or (o.?[1] != .new_folder and o.?[1] != .rename and o.?[1] != .undo)) continue;
        if (o) |v| {
            iconButton(.{ .x = x, .y = y, .w = b, .h = b }, v[0], v[1], false);
            // The folder glyph is solid; recolour it to match its neighbours.
            if (v[0] == .folder) gfx.icon(&c, .folder, x + S(6), y + S(6), S(17), if (app.can(.new_folder)) gfx.folder_col else th.line);
            x += b + S(3);
        } else {
            c.fill(.{ .x = x + S(4), .y = y + S(6), .w = 1, .h = b - S(12) }, th.line);
            x += S(10);
        }
    }
    var rx = r.w - S(8) - b;
    const right = [_]struct { Icon, Cmd, bool }{
        .{ .preview, .preview, s.preview },                .{ .dual, .dual, s.dual },                     .{ .eye, .hidden, s.hidden },
        .{ .grid, .view_icons, t.view == .icons },         .{ .list, .view_list, t.view == .list },       .{ .details, .view_details, t.view == .details },
    };
    for (right, 0..) |v, i| {
        if (rx < x) break;
        if (chooser.on and v[1] == .dual) continue;
        iconButton(.{ .x = rx, .y = y, .w = b, .h = b }, v[0], v[1], v[2]);
        rx -= b + S(if (i == 2) 13 else 3);
    }
}

/// What the pointer rests on, and since when: the number of a drive, which
/// gets a card, or a control marked by the top bit, which gets a line of text.
/// Either appears after a moment.
pub var tip: ?u64 = null;
pub var tip_since: i64 = 0;
/// The control just clicked. It has been understood, so its text goes away.
pub var tip_off: ?u64 = null;
var tip_now: ?u64 = null;
var tip_y: i32 = 0;
var tip_x: i32 = 0;
const bubble_bit: u64 = 1 << 63;
var bub: struct { r: Rect = .{}, s: []const u8 = "", keys: []const u8 = "" } = .{};

pub fn tipIsDrive() bool {
    return tip != null and tip.? & bubble_bit == 0;
}
pub fn tipDelay() i64 {
    return if (tipIsDrive()) 300 else 450;
}

/// Says what `r` is for while the pointer rests on it. `s` must last until the
/// frame is done. A later call for something on top of `r` wins.
fn explain(r: Rect, s: []const u8, keys: []const u8) void {
    if (s.len == 0 or !hot(r)) return;
    bub = .{ .r = r.cut(c.clip), .s = s, .keys = keys };
    var h = std.hash.Wyhash.init(0);
    h.update(std.mem.asBytes(&[2]i32{ r.x, r.y }));
    h.update(s);
    tip_now = h.final() | bubble_bit;
}
fn explainCmd(r: Rect, cmd: Cmd) void {
    const n = app.info(cmd);
    // A menu has room around it for context; a lone button needs a few words more.
    explain(r, switch (cmd) {
        .hidden => "Show or hide hidden files",
        .preview => "Show or hide the preview pane",
        .dual => "Two panes side by side",
        .terminal => "Open a terminal in this folder",
        .address => "Click to type a path",
        .palette => "All commands and settings",
        .up => "Up to the parent folder",
        else => n.label,
    }, n.keys);
}

fn bubble() void {
    const id = tip orelse return;
    if (tipIsDrive() or id == tip_off or drag_label.len > 0 or band != null or app.now - tip_since < tipDelay()) return;
    const z = fs - S(1);
    const kw = if (bub.keys.len > 0) text.width(bub.keys, z, false) + S(12) else 0;
    const most = @min(S(440), c.w - S(30)) - kw;
    // Break into lines, at spaces where there are any.
    var lines: [6][]const u8 = undefined;
    var n: usize = 0;
    var rest = bub.s;
    var wide: i32 = 0;
    while (rest.len > 0 and n < lines.len) : (n += 1) {
        var k = rest.len;
        if (n + 1 < lines.len and text.width(rest, z, false) > most) {
            k = @max(1, text.hit(rest, z, most - S(4)));
            if (std.mem.lastIndexOfScalar(u8, rest[0..k], ' ')) |sp| if (sp > k / 3) {
                k = sp + 1;
            };
        }
        lines[n] = rest[0..k];
        wide = @max(wide, @min(most, text.width(rest[0..k], z, false)));
        rest = rest[k..];
    }
    const lh = S(18);
    const w = wide + kw + S(18);
    const h = @as(i32, @intCast(n)) * lh + S(9);
    // Under the control, or above it where there is no room. Near the pointer
    // when the control is wide.
    const x = std.math.clamp(if (bub.r.w > S(300)) @max(bub.r.x, tip_x - S(12)) else bub.r.x, S(4), @max(S(4), c.w - w - S(4)));
    var y = bub.r.y + bub.r.h + S(5);
    if (y + h > c.h - S(3)) y = @max(S(3), bub.r.y - h - S(5));
    c.shade(.{ .x = x + S(2), .y = y + S(3), .w = w, .h = h }, 0, 60);
    c.frame(.{ .x = x, .y = y, .w = w, .h = h }, S(5), gfx.mix(th.line, th.dim, 90), if (cfg.s.dark) th.raised else th.bg);
    for (lines[0..n], 0..) |l, i| _ = text.draw(&c, x + S(9), y + S(4) + @as(i32, @intCast(i)) * lh, lh, l, z, th.fg, false, most + 1);
    if (kw > 0) _ = text.draw(&c, x + S(9) + wide + S(12), y + S(4), lh, bub.keys, z, th.dim, false, kw);
}

fn driveTip(h: i32) void {
    const d = app.drives orelse return;
    const i = tip orelse return;
    if (i >= d.list.len or drag_label.len > 0 or app.now - tip_since < tipDelay()) return;
    const v = d.list[i];
    const known = v.path.len > 0 and v.total > 0;
    const Row = struct { k: []const u8, v: []const u8 };
    var rows: [8]Row = undefined;
    var n: usize = 0;
    var b: [3][24]u8 = undefined;
    const used = v.total - @min(v.free, v.total);
    const pct = if (v.total > 0) @as(f64, @floatFromInt(used)) * 100 / @as(f64, @floatFromInt(v.total)) else 0;
    const all = [_]Row{
        .{ .k = "Used", .v = if (known) app.tmp("{s} ({d:.0}%)", .{ fsx.human(used, &b[0]), pct }) else "" },
        .{ .k = "Free", .v = if (known) fsx.human(v.free, &b[1]) else "" },
        .{ .k = "Capacity", .v = if (v.total > 0) fsx.human(v.total, &b[2]) else "" },
        .{ .k = "File system", .v = if (v.fs.len > 0) app.tmp("{s}{s}", .{ v.fs, if (v.read_only) ", read-only" else "" }) else "" },
        .{ .k = "Location", .v = if (v.path.len > 0) v.path else "Not mounted" },
        .{ .k = "Device", .v = v.dev },
        .{ .k = "Model", .v = v.model },
    };
    for (all) |q| if (q.v.len > 0) {
        rows[n] = q;
        n += 1;
    };
    const w = S(310);
    const hh = S(46) + (if (known) S(14) else 0) + @as(i32, @intCast(n)) * S(22) + S(6);
    const x = side_area.x + side_area.w + S(6);
    const y = std.math.clamp(tip_y, S(4), @max(S(4), h - hh - S(4)));
    c.shade(.{ .x = x + S(3), .y = y + S(4), .w = w, .h = hh }, 0, 60);
    c.frame(.{ .x = x, .y = y, .w = w, .h = hh }, S(7), th.line, if (cfg.s.dark) th.raised else th.bg);
    _ = strong(x + S(14), y + S(8), S(26), if (v.label.len > 0) v.label else "Device", th.fg, w - S(28));
    var ry = y + S(40);
    if (known) {
        const bar: Rect = .{ .x = x + S(14), .y = ry, .w = w - S(28), .h = S(6) };
        c.round(bar, S(3), th.line);
        c.round(.{ .x = bar.x, .y = bar.y, .w = @intFromFloat(@as(f64, @floatFromInt(bar.w)) * pct / 100), .h = bar.h }, S(3), if (pct > 92) 0xd9534f else accent);
        ry += S(14);
    }
    for (rows[0..n]) |q| ry = fact(x + S(14), ry, w - S(28), q.k, q.v);
}

pub var side_scroll: i32 = 0;
pub var side_area: Rect = .{};
pub var side_total: i32 = 0;
fn sidebar(r: Rect) void {
    c.fill(r, th.panel);
    side_area = r;
    const old = c.push(r);
    defer c.clip = old;
    side_scroll = std.math.clamp(side_scroll, 0, @max(0, side_total - r.h));
    var y = r.y + S(8) - side_scroll;
    const t = app.cur();
    for (app.places.items, 0..) |p, i| y = row(r, y, p.icon, p.label, t.kind == .dir and std.mem.eql(u8, t.path, p.path), p.path, .place, i);
    if (!chooser.on) y = row(r, y, .trash, "Trash", t.kind == .trash, "\x00trash", .trash, 0);
    if (cfg.s.recent) y = row(r, y, .clock, "Recent", t.kind == .recent, "", .recent, 0);
    if (cfg.pins.items.len > 0) {
        y = section(r, y, "Favorites");
        for (cfg.pins.items, 0..) |p, i| y = row(r, y, .star, fsx.base(p), t.kind == .dir and std.mem.eql(u8, t.path, p), p, .pin, i);
    }
    y = section(r, y, "Drives and devices");
    if (app.drives) |d| for (d.list, 0..) |v, i| {
        const y0 = y;
        const ic: Icon = if (v.phone) .phone else if (v.remote) .net else if (v.removable) .usb else .drive;
        const on = t.kind == .dir and v.path.len > 0 and std.mem.eql(u8, t.path, v.path);
        const bar_h: i32 = if (v.path.len > 0 and v.total > 0) S(9) else 0;
        const whole: Rect = .{ .x = r.x + S(6), .y = y0, .w = r.w - S(12), .h = S(30) + bar_h };
        if (hot(whole)) {
            c.frame(whole, S(5), gfx.mix(th.panel, accent, 130), gfx.mix(th.panel, accent, 40));
            tip_now = i;
            tip_y = y0;
        }
        hit(whole, .drive, i, 0);
        y = row(r, y, ic, if (v.label.len > 0) v.label else "Device", on, v.path, .drive, i);
        if (v.path.len == 0) {
            const mw = text.width("Mount", fs - S(2), false) + S(12);
            const m: Rect = .{ .x = r.x + r.w - mw - S(10), .y = y0 + S(5), .w = mw, .h = S(20) };
            c.frame(m, S(4), th.line, if (hot(m)) th.hover else th.panel);
            _ = small(m.x + S(6), m.y, m.h, "Mount", th.fg, mw);
            hit(m, .drive, i, 0);
            explain(m, "Mount this drive and open it", "");
        } else if (v.path.len > 1) {
            const e: Rect = .{ .x = r.x + r.w - S(34), .y = y0 + S(2), .w = S(26), .h = S(26) };
            if (hot(e)) c.round(e, S(4), th.hover);
            explain(e, if (v.removable) "Eject: finish writing, unmount and power off, so it is safe to unplug" else if (v.remote or v.phone) "Disconnect" else "Unmount this drive", "");
            gfx.icon(&c, .eject, e.x + S(6), e.y + S(6), S(14), th.dim);
            hit(e, .eject, i, 0);
        }
        if (v.path.len > 0 and v.total > 0) {
            const bar: Rect = .{ .x = r.x + S(40), .y = y, .w = r.w - S(54), .h = S(3) };
            c.round(bar, S(1), th.line);
            const used = v.total - @min(v.free, v.total);
            const frac = @as(f64, @floatFromInt(used)) / @as(f64, @floatFromInt(v.total));
            c.round(.{ .x = bar.x, .y = bar.y, .w = @intFromFloat(@as(f64, @floatFromInt(bar.w)) * frac), .h = bar.h }, S(1), if (frac > 0.92) 0xd9534f else accent);
            y += S(9);
        }
    };
    const nr: Rect = .{ .x = r.x + S(6), .y = y, .w = r.w - S(12), .h = S(30) };
    if (hot(nr)) c.round(nr, S(5), th.hover);
    gfx.icon(&c, .net, nr.x + S(8), y + S(7), S(16), th.dim);
    _ = label(nr.x + S(34), y, nr.h, "Connect to server…", th.dim, nr.w - S(40));
    hit(nr, .cmd, @intFromEnum(Cmd.connect), 0);
    explain(nr, "Open a folder on another computer: SMB, SFTP, FTP or WebDAV", "");
    side_total = y + S(38) + side_scroll - r.y;
}
fn section(r: Rect, y: i32, s: []const u8) i32 {
    _ = text.draw(&c, r.x + S(14), y + S(10), S(22), s, fs - S(2), th.dim, true, r.w - S(20));
    return y + S(34);
}
fn row(r: Rect, y: i32, ic: Icon, s: []const u8, on: bool, path: []const u8, act: Act, i: usize) i32 {
    const b: Rect = .{ .x = r.x + S(6), .y = y, .w = r.w - S(12), .h = S(30) };
    // A drive under the pointer keeps its hover frame, also when it is open.
    if (on and !(act == .drive and hot(b))) c.round(b, S(5), gfx.mix(th.panel, accent, 56)) else if ((hot(b) and act != .drive) or (path.len > 0 and dropping(path))) c.round(b, S(5), th.hover);
    if (on) c.round(.{ .x = b.x, .y = b.y + S(8), .w = S(3), .h = b.h - S(16) }, S(1), accent);
    gfx.icon(&c, ic, b.x + S(9), y + S(7), S(16), if (on) accent else th.dim);
    _ = label(b.x + S(34), y, b.h, s, th.fg, b.w - S(if (act == .drive) 66 else 40));
    hit(b, act, i, 0);
    // A drive shows its card instead.
    explain(b, switch (act) {
        .place, .pin => path,
        .trash => "Deleted files wait here until you empty it",
        .recent => "Files you opened lately. Turn this off in Settings",
        else => "",
    }, "");
    return y + S(31);
}

// ---------------------------------------------------------------- file panes

fn pane(p: usize, r: Rect) void {
    const pn = &app.panes[p];
    const t = app.tabOf(p);
    const active = p == app.side;
    hit(r, .bg, 0, p);
    // Tabs
    // One place at a time in the picker, so no tabs.
    const thh = if (chooser.on) 0 else S(34);
    if (thh > 0) c.fill(.{ .x = r.x, .y = r.y, .w = r.w, .h = thh }, th.panel);
    const n: i32 = @intCast(pn.tabs.items.len);
    const tw = @max(S(40), @min(S(190), @divTrunc(r.w - S(40), n)));
    const first: i32 = @max(0, @as(i32, @intCast(pn.active)) + 1 - @max(1, @divTrunc(r.w - S(40), tw)));
    var x = r.x + S(4);
    for (pn.tabs.items, 0..) |q, i| {
        if (i < first or thh == 0) continue;
        if (x + tw > r.x + r.w - S(34)) break;
        const b: Rect = .{ .x = x, .y = r.y + S(4), .w = tw - S(3), .h = thh - S(4) };
        const on = i == pn.active;
        if (on) {
            c.round(b, S(6), th.bg);
            c.fill(.{ .x = b.x, .y = b.y + S(12), .w = b.w, .h = b.h - S(12) }, th.bg);
            c.round(.{ .x = b.x + S(8), .y = b.y, .w = b.w - S(16), .h = S(2) }, 1, if (active) accent else th.line);
        } else if (hot(b)) c.round(b, S(6), th.hover);
        _ = label(b.x + S(11), b.y, b.h, q.title(), if (on) th.fg else th.dim, b.w - S(36));
        hit(b, .tab, i, p);
        explain(b, if (q.kind == .dir) q.path else q.title(), "");
        if (tw > S(70)) {
            const k: Rect = .{ .x = b.x + b.w - S(25), .y = b.y + S(5), .w = S(20), .h = S(20) };
            if (hot(k)) c.round(k, S(4), th.line);
            if (on or hot(b)) gfx.icon(&c, .close, k.x + S(4), k.y + S(4), S(12), th.dim);
            hit(k, .tab_close, i, p);
            explain(k, "Close tab", if (on) "Ctrl+W" else "");
        }
        x += tw;
    }
    const plus: Rect = .{ .x = x, .y = r.y + S(6), .w = S(26), .h = S(24) };
    if (thh > 0) {
        if (hot(plus)) c.round(plus, S(4), th.hover);
        gfx.icon(&c, .plus, plus.x + S(6), plus.y + S(5), S(14), th.dim);
        hit(plus, .tab_new, 0, p);
        explainCmd(plus, .new_tab);
    }

    var a: Rect = .{ .x = r.x, .y = r.y + thh, .w = r.w, .h = r.h - thh };
    if (t.kind == .trash and t.all.items.len > 0) {
        const bar: Rect = .{ .x = a.x, .y = a.y, .w = a.w, .h = S(38) };
        _ = label(bar.x + S(12), bar.y, bar.h, "Select items to restore them.", th.dim, bar.w - S(140));
        button(.{ .x = bar.x + bar.w - S(116), .y = bar.y + S(5), .w = S(106), .h = S(28) }, "Empty trash", false, .cmd, @intFromEnum(Cmd.empty_trash));
        a.y += bar.h;
        a.h -= bar.h;
    }
    if (t.view == .details) {
        header(a, t, p);
        a.y += S(28);
        a.h -= S(28);
    }
    t.area = a;
    items(a, t, p, active);
}

const Cols = struct { name: i32, size: i32, kind: i32, date: i32 };
fn columns(w: i32, t: *const app.Tab) Cols {
    var r: Cols = .{ .name = 0, .size = S(86), .kind = S(if (t.kind == .dir) 130 else 260), .date = S(132) };
    if (w < S(560)) r.kind = if (t.kind == .dir) 0 else @divTrunc(w, 3);
    if (w < S(420)) r.date = 0;
    r.name = w - r.size - r.kind - r.date - S(12);
    return r;
}
fn header(a: Rect, t: *app.Tab, p: usize) void {
    const k = columns(a.w, t);
    var x = a.x;
    const ws = [_]i32{ k.name, k.size, k.kind, k.date };
    const noted = t.kind != .dir;
    const names = [_][]const u8{ "Name", "Size", if (t.kind == .trash) "Original folder" else if (noted) "Folder" else "Type", "Modified" };
    for (ws, names, 0..) |w, n, i| {
        if (w == 0) continue;
        const r: Rect = .{ .x = x, .y = a.y, .w = w, .h = S(28) };
        const by: fsx.Sort = @enumFromInt(i);
        if (hot(r)) c.fill(r, th.hover);
        const on = t.order.by == by;
        const lw = @min(text.width(n, fs - S(1), on), w - S(20));
        const lx = if (i == 1) r.x + w - lw - S(16) else r.x + S(if (i == 0) 12 else 10);
        _ = text.draw(&c, lx, r.y, r.h, n, fs - S(1), if (on) th.fg else th.dim, on, lw + 1);
        if (on) gfx.icon(&c, if (t.order.desc) .down else .up, lx + lw + S(3), r.y + S(9), S(10), accent);
        hit(r, .header, i, p);
        explain(r, if (on) app.tmp("{s} first. Click to turn around", .{@as([]const u8, switch (i) {
            1 => if (t.order.desc) "Largest" else "Smallest",
            3 => if (t.order.desc) "Newest" else "Oldest",
            else => if (t.order.desc) "Z" else "A",
        })}) else switch (i) {
            0 => "Sort by name",
            1 => "Sort by size",
            2 => if (noted) "Sort by folder" else "Sort by type",
            else => "Sort by date",
        }, "");
        x += w;
    }
    c.fill(.{ .x = a.x, .y = a.y + S(28) - 1, .w = a.w, .h = 1 }, th.line);
}

fn metrics(t: *app.Tab, w: i32) void {
    switch (t.view) {
        .details => {
            t.cols = 1;
            t.cw = w;
            t.ch = S(28);
        },
        .list => {
            t.cols = @max(1, @divTrunc(w - S(12), S(230)));
            t.cw = @divTrunc(w - S(12), t.cols);
            t.ch = S(28);
        },
        .icons => {
            const z = S(cfg.s.icon_size);
            t.cols = @max(1, @divTrunc(w - S(16), z + S(28)));
            t.cw = @divTrunc(w - S(16), t.cols);
            t.ch = z + S(46);
        },
    }
    var y: i32 = if (t.view == .icons) S(6) else S(2);
    for (t.blocks.items) |*b| {
        if (b.name.len > 0) y += S(32);
        b.y = y;
        const n: i32 = @intCast(b.end - b.start);
        y += @divTrunc(n + t.cols - 1, t.cols) * t.ch;
    }
    t.total_h = y + S(8);
}
/// Where item `i` sits, in content coordinates.
pub fn cell(t: *app.Tab, i: usize) Rect {
    for (t.blocks.items) |b| {
        if (i < b.start or i >= b.end) continue;
        const k: i32 = @intCast(i - b.start);
        return .{ .x = @rem(k, t.cols) * t.cw + (if (t.view == .icons) S(6) else if (t.view == .list) S(4) else 0), .y = b.y + @divTrunc(k, t.cols) * t.ch, .w = t.cw, .h = t.ch };
    }
    return .{};
}
/// Selects what the rubber band touches, only looking at rows it covers.
pub fn inBand(t: *app.Tab, r: Rect, ctx: anytype) void {
    for (t.blocks.items) |b| {
        if (b.end == b.start) continue;
        const n: i32 = @intCast(b.end - b.start);
        const rows = @divTrunc(n + t.cols - 1, t.cols);
        const r0 = std.math.clamp(@divFloor(r.y - b.y, t.ch), 0, rows);
        const r1 = std.math.clamp(@divFloor(r.y + r.h - b.y, t.ch) + 1, 0, rows);
        var i = r0 * t.cols;
        while (i < @min(n, r1 * t.cols)) : (i += 1) {
            const k = b.start + @as(usize, @intCast(i));
            const q = cell(t, k).cut(r);
            if (q.w > 0 and q.h > 0) ctx.add(k);
        }
    }
}

fn items(a: Rect, t: *app.Tab, p: usize, active: bool) void {
    const old = c.push(a);
    defer c.clip = old;
    metrics(t, a.w);
    if (t.reveal and t.cursor < t.vis.items.len) {
        const q = cell(t, t.cursor);
        if (q.y < t.scroll) t.scroll = q.y - S(4);
        if (q.y + q.h > t.scroll + a.h) t.scroll = q.y + q.h - a.h + S(4);
    }
    t.reveal = false;
    t.scroll = std.math.clamp(t.scroll, 0, @max(0, t.total_h - a.h));
    hit(a, .bg, 1, p);
    if (dropping("\x00here") and active) c.shade(a, accent, 16);

    if (t.vis.items.len == 0) {
        const s = if (t.loading != 0) (if (app.now - t.loading > 2000) "This place isn't answering. You can keep working and come back" else "Loading…") else if (t.err.len > 0) app.tmp("Can't open this folder: {s}", .{t.err}) else if (t.filter.buf.items.len > 0) "Nothing matches the filter. Press Enter to search subfolders" else if (chooser.on and t.all.items.len > 0) (if (chooser.mode == .folder) "No folders in here" else "No files of this type here") else if (t.search) |q| (if (q.done.load(.acquire)) (if (t.dups) "No duplicate files found" else "Nothing found") else "Searching…") else if (t.kind == .trash) "Trash is empty" else "This folder is empty";
        centered(.{ .x = a.x + S(10), .y = a.y + @divTrunc(a.h, 3), .w = a.w - S(20), .h = S(30) }, s, th.dim, false);
        return;
    }
    for (t.blocks.items) |b| {
        if (b.name.len > 0) {
            const y = a.y + b.y - t.scroll - S(28);
            if (y < a.y + a.h and y > a.y - S(30)) {
                const w = text.draw(&c, a.x + S(12), y, S(26), b.name, fs, accent, true, a.w - S(100));
                _ = small(a.x + S(20) + w, y, S(26), app.tmp("{d}", .{b.end - b.start}), th.dim, S(80));
            }
        }
        const n: i32 = @intCast(b.end - b.start);
        const r0 = @max(0, @divFloor(t.scroll - b.y, t.ch));
        const r1 = @divFloor(t.scroll + a.h - b.y, t.ch) + 1;
        var i = r0 * t.cols;
        while (i < @min(n, r1 * t.cols)) : (i += 1) {
            const k = b.start + @as(usize, @intCast(i));
            var q = cell(t, k);
            q.x += a.x;
            q.y += a.y - t.scroll;
            item(t, k, q, p, active);
        }
    }
    if (band) |bb| if (active) {
        const q: Rect = .{ .x = bb.x + a.x, .y = bb.y + a.y - t.scroll, .w = bb.w, .h = bb.h };
        c.shade(q, accent, 50);
        for ([_]Rect{ .{ .x = q.x, .y = q.y, .w = q.w, .h = 1 }, .{ .x = q.x, .y = q.y + q.h - 1, .w = q.w, .h = 1 }, .{ .x = q.x, .y = q.y, .w = 1, .h = q.h }, .{ .x = q.x + q.w - 1, .y = q.y, .w = 1, .h = q.h } }) |l| c.fill(l, accent);
    };
    if (t.total_h > a.h) {
        const track: Rect = .{ .x = a.x + a.w - S(12), .y = a.y, .w = S(12), .h = a.h };
        const hh = @max(S(28), @as(i32, @intCast(@divTrunc(@as(i64, a.h) * a.h, t.total_h))));
        const yy: i32 = @intCast(@divTrunc(@as(i64, a.h - hh) * t.scroll, @max(1, t.total_h - a.h)));
        const fat = hot(track);
        c.round(.{ .x = track.x + S(if (fat) 3 else 6), .y = a.y + yy + S(2), .w = S(if (fat) 7 else 4), .h = hh - S(4) }, S(3), if (fat) th.dim else gfx.mix(th.bg, th.dim, 130));
        hit(track, .scroll, 0, p);
    }
}

fn shown(e: *const app.Entry) []const u8 {
    if (cfg.s.extensions or e.dir) return e.name;
    const x = std.fs.path.extension(e.name);
    return e.name[0 .. e.name.len - x.len];
}

fn item(t: *app.Tab, k: usize, r: Rect, p: usize, active: bool) void {
    const e = t.at(k);
    if (!e.stated and !t.remote) fsx.fill(t.path, e);
    const cursor = active and k == t.cursor and app.focus == .list;
    const renaming = app.rename_tab == t and app.focus == .rename and k == t.cursor;
    const b: Rect = if (t.view == .details) .{ .x = r.x + S(4), .y = r.y, .w = r.w - S(16), .h = r.h } else .{ .x = r.x + S(2), .y = r.y + 1, .w = r.w - S(4), .h = r.h - 2 };
    const full = if (e.dir and drop_path.len > 0) t.full(app.frame.allocator(), e) else "";
    if (full.len > 0 and dropping(full)) c.frame(b, S(5), accent, sel_col) else if (e.selected) c.round(b, S(5), if (active) sel_col else th.hover) else if (hot(b) and band == null) c.round(b, S(5), gfx.mix(th.bg, th.hover, 170));
    if (cursor and !e.selected) c.frame(b, S(5), th.line, if (hot(b)) th.hover else th.bg);
    const cut = app.clip_cut and app.owns_clip and !t.remote and isCut(t, e);
    const fg = if (e.name[0] == '.' or cut) gfx.mix(th.bg, th.fg, 150) else th.fg;
    hit(r, .item, k, p);

    if (t.view == .icons) {
        const z = S(cfg.s.icon_size);
        const pbox: Rect = .{ .x = r.x + @divTrunc(r.w - z, 2), .y = r.y + S(6), .w = z, .h = z };
        picture(t, e, pbox, cut);
        const name = shown(e);
        const lh = S(17);
        const w = r.w - S(12);
        if (renaming) return renameField(.{ .x = r.x + S(2), .y = pbox.y + z + S(4), .w = r.w - S(4), .h = S(26) });
        // Up to two lines, the second with an ellipsis.
        const cutat = wrap(name, w);
        const l1 = name[0..cutat];
        const w1 = @min(text.width(l1, fs, false), w);
        _ = label(r.x + @divTrunc(r.w - w1, 2), pbox.y + z + S(3), lh, l1, fg, w);
        if (cutat < name.len) {
            const l2 = std.mem.trimLeft(u8, name[cutat..], " ");
            const w2 = @min(text.width(l2, fs, false), w);
            if (text.width(l2, fs, false) > w) explain(b, name, "");
            _ = label(r.x + @divTrunc(r.w - w2, 2), pbox.y + z + S(3) + lh, lh, l2, fg, w);
        }
        return;
    }
    const z = S(18);
    icon(e, r.x + S(12), r.y + @divTrunc(r.h - z, 2), z);
    const nx = r.x + S(38);
    if (t.view == .list) {
        if (renaming) return renameField(.{ .x = nx - S(6), .y = r.y + 1, .w = r.x + r.w - nx, .h = r.h - 2 });
        if (text.width(shown(e), fs, false) > r.x + r.w - nx - S(6)) explain(b, shown(e), "");
        _ = label(nx, r.y, r.h, shown(e), fg, r.x + r.w - nx - S(6));
        return;
    }
    const k2 = columns(r.w, t);
    if (renaming) renameField(.{ .x = nx - S(6), .y = r.y + 1, .w = r.x + k2.name - nx, .h = r.h - 2 }) else {
        const room = r.x + k2.name - nx - S(8);
        if (hot(b) and text.width(shown(e), fs, false) > room) explain(.{ .x = nx, .y = b.y, .w = room, .h = b.h }, shown(e), "");
        _ = label(nx, r.y, r.h, shown(e), fg, room);
    }
    var x = r.x + k2.name;
    var sb: [48]u8 = undefined;
    if (!e.dir or e.sized) {
        const s = fsx.human(e.size, &sb);
        const w = text.width(s, fs - S(1), false);
        _ = text.draw(&c, x + k2.size - w - S(16), r.y, r.h, s, fs - S(1), th.dim, false, k2.size);
    }
    x += k2.size;
    if (k2.kind > 0) {
        const s = if (t.kind == .dir) fsx.typeName(e, &sb) else e.note;
        _ = text.draw(&c, x + S(10), r.y, r.h, s, fs - S(1), th.dim, false, k2.kind - S(16));
        // The place of a search result or of something in the trash.
        if (t.kind != .dir and hot(b) and text.width(s, fs - S(1), false) > k2.kind - S(16)) {
            const q: Rect = .{ .x = x, .y = r.y, .w = k2.kind, .h = r.h };
            hit(q, .item, k, p);
            explain(q, s, "");
        }
    }
    x += k2.kind;
    if (k2.date > 0) _ = text.draw(&c, x + S(10), r.y, r.h, fsx.date(e.mtime, &sb), fs - S(1), th.dim, false, k2.date - S(12));
}
fn renameField(r: Rect) void {
    c.frame(r, S(4), accent, th.field);
    edit(r.inset(1), &app.rename, true, "", false);
    hit(r, .rename, 0, 0);
}
fn isCut(t: *app.Tab, e: *const app.Entry) bool {
    if (app.clip.items.len == 0 or app.clip.items.len > 200) return false;
    const f = t.full(app.frame.allocator(), e);
    for (app.clip.items) |q| if (std.mem.eql(u8, q, f)) return true;
    return false;
}
fn wrap(s: []const u8, w: i32) usize {
    if (text.width(s, fs, false) <= w) return s.len;
    const n = @max(1, text.hit(s, fs, w - S(4)));
    if (n >= s.len) return s.len;
    // Prefer to break after a space, dash, dot or underscore.
    var i = n;
    while (i > n / 2) : (i -= 1) if (std.mem.indexOfScalar(u8, " -_.", s[i - 1]) != null) return i;
    return n;
}

fn icon(e: *const app.Entry, x: i32, y: i32, z: i32) void {
    if (e.dir) gfx.icon(&c, .folder, x, y, z, gfx.folder_col) else {
        const i = fsx.catInfo(fsx.category(e.name));
        gfx.fileIcon(&c, i.icon, x, y, z, if (cfg.s.dark) i.col else gfx.mix(i.col, 0, 50), th.bg);
    }
    if (e.link) {
        const s = @max(S(10), @divTrunc(z, 4));
        const b: Rect = .{ .x = x, .y = y + z - s, .w = s, .h = s };
        c.round(b, S(2), if (e.broken) 0xd9534f else th.raised);
        gfx.icon(&c, .link, b.x, b.y, s, if (e.broken) 0xffffff else th.fg);
    }
}
fn picture(t: *app.Tab, e: *const app.Entry, r: Rect, cut: bool) void {
    if (cfg.s.thumbnails and !e.dir and !t.remote and e.size > 0 and thumbs.canPreview(e.name)) {
        if (thumbs.get(.{ .path = t.full(app.frame.allocator(), e), .mtime = e.mtime, .size = e.size, .px = r.w })) |th2| if (!th2.failed) {
            const x = r.x + @divTrunc(r.w - th2.w, 2);
            const y = r.y + r.h - th2.h;
            c.image(x, y, th2.w, th2.h, th2.px);
            if (cut) c.shade(.{ .x = x, .y = y, .w = th2.w, .h = th2.h }, th.bg, 130);
            if (fsx.category(e.name) == .video) {
                const s = @max(S(16), @divTrunc(r.w, 5));
                const cx: f32 = @floatFromInt(r.x + @divTrunc(r.w, 2));
                const cy: f32 = @floatFromInt(y + @divTrunc(th2.h, 2));
                c.disc(cx, cy, @floatFromInt(@divTrunc(s * 3, 4)), 0x17191e);
const q: f32 = @floatFromInt(s);
                var k: f32 = 0;
                while (k <= 1) : (k += 0.1) c.line(cx - 0.22 * q + 0.55 * q * k, cy - 0.32 * q * (1 - k), cx - 0.22 * q + 0.55 * q * k, cy + 0.32 * q * (1 - k), 0.1 * q, 0xffffff);
            }
            return;
        };
    }
    icon(e, r.x, r.y, r.w);
}

// ---------------------------------------------------------------- preview and status

fn preview(r: Rect) void {
    c.fill(r, th.panel);
    const old = c.push(r);
    defer c.clip = old;
    const t = app.cur();
    const x = r.x + S(16);
    const w = r.w - S(32);
    var y = r.y + S(16);
    const e = app.one() orelse {
        const s = if (t.nsel > 1) app.tmp("{d} items selected", .{t.nsel}) else "Select a file to preview it";
        return centered(.{ .x = x, .y = r.y + @divTrunc(r.h, 3), .w = w, .h = S(30) }, s, th.dim, false);
    };
    const boxh = @min(w, @divTrunc(r.h, 2));
    const local = !t.remote and !e.dir and e.size > 0;
    var pic: ?*const thumbs.Thumb = null;
    var txt: ?*const thumbs.Thumb = null;
    if (local) {
        const path = t.full(app.frame.allocator(), e);
        const cat = fsx.category(e.name);
        if (thumbs.canPreview(e.name)) pic = thumbs.get(.{ .path = path, .mtime = e.mtime, .size = e.size, .px = @max(S(260), @min(w, S(900))) }) else if (cat == .document or cat == .code or cat == .other)
            txt = thumbs.get(.{ .path = path, .mtime = e.mtime, .size = e.size, .px = 0, .text = true });
    }
    if (txt != null and !txt.?.failed) {
        const b: Rect = .{ .x = x, .y = y, .w = w, .h = @divTrunc(r.h * 6, 10) };
        c.frame(b, S(5), th.line, th.field);
        const o2 = c.push(b.inset(S(8)));
        var ly = b.y + S(8);
        var it = std.mem.splitScalar(u8, txt.?.text, '\n');
        while (it.next()) |l| {
            if (ly > b.y + b.h) break;
            _ = text.draw(&c, b.x + S(10), ly, S(17), std.mem.trimRight(u8, l[0..@min(l.len, 400)], "\r"), fs - S(1), th.fg, false, b.w * 2);
            ly += S(17);
        }
        c.clip = o2;
        y += b.h + S(14);
    } else {
        const pw = if (pic) |q| q.w else 0;
        if (pic != null and !pic.?.failed) {
            const q = pic.?;
            c.image(x + @divTrunc(w - pw, 2), y, q.w, q.h, q.px);
            y += q.h + S(14);
        } else {
            const z = @min(boxh, S(110));
            icon(e, x + @divTrunc(w - z, 2), y + S(20), z);
            y += z + S(44);
        }
    }
    // Name on up to three lines
    var rest = e.name;
    var ln: usize = 0;
    while (rest.len > 0 and ln < 3) : (ln += 1) {
        const n = if (ln == 2) rest.len else wrap(rest, w - S(12));
        _ = strong(x, y, S(20), rest[0..n], th.fg, w);
        rest = rest[n..];
        y += S(20);
    }
    y += S(8);
    var b1: [48]u8 = undefined;
    var b2: [48]u8 = undefined;
    var b3: [48]u8 = undefined;
    y = fact(x, y, w, "Type", fsx.typeName(e, &b1));
    if (!e.dir or e.sized) y = fact(x, y, w, "Size", fsx.human(e.size, &b2));
    if (pic) |q| if (q.ow > 0) {
        y = fact(x, y, w, "Dimensions", app.tmp("{d} × {d}", .{ q.ow, q.oh }));
    };
    y = fact(x, y, w, "Modified", fsx.date(e.mtime, &b3));
    if (e.note.len > 0) y = fact(x, y, w, "Folder", e.note);
}
fn fact(x: i32, y: i32, w: i32, k: []const u8, v: []const u8) i32 {
    _ = label(x, y, S(22), k, th.dim, S(90));
    _ = label(x + S(96), y, S(22), v, th.fg, w - S(96));
    const r: Rect = .{ .x = x + S(96), .y = y, .w = w - S(96), .h = S(22) };
    if (text.width(v, fs, false) > r.w) {
        hit(r, .none, 0, 0);
        explain(r, app.frame.allocator().dupe(u8, v) catch "", "");
    }
    return y + S(22);
}

var space_path: []const u8 = "";
var space_at: i64 = 0;
var space_txt: []const u8 = "";
fn freeSpace(t: *app.Tab) []const u8 {
    if (t.remote or t.kind != .dir) return "";
    if (!std.mem.eql(u8, space_path, t.path) or app.now - space_at > 3000) {
        app.gpa.free(space_path);
        space_path = fsx.dupe(t.path);
        space_at = app.now;
        app.gpa.free(space_txt);
        space_txt = "";
        var a: [24]u8 = undefined;
        var b: [24]u8 = undefined;
        if (fsx.space(t.path)) |s| if (s.total > 0) {
            space_txt = std.fmt.allocPrint(app.gpa, "{s} free of {s}", .{ fsx.human(s.free, &a), fsx.human(s.total, &b) }) catch "";
        };
    }
    return space_txt;
}

fn status(r: Rect) void {
    c.fill(r, th.panel);
    c.fill(.{ .y = r.y, .w = r.w, .h = 1 }, th.line);
    const t = app.cur();
    var b: [48]u8 = undefined;
    var x = S(14);
    var right = r.w - S(14);
    const act = ops.active();
    if (act.job) |j| if (app.now - j.started > 250) {
        const total = j.total.load(.monotonic);
        const done = j.done.load(.monotonic);
        const xr: Rect = .{ .x = right - S(20), .y = r.y + S(4), .w = S(20), .h = S(20) };
        if (hot(xr)) c.round(xr, S(4), th.hover);
        gfx.icon(&c, .close, xr.x + S(4), xr.y + S(4), S(12), th.fg);
        hit(xr, .cancel_job, 0, 0);
        explain(xr, app.tmp("Cancel: {s}", .{j.title}), "");
        right -= S(28);
        const bar: Rect = .{ .x = right - S(140), .y = r.y + S(12), .w = S(140), .h = S(5) };
        c.round(bar, S(2), th.line);
        var note: []const u8 = j.title;
        if (total > 0) {
            const f = @min(1, @as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(total)));
            c.round(.{ .x = bar.x, .y = bar.y, .w = @intFromFloat(@as(f64, @floatFromInt(bar.w)) * f), .h = bar.h }, S(2), accent);
            const secs = @as(f64, @floatFromInt(@max(1, app.now - j.started))) / 1000;
            const rate = @as(f64, @floatFromInt(done)) / secs;
            note = if (j.kind == .delete) app.tmp("{s} {d} of {d}", .{ j.title, done, total }) else app.tmp("{s} {d:.0}%, {s}/s", .{ j.title, f * 100, fsx.human(@intFromFloat(rate), &b) });
        }
        if (j.settling.load(.acquire)) note = "Finishing the last writes to the drive";
        if (act.waiting > 0) note = app.tmp("{s}, {d} waiting", .{ note, act.waiting });
        const nw = text.width(note, fs - S(1), false);
        _ = text.draw(&c, bar.x - nw - S(10), r.y, r.h, note, fs - S(1), th.fg, false, nw + 1);
        right = bar.x - nw - S(26);
    };
    if (t.view == .icons and act.job == null) {
        const bar: Rect = .{ .x = right - S(110), .y = r.y, .w = S(110), .h = r.h };
        slider(bar, cfg.s.icon_size, .status_slider);
        explain(bar, "Icon size", "Ctrl++  Ctrl+-");
        right -= S(130);
    }
    if (app.updated and !chooser.on) {
        const s = "New version installed: restart";
        const w = text.width(s, fs - S(2), true) + S(20);
        const q: Rect = .{ .x = right - w, .y = r.y + S(4), .w = w, .h = r.h - S(7) };
        c.round(q, S(5), if (hot(q)) gfx.mix(accent, th.fg, 30) else accent);
        _ = text.draw(&c, q.x + S(10), q.y, q.h, s, fs - S(2), onAccent(), true, w);
        hit(q, .restart, 0, 0);
        explain(q, "Closes this window and opens the new version with the same tabs", "");
        right -= w + S(14);
    }
    x += small(x, r.y, r.h, app.tmp("{d} item{s}", .{ t.vis.items.len, if (t.vis.items.len == 1) "" else "s" }), th.dim, right - x) + S(18);
    if (t.nsel > 0) x += small(x, r.y, r.h, if (t.sel_unknown == 0) app.tmp("{d} selected, {s}", .{ t.nsel, fsx.human(t.sel_bytes, &b) }) else if (t.sel_unknown == t.nsel) app.tmp("{d} selected", .{t.nsel}) else app.tmp("{d} selected, {s} without the folder{s}", .{ t.nsel, fsx.human(t.sel_bytes, &b), plural(t.sel_unknown) }), th.fg, right - x) + S(18);
    if (t.search) |s| {
        const d = s.done.load(.acquire);
        x += small(x, r.y, r.h, if (t.all.items.len >= scan.max_results) "Stopped at 50,000 results" else if (d) app.tmp("Looked at {d} files", .{s.scanned.load(.monotonic)}) else app.tmp("Searching… {d} files", .{s.scanned.load(.monotonic)}), th.dim, right - x) + S(18);
    }
    const f = freeSpace(t);
    const fw = text.width(f, fs - S(2), false);
    if (right - fw > x) _ = small(right - fw, r.y, r.h, f, th.dim, fw + 1);
}
pub var slide: Rect = .{};
fn slider(r: Rect, v: i32, act: Act) void {
    slide = r;
    const y = r.y + @divTrunc(r.h, 2);
    c.round(.{ .x = r.x, .y = y - S(1), .w = r.w, .h = S(3) }, S(1), th.line);
    const x = r.x + @divTrunc((r.w) * (v - 32), 256 - 32);
    c.disc(@floatFromInt(x), @floatFromInt(y), @floatFromInt(S(6)), accent);
    hit(.{ .x = r.x - S(8), .y = r.y, .w = r.w + S(16), .h = r.h }, act, 0, 0);
}

fn drawToast(w: i32, bottom: i32) void {
    if (app.toast.len == 0 or app.now > app.toast_until) return;
    const uw: i32 = if (app.toast_undo) S(62) else 0;
    const tw = @min(text.width(app.toast, fs, false), w - S(80) - uw);
    const r: Rect = .{ .x = @divTrunc(w - tw - S(32) - uw, 2), .y = bottom - S(50), .w = tw + S(32) + uw, .h = S(38) };
    c.frame(r, S(8), th.line, if (cfg.s.dark) 0x26303f else 0x222a37);
    _ = label(r.x + S(16), r.y, r.h, app.toast, 0xf2f3f5, tw + 1);
    hit(r, .none, 0, 0);
    if (app.toast_undo) {
        const b: Rect = .{ .x = r.x + r.w - S(66), .y = r.y + S(5), .w = S(60), .h = S(28) };
        if (hot(b)) c.round(b, S(5), 0x3a475c);
        centered(b, "Undo", gfx.mix(accent, 0xffffff, 60), true);
        hit(b, .undo, 0, 0);
    }
}

// ---------------------------------------------------------------- overlays

fn box(w0: i32, h: i32, title: []const u8) Rect {
    c.shade(.{ .w = c.w, .h = c.h }, 0, 110);
    hits.clearRetainingCapacity();
    hit(.{ .w = c.w, .h = c.h }, .dismiss, 0, 0);
    const w = @min(w0, c.w - S(20));
    const r: Rect = .{ .x = @divTrunc(c.w - w, 2), .y = @max(S(10), @divTrunc(c.h - h, 3)), .w = w, .h = h };
    c.frame(r, S(10), th.line, if (cfg.s.dark) th.panel else th.bg);
    hit(r, .overlay, 0, 0);
    if (title.len > 0) _ = text.draw(&c, r.x + S(20), r.y + S(14), S(28), title, fs + S(3), th.fg, true, w - S(40));
    return r;
}

pub var menu_items: std.ArrayList(?Cmd) = .empty;
fn menu() void {
    hits.clearRetainingCapacity();
    hit(.{ .w = c.w, .h = c.h }, .dismiss, 0, 0);
    const w = S(270);
    var h: i32 = S(10);
    for (menu_items.items) |m| h += if (m == null) S(9) else S(28);
    const r: Rect = .{ .x = std.math.clamp(app.ov_x, 0, @max(0, c.w - w - S(4))), .y = std.math.clamp(app.ov_y, 0, @max(0, c.h - h - S(4))), .w = w, .h = h };
    c.shade(.{ .x = r.x + S(3), .y = r.y + S(4), .w = w, .h = h }, 0, 60);
    c.frame(r, S(7), th.line, if (cfg.s.dark) th.raised else th.bg);
    hit(r, .overlay, 0, 0);
    var y = r.y + S(5);
    for (menu_items.items, 0..) |m, i| {
        const cmd = m orelse {
            c.fill(.{ .x = r.x + S(10), .y = y + S(4), .w = w - S(20), .h = 1 }, th.line);
            y += S(9);
            continue;
        };
        const q: Rect = .{ .x = r.x + S(5), .y = y, .w = w - S(10), .h = S(28) };
        const n = app.info(cmd);
        const ok = app.can(cmd);
        if (ok and (hot(q) or app.sel_row == i + 1)) c.round(q, S(5), if (cfg.s.dark) th.line else th.hover);
        const col = if (ok) th.fg else gfx.mix(th.raised, th.dim, 130);
        if (n.icon) |ic| gfx.icon(&c, ic, q.x + S(8), y + S(6), S(16), if (ic == .folder) gfx.folder_col else if (ok) th.dim else col);
        const kw = text.width(n.keys, fs - S(2), false);
        _ = label(q.x + S(34), y, q.h, n.label, col, q.w - kw - S(50));
        _ = small(q.x + q.w - kw - S(8), y, q.h, n.keys, th.dim, kw + 1);
        if (ok) hit(q, .menu_item, i, 0);
        y += S(28);
    }
}

pub const pick_rows = 12;
fn picker() void {
    const keep = app.pick_kind == .apps and app.pick_keys.len > 0;
    const r = box(S(520), S(62 + 34 * pick_rows) + if (keep) S(44) else 0, "");
    field(.{ .x = r.x + S(12), .y = r.y + S(12), .w = r.w - S(24), .h = S(36) }, &app.pick_edit, true, switch (app.pick_kind) {
        .commands => "Type a command or a place",
        .apps => "Open with which program?",
        .send => "Copy to which place?",
    }, false, .field, 0);
    if (app.sel_row < app.pick_scroll) app.pick_scroll = app.sel_row;
    if (app.sel_row >= app.pick_scroll + pick_rows) app.pick_scroll = app.sel_row + 1 - pick_rows;
    var y = r.y + S(56);
    if (app.picks.items.len == 0) centered(.{ .x = r.x, .y = y, .w = r.w, .h = S(34) }, "No match", th.dim, false);
    for (app.picks.items, 0..) |p, i| {
        if (i < app.pick_scroll) continue;
        if (i >= app.pick_scroll + pick_rows) break;
        const q: Rect = .{ .x = r.x + S(8), .y = y, .w = r.w - S(16), .h = S(34) };
        if (i == app.sel_row) c.round(q, S(6), sel_col) else if (hot(q)) c.round(q, S(6), th.hover);
        gfx.icon(&c, p.icon, q.x + S(10), y + S(9), S(16), if (p.icon == .folder) gfx.folder_col else if (p.icon == .chevron) th.line else th.dim);
        const dw = @min(text.width(p.detail, fs - S(2), false), S(230));
        _ = label(q.x + S(38), y, q.h, p.label, th.fg, q.w - dw - S(56));
        _ = small(q.x + q.w - dw - S(10), y, q.h, p.detail, th.dim, dw + 1);
        hit(q, .pick, i, 0);
        y += S(34);
    }
    if (keep) {
        const q: Rect = .{ .x = r.x + S(18), .y = r.y + r.h - S(40), .w = r.w - S(36), .h = S(28) };
        check(q.x, q.y, app.tmp("Always open {s} with it", .{app.pick_what}), app.pick_always, .always, 0);
        explain(q, "Off: only this once", "Tab");
    }
}

/// Wraps text at spaces. Returns the y below it.
fn para(x: i32, y0: i32, w: i32, s: []const u8, col: u32) i32 {
    var y = y0;
    var rest = s;
    while (rest.len > 0) {
        var n = rest.len;
        if (text.width(rest, fs, false) > w) {
            n = @max(1, text.hit(rest, fs, w - S(6)));
            if (std.mem.lastIndexOfScalar(u8, rest[0..n], ' ')) |sp| if (sp > n / 3) {
                n = sp + 1;
            };
        }
        _ = label(x, y, S(20), rest[0..n], col, w);
        rest = rest[n..];
        y += S(20);
    }
    return y;
}

fn confirmBox() void {
    const run = app.confirm == .run;
    const over = app.confirm == .replace;
    const r = box(S(430), S(180), if (run) "Run a program" else if (over) "Replace the file" else if (app.confirm == .empty) "Empty trash" else "Delete permanently");
    _ = para(r.x + S(20), r.y + S(50), r.w - S(40), app.confirm_text, th.fg);
    button(.{ .x = r.x + r.w - S(230), .y = r.y + r.h - S(48), .w = S(100), .h = S(32) }, "Cancel", false, .no, 0);
    button(.{ .x = r.x + r.w - S(120), .y = r.y + r.h - S(48), .w = S(100), .h = S(32) }, if (run) "Run" else if (over) "Replace" else "Delete", true, .yes, 0);
}

fn conflict(q: ops.Question) void {
    const r = box(S(520), S(250), if (q.dir) "Folder already exists" else "File already exists");
    const x = r.x + S(20);
    var y = r.y + S(50);
    _ = strong(x, y, S(22), fsx.base(q.dst), th.fg, r.w - S(40));
    y += S(26);
    var b: [2][64]u8 = undefined;
    for ([_][]const u8{ q.src, q.dst }, [_][]const u8{ "New", "Existing" }, 0..) |p, n, i| {
        // The worker is waiting and just read both, so this is quick.
        const st = fsx.lstat(p);
        const d = if (st) |s| fsx.date(s.mtime.sec, b[i][0..32]) else "";
        const z = if (st) |s| (if (fsx.isDirSt(s)) "" else fsx.human(s.size, b[i][32..])) else "";
        y = fact(x, y, r.w - S(40), n, app.tmp("{s}  {s}  in {s}", .{ d, z, fsx.parent(p) }));
    }
    y += S(8);
    check(x, y, "Do this for all remaining conflicts", answer_all, .answer_all, 0);
    const w = @divTrunc(r.w - S(40) - S(24), 4);
    for ([_][]const u8{ if (q.dir) "Merge" else "Replace", "Keep both", "Skip", "Cancel" }, [_]ops.Answer{ .replace, .both, .skip, .cancel }, 0..) |s, a, i| {
        button(.{ .x = x + @as(i32, @intCast(i)) * (w + S(8)), .y = r.y + r.h - S(50), .w = w, .h = S(32) }, s, i == 1, .answer, @intFromEnum(a));
    }
}
fn check(x: i32, y: i32, s: []const u8, on: bool, act: Act, i: usize) void {
    const b: Rect = .{ .x = x, .y = y + S(5), .w = S(18), .h = S(18) };
    c.frame(b, S(4), if (on) accent else th.dim, if (on) accent else th.field);
    if (on) gfx.icon(&c, .check, b.x + S(2), b.y + S(2), S(14), onAccent());
    const w = label(x + S(28), y, S(28), s, th.fg, S(400));
    hit(.{ .x = x, .y = y, .w = w + S(32), .h = S(28) }, act, i, 0);
}

fn plural(n: u64) []const u8 {
    return if (n == 1) "" else "s";
}
fn propsBox() void {
    const p = &app.props;
    const single = p.paths.len == 1;
    const st = p.st;
    const link = p.target.len > 0;
    const is_dir = if (st) |s| fsx.isDirSt(s) else single and p.dir;
    const perms = single and st != null and !link;
    const r = box(S(500), S(if (perms) 440 else 270), if (single) (if (p.paths[0].len == 1) "/" else fsx.base(p.paths[0])) else app.tmp("{d} items", .{p.paths.len}));
    const x = r.x + S(20);
    const w = r.w - S(40);
    var y = r.y + S(52);
    var b: [48]u8 = undefined;
    var b2: [48]u8 = undefined;
    if (single) {
        const e: app.Entry = .{ .name = fsx.base(p.paths[0]), .dir = is_dir, .link = link, .mode = if (st) |s| s.mode else 0 };
        y = fact(x, y, w, "Type", if (link) "Link" else fsx.typeName(&e, &b));
    }
    y = fact(x, y, w, "Location", fsx.parent(p.paths[0]));
    if (link) y = fact(x, y, w, "Points to", p.target);
    const t = p.sum.plus(p.now);
    // A count that has only begun must not look like an empty folder.
    const stalled = if (app.stallAt()) |at| app.now >= at else false;
    const wait = if (stalled) "Waiting for the drive…" else "Counting…";
    const lost = t.lost_dirs + t.lost_files > 0;
    const unread = lost and t.files == 0 and t.dirs == 0;
    y = fact(x, y, w, "Size", if (!p.done and t.bytes == 0) wait else if (unread) "Unknown, it couldn't be read" else app.tmp("{s}{s} ({d} bytes){s}", .{ if (p.done and lost) "At least " else "", fsx.human(t.bytes, &b2), t.bytes, if (p.done) "" else if (stalled) " so far, waiting for the drive…" else " so far…" }));
    if (is_dir or !single) y = fact(x, y, w, "Contains", if (!p.done and t.files == 0) wait else if (unread) "Unknown" else app.tmp("{d} file{s}, {d} folder{s}", .{ t.files, plural(t.files), t.dirs, plural(t.dirs) }));
    if (lost) {
        const a = if (t.lost_dirs > 0) app.tmp("{d} folder{s}", .{ t.lost_dirs, plural(t.lost_dirs) }) else "";
        const f = if (t.lost_files > 0) app.tmp("{d} file{s}", .{ t.lost_files, plural(t.lost_files) }) else "";
        y = fact(x, y, w, "Not counted", app.tmp("{s}{s}{s} that couldn't be read", .{ a, if (a.len > 0 and f.len > 0) " and " else "", f }));
    }
    var b3: [48]u8 = undefined;
    if (st) |s| {
        y = fact(x, y, w, "Modified", fsx.date(s.mtime.sec, &b3));
        y = fact(x, y, w, "Owner", p.owner);
    }
    if (perms) {
        y += S(8);
        for ([_][]const u8{ "Read", "Write", if (is_dir) "Open" else "Run" }, 0..) |n, i| _ = small(x + S(110) + @as(i32, @intCast(i)) * S(90), y, S(20), n, th.dim, S(80));
        y += S(20);
        for ([_][]const u8{ "Owner", "Group", "Everyone else" }, 0..) |n, k| {
            _ = label(x, y, S(28), n, th.fg, S(100));
            for (0..3) |i| {
                const bit: u4 = @intCast(8 - k * 3 - i);
                check(x + S(110) + @as(i32, @intCast(i)) * S(90), y, "", st.?.mode & (@as(u16, 1) << bit) != 0, .mode, bit);
            }
            y += S(28);
        }
        if (!is_dir) {
            y += S(8);
            if (p.hash.len > 0) {
                _ = label(x, y, S(28), "SHA-256", th.dim, S(80));
                _ = text.draw(&c, x + S(70), y, S(28), p.hash, fs - S(2), th.fg, false, w - S(130));
                button(.{ .x = r.x + r.w - S(76), .y = y, .w = S(56), .h = S(26) }, "Copy", false, .copy_hash, 0);
            } else button(.{ .x = x, .y = y, .w = S(180), .h = S(30) }, if (p.hashing) "Calculating…" else "Calculate SHA-256", false, .hash, 0);
        }
    }
    button(.{ .x = r.x + r.w - S(110), .y = r.y + r.h - S(46), .w = S(90), .h = S(32) }, "Close", true, .no, 0);
}

fn batchBox() void {
    const r = box(S(620), S(470), app.tmp("Rename {d} items", .{app.cur().nsel}));
    const x = r.x + S(20);
    var y = r.y + S(54);
    const w = r.w - S(40);
    for ([_][]const u8{ "Find", "Replace with", "New name" }, 0..) |n, i| {
        _ = label(x, y, S(32), n, th.dim, S(100));
        field(.{ .x = x + S(110), .y = y, .w = w - S(110), .h = S(32) }, &app.fields[i], app.focus == .field and app.field == i, "", false, .field, i);
        y += S(38);
    }
    _ = small(x + S(110), y, S(20), "{name}  {n} 1  {nn} 01  {nnn} 001  {date}. Extensions are kept.", th.dim, w - S(110));
    y += S(30);
    const t = app.cur();
    var i: usize = 0;
    for (t.vis.items) |k| {
        const e = &t.all.items[k];
        if (!e.selected) continue;
        if (i >= 7) break;
        _ = label(x, y, S(24), e.name, th.dim, @divTrunc(w, 2) - S(20));
        gfx.icon(&c, .forward, x + @divTrunc(w, 2) - S(10), y + S(6), S(12), th.dim);
        _ = label(x + @divTrunc(w, 2) + S(12), y, S(24), app.batchName(app.frame.allocator(), e, i), th.fg, @divTrunc(w, 2) - S(12));
        y += S(24);
        i += 1;
    }
    const bad = app.batchProblem();
    if (bad) |s| _ = label(x, r.y + r.h - S(48), S(32), s, 0xd9534f, w - S(210));
    button(.{ .x = r.x + r.w - S(210), .y = r.y + r.h - S(48), .w = S(90), .h = S(32) }, "Cancel", false, .no, 0);
    button(.{ .x = r.x + r.w - S(110), .y = r.y + r.h - S(48), .w = S(90), .h = S(32) }, "Rename", bad == null, .batch, 0);
}

/// Name, file type and the two buttons of the file picker.
fn chooserBar(r: Rect) void {
    c.fill(r, th.panel);
    c.fill(.{ .y = r.y, .w = r.w, .h = 1 }, th.line);
    var y = r.y + S(11);
    if (chooser.choices.items.len > 0) {
        var x = S(14);
        for (chooser.choices.items, 0..) |*q, i| {
            if (q.options.len == 0) {
                check(x, y, q.label, std.mem.eql(u8, q.value, "true"), .choice, i);
                x += text.width(q.label, fs, false) + S(50);
            } else {
                x += label(x, y, S(30), q.label, th.dim, S(220)) + S(8);
                const s = chooser.choiceLabel(q);
                const w = @min(text.width(s, fs, false), S(240)) + S(24);
                button(.{ .x = x, .y = y, .w = w, .h = S(30) }, s, false, .choice, i);
                x += w + S(20);
            }
        }
        y += S(40);
    }
    var right = r.w - S(14);
    const ok = chooser.accept_label;
    const ow = std.math.clamp(text.width(ok, fs, true) + S(32), S(92), S(200));
    button(.{ .x = right - ow, .y = y, .w = ow, .h = S(32) }, ok, true, .accept, 0);
    right -= ow + S(8);
    button(.{ .x = right - S(84), .y = y, .w = S(84), .h = S(32) }, "Cancel", false, .refuse, 0);
    right -= S(84) + S(12);
    if (chooser.filters.items.len > 0) {
        const n = chooser.filters.items[chooser.filter].name;
        const w = std.math.clamp(text.width(n, fs, false) + S(40), S(90), @min(S(230), @divTrunc(r.w, 4)));
        const q: Rect = .{ .x = right - w, .y = y, .w = w, .h = S(32) };
        c.frame(q, S(5), th.line, if (hot(q)) th.hover else th.raised);
        _ = label(q.x + S(12), q.y, q.h, n, th.fg, w - S(34));
        // A small arrow pointing down.
        const ax = q.x + w - S(18);
        for (0..@intCast(S(5))) |k| c.fill(.{ .x = ax - S(4) + @as(i32, @intCast(k)), .y = q.y + S(14) + @as(i32, @intCast(k)), .w = @max(1, S(9) - 2 * @as(i32, @intCast(k))), .h = 1 }, th.dim);
        hit(q, .types, 0, 0);
        explain(q, app.tmp("Which files to show: {s}", .{n}), "");
        types_at = q;
        right -= w + S(12);
    }
    const x = S(14);
    if (chooser.mode == .save) {
        const w = label(x, y, S(32), "Name", th.dim, S(80)) + S(10);
        field(.{ .x = x + w, .y = y, .w = right - x - w, .h = S(32) }, &chooser.name, app.focus == .name, "File name", false, .name, 0);
        return;
    }
    const t = app.cur();
    const e = app.one();
    const s = if (t.nsel > 1) app.tmp("{d} selected", .{t.nsel}) else if (e != null and (e.?.dir or chooser.mode == .open)) e.?.name else if (chooser.mode == .open) chooser.title else app.tmp("{s}: {s}", .{ chooser.title, t.title() });
    _ = label(x, y, S(32), s, if (t.nsel > 0) th.fg else th.dim, right - x);
}
var types_at: Rect = .{};
fn typesBox() void {
    const n: i32 = @intCast(@min(chooser.filters.items.len, 14));
    hits.clearRetainingCapacity();
    hit(.{ .w = c.w, .h = c.h }, .dismiss, 0, 0);
    var w = types_at.w;
    for (chooser.filters.items) |f| w = @max(w, @min(text.width(f.name, fs, false) + S(28), S(420)));
    const r: Rect = .{ .x = @max(S(4), @min(types_at.x, c.w - w - S(4))), .y = types_at.y - n * S(30) - S(12), .w = w, .h = n * S(30) + S(8) };
    c.frame(r, S(6), th.line, th.raised);
    hit(r, .overlay, 0, 0);
    // Keep the current one in view when there are very many.
    const total = chooser.filters.items.len;
    const first = if (app.sel_row >= 14) @min(app.sel_row - 13, total - 14) else 0;
    for (first..@min(total, first + 14)) |i| {
        const q: Rect = .{ .x = r.x + S(4), .y = r.y + S(4) + @as(i32, @intCast(i - first)) * S(30), .w = r.w - S(8), .h = S(30) };
        if (hot(q) or i == app.sel_row) c.round(q, S(4), th.hover);
        _ = label(q.x + S(10), q.y, q.h, chooser.filters.items[i].name, if (i == chooser.filter) accent else th.fg, q.w - S(16));
        hit(q, .type_pick, i, 0);
    }
}

pub const accents = [_]u32{ 0x2f95ff, 0xe3a94f, 0xe07a5f, 0xd9738a, 0xb07fd8, 0x7a5cf0, 0x4db6a0, 0x7fb35a, 0x9aa3b2 };
pub const Toggle = struct { []const u8, []const u8 };
pub const toggles = [_]Toggle{
    .{ "dark", "Dark theme" },                                 .{ "hidden", "Show hidden files" },
    .{ "extensions", "Always show file extensions" },          .{ "thumbnails", "Picture and video thumbnails" },
    .{ "recent", "Remember recent files" },                    .{ "restore_tabs", "Reopen tabs after a restart or crash" },
    .{ "sidebar", "Show the sidebar" },
};
const toggle_tips = [toggles.len][]const u8{
    "Off is the light theme",
    "Files and folders whose name starts with a dot",
    "Off hides endings such as .jpg and .txt",
    "Off shows plain icons, which is lighter on slow computers",
    "Adds a Recent list to the sidebar. Off means nothing is remembered",
    "Off opens your home folder each time",
    "The list of places and drives on the left",
};
const accent_names = [accents.len][]const u8{ "Blue", "Amber", "Coral", "Pink", "Lilac", "Violet", "Teal", "Green", "Gray" };
fn settingsBox() void {
    const r = box(S(460), S(502), "Settings");
    const x = r.x + S(20);
    var y = r.y + S(52);
    inline for (toggles, 0..) |t, i| {
        check(x, y, t[1], @field(cfg.s, t[0]), .toggle, i);
        explain(.{ .x = x, .y = y, .w = S(300), .h = S(28) }, toggle_tips[i], "");
        y += S(32);
    }
    check(x, y, "Default file manager and file picker", setup.active, .default_app, 0);
    explain(.{ .x = x, .y = y, .w = S(300), .h = S(28) }, "Other programs open folders, choose files and show downloads with Den Penthouse. Off brings back what you had before", "");
    y += S(40);
    _ = label(x, y, S(30), "Accent color", th.fg, S(110));
    for (accents, 0..) |a, i| {
        const q: Rect = .{ .x = x + S(120) + @as(i32, @intCast(i)) * S(31), .y = y + S(3), .w = S(24), .h = S(24) };
        if (a == cfg.s.accent) c.round(q.inset(-S(2)), S(14), th.fg);
        c.round(q, S(12), a);
        hit(q, .accent, i, 0);
        explain(q, accent_names[i], "");
    }
    y += S(40);
    _ = label(x, y, S(30), "Icon size", th.fg, S(110));
    slider(.{ .x = x + S(128), .y = y, .w = S(200), .h = S(30) }, cfg.s.icon_size, .slider);
    _ = label(x + S(345), y, S(30), app.tmp("{d}", .{cfg.s.icon_size}), th.dim, S(50));
    y += S(40);
    _ = label(x, y, S(30), "Interface size", th.fg, S(110));
    button(.{ .x = x + S(120), .y = y, .w = S(32), .h = S(30) }, "-", false, .scale, 0);
    explain(.{ .x = x + S(120), .y = y, .w = S(32), .h = S(30) }, "Smaller text and buttons", "");
    centered(.{ .x = x + S(152), .y = y, .w = S(60), .h = S(30) }, app.tmp("{d:.0}%", .{scale * 100}), th.fg, false);
    button(.{ .x = x + S(212), .y = y, .w = S(32), .h = S(30) }, "+", false, .scale, 1);
    explain(.{ .x = x + S(212), .y = y, .w = S(32), .h = S(30) }, "Larger text and buttons", "");
    y += S(44);
    _ = small(x, y, S(20), app.tmp("Saved as plain text in {s}", .{cfg.file("penthouse.conf")}), th.dim, r.w - S(150));
    button(.{ .x = r.x + r.w - S(110), .y = r.y + r.h - S(46), .w = S(90), .h = S(32) }, "Close", true, .no, 0);
}

fn connectBox() void {
    const r = box(S(480), S(270), "Connect to server");
    const x = r.x + S(20);
    var y = r.y + S(54);
    const w = r.w - S(40);
    for ([_][]const u8{ "Address", "User", "Password" }, [_][]const u8{ "smb://server/share or sftp://server", "Leave empty if not needed", "" }, 0..) |n, ph, i| {
        _ = label(x, y, S(32), n, th.dim, S(90));
        field(.{ .x = x + S(90), .y = y, .w = w - S(90), .h = S(32) }, &app.fields[i], app.focus == .field and app.field == i, ph, i == 2, .field, i);
        y += S(38);
    }
    _ = small(x + S(90), y, S(20), "The password is used once and never stored.", th.dim, w - S(90));
    button(.{ .x = r.x + r.w - S(220), .y = r.y + r.h - S(48), .w = S(90), .h = S(32) }, "Cancel", false, .no, 0);
    button(.{ .x = r.x + r.w - S(120), .y = r.y + r.h - S(48), .w = S(100), .h = S(32) }, "Connect", true, .connect, 0);
}

extern fn ph_image(d: [*]const u8, n: c_int, w: *c_int, h: *c_int) ?[*]u8;
extern fn ph_free(p: ?*anyopaque) void;
const about_jpg = @embedFile("assets/about.jpg");
var about_px: []u32 = &.{};
/// Unpacks an embedded picture. Caller frees.
pub fn asset(data: []const u8, side: *i32) []u32 {
    var w: c_int = 0;
    var h: c_int = 0;
    const p = ph_image(data.ptr, @intCast(data.len), &w, &h) orelse return &.{};
    defer ph_free(p);
    const out = app.gpa.alloc(u32, @intCast(w * h)) catch return &.{};
    for (out, 0..) |*o, i| {
        const q = p[i * 4 ..][0..4];
        o.* = @as(u32, q[3]) << 24 | @as(u32, q[0]) << 16 | @as(u32, q[1]) << 8 | q[2];
    }
    side.* = w;
    return out;
}
pub fn dropAbout() void {
    app.gpa.free(about_px);
    about_px = &.{};
}
fn aboutBox() void {
    var n: i32 = 440;
    if (about_px.len == 0) about_px = asset(about_jpg, &n);
    const r = box(n + S(40), n + S(110), "");
    c.image(r.x + @divTrunc(r.w - n, 2), r.y + S(20), n, n, about_px);
    _ = label(r.x + S(20), r.y + r.h - S(66), S(22), app.tmp("Version {s}. Written in Zig. No telemetry.", .{@import("options").version}), th.fg, r.w - S(130));
    _ = small(r.x + S(20), r.y + r.h - S(44), S(20), "Uses stb_truetype and stb_image (public domain)", th.dim, r.w - S(130));
    button(.{ .x = r.x + r.w - S(100), .y = r.y + r.h - S(52), .w = S(80), .h = S(32) }, "Close", true, .no, 0);
}
