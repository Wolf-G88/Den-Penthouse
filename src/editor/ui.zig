//! Draws the whole window each frame and records what can be clicked. Only
//! the lines on screen are touched, so the size of a file doesn't matter.
const std = @import("std");
const gfx = @import("../gfx.zig");
const text = @import("../text.zig");
const edit = @import("../edit.zig");
const ed = @import("ed.zig");
const hl = @import("hl.zig");
const md = @import("md.zig");
const conf = @import("conf.zig");
const Doc = @import("doc.zig").Doc;
const Rect = gfx.Rect;
const Icon = gfx.Icon;
const Cmd = ed.Cmd;

pub const Act = enum { none, cmd, tab, tab_close, text, page, scroll, item, ask, prompt_ok, dismiss, field, case, find_close, repl_one, repl_all, link, numbers };
pub const Hit = struct { r: Rect, act: Act, i: usize = 0 };
pub var hits: std.ArrayList(Hit) = .empty;
pub var mx: i32 = -1;
pub var my: i32 = -1;
pub var c: gfx.Canvas = undefined;
pub var scale: f32 = 1;
pub var blink = true;
var modal = false;

pub fn S(v: i32) i32 {
    return @intFromFloat(@round(@as(f32, @floatFromInt(v)) * scale));
}

// The same colours as Den Penthouse.
const Theme = struct { bg: u32, panel: u32, raised: u32, line: u32, fg: u32, dim: u32, hover: u32, field: u32, current: u32, comment: u32, string: u32, number: u32, keyword: u32, name: u32 };
const dark: Theme = .{ .bg = 0x0f131b, .panel = 0x151a24, .raised = 0x1e2532, .line = 0x283142, .fg = 0xe4e9f2, .dim = 0x8c98ab, .hover = 0x202938, .field = 0x0b0f16, .current = 0x151b26, .comment = 0x7a869a, .string = 0x8fce9b, .number = 0xf0b070, .keyword = 0x7db8ff, .name = 0xc9a5f5 };
const light: Theme = .{ .bg = 0xffffff, .panel = 0xf3f4f6, .raised = 0xffffff, .line = 0xd9dce1, .fg = 0x1d2026, .dim = 0x626975, .hover = 0xe9ebef, .field = 0xffffff, .current = 0xf5f7fa, .comment = 0x68707d, .string = 0x1d7a36, .number = 0xa3500a, .keyword = 0x1259b8, .name = 0x7a35b3 };
var th: Theme = dark;
var accent: u32 = 0;
var sel_col: u32 = 0;
var fs: i32 = 13;

fn hit(r: Rect, act: Act, i: usize) void {
    const v = r.cut(c.clip);
    if (v.w > 0 and v.h > 0) hits.append(ed.gpa, .{ .r = v, .act = act, .i = i }) catch {};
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
fn small(x: i32, y: i32, h: i32, s: []const u8, col: u32, max: i32) i32 {
    return text.draw(&c, x, y, h, s, fs - S(1), col, false, max);
}
fn centered(r: Rect, s: []const u8, col: u32, b: bool) void {
    const w = @min(text.width(s, fs, b), r.w);
    _ = text.draw(&c, r.x + @divTrunc(r.w - w, 2), r.y, r.h, s, fs, col, b, r.w);
}
fn onAccent() u32 {
    const l = (accent >> 16) * 3 + ((accent >> 8) & 255) * 6 + (accent & 255);
    return if (l > 1400) 0x17191e else 0xffffff;
}
fn button(r: Rect, s: []const u8, primary: bool, act: Act, i: usize) void {
    const h = hot(r);
    c.frame(r, S(5), if (primary) accent else th.line, if (primary) gfx.mix(accent, th.fg, if (h) 30 else 0) else if (h) th.hover else th.raised);
    centered(r, s, if (primary) onAccent() else th.fg, primary);
    hit(r, act, i);
}
fn iconAt(r: Rect, ic: Icon, col: u32) void {
    const z = S(17);
    gfx.icon(&c, ic, r.x + @divTrunc(r.w - z, 2), r.y + @divTrunc(r.h - z, 2), z, col);
}
fn iconButton(r: Rect, cmd: Cmd) void {
    const n = ed.info(cmd);
    const ok = ed.can(cmd);
    const on = cmd != .dark and (ed.checked(cmd) orelse false);
    if (on) c.round(r, S(5), gfx.mix(th.panel, accent, 60)) else if (hot(r) and ok) c.round(r, S(5), th.hover);
    iconAt(r, n.icon.?, if (!ok) gfx.mix(th.panel, th.dim, 90) else if (on) accent else if (cmd == .open) gfx.folder_col else th.fg);
    explain(r, n.label, n.keys);
    hit(r, .cmd, @intFromEnum(cmd));
}

pub var edit_x: i32 = 0; // where the text of the focused field begins
pub var edit_size: i32 = 13;
fn field(r: Rect, e: *edit.Edit, which: ed.Focus, placeholder: []const u8) void {
    const focused = ed.focus == which;
    c.frame(r, S(5), if (focused) accent else th.line, th.field);
    hit(r, .field, @intFromEnum(which));
    const old = c.push(.{ .x = r.x + S(4), .y = r.y, .w = r.w - S(8), .h = r.h });
    defer c.clip = old;
    const t = e.text();
    const pad = S(8);
    const upto = text.width(t[0..e.cur], fs, false);
    const x0 = r.x + pad - @max(0, upto - (r.w - 2 * pad));
    if (focused) {
        edit_x = x0;
        edit_size = fs;
    }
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
    if (focused and blink) c.fill(.{ .x = x0 + upto, .y = r.y + S(5), .w = @max(1, S(1)), .h = r.h - S(10) }, th.fg);
}

// ---------------------------------------------------------------- frame

/// Set by "drop files here" while something is dragged over the window.
pub var dropping = false;

pub fn draw(px: []u32, w: i32, h: i32) void {
    c = .init(px, w, h);
    hits.clearRetainingCapacity();
    tip_now = null;
    th = if (conf.s.dark) dark else light;
    accent = conf.s.accent;
    sel_col = gfx.mix(th.bg, accent, if (conf.s.dark) 95 else 80);
    fs = S(13);
    modal = ed.overlay != .none;
    c.fill(c.clip, th.bg);

    const d = ed.cur();
    var y: i32 = 0;
    toolbar(.{ .y = y, .w = w, .h = S(44) });
    y += S(44);
    tabs(.{ .y = y, .w = w, .h = S(32) });
    y += S(32);
    var foot = h - S(27);
    status(.{ .y = foot, .w = w, .h = S(27) });
    if (ed.find_open) {
        const both = ed.repl_open and !d.reading;
        const fh = S(if (both) 82 else 44);
        foot -= fh;
        findBar(.{ .y = foot, .w = w, .h = fh }, both);
    }
    const body: Rect = .{ .y = y, .w = w, .h = @max(0, foot - y) };
    const old = c.push(body);
    if (d.reading) page(d, body) else if (d.bytes) bytesView(d, body) else editor(d, body);
    c.clip = old;
    if (dropping) {
        c.shade(body, accent, 40);
        centered(body, "Drop to open", th.fg, true);
    }
    toast(w, foot);
    if (modal) {
        modal = false;
        switch (ed.overlay) {
            .none => {},
            .menu => menu(),
            .ask => askBox(),
            .prompt => promptBox(),
        }
    }
    if (tip_now != tip) {
        tip = tip_now;
        tip_since = ed.now;
        tip_off = null;
    }
    bubble();
}

fn toolbar(r: Rect) void {
    c.fill(r, th.panel);
    const b = S(32);
    const y = r.y + S(6);
    var x = S(8);
    const d = ed.cur();
    const right = r.w - S(8) - S(if (d.lang.kind == .markdown or d.binary) 236 else 82);
    for ([_]?Cmd{ .new, .open, .save, null, .undo, .redo, null, .cut, .copy, .paste, null, .find, .wrap }) |o| {
        if (x + b > right) break;
        if (o) |cmd| {
            iconButton(.{ .x = x, .y = y, .w = b, .h = b }, cmd);
            x += b + S(2);
        } else {
            c.fill(.{ .x = x + S(4), .y = y + S(7), .w = 1, .h = b - S(14) }, th.line);
            x += S(10);
        }
    }
    x = r.w - S(8) - b;
    iconButton(.{ .x = x, .y = y, .w = b, .h = b }, .menu);
    x -= b + S(2);
    iconButton(.{ .x = x, .y = y, .w = b, .h = b }, .dark);
    if (d.lang.kind != .markdown and !d.binary) return;
    // Two halves of one switch: how a Markdown file, or one that isn't text, is shown.
    const seg: Rect = .{ .x = x - S(154), .y = y + S(1), .w = S(144), .h = b - S(2) };
    c.frame(seg, S(6), th.line, th.field);
    const names: [2][]const u8 = if (d.binary) .{ "Bytes", "Text" } else .{ "Read", "Edit" };
    const tells: [2][]const u8 = if (d.binary) .{ "Show every byte as a number", "Show the text that is in it" } else .{ "Show the page formatted", "Change the text" };
    for (names, tells, 0..) |s, t, i| {
        const q: Rect = .{ .x = seg.x + S(2) + @as(i32, @intCast(i)) * S(70), .y = seg.y + S(2), .w = S(70), .h = seg.h - S(4) };
        const on = (if (d.binary) d.bytes else d.reading) == (i == 0);
        if (on) c.round(q, S(5), accent) else if (hot(q)) c.round(q, S(5), th.hover);
        centered(q, s, if (on) onAccent() else th.fg, on);
        explain(q, t, "Ctrl+E");
        hit(q, if (on) .none else .cmd, @intFromEnum(Cmd.read));
    }
}

fn tabs(r: Rect) void {
    c.fill(r, th.panel);
    c.fill(.{ .x = 0, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, th.line);
    const n: i32 = @intCast(ed.docs.items.len);
    const plus = S(34);
    const w = std.math.clamp(@divTrunc(r.w - S(8) - plus, n), S(90), S(190));
    // With very many tabs, show the ones around the current one.
    const fit = @max(1, @divTrunc(r.w - S(8) - plus, w));
    const first = std.math.clamp(@as(i32, @intCast(ed.active)) - @divTrunc(fit, 2), 0, @max(0, n - fit));
    var x = S(8);
    var i = first;
    while (i < n and i < first + fit) : (i += 1) {
        const k: usize = @intCast(i);
        const d = ed.docs.items[k];
        const on = k == ed.active;
        const q: Rect = .{ .x = x, .y = r.y, .w = w, .h = r.h };
        if (on) {
            c.fill(q, th.bg);
            c.fill(.{ .x = q.x, .y = q.y, .w = q.w, .h = @max(2, S(2)) }, accent);
        } else if (hot(q)) c.fill(.{ .x = q.x, .y = q.y, .w = q.w, .h = q.h - 1 }, th.hover);
        hit(q, .tab, k);
        explain(q, if (d.path.len > 0) d.path else "Not saved yet", "");
        const cr: Rect = .{ .x = q.x + q.w - S(27), .y = q.y + S(5), .w = S(22), .h = S(22) };
        const changed = ed.unsaved(d);
        _ = label(q.x + S(11), q.y, q.h, ed.title(d), if (on) th.fg else th.dim, q.w - S(41));
        if (hot(cr)) c.round(cr, S(4), th.raised);
        if (changed and !hot(cr)) c.disc(@floatFromInt(cr.x + S(11)), @floatFromInt(cr.y + S(11)), 4 * scale, accent) else if (on or hot(q)) gfx.icon(&c, .close, cr.x + S(4), cr.y + S(4), S(14), if (hot(cr)) th.fg else th.dim);
        hit(cr, .tab_close, k);
        explain(cr, if (changed) "Close. It has changes that aren't saved" else "Close", "Ctrl+W");
        x += w;
    }
    const p: Rect = .{ .x = x + S(3), .y = r.y + S(3), .w = S(26), .h = S(26) };
    if (hot(p)) c.round(p, S(5), th.hover);
    gfx.icon(&c, .plus, p.x + S(6), p.y + S(6), S(14), th.dim);
    explain(p, "New tab", "Ctrl+N");
    hit(p, .cmd, @intFromEnum(Cmd.new));
}

var counted: struct { id: u32 = 0, rev: u32 = 0, words: usize = 0 } = .{};
fn plural(n: usize, one: []const u8) []const u8 {
    var b: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&b, "{d}", .{n}) catch unreachable;
    var o: [48]u8 = undefined;
    var k: usize = 0;
    for (s, 0..) |ch, i| {
        if (i > 0 and (s.len - i) % 3 == 0) {
            o[k] = ',';
            k += 1;
        }
        o[k] = ch;
        k += 1;
    }
    return ed.tmp("{s} {s}{s}", .{ o[0..k], one, if (n == 1) "" else "s" });
}
fn words(s: []const u8) usize {
    var n: usize = 0;
    var in = false;
    for (s) |ch| {
        const w = ch > ' ';
        n += @intFromBool(w and !in);
        in = w;
    }
    return n;
}
fn status(r: Rect) void {
    c.fill(r, th.panel);
    c.fill(.{ .x = 0, .y = r.y, .w = r.w, .h = 1 }, th.line);
    const d = ed.cur();
    // Right to left
    var x = r.w - S(6);
    const z = conf.s.text_size;
    const plus: Rect = .{ .x = x - S(24), .y = r.y + S(2), .w = S(24), .h = r.h - S(3) };
    const num: Rect = .{ .x = plus.x - S(44), .y = plus.y, .w = S(44), .h = plus.h };
    const minus: Rect = .{ .x = num.x - S(24), .y = plus.y, .w = S(24), .h = plus.h };
    for ([_]Rect{ minus, num, plus }, [_]Cmd{ .smaller, .normal_size, .bigger }) |q, cmd| {
        if (hot(q)) c.round(q, S(4), th.hover);
        if (cmd == .normal_size) {
            const s = ed.tmp("{d}%", .{@divTrunc(z * 100, 15)});
            _ = small(q.x + @divTrunc(q.w - text.width(s, fs - S(1), false), 2), q.y, q.h, s, th.dim, q.w);
        } else gfx.icon(&c, ed.info(cmd).icon.?, q.x + S(6), q.y + S(6), S(12), th.dim);
        explain(q, ed.info(cmd).label, ed.info(cmd).keys);
        hit(q, .cmd, @intFromEnum(cmd));
    }
    x = minus.x - S(10);
    var left: i32 = S(12);
    if (!d.reading) {
        const s = if (d.bytes) ed.tmp("Byte {d} of {d} (0x{X})", .{ d.cur, d.buf.items.len, d.cur }) else blk: {
            const l = d.lineOf(d.cur);
            const col = std.unicode.utf8CountCodepoints(d.text()[d.lines.items[l]..d.cur]) catch 0;
            break :blk ed.tmp("Line {d} of {d}, column {d}", .{ l + 1, d.lines.items.len, col + 1 });
        };
        const sw = text.width(s, fs - S(1), false);
        const q: Rect = .{ .x = left - S(6), .y = r.y + S(2), .w = sw + S(12), .h = r.h - S(3) };
        if (hot(q)) c.round(q, S(4), th.hover);
        _ = small(left, r.y, r.h, s, th.dim, sw + 1);
        explain(q, if (d.bytes) "Go to a byte" else "Go to a line", "Ctrl+G");
        hit(q, .cmd, @intFromEnum(Cmd.goto));
        left += sw + S(20);
    }
    const some = ed.picked();
    const count = if (d.bytes) (if (some.len > 0) ed.tmp("{s} selected", .{plural(some.len, "byte")}) else "") else if (some.len > 0) ed.tmp("{s} selected, {s}", .{ plural(std.unicode.utf8CountCodepoints(some) catch some.len, "character"), plural(words(some), "word") }) else blk: {
        if (d.buf.items.len > 8 << 20) break :blk "";
        if (counted.id != d.id or counted.rev != d.rev) counted = .{ .id = d.id, .rev = d.rev, .words = words(d.text()) };
        break :blk plural(counted.words, "word");
    };
    const enc = switch (d.enc) {
        .utf8 => "",
        .utf8_bom => "UTF-8 with mark",
        .utf16le, .utf16be => "UTF-16",
        .win1252 => "Windows-1252",
    };
    // What is worth knowing about the file. Plain UTF-8 goes without saying.
    var parts: std.ArrayList([]const u8) = .empty;
    const a = ed.frame.allocator();
    if (d.read_only) parts.append(a, "Read-only") catch {};
    if (enc.len > 0) parts.append(a, enc) catch {};
    if (d.crlf) parts.append(a, "Windows line endings") catch {};
    parts.append(a, if (d.binary and d.lang.kind == .plain) "Not a text file" else d.lang.name) catch {};
    const s = std.mem.join(a, "   ", parts.items) catch "";
    const sw = text.width(s, fs - S(1), false);
    if (x - sw > left) {
        _ = small(x - sw, r.y, r.h, s, th.dim, sw + 1);
        x -= sw + S(16);
    }
    _ = small(left, r.y, r.h, count, th.dim, x - left);
}

fn findBar(r: Rect, both: bool) void {
    c.fill(r, th.panel);
    c.fill(.{ .x = 0, .y = r.y, .w = r.w, .h = 1 }, th.line);
    const h = S(30);
    const y = r.y + S(7);
    const fw = std.math.clamp(r.w - S(330), S(140), S(420));
    field(.{ .x = S(10), .y = y, .w = fw, .h = h }, &ed.find, .find, "Find");
    var x = S(10) + fw + S(8);
    for ([_]Cmd{ .find_prev, .find_next }, [_]Icon{ .up, .down }) |cmd, ic| {
        const q: Rect = .{ .x = x, .y = y, .w = h, .h = h };
        if (hot(q)) c.round(q, S(5), th.hover);
        iconAt(q, ic, th.fg);
        explain(q, ed.info(cmd).label, ed.info(cmd).keys);
        hit(q, .cmd, @intFromEnum(cmd));
        x += h + S(2);
    }
    const cs: Rect = .{ .x = x, .y = y, .w = S(36), .h = h };
    if (ed.match_case) c.round(cs, S(5), gfx.mix(th.panel, accent, 60)) else if (hot(cs)) c.round(cs, S(5), th.hover);
    centered(cs, "Aa", if (ed.match_case) accent else th.fg, false);
    explain(cs, "Match capital letters exactly", "");
    hit(cs, .case, 0);
    x += S(46);
    const l = ed.matches();
    const cl: Rect = .{ .x = r.w - S(38), .y = y, .w = h, .h = h };
    if (ed.find.text().len > 0) {
        const at = if (ed.cur().reading) pageRange() else ed.cur().range();
        const k = ed.firstHit(l, at[0]);
        const s = if (l.len == 0) "Not found" else if (k < l.len and l[k][0] == at[0] and l[k][1] == at[1]) ed.tmp("{d} of {d}", .{ k + 1, l.len }) else if (l.len == 1) "1 match" else ed.tmp("{d} matches", .{l.len});
        _ = label(x, y, h, s, if (l.len == 0) th.number else th.dim, cl.x - x - S(6));
    }
    if (hot(cl)) c.round(cl, S(5), th.hover);
    iconAt(cl, .close, th.dim);
    explain(cl, "Close", "Esc");
    hit(cl, .find_close, 0);
    if (!both) return;
    const y2 = y + S(38);
    field(.{ .x = S(10), .y = y2, .w = fw, .h = h }, &ed.repl, .replace, "Replace with");
    button(.{ .x = S(18) + fw, .y = y2, .w = S(84), .h = h }, "Replace", false, .repl_one, 0);
    button(.{ .x = S(110) + fw, .y = y2, .w = S(100), .h = h }, "Replace all", false, .repl_all, 0);
    explain(.{ .x = S(18) + fw, .y = y2, .w = S(84), .h = h }, "Replace this one and go to the next", "Enter");
    explain(.{ .x = S(110) + fw, .y = y2, .w = S(100), .h = h }, "Replace every match in this file", "Ctrl+Enter");
}

// ---------------------------------------------------------------- the text

/// Where the text is, without line numbers and scroll bar.
pub var area: Rect = .{};
pub var bar: Rect = .{};
var size: i32 = 15;
var row_h: i32 = 22;
var cw: f32 = 8; // of most characters
var wrap_w: f32 = 0; // 0 when long lines don't wrap

fn adv(s: []const u8, i: *usize, x: f32) f32 {
    const ch = s[i.*];
    if (ch >= 0x20 and ch < 0x7f) {
        i.* += 1;
        return cw;
    }
    if (ch == '\t') {
        i.* += 1;
        const t = cw * 4;
        return (@floor(x / t + 0.01) + 1) * t - x;
    }
    return text.advance(text.decode(s, i), size, .mono);
}
/// Where the row that starts at `from` ends.
fn rowEnd(s: []const u8, from: usize) usize {
    if (wrap_w == 0) return s.len;
    // Most lines fit, and then there is nothing to measure.
    if (@as(f32, @floatFromInt(s.len - from)) * cw <= wrap_w and simple(s[from..])) return s.len;
    var i = from;
    var x: f32 = 0;
    var brk: usize = 0;
    while (i < s.len) {
        const at = i;
        x += adv(s, &i, x);
        if (s[at] == ' ' or s[at] == '\t') {
            brk = i;
        } else if (x > wrap_w and at > from) return if (brk > from) brk else at;
    }
    return s.len;
}
fn simple(s: []const u8) bool {
    for (s) |ch| if (ch < 0x20 or ch >= 0x7f) return false;
    return true;
}
fn xAt(s: []const u8, start: usize, off: usize) f32 {
    var i = start;
    var x: f32 = 0;
    while (i < off) x += adv(s, &i, x);
    return x;
}
fn offAt(s: []const u8, start: usize, end: usize, px: f32) usize {
    var i = start;
    var x: f32 = 0;
    while (i < end) {
        const at = i;
        const w = adv(s, &i, x);
        if (px < x + w / 2) return at;
        x += w;
    }
    // The end of a wrapped row belongs to the next one.
    if (end < s.len and end > start) {
        var k = end - 1;
        while (k > start and s[k] & 0xc0 == 0x80) k -= 1;
        return k;
    }
    return end;
}
const Row = struct { n: usize, start: usize, end: usize };
fn rowOf(s: []const u8, off: usize) Row {
    var r: Row = .{ .n = 0, .start = 0, .end = rowEnd(s, 0) };
    while (off >= r.end and r.end < s.len) r = .{ .n = r.n + 1, .start = r.end, .end = rowEnd(s, r.end) };
    return r;
}
fn rowNo(s: []const u8, n: usize) Row {
    var r: Row = .{ .n = 0, .start = 0, .end = rowEnd(s, 0) };
    while (r.n < n and r.end < s.len) r = .{ .n = r.n + 1, .start = r.end, .end = rowEnd(s, r.end) };
    return r;
}
fn lastRow(s: []const u8) usize {
    return rowOf(s, s.len).n;
}
const Spot = struct { l: usize, row: usize };
fn back(d: *Doc, from: Spot, rows: usize) Spot {
    var p = from;
    var left = rows;
    while (left > 0) {
        if (p.row >= left) return .{ .l = p.l, .row = p.row - left };
        left -= p.row + 1;
        if (p.l == 0) return .{ .l = 0, .row = 0 };
        p.l -= 1;
        p.row = lastRow(d.line(p.l));
    }
    return p;
}
fn ahead(d: *Doc, from: Spot, rows: usize) Spot {
    var p = from;
    var left = rows;
    while (left > 0) {
        const last = lastRow(d.line(p.l));
        if (p.row + left <= last) return .{ .l = p.l, .row = p.row + left };
        if (p.l + 1 >= d.lines.items.len) return .{ .l = p.l, .row = last };
        left -= last - p.row + 1;
        p = .{ .l = p.l + 1, .row = 0 };
    }
    return p;
}
fn visible() usize {
    return @intCast(@max(1, @divTrunc(area.h, @max(1, row_h))));
}
fn before(a: Spot, b: Spot) bool {
    return a.l < b.l or (a.l == b.l and a.row < b.row);
}
fn bottom(d: *Doc) Spot {
    const l = d.lines.items.len - 1;
    return back(d, .{ .l = l, .row = lastRow(d.line(l)) }, visible() -| 2);
}
pub fn scrollBy(rows: i32) void {
    const d = ed.cur();
    if (d.reading) {
        d.read_y += rows * S(20);
        return;
    }
    if (d.bytes) {
        // Drawing puts it back when this is past the end.
        d.top = if (rows < 0) d.top -| @as(usize, @intCast(-rows)) else d.top + @as(usize, @intCast(rows));
        return;
    }
    const p: Spot = .{ .l = d.top, .row = d.top_row };
    const q = if (rows < 0) back(d, p, @intCast(-rows)) else ahead(d, p, @intCast(rows));
    d.top = q.l;
    d.top_row = q.row;
}
fn showCursor(d: *Doc) void {
    const l = d.lineOf(d.cur);
    const s = d.line(l);
    const off = d.cur - d.lines.items[l];
    const r = rowOf(s, off);
    const at: Spot = .{ .l = l, .row = r.n };
    const top: Spot = .{ .l = d.top, .row = d.top_row };
    const n = visible();
    if (before(at, top)) {
        // A long way off lands in the middle, a line above only just shows.
        const far = before(ahead(d, at, n), top);
        const q = back(d, at, if (far) n / 2 else 0);
        d.top = q.l;
        d.top_row = q.row;
    } else {
        const last = ahead(d, top, n - 1);
        if (before(last, at)) {
            const far = before(ahead(d, last, n), at);
            const q = back(d, at, if (far) n / 2 else n - 1);
            d.top = q.l;
            d.top_row = q.row;
        }
    }
    if (wrap_w == 0) {
        const x: i32 = @intFromFloat(xAt(s, r.start, off));
        const m = @min(S(40), @divTrunc(area.w, 4));
        if (x - m < d.left) d.left = @max(0, x - m);
        if (x + m > d.left + area.w) d.left = x + m - area.w;
    }
}

fn measure(d: *Doc, r: Rect) i32 {
    size = S(conf.s.text_size);
    row_h = @divTrunc(size * 3, 2);
    cw = text.advance('0', size, .mono);
    var digits: usize = 1;
    var n = d.lines.items.len;
    while (n > 9) : (n /= 10) digits += 1;
    const gutter = if (conf.s.numbers) @as(i32, @intFromFloat(cw * @as(f32, @floatFromInt(@max(digits, 3))))) + S(24) else 0;
    bar = .{ .x = r.x + r.w - S(12), .y = r.y, .w = S(12), .h = r.h };
    const pad = S(if (gutter > 0) 4 else 14);
    area = .{ .x = r.x + gutter + pad, .y = r.y + S(4), .w = @max(S(20), r.w - gutter - pad - bar.w - S(6)), .h = r.h - S(4) };
    wrap_w = if (conf.s.wrap) @floatFromInt(area.w) else 0;
    return gutter;
}
fn inkOf(k: hl.Class) u32 {
    return switch (k) {
        .none => th.fg,
        .comment, .mark => th.comment,
        .string, .code => th.string,
        .number => th.number,
        .keyword, .heading, .link => th.keyword,
        .name, .strong => th.name,
    };
}

fn editor(d: *Doc, r: Rect) void {
    const gutter = measure(d, r);
    if (d.top >= d.lines.items.len) d.top = d.lines.items.len - 1;
    d.top_row = @min(d.top_row, lastRow(d.line(d.top)));
    if (ed.reveal) showCursor(d);
    ed.reveal = false;
    const low = bottom(d);
    if (before(low, .{ .l = d.top, .row = d.top_row })) {
        d.top = low.l;
        d.top_row = low.row;
    }
    if (wrap_w > 0) d.left = 0;
    d.left = @max(0, d.left);
    hit(r, .text, 0);
    if (gutter > 0) {
        c.fill(.{ .x = r.x, .y = r.y, .w = gutter, .h = r.h }, gfx.mix(th.bg, th.panel, 150));
        hit(.{ .x = r.x, .y = r.y, .w = gutter, .h = r.h }, .numbers, 0);
    }
    const cl = d.lineOf(d.cur);
    const g = d.range();
    const found = ed.matches();
    const colours = d.buf.items.len < 8 << 20 and d.lang.kind != .plain or d.lang.name[0] == 'D' and d.lang.kind == .plain;
    const a = ed.frame.allocator();
    var y = area.y;
    var l = d.top;
    var skip = d.top_row;
    while (l < d.lines.items.len and y < r.y + r.h) : (l += 1) {
        const s = d.line(l);
        const at = d.lines.items[l];
        var class: []hl.Class = &.{};
        if (colours) {
            if (d.states.items.len == 0) d.states.append(ed.gpa, .normal) catch {};
            while (d.states.items.len <= l) {
                const k = d.states.items.len - 1;
                d.states.append(ed.gpa, hl.scan(d.lang, d.line(k), d.states.items[k], null)) catch break;
            }
            if (s.len < 50_000 and l < d.states.items.len) if (a.alloc(hl.Class, s.len)) |m| {
                class = m;
                _ = hl.scan(d.lang, s, d.states.items[l], m);
            } else |_| {};
        }
        var row = rowNo(s, skip);
        skip = 0;
        var m = ed.firstHit(found, at + row.start -| 200);
        while (true) {
            const old = c.push(.{ .x = r.x + gutter, .y = y, .w = r.w - gutter - bar.w, .h = row_h });
            const x0: f32 = @floatFromInt(area.x - d.left);
            if (l == cl and g[0] == g[1]) c.fill(.{ .x = r.x + gutter, .y = y, .w = r.w, .h = row_h }, th.current);
            // Matches, then the selection on top of them
            while (m < found.len and found[m][0] < at + row.end) : (m += 1) {
                if (found[m][1] <= at + row.start) continue;
                const p = @max(found[m][0], at + row.start) - at;
                const q = @min(found[m][1], at + row.end) - at;
                const xa = xAt(s, row.start, p);
                const xb = xAt(s, row.start, q);
                c.round(.{ .x = @intFromFloat(x0 + xa - 1), .y = y + S(1), .w = @intFromFloat(xb - xa + 2), .h = row_h - S(2) }, S(3), gfx.mix(th.bg, th.number, 90));
                if (found[m][1] > at + row.end) break;
            }
            if (g[0] < g[1] and g[0] <= at + row.end and g[1] > at + row.start) {
                const xa = xAt(s, row.start, @max(g[0], at + row.start) - at);
                var xb = xAt(s, row.start, @min(g[1], at + row.end) - at);
                if (g[1] > at + row.end and row.end == s.len) xb += cw / 2;
                c.fill(.{ .x = @intFromFloat(x0 + xa), .y = y, .w = @intFromFloat(@ceil(xb - xa)), .h = row_h }, sel_col);
            }
            const base = text.baseline(y, row_h, size, .mono);
            var i = row.start;
            var x: f32 = 0;
            const right: f32 = @floatFromInt(c.clip.x + c.clip.w);
            while (i < row.end) {
                const k = i;
                const w = adv(s, &i, x);
                const px = x0 + x;
                x += w;
                if (px + w < @as(f32, @floatFromInt(c.clip.x)) or s[k] == ' ' or s[k] == '\t') continue;
                if (px > right) break;
                var j = k;
                const col = if (class.len > 0) inkOf(class[k]) else th.fg;
                if (s[k] < 0x20 or s[k] == 0x7f) {
                    _ = text.put(&c, px, base, 0xb7, size, th.dim, .mono); // control characters
                } else _ = text.put(&c, px, base, text.decode(s, &j), size, col, .mono);
            }
            if (l == cl and ed.focus == .text and blink and ed.overlay == .none) {
                const o = d.cur - at;
                if (o >= row.start and (o < row.end or row.end == s.len)) c.fill(.{ .x = @intFromFloat(x0 + xAt(s, row.start, o)), .y = y + S(1), .w = @max(2, S(2)), .h = row_h - S(2) }, gfx.mix(accent, th.fg, 120));
            }
            c.clip = old;
            if (gutter > 0 and row.n == 0) {
                const z = @divTrunc(size * 9, 10);
                const t = ed.tmp("{d}", .{l + 1});
                var nx: f32 = @as(f32, @floatFromInt(r.x + gutter - S(12))) - @as(f32, @floatFromInt(t.len)) * text.advance('0', z, .mono);
                for (t) |ch| nx = text.put(&c, nx, base, ch, z, if (l == cl) th.fg else gfx.mix(th.bg, th.dim, 170), .mono);
            }
            y += row_h;
            if (row.end >= s.len or y >= r.y + r.h) break;
            row = .{ .n = row.n + 1, .start = row.end, .end = rowEnd(s, row.end) };
        }
    }
    const seen: i64 = @intCast(visible());
    scrollBar(@intCast(d.top), @intCast(low.l), @intCast(d.lines.items.len), seen);
}
var thumb: Rect = .{};
var thumb_max: i64 = 0;
fn scrollBar(at: i64, max: i64, total: i64, seen: i64) void {
    thumb = .{};
    thumb_max = max;
    if (max <= 0) return;
    const h = std.math.clamp(@divTrunc(bar.h * seen, @max(1, total)), S(30), bar.h);
    thumb = .{ .x = bar.x + S(3), .y = bar.y + @as(i32, @intCast(@divTrunc((bar.h - h) * @min(at, max), max))), .w = S(7), .h = @intCast(h) };
    c.round(thumb, S(3), if (hot(bar) or dragging) th.dim else gfx.mix(th.bg, th.dim, 100));
    hit(bar, .scroll, 0);
}
pub var dragging = false;
/// Where on the handle it was taken. Beside it, the handle jumps there.
pub fn grabBar(py: i32) i32 {
    return if (py >= thumb.y and py < thumb.y + thumb.h) py - thumb.y else @divTrunc(thumb.h, 2);
}
pub fn dragBar(py: i32, grab: i32) void {
    const room = @max(1, bar.h - thumb.h);
    const v: i64 = std.math.clamp(py - grab - bar.y, 0, room);
    const to = @divTrunc(v * thumb_max, room);
    const d = ed.cur();
    if (d.reading) d.read_y = @intCast(to) else {
        d.top = @intCast(to);
        d.top_row = 0;
    }
}

/// The place in the text under a point.
pub fn offsetAt(px: i32, py: i32) usize {
    const d = ed.cur();
    if (d.bytes) return byteAt(d, px, py);
    const n = @divFloor(py - area.y, row_h);
    if (n < 0) {
        const p = back(d, .{ .l = d.top, .row = d.top_row }, @intCast(-n));
        return inRow(d, p, @floatFromInt(px - area.x + d.left));
    }
    // Below the last line is the end of the file.
    var p: Spot = .{ .l = d.top, .row = d.top_row };
    var left: usize = @intCast(n);
    while (left > 0) {
        const last = lastRow(d.line(p.l));
        if (p.row + left <= last) {
            p.row += left;
            break;
        }
        if (p.l + 1 >= d.lines.items.len) return d.buf.items.len;
        left -= last - p.row + 1;
        p = .{ .l = p.l + 1, .row = 0 };
    }
    return inRow(d, p, @floatFromInt(px - area.x + d.left));
}
fn inRow(d: *Doc, p: Spot, x: f32) usize {
    const s = d.line(p.l);
    const r = rowNo(s, p.row);
    return d.lines.items[p.l] + offAt(s, r.start, r.end, x);
}
fn spotOf(d: *Doc, off: usize) struct { Spot, Row } {
    const l = d.lineOf(off);
    const r = rowOf(d.line(l), off - d.lines.items[l]);
    return .{ .{ .l = l, .row = r.n }, r };
}
/// One screen row up or down, or a page.
pub fn vertical(rows: i32, extend: bool) void {
    const d = ed.cur();
    if (d.bytes) {
        const by = @as(usize, @abs(rows)) * d.per;
        return ed.moveTo(if (rows > 0) @min(d.cur + by, d.buf.items.len) else if (d.cur >= by) d.cur - by else 0, extend);
    }
    const p = spotOf(d, d.cur);
    const s = d.line(p[0].l);
    if (d.want_x < 0) d.want_x = xAt(s, p[1].start, d.cur - d.lines.items[p[0].l]);
    const x = d.want_x;
    const q = if (rows < 0) back(d, p[0], @intCast(-rows)) else ahead(d, p[0], @intCast(rows));
    const same = q.l == p[0].l and q.row == p[0].row;
    ed.moveTo(if (!same) inRow(d, q, x) else if (rows < 0) 0 else d.buf.items.len, extend);
    d.want_x = x;
}
pub fn pageRows() i32 {
    return @intCast(visible() -| 1);
}
/// Start or end of the row. Home first goes to where the text begins.
pub fn sideways(end: bool, extend: bool) void {
    const d = ed.cur();
    if (d.bytes) {
        const l = d.lineSpan(d.cur);
        // A selection takes in the last byte, the cursor alone stops on it.
        return ed.moveTo(if (!end) l[0] else if (extend or l[1] == d.buf.items.len) l[1] else l[1] - 1, extend);
    }
    const p = spotOf(d, d.cur);
    const at = d.lines.items[p[0].l];
    const s = d.line(p[0].l);
    var to = at + p[1].start;
    if (end) {
        to = at + p[1].end;
        if (p[1].end < s.len) to = d.step(to, false, false);
    } else if (p[1].start == 0) {
        const ink = at + (s.len - std.mem.trimLeft(u8, s, " \t").len);
        if (d.cur != ink and ink < at + p[1].end) to = ink;
    }
    ed.moveTo(to, extend);
}

// ---------------------------------------------------------------- the bytes of a file that isn't text

/// The last click was in the column of characters, not of numbers.
pub var in_chars = false;
var chars_x: i32 = 0;

/// Left edge of byte `i` of a row, in the numbers or the characters. There is
/// a gap in the middle of the numbers.
fn cell(i: usize, chars: bool) i32 {
    if (chars) return chars_x + @as(i32, @intFromFloat(cw * @as(f32, @floatFromInt(i))));
    return area.x + @as(i32, @intFromFloat(cw * (@as(f32, @floatFromInt(i * 3)) + @as(f32, if (i >= 8) 1 else 0))));
}
fn byteAt(d: *Doc, px: i32, py: i32) usize {
    if (!dragging_bytes) in_chars = px >= chars_x - @as(i32, @intFromFloat(cw));
    const row = @as(i64, @intCast(d.top)) + @divFloor(py - area.y, row_h);
    if (row < 0) return 0;
    const at = @as(usize, @intCast(row)) * d.per;
    if (at >= d.buf.items.len) return d.buf.items.len;
    const w: i32 = @intFromFloat(if (in_chars) cw else cw * 2);
    var i: usize = 0;
    while (i < d.per and px >= cell(i, in_chars) + @divTrunc(w, 2)) i += 1;
    return @min(at + i, d.buf.items.len);
}
/// While a selection is being dragged it stays in the column it began in.
pub var dragging_bytes = false;

fn bytesView(d: *Doc, r: Rect) void {
    _ = measure(d, r);
    const b = d.buf.items;
    var digits: usize = 8;
    while (digits < 16 and b.len >> @intCast(digits * 4) != 0) digits += 1;
    const gutter: i32 = @as(i32, @intFromFloat(cw * @as(f32, @floatFromInt(digits)))) + S(24);
    area = .{ .x = r.x + gutter + S(12), .y = r.y + S(4), .w = @max(S(20), r.w - gutter - S(12) - bar.w - S(6)), .h = r.h - S(4) };
    // As many in a row as fit: 16, 8 or 4.
    var per: usize = 16;
    while (per > 4 and cw * @as(f32, @floatFromInt(per * 4 + 3)) > @as(f32, @floatFromInt(area.w))) per /= 2;
    if (d.per != per) {
        d.top = d.top * d.per / per;
        d.per = per;
    }
    chars_x = area.x + @as(i32, @intFromFloat(cw * @as(f32, @floatFromInt(per * 3 + 2))));
    const n = visible();
    const rows = (b.len + per - 1) / per;
    if (ed.reveal) {
        const at = @min(d.cur, b.len -| 1) / per;
        const far = at + n < d.top or at > d.top + 2 * n;
        if (at < d.top or at >= d.top + n) d.top = if (far) at -| n / 2 else if (at < d.top) at else at + 1 - n;
    }
    ed.reveal = false;
    const max = (rows + 2) -| n;
    d.top = @min(d.top, max);
    d.top_row = 0;
    d.left = 0;
    hit(r, .text, 0);
    c.fill(.{ .x = r.x, .y = r.y, .w = gutter, .h = r.h }, gfx.mix(th.bg, th.panel, 150));
    hit(.{ .x = r.x, .y = r.y, .w = gutter, .h = r.h }, .numbers, 0);
    const g = d.range();
    const found = ed.matches();
    const faint = gfx.mix(th.bg, th.dim, 150);
    const old = c.push(.{ .x = r.x, .y = r.y, .w = r.w - bar.w, .h = r.h });
    var y = area.y;
    var l = d.top;
    while (l < rows and y < r.y + r.h) : (l += 1) {
        const at = l * per;
        const s = b[at..@min(at + per, b.len)];
        const base = text.baseline(y, row_h, size, .mono);
        const here = g[0] == g[1] and d.cur >= at and d.cur < at + per;
        if (here) c.fill(.{ .x = r.x + gutter, .y = y, .w = r.w, .h = row_h }, th.current);
        var m = ed.firstHit(found, at -| 256);
        while (m < found.len and found[m][0] < at + s.len) : (m += 1) if (found[m][1] > at)
            rowMark(at, s.len, y, found[m][0], found[m][1], gfx.mix(th.bg, th.number, 90));
        if (g[0] < g[1]) rowMark(at, s.len, y, g[0], g[1], sel_col);
        var x: f32 = @floatFromInt(r.x + S(12));
        for (0..digits) |i| x = text.put(&c, x, base, hexDigit(at >> @intCast((digits - 1 - i) * 4)), size, if (here) th.fg else faint, .mono);
        for (s, 0..) |v, i| {
            const plain = v >= 0x20 and v < 0x7f;
            const col = if (v == 0) faint else if (plain) th.fg else th.number;
            if (ed.focus == .text and ed.overlay == .none and g[0] == g[1] and at + i == d.cur) {
                const mark = gfx.mix(th.bg, accent, if (blink) 150 else 70);
                c.round(.{ .x = cell(i, false) - S(2), .y = y + S(1), .w = @as(i32, @intFromFloat(cw * 2)) + S(4), .h = row_h - S(2) }, S(3), mark);
                c.fill(.{ .x = cell(i, true), .y = y + S(1), .w = @intFromFloat(@ceil(cw)), .h = row_h - S(2) }, mark);
            }
            const next = text.put(&c, @floatFromInt(cell(i, false)), base, hexDigit(v >> 4), size, col, .mono);
            _ = text.put(&c, next, base, hexDigit(v), size, col, .mono);
            if (v != ' ') _ = text.put(&c, @floatFromInt(cell(i, true)), base, if (plain) v else 0xb7, size, if (plain) th.string else faint, .mono);
        }
        y += row_h;
    }
    c.clip = old;
    scrollBar(@intCast(d.top), @intCast(max), @intCast(rows), @intCast(n));
}
fn hexDigit(v: usize) u21 {
    return "0123456789ABCDEF"[v & 15];
}
/// Colours what bytes `a` to `b` take up in the row that starts at `at`.
fn rowMark(at: usize, len: usize, y: i32, a: usize, b: usize, col: u32) void {
    if (a >= at + len or b <= at) return;
    const p = @max(a, at) - at;
    const q = @min(b, at + len) - at;
    for ([_]bool{ false, true }) |chars| {
        const x = cell(p, chars);
        const e = cell(q - 1, chars) + @as(i32, @intFromFloat(@ceil(if (chars) cw else cw * 2)));
        c.fill(.{ .x = x, .y = y, .w = e - x, .h = row_h }, col);
    }
}

// ---------------------------------------------------------------- the formatted page

var shown: struct { page: ?*md.Page = null, id: u32 = 0, rev: u32 = 0, w: i32 = 0, unit: i32 = 0, a: usize = 0, b: usize = 0, x: i32 = 0, y: i32 = 0 } = .{};
var goal: ?usize = null; // place in the source to scroll to
var page_rev: u32 = 0;
var show_sel = false;

pub fn forget(id: u32) void {
    if (shown.id == id) dropPage();
}
fn dropPage() void {
    if (shown.page) |p| {
        p.deinit();
        ed.gpa.destroy(p);
    }
    shown = .{};
}
/// Below 1 MB laying out takes a few milliseconds, so it is simply redone.
fn ready(d: *Doc, w: i32, unit: i32) *md.Page {
    if (shown.page) |p| if (shown.id == d.id and shown.rev == d.rev and shown.w == w and shown.unit == unit) return p;
    const same = shown.page != null and shown.id == d.id;
    const src = if (same) shown.page.?.srcAt(d.read_y) else 0;
    const keep = same and d.read_y > 0;
    dropPage();
    const p = md.make(ed.gpa, d.text(), w, unit);
    page_rev +%= 1;
    shown = .{ .page = p, .id = d.id, .rev = d.rev, .w = w, .unit = unit };
    if (keep and goal == null) d.read_y = p.yOf(src);
    return p;
}
fn current() ?*md.Page {
    const d = ed.cur();
    if (!d.reading) return null;
    if (shown.page == null or shown.id != d.id or shown.rev != d.rev) {
        const z = if (shown.unit > 0) shown.unit else S(conf.s.text_size);
        return ready(d, if (shown.w > 0) shown.w else 600, z);
    }
    return shown.page;
}
pub fn pageText() []const u8 {
    return if (current()) |p| p.plain.items else "";
}
pub fn pageStamp() u32 {
    return if (ed.cur().reading) page_rev else 0;
}
pub fn pageRange() [2]usize {
    return .{ @min(shown.a, shown.b), @max(shown.a, shown.b) };
}
pub fn pageSelection() []const u8 {
    if (current() == null) return "";
    const r = pageRange();
    const t = pageText();
    return t[@min(r[0], t.len)..@min(r[1], t.len)];
}
pub fn pageSelect(a: usize, b: usize) void {
    shown.a = a;
    shown.b = b;
    show_sel = a != b and b < pageText().len;
}
pub fn pageExtend(b: usize) void {
    shown.b = b;
}
pub fn pageScrollTo(src: usize) void {
    goal = src;
}
pub fn pageTop() usize {
    const p = current() orelse return 0;
    return if (ed.cur().read_y <= 0) 0 else p.srcAt(ed.cur().read_y);
}
pub fn pageAnchor(name: []const u8) bool {
    const p = current() orelse return false;
    ed.cur().read_y = p.anchor(name) orelse return false;
    return true;
}
pub fn pageAt(px: i32, py: i32) usize {
    const p = current() orelse return 0;
    const x = px - shown.x;
    const y = py - shown.y;
    // The nearest line, then the nearest piece on it.
    var best: ?*const md.Piece = null;
    var bd: i64 = std.math.maxInt(i64);
    for (p.pieces.items) |*q| {
        const dy: i64 = if (y < q.y) q.y - y else if (y >= q.y + q.h) y - q.y - q.h + 1 else 0;
        const dx: i64 = if (x < q.x) q.x - x else if (x >= q.x + q.w) x - q.x - q.w + 1 else 0;
        const v = dy * 100_000 + dx;
        if (v < bd) {
            bd = v;
            best = q;
        }
    }
    const q = best orelse return 0;
    if (y >= q.y + q.h and bd >= 100_000 and q == &p.pieces.items[p.pieces.items.len - 1]) return p.plain.items.len;
    var i: usize = q.a;
    var at: f32 = @floatFromInt(q.x);
    while (i < q.b) {
        const k = i;
        const w = text.advance(text.decode(p.plain.items, &i), q.size, q.face);
        if (@as(f32, @floatFromInt(x)) < at + w / 2) return k;
        at += w;
    }
    return q.b;
}
pub fn linkUrl(i: usize) []const u8 {
    const p = current() orelse return "";
    return if (i > 0 and i <= p.links.items.len) p.links.items[i - 1] else "";
}

fn page(d: *Doc, r: Rect) void {
    const unit = S(conf.s.text_size);
    bar = .{ .x = r.x + r.w - S(12), .y = r.y, .w = S(12), .h = r.h };
    const side = S(28);
    const w = std.math.clamp(r.w - bar.w - 2 * side, S(120), unit * 52);
    const p = ready(d, w, unit);
    const pad = S(22);
    const full = p.height + 2 * pad + S(30);
    if (goal) |g| d.read_y = if (g == 0) 0 else p.yOf(g);
    goal = null;
    if (show_sel) {
        const at = pageRange()[0];
        for (p.pieces.items) |q| if (at >= q.a and at < q.b) {
            if (q.y < d.read_y or q.y + q.h > d.read_y + r.h - 2 * pad) d.read_y = q.y - @divTrunc(r.h, 3);
            break;
        };
    }
    show_sel = false;
    const max = @max(0, full - r.h);
    d.read_y = std.math.clamp(d.read_y, 0, max);
    const x0 = r.x + @divTrunc(r.w - bar.w - w, 2);
    const y0 = r.y + pad - d.read_y;
    shown.x = x0;
    shown.y = y0;
    area = r;
    row_h = S(20);
    hit(r, .page, 0);
    if (p.pieces.items.len == 0) centered(r, "This file is empty. Press Edit to write in it", th.dim, false);
    for (p.boxes.items) |b| {
        if (y0 + b.y > r.y + r.h or y0 + b.y + b.h < r.y) continue;
        const q: Rect = .{ .x = x0 + b.x, .y = y0 + b.y, .w = b.w, .h = b.h };
        switch (b.look) {
            .panel => c.frame(q, S(6), th.line, th.panel),
            .rule => c.fill(q, th.line),
            .bar => c.round(q, S(2), gfx.mix(th.bg, accent, 150)),
            .chip => c.round(q, S(4), th.raised),
            .head_row => c.fill(q, th.panel),
            .cell => {
                c.fill(.{ .x = q.x, .y = q.y, .w = q.w, .h = 1 }, th.line);
                c.fill(.{ .x = q.x, .y = q.y + q.h - 1, .w = q.w, .h = 1 }, th.line);
                c.fill(.{ .x = q.x, .y = q.y, .w = 1, .h = q.h }, th.line);
                c.fill(.{ .x = q.x + q.w - 1, .y = q.y, .w = 1, .h = q.h }, th.line);
            },
            .dot => c.disc(@as(f32, @floatFromInt(q.x)) + @as(f32, @floatFromInt(q.w)) / 2, @as(f32, @floatFromInt(q.y)) + @as(f32, @floatFromInt(q.h)) / 2, @as(f32, @floatFromInt(q.w)) / 2, th.dim),
            .tick => c.frame(q, S(3), th.dim, th.bg),
            .tick_on => {
                c.round(q, S(3), accent);
                gfx.icon(&c, .check, q.x, q.y, q.w, onAccent());
            },
        }
    }
    const g = pageRange();
    const found = ed.matches();
    const over = hitLink(p, x0, y0);
    for (p.pieces.items) |q| {
        if (y0 + q.y > r.y + r.h or y0 + q.y + q.h < r.y) continue;
        const x = x0 + q.x;
        const y = y0 + q.y;
        var m = ed.firstHit(found, q.a -| 200);
        while (m < found.len and found[m][0] < q.b) : (m += 1) if (found[m][1] > q.a) lit(p, q, x, y, found[m][0], found[m][1], gfx.mix(th.bg, th.number, 90));
        if (g[0] < q.b and g[1] > q.a) lit(p, q, x, y, g[0], g[1], sel_col);
        const col = switch (q.ink) {
            .body => th.fg,
            .dim => gfx.mix(th.fg, th.dim, 180),
            .link => th.keyword,
            .code => th.fg,
            .class => inkOf(q.class),
        };
        const base = text.baseline(y, q.h, q.size, q.face);
        var i: usize = q.a;
        var px: f32 = @floatFromInt(x);
        while (i < q.b) px = text.put(&c, px, base, text.decode(p.plain.items, &i), q.size, col, q.face);
        if (q.strike) c.fill(.{ .x = x, .y = base - @divTrunc(q.size * 3, 10), .w = q.w, .h = @max(1, S(1)) }, col);
        if (q.link != 0) {
            if (q.link == over) c.fill(.{ .x = x, .y = base + S(2), .w = q.w, .h = @max(1, S(1)) }, col);
            const lr: Rect = .{ .x = x, .y = y, .w = q.w, .h = q.h };
            hit(lr, .link, q.link);
            explain(lr, p.links.items[q.link - 1], "");
        }
    }
    scrollBar(d.read_y, max, full, r.h);
}
fn hitLink(p: *md.Page, x0: i32, y0: i32) u32 {
    if (modal) return 0;
    for (p.pieces.items) |q| if (q.link != 0 and (Rect{ .x = x0 + q.x, .y = y0 + q.y, .w = q.w, .h = q.h }).has(mx, my)) return q.link;
    return 0;
}
fn lit(p: *md.Page, q: md.Piece, x: i32, y: i32, a: usize, b: usize, col: u32) void {
    var i: usize = q.a;
    var at: f32 = @floatFromInt(x);
    var from = at;
    while (i < q.b) {
        if (i == a) from = at;
        if (i == b) break;
        at += text.advance(text.decode(p.plain.items, &i), q.size, q.face);
    }
    c.fill(.{ .x = @intFromFloat(from), .y = y, .w = @intFromFloat(@ceil(at - from)), .h = q.h }, col);
}

// ---------------------------------------------------------------- menus and boxes

pub const main_menu = [_]?Cmd{ .new, .open, .save, .save_as, .reopen, .show_folder, null, .find, .replace, .goto, null, .duplicate, .line_up, .line_down, .comment, null, .read, .bytes, .wrap, .numbers, .dark, .read_first, .make_default, null, .quit };
pub const text_menu = [_]?Cmd{ .cut, .copy, .paste, null, .select_all, .find, null, .read, .bytes, .copy_path, .show_folder };
pub const page_menu = [_]?Cmd{ .copy, .select_all, null, .find, .read, null, .copy_path, .show_folder };
pub const tab_menu = [_]?Cmd{ .save, .save_as, .close, null, .copy_path, .show_folder };
var items: []const ?Cmd = &.{};
pub var menu_row: ?usize = null;
var at_x: i32 = 0;
var at_y: i32 = 0;

pub fn openMenu(l: []const ?Cmd, px: i32, py: i32) void {
    items = l;
    menu_row = null;
    at_x = px;
    at_y = py;
    ed.overlay = .menu;
}
fn shows(o: ?Cmd) bool {
    const cmd = o orelse return true;
    return (cmd != .read and cmd != .bytes) or ed.can(cmd);
}
pub fn menuStep(down: bool) void {
    var n: usize = 0;
    var i = menu_row orelse if (down) items.len - 1 else 0;
    while (n < items.len) : (n += 1) {
        i = if (down) (i + 1) % items.len else (i + items.len - 1) % items.len;
        if (items[i]) |q| if (shows(q) and ed.can(q)) {
            menu_row = i;
            return;
        };
    }
}
pub fn menuPick(i: usize) void {
    const cmd = items[i] orelse return;
    if (!ed.can(cmd)) return;
    ed.overlay = .none;
    ed.run(cmd);
}
fn menu() void {
    hits.clearRetainingCapacity();
    hit(.{ .w = c.w, .h = c.h }, .dismiss, 0);
    const main = at_x < 0;
    const rh = S(28);
    var h: i32 = S(12) + if (main) S(28) else 0;
    var w: i32 = S(210);
    for (items) |o| {
        if (!shows(o)) continue;
        h += if (o == null) S(9) else rh;
        if (o) |q| w = @max(w, text.width(ed.info(q).label, fs, false) + text.width(ed.info(q).keys, fs - S(1), false) + S(82));
    }
    const x = std.math.clamp(if (main) c.w - w - S(8) else at_x, S(4), @max(S(4), c.w - w - S(4)));
    var y = std.math.clamp(if (main) S(42) else at_y, S(4), @max(S(4), c.h - h - S(4)));
    const r: Rect = .{ .x = x, .y = y, .w = w, .h = h };
    c.shade(.{ .x = r.x + S(3), .y = r.y + S(4), .w = r.w, .h = r.h }, 0, 70);
    c.frame(r, S(8), th.line, if (conf.s.dark) th.raised else th.bg);
    hit(r, .none, 0);
    y += S(6);
    for (items, 0..) |o, i| {
        if (!shows(o)) continue;
        const q = o orelse {
            c.fill(.{ .x = x + S(10), .y = y + S(4), .w = w - S(20), .h = 1 }, th.line);
            y += S(9);
            continue;
        };
        const n = ed.info(q);
        const ok = ed.can(q);
        const b: Rect = .{ .x = x + S(5), .y = y, .w = w - S(10), .h = rh };
        if (hot(b)) menu_row = i;
        if (ok and menu_row == i) c.round(b, S(5), if (conf.s.dark) gfx.mix(th.raised, th.fg, 25) else th.hover);
        const col = if (ok) th.fg else gfx.mix(th.raised, th.dim, 140);
        if (ed.checked(q)) |on| {
            if (on) gfx.icon(&c, .check, b.x + S(9), b.y + S(7), S(14), accent);
        } else if (n.icon) |ic| gfx.icon(&c, ic, b.x + S(8), b.y + S(6), S(16), if (ok) th.dim else col);
        _ = label(b.x + S(34), b.y, b.h, n.label, col, w);
        const kw = text.width(n.keys, fs - S(1), false);
        _ = small(b.x + b.w - kw - S(10), b.y, b.h, n.keys, th.dim, kw + 1);
        hit(b, .item, i);
        y += rh;
    }
    if (main) {
        c.fill(.{ .x = x + S(10), .y = y + S(2), .w = w - S(20), .h = 1 }, th.line);
        _ = small(x + S(15), y + S(4), S(24), "Den Text Editor " ++ @import("options").version ++ ", by Wolf Tech", th.dim, w);
    }
}

fn box(w0: i32, h: i32, title: []const u8) Rect {
    c.shade(.{ .w = c.w, .h = c.h }, 0, 110);
    hits.clearRetainingCapacity();
    hit(.{ .w = c.w, .h = c.h }, .dismiss, 0);
    const w = @min(w0, c.w - S(20));
    const r: Rect = .{ .x = @divTrunc(c.w - w, 2), .y = @max(S(10), @divTrunc(c.h - h, 3)), .w = w, .h = h };
    c.frame(r, S(10), th.line, if (conf.s.dark) th.panel else th.bg);
    hit(r, .none, 0);
    _ = text.draw(&c, r.x + S(20), r.y + S(14), S(28), title, fs + S(3), th.fg, true, w - S(40));
    return r;
}
fn askBox() void {
    const q = &ed.ask;
    const r = box(S(480), S(134), q.title);
    // Break the text at a space when it is too long for one line.
    const w = r.w - S(40);
    var y = r.y + S(44);
    var rest = q.body;
    while (rest.len > 0) {
        var k = rest.len;
        if (text.width(rest, fs, false) > w) {
            k = text.hit(rest, fs, w);
            k = (std.mem.lastIndexOfScalar(u8, rest[0..k], ' ') orelse k - 1) + 1;
        }
        _ = label(r.x + S(20), y, S(20), rest[0..k], th.dim, w + S(4));
        rest = rest[k..];
        y += S(19);
    }
    var x = r.x + r.w - S(16);
    var i: usize = 3;
    while (i > 0) {
        i -= 1;
        const s = q.buttons[i];
        if (s.len == 0) continue;
        const bw = @max(S(84), text.width(s, fs, true) + S(28));
        x -= bw;
        const b: Rect = .{ .x = x, .y = r.y + r.h - S(44), .w = bw, .h = S(32) };
        button(b, s, i == q.sel, .ask, i);
        x -= S(8);
    }
}
fn promptBox() void {
    const line = ed.prompt_for == .line;
    const r = box(S(if (line) 320 else 560), S(142), switch (ed.prompt_for) {
        .open => "Open a file",
        .save => "Save as",
        .line => if (ed.cur().bytes) "Go to byte" else "Go to line",
    });
    field(.{ .x = r.x + S(20), .y = r.y + S(50), .w = r.w - S(40), .h = S(32) }, &ed.prompt, .prompt, if (line and ed.cur().bytes) ed.tmp("0 to {d}, or like 0x200", .{ed.cur().buf.items.len -| 1}) else if (line) ed.tmp("1 to {d}", .{ed.cur().lines.items.len}) else "/path/to/file");
    const y = r.y + r.h - S(46);
    button(.{ .x = r.x + r.w - S(104), .y = y, .w = S(84), .h = S(32) }, switch (ed.prompt_for) {
        .open => "Open",
        .save => "Save",
        .line => "Go",
    }, true, .prompt_ok, 0);
    button(.{ .x = r.x + r.w - S(196), .y = y, .w = S(84), .h = S(32) }, "Cancel", false, .dismiss, 0);
}
fn toast(w: i32, bottom_y: i32) void {
    if (ed.toast.len == 0 or ed.now > ed.toast_until) return;
    const tw = @min(text.width(ed.toast, fs, false), w - S(60));
    const r: Rect = .{ .x = @divTrunc(w - tw - S(32), 2), .y = bottom_y - S(50), .w = tw + S(32), .h = S(38) };
    c.frame(r, S(8), th.line, if (conf.s.dark) 0x26303f else 0x222a37);
    _ = label(r.x + S(16), r.y, r.h, ed.toast, 0xf2f3f5, tw + 1);
    hit(r, .none, 0);
}

// ---------------------------------------------------------------- what a control does, after a moment

pub var tip: ?u64 = null;
pub var tip_since: i64 = 0;
/// The control just clicked. It has been understood, so its text goes away.
pub var tip_off: ?u64 = null;
pub const tip_delay = 450;
var tip_now: ?u64 = null;
var bub: struct { r: Rect = .{}, s: []const u8 = "", keys: []const u8 = "" } = .{};

fn explain(r: Rect, s: []const u8, keys: []const u8) void {
    if (s.len == 0 or !hot(r)) return;
    bub = .{ .r = r.cut(c.clip), .s = s, .keys = keys };
    var h = std.hash.Wyhash.init(0);
    h.update(std.mem.asBytes(&[2]i32{ r.x, r.y }));
    h.update(s);
    tip_now = h.final();
}
fn bubble() void {
    const id = tip orelse return;
    if (id == tip_off or ed.now - tip_since < tip_delay or ed.overlay != .none) return;
    const z = fs - S(1);
    const kw = if (bub.keys.len > 0) text.width(bub.keys, z, false) + S(12) else 0;
    const wide = @min(text.width(bub.s, z, false), c.w - S(30) - kw);
    const w = wide + kw + S(18);
    const h = S(27);
    const x = std.math.clamp(bub.r.x, S(4), @max(S(4), c.w - w - S(4)));
    var y = bub.r.y + bub.r.h + S(5);
    if (y + h > c.h - S(3)) y = @max(S(3), bub.r.y - h - S(5));
    c.shade(.{ .x = x + S(2), .y = y + S(3), .w = w, .h = h }, 0, 60);
    c.frame(.{ .x = x, .y = y, .w = w, .h = h }, S(5), gfx.mix(th.line, th.dim, 90), if (conf.s.dark) th.raised else th.bg);
    _ = text.draw(&c, x + S(9), y, h, bub.s, z, th.fg, false, wide + 1);
    if (kw > 0) _ = text.draw(&c, x + S(9) + wide + S(12), y, h, bub.keys, z, th.dim, false, kw);
}
