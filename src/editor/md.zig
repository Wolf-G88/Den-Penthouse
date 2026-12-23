//! Turns Markdown into a page: positioned pieces of text and a few boxes.
//! All visible text also goes into `plain`, in reading order, so selecting,
//! copying and finding work on what you see.
const std = @import("std");
const text = @import("../text.zig");
const hl = @import("hl.zig");
const Face = text.Face;
const List = std.ArrayList;

pub const Ink = enum { body, dim, link, code, class };
pub const Piece = struct { x: i32, y: i32, w: i32, h: i32, a: u32, b: u32, size: i32, face: Face, ink: Ink = .body, class: hl.Class = .none, strike: bool = false, link: u32 = 0 };
pub const Look = enum { panel, rule, bar, tick, tick_on, dot, head_row, cell, chip };
pub const Box = struct { x: i32, y: i32, w: i32, h: i32, look: Look };
const Head = struct { slug: []const u8, y: i32 };
const Mark = struct { src: usize, y: i32 };

const Style = struct { bold: bool = false, italic: bool = false, code: bool = false, strike: bool = false, link: u32 = 0 };
const Run = struct { a: u32, b: u32, s: Style };

pub const Page = struct {
    ar: std.heap.ArenaAllocator,
    plain: List(u8) = .empty,
    pieces: List(Piece) = .empty,
    boxes: List(Box) = .empty,
    links: List([]const u8) = .empty,
    heads: List(Head) = .empty,
    /// Where parts of the source ended up, to keep the place when switching.
    marks: List(Mark) = .empty,
    height: i32 = 0,

    pub fn deinit(p: *Page) void {
        p.ar.deinit();
    }
    pub fn yOf(p: *const Page, src: usize) i32 {
        var y: i32 = 0;
        for (p.marks.items) |m| {
            if (m.src > src) break;
            y = m.y;
        }
        return y;
    }
    pub fn srcAt(p: *const Page, y: i32) usize {
        var s: usize = 0;
        for (p.marks.items) |m| if (m.y <= y + 2) {
            s = m.src;
        };
        return s;
    }
    pub fn anchor(p: *const Page, name: []const u8) ?i32 {
        for (p.heads.items) |h| if (std.ascii.eqlIgnoreCase(h.slug, name)) return h.y;
        return null;
    }
};

const Def = struct { name: []const u8, url: []const u8 };

const Maker = struct {
    p: *Page,
    a: std.mem.Allocator,
    src: []const u8,
    unit: i32, // body text size
    defs: List(Def) = .empty,
    y: i32 = 0,

    fn dy(m: *const Maker, tenths: i32) i32 {
        return @divTrunc(m.unit * tenths, 10);
    }
    fn mark(m: *Maker, l: []const u8) void {
        const at = @intFromPtr(l.ptr) -% @intFromPtr(m.src.ptr);
        if (at <= m.src.len) m.p.marks.append(m.a, .{ .src = at, .y = m.y }) catch {};
    }
    fn box(m: *Maker, b: Box) void {
        m.p.boxes.append(m.a, b) catch {};
    }

    // -------------------------------------------------------- inline

    fn say(m: *Maker, runs: *List(Run), s: []const u8, st: Style) void {
        if (s.len == 0) return;
        const a: u32 = @intCast(m.p.plain.items.len);
        m.p.plain.appendSlice(m.a, s) catch return;
        const b: u32 = @intCast(m.p.plain.items.len);
        if (runs.items.len > 0) {
            const l = &runs.items[runs.items.len - 1];
            if (l.b == a and std.meta.eql(l.s, st)) {
                l.b = b;
                return;
            }
        }
        runs.append(m.a, .{ .a = a, .b = b, .s = st }) catch {};
    }
    fn link(m: *Maker, url: []const u8) u32 {
        m.p.links.append(m.a, m.a.dupe(u8, url) catch "") catch return 0;
        return @intCast(m.p.links.items.len);
    }
    fn def(m: *const Maker, name: []const u8) ?[]const u8 {
        for (m.defs.items) |d| if (std.ascii.eqlIgnoreCase(d.name, name)) return d.url;
        return null;
    }

    fn closer(s: []const u8, from: usize, d: []const u8) ?usize {
        var i = from;
        while (i < s.len) {
            if (s[i] == '\\') {
                i += 2;
                continue;
            }
            if (s[i] == '`') if (ticks(s, i)) |t| {
                i = t.end;
                continue;
            };
            if (std.mem.startsWith(u8, s[i..], d) and i > from and !space(s[i - 1])) {
                var n: usize = i;
                while (n < s.len and s[n] == d[0]) n += 1;
                const run = n - i;
                // A lone * must not stop at half of a **.
                if (d.len == 1 and run == 2) {
                    i = n;
                    continue;
                }
                const at = n - d.len; // the innermost pair closes first
                if (d[0] != '_' or n >= s.len or !word(s[n])) return at;
                i = n;
                continue;
            }
            i += 1;
        }
        return null;
    }
    fn ticks(s: []const u8, i: usize) ?struct { a: usize, b: usize, end: usize } {
        const n = (std.mem.indexOfNonePos(u8, s, i, "`") orelse s.len) - i;
        var k = i + n;
        while (std.mem.indexOfScalarPos(u8, s, k, '`')) |q| {
            const e = std.mem.indexOfNonePos(u8, s, q, "`") orelse s.len;
            if (e - q == n) return .{ .a = i + n, .b = q, .end = e };
            k = e;
        }
        return null;
    }
    fn bracket(s: []const u8, i: usize, o: u8, c: u8) ?usize {
        var deep: usize = 0;
        var k = i;
        while (k < s.len) : (k += 1) {
            if (s[k] == '\\') k += 1 else if (s[k] == o) deep += 1 else if (s[k] == c) {
                deep -= 1;
                if (deep == 0) return k;
            }
        }
        return null;
    }
    const Target = struct { url: []const u8, end: usize };
    /// What follows [text]: (url "title"), [name] or nothing.
    fn target(m: *const Maker, s: []const u8, a: usize, b: usize) ?Target {
        if (b + 1 < s.len and s[b + 1] == '(') if (bracket(s, b + 1, '(', ')')) |e| {
            const t = std.mem.trim(u8, s[b + 2 .. e], " \t\n");
            if (t.len > 1 and t[0] == '<') return .{ .url = t[1 .. std.mem.indexOfScalar(u8, t, '>') orelse t.len], .end = e + 1 };
            return .{ .url = t[0 .. std.mem.indexOfAny(u8, t, " \t\n") orelse t.len], .end = e + 1 };
        };
        if (b + 1 < s.len and s[b + 1] == '[') if (std.mem.indexOfScalarPos(u8, s, b + 2, ']')) |e| {
            if (m.def(if (e == b + 2) s[a..b] else s[b + 2 .. e])) |u| return .{ .url = u, .end = e + 1 };
        };
        if (m.def(s[a..b])) |u| return .{ .url = u, .end = b + 1 };
        return null;
    }

    fn spans(m: *Maker, runs: *List(Run), s: []const u8, st0: Style, deep: u8) void {
        var st = st0;
        var i: usize = 0;
        var from: usize = 0;
        var hopeless: [5]bool = @splat(false); // no closer from here on
        while (i < s.len) {
            const c = s[i];
            switch (c) {
                '\\' => {
                    if (i + 1 >= s.len) break;
                    if (s[i + 1] == '\n') {
                        m.say(runs, s[from..i], st);
                        from = i + 1;
                        m.say(runs, "\n", .{});
                        from = i + 2;
                        i += 2;
                    } else if (std.ascii.isPrint(s[i + 1]) and !std.ascii.isAlphanumeric(s[i + 1]) and s[i + 1] != ' ') {
                        m.say(runs, s[from..i], st);
                        from = i + 1;
                        i += 2;
                    } else i += 1;
                    continue;
                },
                '\n' => {
                    const t = std.mem.trimRight(u8, s[from..i], " ");
                    const hard = s[from..i].len >= t.len + 2;
                    m.say(runs, t, st);
                    m.say(runs, if (hard) "\n" else " ", if (hard) .{} else st);
                    i += 1;
                    while (i < s.len and s[i] == ' ') i += 1;
                    from = i;
                    continue;
                },
                '`' => if (ticks(s, i)) |t| {
                    m.say(runs, s[from..i], st);
                    var q = st;
                    q.code = true;
                    var in = s[t.a..t.b];
                    if (in.len > 2 and in[0] == ' ' and in[in.len - 1] == ' ') in = in[1 .. in.len - 1];
                    const flat = m.a.dupe(u8, in) catch return;
                    std.mem.replaceScalar(u8, flat, '\n', ' ');
                    m.say(runs, flat, q);
                    i = t.end;
                    from = i;
                    continue;
                } else {
                    i = std.mem.indexOfNonePos(u8, s, i, "`") orelse s.len;
                    continue;
                },
                '!' => if (i + 1 < s.len and s[i + 1] == '[' and deep < 8) {
                    if (bracket(s, i + 1, '[', ']')) |b| if (m.target(s, i + 2, b)) |t| {
                        m.say(runs, s[from..i], st);
                        m.picture(runs, s[i + 2 .. b], t.url, st);
                        i = t.end;
                        from = i;
                        continue;
                    };
                },
                '[' => if (deep < 8 and st.link == 0) {
                    if (bracket(s, i, '[', ']')) |b| if (m.target(s, i + 1, b)) |t| {
                        m.say(runs, s[from..i], st);
                        var q = st;
                        q.link = m.link(t.url);
                        m.spans(runs, s[i + 1 .. b], q, deep + 1);
                        i = t.end;
                        from = i;
                        continue;
                    };
                },
                '*', '_', '~' => if (deep < 8) {
                    const two = i + 1 < s.len and s[i + 1] == c;
                    const n: usize = if (two) 2 else 1;
                    const k: usize = if (c == '~') 4 else (if (c == '*') @as(usize, 0) else 2) + n - 1;
                    const opens = i + n < s.len and !space(s[i + n]) and (c != '_' or i == 0 or !word(s[i - 1])) and (c != '~' or two);
                    if (opens and !hopeless[k]) {
                        if (closer(s, i + n, s[i..][0..n])) |e| {
                            m.say(runs, s[from..i], st);
                            var q = st;
                            if (c == '~') q.strike = true else if (two) q.bold = true else q.italic = true;
                            m.spans(runs, s[i + n .. e], q, deep + 1);
                            i = e + n;
                            from = i;
                            continue;
                        }
                        hopeless[k] = true;
                    }
                    i += n;
                    continue;
                },
                '<' => if (std.mem.indexOfScalarPos(u8, s, i, '>')) |e| {
                    const t = s[i + 1 .. e];
                    if (std.mem.startsWith(u8, s[i..], "<!--")) {
                        m.say(runs, s[from..i], st);
                        i = if (std.mem.indexOfPos(u8, s, i, "-->")) |z| z + 3 else s.len;
                        from = i;
                        continue;
                    }
                    const mail = std.mem.indexOfScalar(u8, t, '@') != null and std.mem.indexOfAny(u8, t, " =") == null;
                    if (web(t) or mail) {
                        m.say(runs, s[from..i], st);
                        var q = st;
                        q.link = m.link(if (web(t)) t else std.mem.concat(m.a, u8, &.{ "mailto:", t }) catch t);
                        m.say(runs, t, q);
                    } else if (t.len > 0 and (std.ascii.isAlphabetic(t[0]) or t[0] == '/')) {
                        m.say(runs, s[from..i], st);
                        m.tag(runs, t, &st, st0);
                    } else {
                        i += 1;
                        continue;
                    }
                    i = e + 1;
                    from = i;
                    continue;
                },
                '&' => if (entity(s[i..])) |v| {
                    m.say(runs, s[from..i], st);
                    var b: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(v[0], &b) catch 0;
                    m.say(runs, b[0..n], st);
                    i += v[1];
                    from = i;
                    continue;
                },
                'h' => if (st.link == 0 and web(s[i..]) and (i == 0 or !word(s[i - 1]))) {
                    var e = std.mem.indexOfAnyPos(u8, s, i, " \t\n<>\"`") orelse s.len;
                    while (e > i and std.mem.indexOfScalar(u8, ".,;:!?'*_", s[e - 1]) != null) e -= 1;
                    if (s[e - 1] == ')' and std.mem.indexOfScalar(u8, s[i..e], '(') == null) e -= 1;
                    m.say(runs, s[from..i], st);
                    var q = st;
                    q.link = m.link(s[i..e]);
                    m.say(runs, s[i..e], q);
                    i = e;
                    from = i;
                    continue;
                },
                else => {},
            }
            i += 1;
        }
        m.say(runs, s[@min(from, s.len)..], st);
    }
    fn picture(m: *Maker, runs: *List(Run), alt: []const u8, url: []const u8, st: Style) void {
        var q = st;
        if (q.link == 0) q.link = m.link(url);
        const n = if (alt.len > 0) alt else std.fs.path.basenamePosix(url);
        m.say(runs, std.fmt.allocPrint(m.a, "[picture: {s}]", .{n}) catch return, q);
    }
    /// The few HTML tags people use in Markdown. Others only disappear.
    fn tag(m: *Maker, runs: *List(Run), t: []const u8, st: *Style, base: Style) void {
        const off = t[0] == '/';
        const r = t[@intFromBool(off)..];
        const n = r[0 .. std.mem.indexOfAny(u8, r, " \t\n/") orelse r.len];
        const is = std.ascii.eqlIgnoreCase;
        if (is(n, "br")) m.say(runs, "\n", .{});
        if (is(n, "b") or is(n, "strong")) st.bold = !off or base.bold;
        if (is(n, "i") or is(n, "em")) st.italic = !off or base.italic;
        if (is(n, "code") or is(n, "kbd") or is(n, "samp")) st.code = !off or base.code;
        if (is(n, "s") or is(n, "del")) st.strike = !off or base.strike;
        if (is(n, "a")) st.link = if (off) base.link else if (attr(r, "href")) |u| m.link(u) else st.link;
        if (is(n, "img")) if (attr(r, "src")) |u| m.picture(runs, attr(r, "alt") orelse "", u, st.*);
    }

    // -------------------------------------------------------- lines on the page

    const Flow = struct { x: i32, w: i32, size: i32, face: Face = .regular, ink: Ink = .body, gap: i32 = 16, side: enum { left, center, right } = .left };

    /// Breaks runs into lines and places them from the current height on.
    /// Everything they cover must be the newest part of `plain`.
    fn flow(m: *Maker, runs: []const Run, f: Flow) void {
        const lh = @divTrunc(f.size * f.gap, 10);
        if (runs.len == 0) return;
        const all = m.p.plain.items;
        const end = runs[runs.len - 1].b;
        var a: usize = runs[0].a;
        var first: usize = 0;
        while (a < end) {
            // Where this line ends
            var w: f32 = 0;
            var i = a;
            var brk: usize = 0;
            var r = first;
            var line_w: f32 = 0;
            var brk_w: f32 = 0;
            var stop = end;
            var next: usize = end;
            while (i < end) {
                while (i >= runs[r].b) r += 1;
                if (all[i] == '\n') {
                    stop = @intCast(i);
                    next = i + 1;
                    break;
                }
                const at = i;
                const cp = text.decode(all, &i);
                const wide = text.advance(cp, size(f, runs[r].s), faceOf(f, runs[r].s));
                if (cp == ' ') {
                    brk = at;
                    brk_w = w;
                }
                w += wide;
                if (cp != ' ') line_w = w;
                if (w > @as(f32, @floatFromInt(f.w)) and cp != ' ' and at > a) {
                    if (brk > a) {
                        stop = @intCast(brk);
                        next = brk + 1;
                        line_w = brk_w;
                    } else {
                        stop = @intCast(at);
                        next = at;
                        line_w = w - wide;
                    }
                    break;
                }
            }
            var x: f32 = @floatFromInt(f.x);
            const spare = @as(f32, @floatFromInt(f.w)) - line_w;
            if (f.side == .center) x += @max(0, spare / 2);
            if (f.side == .right) x += @max(0, spare);
            r = first;
            while (r < runs.len and runs[r].a < stop) : (r += 1) {
                const s = @max(runs[r].a, a);
                const e = @min(runs[r].b, stop);
                if (s >= e) continue;
                const st = runs[r].s;
                const z = size(f, st);
                const fc = faceOf(f, st);
                const x1 = x + widthOf(all[s..e], z, fc);
                const px: i32 = @intFromFloat(@floor(x));
                const pw = @as(i32, @intFromFloat(@ceil(x1))) - px;
                if (st.code) m.box(.{ .x = px - 2, .y = m.y + @divTrunc(lh - z, 2) - @divTrunc(z, 5), .w = pw + 4, .h = z + @divTrunc(z * 2, 5), .look = .chip });
                m.p.pieces.append(m.a, .{ .x = px, .y = m.y, .w = pw, .h = lh, .a = @intCast(s), .b = @intCast(e), .size = z, .face = fc, .ink = if (st.link != 0) .link else if (st.code) .code else f.ink, .strike = st.strike, .link = st.link }) catch return;
                x = x1;
            }
            m.y += lh;
            a = next;
            while (first + 1 < runs.len and runs[first].b <= a) first += 1;
        }
    }
    fn size(f: Flow, s: Style) i32 {
        return if (s.code) @divTrunc(f.size * 9, 10) else f.size;
    }
    fn faceOf(f: Flow, s: Style) Face {
        return if (s.code) .mono else if (s.bold) .bold else if (s.italic) .italic else f.face;
    }
    fn endBlock(m: *Maker, s: []const u8) void {
        m.p.plain.appendSlice(m.a, s) catch {};
    }

    // -------------------------------------------------------- blocks

    fn blocks(m: *Maker, lines: []const []const u8, x: i32, w0: i32, deep: u8, tight: bool, quoted: bool) void {
        const w = @max(w0, m.unit * 4);
        const gap = if (tight) m.dy(2) else m.dy(8);
        const ink: Ink = if (quoted) .dim else .body;
        var i: usize = 0;
        while (i < lines.len) {
            const l = lines[i];
            const t = std.mem.trim(u8, l, " \t");
            if (t.len == 0) {
                i += 1;
                continue;
            }
            m.mark(l);
            const in = indentOf(l);
            if (in >= 4) {
                var e = i;
                var last = i;
                while (e < lines.len and (blank(lines[e]) or indentOf(lines[e]) >= 4)) : (e += 1) if (!blank(lines[e])) {
                    last = e;
                };
                const c = m.a.alloc([]const u8, last + 1 - i) catch return;
                for (c, lines[i .. last + 1]) |*o, q| o.* = cut(q, 4);
                m.listing(c, null, x, w);
                i = last + 1;
                continue;
            }
            if (fenceOf(t)) |f| {
                var e = i + 1;
                while (e < lines.len) : (e += 1) {
                    const q = std.mem.trim(u8, lines[e], " \t");
                    if (q.len >= f.n and std.mem.indexOfNone(u8, q, t[0..1]) == null) break;
                }
                const c = m.a.alloc([]const u8, e - i - 1) catch return;
                for (c, lines[i + 1 .. e]) |*o, q| o.* = cut(q, in);
                m.listing(c, hl.named(f.lang), x, w);
                i = @min(e + 1, lines.len);
                continue;
            }
            if (heading(t)) |h| {
                m.head(h.level, h.text, x, w);
                i += 1;
                continue;
            }
            if (isRule(t)) {
                m.y += m.dy(6);
                m.box(.{ .x = x, .y = m.y, .w = w, .h = 1, .look = .rule });
                m.y += m.dy(14);
                i += 1;
                continue;
            }
            if (t[0] == '>' and deep < 12) {
                var e = i;
                var c: List([]const u8) = .empty;
                while (e < lines.len) : (e += 1) {
                    const q = std.mem.trimLeft(u8, lines[e], " ");
                    if (q.len > 0 and q[0] == '>') {
                        c.append(m.a, if (q.len > 1 and q[1] == ' ') q[2..] else q[1..]) catch return;
                    } else if (!blank(q) and !starts(q) and !blank(c.items[c.items.len - 1])) c.append(m.a, q) catch return else break;
                }
                const y0 = m.y;
                m.blocks(c.items, x + m.dy(14), w - m.dy(14), deep + 1, false, true);
                m.box(.{ .x = x, .y = y0, .w = @max(2, @divTrunc(m.unit, 5)), .h = m.y - y0 - m.dy(8), .look = .bar });
                i = e;
                continue;
            }
            if (marker(l) != null and deep < 12) {
                i = m.list(lines, i, x, w, deep, quoted);
                m.y += if (tight and deep > 0) 0 else m.dy(6);
                continue;
            }
            if (i + 1 < lines.len and std.mem.indexOfScalar(u8, t, '|') != null and isDivider(lines[i + 1])) {
                var e = i + 2;
                while (e < lines.len and !blank(lines[e]) and std.mem.indexOfScalar(u8, lines[e], '|') != null) e += 1;
                m.table(lines[i..e], x, w);
                i = e;
                continue;
            }
            if (std.mem.startsWith(u8, t, "<!--")) {
                while (i < lines.len and std.mem.indexOf(u8, lines[i], "-->") == null) i += 1;
                i += 1;
                continue;
            }
            // A paragraph runs until something else begins.
            var e = i + 1;
            var under: u8 = 0;
            while (e < lines.len and !blank(lines[e])) : (e += 1) {
                const q = std.mem.trim(u8, lines[e], " \t");
                if (indentOf(lines[e]) < 4 and std.mem.indexOfNone(u8, q, "=") == null) under = 1;
                if (indentOf(lines[e]) < 4 and std.mem.indexOfNone(u8, q, "-") == null) under = 2;
                if (under > 0 or (indentOf(lines[e]) < 4 and starts(lines[e]))) break;
            }
            const joined = std.mem.join(m.a, "\n", lines[i..e]) catch return;
            const body = std.mem.trim(u8, joined, " \t");
            i = e + @intFromBool(under > 0);
            if (under > 0) {
                m.head(under, body, x, w);
                continue;
            }
            var runs: List(Run) = .empty;
            m.spans(&runs, body, .{}, 0);
            // HTML that leaves nothing to see leaves no gap either.
            var seen = false;
            for (runs.items) |r| seen = seen or !blank(m.p.plain.items[r.a..r.b]);
            if (!seen) continue;
            m.flow(runs.items, .{ .x = x, .w = w, .size = m.unit, .ink = ink });
            m.endBlock(if (tight) "\n" else "\n\n");
            m.y += gap;
        }
    }

    fn head(m: *Maker, level: u8, s: []const u8, x: i32, w: i32) void {
        const z = m.dy(([_]i32{ 0, 20, 16, 13, 11, 10, 10 })[level]);
        if (m.p.plain.items.len > 0) m.y += m.dy(if (level < 3) 10 else 5);
        const y0 = m.y;
        const at = m.p.plain.items.len;
        var runs: List(Run) = .empty;
        m.spans(&runs, s, .{}, 0);
        for (runs.items) |*r| r.s.bold = !r.s.code;
        m.flow(runs.items, .{ .x = x, .w = w, .size = z, .face = .bold, .gap = 14, .ink = if (level == 6) .dim else .body });
        m.p.heads.append(m.a, .{ .slug = m.slug(m.p.plain.items[at..]), .y = y0 }) catch {};
        m.endBlock("\n\n");
        if (level < 3) {
            m.y += m.dy(3);
            m.box(.{ .x = x, .y = m.y, .w = w, .h = 1, .look = .rule });
            m.y += m.dy(4);
        }
        m.y += m.dy(6);
    }
    fn slug(m: *Maker, s: []const u8) []const u8 {
        var o: List(u8) = .empty;
        for (s) |c| if (c == ' ' or c == '-') o.append(m.a, '-') catch {} else if (word(c)) o.append(m.a, std.ascii.toLower(c)) catch {};
        return o.items;
    }

    fn listing(m: *Maker, lines: []const []const u8, lang: ?*const hl.Lang, x: i32, w: i32) void {
        const z = @divTrunc(m.unit * 9, 10);
        const lh = @divTrunc(z * 15, 10);
        const pad = m.dy(8);
        const y0 = m.y;
        m.y += pad;
        const wide: f32 = @floatFromInt(w - 2 * pad);
        var st: hl.State = .normal;
        for (lines) |raw| {
            const l = untab(m.a, raw);
            const cl = m.a.alloc(hl.Class, l.len) catch return;
            st = hl.scan(lang orelse &hl.plain, l, st, cl);
            const at = m.p.plain.items.len;
            m.p.plain.appendSlice(m.a, l) catch return;
            m.p.plain.append(m.a, '\n') catch return;
            var i: usize = 0;
            var px: f32 = 0;
            while (i < l.len) {
                const a = i;
                const x0 = px;
                var over = false;
                while (i < l.len and cl[i] == cl[a]) {
                    var n = i;
                    const adv = text.advance(text.decode(l, &n), z, .mono);
                    if (px + adv > wide and px > 0) {
                        over = true;
                        break;
                    }
                    px += adv;
                    i = n;
                }
                if (i > a) m.p.pieces.append(m.a, .{ .x = x + pad + @as(i32, @intFromFloat(@round(x0))), .y = m.y, .w = @intFromFloat(@ceil(px - x0)), .h = lh, .a = @intCast(at + a), .b = @intCast(at + i), .size = z, .face = .mono, .ink = .class, .class = cl[a] }) catch return;
                if (over) {
                    m.y += lh;
                    px = 0;
                }
            }
            m.y += lh;
        }
        m.endBlock("\n");
        m.y += pad;
        m.box(.{ .x = x, .y = y0, .w = w, .h = m.y - y0, .look = .panel });
        m.y += m.dy(9);
    }

    fn list(m: *Maker, lines: []const []const u8, from: usize, x: i32, w: i32, deep: u8, quoted: bool) usize {
        const kind = marker(lines[from]).?.kind;
        // Blank lines between items spread the list out.
        var i = from;
        var loose = false;
        var items: List([][]const u8) = .empty;
        var blanks = false;
        while (i < lines.len) {
            const k = marker(lines[i]) orelse break;
            if (k.kind != kind or indentOf(lines[i]) >= 4) break;
            if (blanks) loose = true;
            var c: List([]const u8) = .empty;
            c.append(m.a, lines[i][@min(k.width, lines[i].len)..]) catch return lines.len;
            i += 1;
            blanks = false;
            while (i < lines.len) : (i += 1) {
                const l = lines[i];
                if (blank(l)) {
                    blanks = true;
                    c.append(m.a, "") catch return lines.len;
                    continue;
                }
                const in = indentOf(l);
                if (in >= k.width) {
                    if (blanks and marker(cut(l, k.width)) == null) loose = true;
                    c.append(m.a, cut(l, k.width)) catch return lines.len;
                } else if (!blanks and !starts(l) and marker(l) == null) {
                    c.append(m.a, std.mem.trimLeft(u8, l, " \t")) catch return lines.len;
                } else break;
                blanks = false;
            }
            items.append(m.a, c.items) catch return lines.len;
        }
        const num = std.fmt.parseInt(u32, marker(lines[from]).?.num, 10) catch 0;
        const lh = @divTrunc(m.unit * 16, 10);
        const in = m.dy(if (kind == '.' or kind == ')') 22 else 18);
        for (items.items, 0..) |c, n| {
            const y0 = m.y;
            m.mark(c[0]);
            var ck: ?bool = null;
            if (c[0].len >= 3 and c[0][0] == '[' and c[0][2] == ']' and (c[0].len == 3 or c[0][3] == ' ')) {
                if (c[0][1] == ' ') ck = false;
                if (c[0][1] == 'x' or c[0][1] == 'X') ck = true;
            }
            if (ck) |on| {
                c[0] = c[0][@min(4, c[0].len)..];
                const z = m.dy(9);
                m.box(.{ .x = x + in - z - m.dy(5), .y = y0 + @divTrunc(lh - z, 2), .w = z, .h = z, .look = if (on) .tick_on else .tick });
                m.p.plain.appendSlice(m.a, if (on) "[x] " else "[ ] ") catch {};
            } else if (kind == '.' or kind == ')') {
                const at = m.p.plain.items.len;
                m.p.plain.print(m.a, "{d}{c} ", .{ num +| n, kind }) catch {};
                const s = m.p.plain.items[at .. m.p.plain.items.len - 1];
                const sw: i32 = @intFromFloat(@ceil(widthOf(s, m.unit, .regular)));
                m.p.pieces.append(m.a, .{ .x = x + in - sw - m.dy(5), .y = y0, .w = sw, .h = lh, .a = @intCast(at), .b = @intCast(at + s.len), .size = m.unit, .face = .regular, .ink = .dim }) catch {};
            } else {
                const z = @max(4, m.dy(4));
                m.box(.{ .x = x + in - z - m.dy(7), .y = y0 + @divTrunc(lh - z, 2) + 1, .w = z, .h = z, .look = .dot });
                m.p.plain.appendSlice(m.a, "- ") catch {};
            }
            m.blocks(c, x + in, w - in, deep + 1, !loose, quoted);
            if (m.y == y0) {
                m.y += lh;
                m.endBlock("\n");
            }
        }
        return i;
    }

    fn table(m: *Maker, lines: []const []const u8, x: i32, w: i32) void {
        const Cell = struct { s: []const u8, want: i32 = 0, least: i32 = 0 };
        const cols = split(m.a, lines[0]);
        const n = cols.len;
        if (n == 0) return;
        const rows = m.a.alloc([]Cell, lines.len - 1) catch return;
        const pad = m.dy(7);
        const want = m.a.alloc(i32, n) catch return;
        const least = m.a.alloc(i32, n) catch return;
        @memset(want, 0);
        @memset(least, 0);
        for (rows, 0..) |*r, k| {
            const c = split(m.a, lines[if (k == 0) 0 else k + 1]);
            r.* = m.a.alloc(Cell, n) catch return;
            for (r.*, 0..) |*o, j| {
                o.* = .{ .s = if (j < c.len) c[j] else "" };
                const s = o.s[0..@min(o.s.len, 400)];
                want[j] = @max(want[j], @as(i32, @intFromFloat(widthOf(s, m.unit, .bold))) + 2 * pad + 4);
                var it = std.mem.tokenizeAny(u8, s, " ");
                while (it.next()) |q| least[j] = @max(least[j], @as(i32, @intFromFloat(widthOf(q[0..@min(q.len, 24)], m.unit, .bold))) + 2 * pad + 4);
            }
        }
        var sum: i32 = 0;
        var low: i32 = 0;
        for (want, least) |a, b| {
            sum += a;
            low += b;
        }
        const ws = m.a.alloc(i32, n) catch return;
        if (sum <= w) @memcpy(ws, want) else if (low < w) {
            // Every column gets its longest word; the rest is shared by need.
            for (ws, want, least) |*o, a, b| o.* = b + @as(i32, @intCast(@divTrunc(@as(i64, w - low) * (a - b), @max(1, sum - low))));
        } else for (ws) |*o| {
            o.* = @max(2 * pad + m.unit, @divTrunc(w, @as(i32, @intCast(n))));
        }
        const al = split(m.a, lines[1]);
        var tw: i32 = 0;
        for (ws) |v| tw += v;
        for (rows, 0..) |r, k| {
            if (k > 0) m.mark(lines[k + 1]);
            const y0 = m.y;
            var y1 = y0 + m.unit + 2 * @divTrunc(pad, 2);
            var cx = x;
            for (r, ws, 0..) |c, cw, j| {
                m.y = y0 + @divTrunc(pad, 2);
                var runs: List(Run) = .empty;
                m.spans(&runs, c.s, .{ .bold = k == 0 }, 0);
                const d = if (j < al.len) al[j] else "";
                const right = d.len > 0 and d[d.len - 1] == ':';
                m.flow(runs.items, .{ .x = cx + pad, .w = cw - 2 * pad, .size = m.unit, .side = if (right and d[0] == ':') .center else if (right) .right else .left });
                m.endBlock(if (j + 1 < n) "\t" else "\n");
                y1 = @max(y1, m.y + @divTrunc(pad, 2));
                cx += cw;
            }
            if (k == 0) m.box(.{ .x = x, .y = y0, .w = tw, .h = y1 - y0, .look = .head_row });
            cx = x;
            for (ws) |cw| {
                m.box(.{ .x = cx, .y = y0, .w = cw + 1, .h = y1 - y0 + 1, .look = .cell });
                cx += cw;
            }
            m.y = y1;
        }
        m.endBlock("\n");
        m.y += m.dy(10);
    }
};

fn widthOf(s: []const u8, z: i32, f: Face) f32 {
    var i: usize = 0;
    var x: f32 = 0;
    while (i < s.len) x += text.advance(text.decode(s, &i), z, f);
    return x;
}
fn space(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n';
}
fn word(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}
fn web(s: []const u8) bool {
    return std.mem.startsWith(u8, s, "https://") or std.mem.startsWith(u8, s, "http://");
}
fn blank(l: []const u8) bool {
    return std.mem.indexOfNone(u8, l, " \t\r\n") == null;
}
fn indentOf(l: []const u8) usize {
    var n: usize = 0;
    for (l) |c| {
        if (c == ' ') n += 1 else if (c == '\t') n += 4 - n % 4 else break;
    }
    return n;
}
/// Without up to `n` columns of leading space.
fn cut(l: []const u8, n: usize) []const u8 {
    var k: usize = 0;
    var i: usize = 0;
    while (i < l.len and k < n) : (i += 1) {
        if (l[i] == ' ') k += 1 else if (l[i] == '\t') k += 4 - k % 4 else break;
    }
    return l[i..];
}
fn untab(a: std.mem.Allocator, l: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, l, '\t') == null) return l;
    var o: List(u8) = .empty;
    for (l) |c| if (c == '\t') o.appendNTimes(a, ' ', 4 - o.items.len % 4) catch {} else o.append(a, c) catch {};
    return o.items;
}
fn heading(t: []const u8) ?struct { level: u8, text: []const u8 } {
    const n = std.mem.indexOfNone(u8, t, "#") orelse t.len;
    if (n == 0 or n > 6 or (n < t.len and t[n] != ' ' and t[n] != '\t')) return null;
    var s = std.mem.trim(u8, t[n..], " \t");
    const e = std.mem.trimRight(u8, s, "#");
    if (e.len == 0 or space(e[e.len - 1])) s = std.mem.trimRight(u8, e, " \t");
    return .{ .level = @intCast(n), .text = s };
}
fn isRule(t: []const u8) bool {
    if (t.len < 3 or std.mem.indexOfScalar(u8, "-*_", t[0]) == null) return false;
    var n: usize = 0;
    for (t) |c| if (c == t[0]) {
        n += 1;
    } else if (!space(c)) return false;
    return n >= 3;
}
fn fenceOf(t: []const u8) ?struct { n: usize, lang: []const u8 } {
    if (t[0] != '`' and t[0] != '~') return null;
    const n = std.mem.indexOfNone(u8, t, t[0..1]) orelse t.len;
    if (n < 3 or (t[0] == '`' and std.mem.indexOfScalar(u8, t[n..], '`') != null)) return null;
    const i = std.mem.trim(u8, t[n..], " \t{.}");
    return .{ .n = n, .lang = i[0 .. std.mem.indexOfAny(u8, i, " \t,}") orelse i.len] };
}
const Marker = struct { kind: u8, width: usize, num: []const u8 = "" };
fn marker(l: []const u8) ?Marker {
    const in = indentOf(l);
    if (in >= 4) return null;
    const t = std.mem.trimLeft(u8, l, " \t");
    if (t.len == 0 or isRule(t)) return null;
    var n: usize = 1;
    var num: []const u8 = "";
    if (std.ascii.isDigit(t[0])) {
        n = std.mem.indexOfNone(u8, t, "0123456789") orelse return null;
        if (n > 9 or (t[n] != '.' and t[n] != ')')) return null;
        num = t[0..n];
        n += 1;
    } else if (std.mem.indexOfScalar(u8, "-*+", t[0]) == null) return null;
    if (n < t.len and !space(t[n])) return null;
    const after = indentOf(t[n..]);
    // Text far to the right is code inside the item.
    return .{ .kind = t[n - 1], .num = num, .width = in + n + (if (after == 0 or after > 4) 1 else after) };
}
/// Whether a line begins something that ends a paragraph.
fn starts(l: []const u8) bool {
    const t = std.mem.trim(u8, l, " \t");
    if (t.len == 0) return false;
    if (marker(l)) |k| return k.num.len == 0 or std.mem.eql(u8, k.num, "1");
    return t[0] == '>' or heading(t) != null or isRule(t) or fenceOf(t) != null;
}
fn isDivider(l: []const u8) bool {
    const t = std.mem.trim(u8, l, " \t");
    return std.mem.indexOfScalar(u8, t, '-') != null and std.mem.indexOfNone(u8, t, "|-: \t") == null and std.mem.indexOfScalar(u8, t, '|') != null;
}
fn split(a: std.mem.Allocator, l0: []const u8) [][]const u8 {
    var l = std.mem.trim(u8, l0, " \t");
    if (l.len > 0 and l[0] == '|') l = l[1..];
    if (l.len > 0 and l[l.len - 1] == '|' and !(l.len > 1 and l[l.len - 2] == '\\')) l = l[0 .. l.len - 1];
    var o: List([]const u8) = .empty;
    var i: usize = 0;
    var from: usize = 0;
    var tick = false;
    while (i <= l.len) : (i += 1) {
        if (i < l.len and l[i] == '\\') {
            i += 1;
            continue;
        }
        if (i < l.len and l[i] == '`') tick = !tick;
        if (i >= l.len or (l[i] == '|' and !tick)) {
            o.append(a, std.mem.trim(u8, l[from..@min(i, l.len)], " \t")) catch {};
            from = i + 1;
        }
    }
    if (from <= l.len and i > l.len + 1) o.append(a, std.mem.trim(u8, l[from..], " \t")) catch {};
    return o.items;
}
fn attr(t: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.ascii.indexOfIgnoreCasePos(t, i, name)) |n| {
        i = n + name.len;
        if (n == 0 or !space(t[n - 1]) or i + 1 >= t.len or t[i] != '=') continue;
        const q = t[i + 1];
        if (q == '"' or q == '\'') return t[i + 2 .. std.mem.indexOfScalarPos(u8, t, i + 2, q) orelse t.len];
        return t[i + 1 .. std.mem.indexOfAnyPos(u8, t, i + 1, " \t\n/") orelse t.len];
    }
    return null;
}
fn entity(s: []const u8) ?struct { u21, usize } {
    const e = std.mem.indexOfScalar(u8, s[0..@min(s.len, 12)], ';') orelse return null;
    const n = s[1..e];
    if (n.len > 1 and n[0] == '#') {
        const v = (if (n[1] == 'x' or n[1] == 'X') std.fmt.parseInt(u21, n[2..], 16) else std.fmt.parseInt(u21, n[1..], 10)) catch return null;
        return if (v >= 32 and std.unicode.utf8ValidCodepoint(v)) .{ v, e + 1 } else null;
    }
    const known = [_]struct { []const u8, u21 }{ .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' }, .{ "nbsp", 0xa0 }, .{ "copy", 0xa9 }, .{ "reg", 0xae }, .{ "trade", 0x2122 }, .{ "mdash", 0x2014 }, .{ "ndash", 0x2013 }, .{ "hellip", 0x2026 }, .{ "bull", 0x2022 }, .{ "rarr", 0x2192 }, .{ "larr", 0x2190 }, .{ "middot", 0xb7 }, .{ "times", 0xd7 }, .{ "deg", 0xb0 } };
    for (known) |k| if (std.mem.eql(u8, k[0], n)) return .{ k[1], e + 1 };
    return null;
}

/// Lays `src` out in a column `w` wide. `unit` is the size of body text.
pub fn make(gpa: std.mem.Allocator, src: []const u8, w: i32, unit: i32) *Page {
    const p = gpa.create(Page) catch @panic("oom");
    p.* = .{ .ar = .init(gpa) };
    const a = p.ar.allocator();
    var m: Maker = .{ .p = p, .a = a, .src = src, .unit = unit };
    var lines: List([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, src, '\n');
    var fenced = false;
    while (it.next()) |raw| {
        const l = std.mem.trimRight(u8, raw, "\r");
        const t = std.mem.trimLeft(u8, l, " ");
        if (std.mem.startsWith(u8, t, "```") or std.mem.startsWith(u8, t, "~~~")) fenced = !fenced;
        // [name]: address
        if (!fenced and l.len - t.len < 4 and t.len > 4 and t[0] == '[' and t[1] != '^') if (std.mem.indexOf(u8, t, "]:")) |e| {
            const r = std.mem.trim(u8, t[e + 2 ..], " \t");
            if (r.len > 0 and e > 1) {
                const u = r[0 .. std.mem.indexOfAny(u8, r, " \t") orelse r.len];
                m.defs.append(a, .{ .name = t[1..e], .url = std.mem.trim(u8, u, "<>") }) catch {};
                lines.append(a, "") catch {};
                continue;
            }
        };
        lines.append(a, l) catch @panic("oom");
    }
    var from: usize = 0;
    // Settings some programs keep at the very top.
    if (lines.items.len > 2 and std.mem.eql(u8, std.mem.trimRight(u8, lines.items[0], " "), "---")) {
        for (lines.items[1..], 1..) |l, k| if (std.mem.eql(u8, std.mem.trimRight(u8, l, " "), "---")) {
            m.listing(lines.items[1..k], hl.named("yaml"), 0, w);
            from = k + 1;
            break;
        };
    }
    m.blocks(lines.items[from..], 0, w, 0, false, false);
    p.height = m.y;
    return p;
}

const T = std.testing;
fn plainOf(src: []const u8, want: []const u8) !*Page {
    const p = make(T.allocator, src, 600, 15);
    errdefer {
        p.deinit();
        T.allocator.destroy(p);
    }
    try T.expectEqualStrings(want, std.mem.trimRight(u8, p.plain.items, "\n"));
    return p;
}
fn check(src: []const u8, want: []const u8) !void {
    const p = try plainOf(src, want);
    p.deinit();
    T.allocator.destroy(p);
}
test "what you see" {
    text.all_faces = true;
    try text.init("");
    try check("# Hi *there*\ntext **bold** and `co de`", "Hi there\n\ntext bold and co de");
    try check("a\nb  \nc\\\nd", "a b\nc\nd");
    try check("snake_case_name 2*3*4 a * b", "snake_case_name 234 a * b");
    try check("***both*** **a *b* c** ~~no~~", "both a b c no");
    try check("- one\n- two\n  - three\n\n1. x\n2. y", "- one\n- two\n- three\n1. x\n2. y");
    try check("- [ ] do\n- [x] done", "[ ] do\n[x] done");
    try check("> quote\nmore\n\nafter", "quote more\n\nafter");
    try check("[a](http://x.y/z_(1) \"t\") <https://q.r> ![pic](b.png) [n][m]\n\n[m]: /u", "a https://q.r [picture: pic] n");
    try check("| a | b |\n|---|:-:|\n| 1 | `x|y` |", "a\tb\n1\tx|y");
    try check("```zig\nconst a = 1;\n\n  b\n```\nend", "const a = 1;\n\n  b\n\nend");
    try check("Title\n=====\nx\n\n---\ny", "Title\n\nx\n\ny");
    try check("<!-- no\nno -->\n<p align=\"center\"><b>B</b> &amp; &lt;</p>", "B & <");
    try check("**not closed and \\*this\\*", "**not closed and *this*");
    try check("---\na: b\n---\nx", "a: b\n\nx");
}
test "links and places" {
    const p = try plainOf("# One Two\n\nsee https://a.b/c. and [z](#one-two)\n\n## Three", "One Two\n\nsee https://a.b/c. and z\n\nThree");
    defer {
        p.deinit();
        T.allocator.destroy(p);
    }
    try T.expectEqualStrings("https://a.b/c", p.links.items[0]);
    try T.expect(p.anchor("one-two").? == 0 and p.anchor("three").? > 50);
    try T.expectEqual(@as(usize, 11), p.srcAt(p.yOf(12)));
    for (p.pieces.items) |q| try T.expect(q.x >= 0 and q.x + q.w <= 600);
}
test "no text breaks the page" {
    var rnd = std.Random.DefaultPrng.init(3);
    const r = rnd.random();
    const bits = [_][]const u8{ "*", "**", "_", "`", "```", "\n", "\n\n", "[", "](", ")", "!", "<", ">", "|", "---", "- ", "1. ", "  ", "    ", "\t", "#", "# ", "a", "word", "\\", "&amp;", "~~", "http://x", "é", ":", "|-|\n", "<!--", "-->", "<b>", "\xff", "=" };
    for (0..4000) |_| {
        var s: [400]u8 = undefined;
        var n: usize = 0;
        for (0..r.uintLessThan(usize, 60)) |_| {
            const b = bits[r.uintLessThan(usize, bits.len)];
            @memcpy(s[n..][0..b.len], b);
            n += b.len;
        }
        const p = make(T.allocator, s[0..n], 100 + @as(i32, r.uintLessThan(u16, 500)), 15);
        for (p.pieces.items) |q| try T.expect(q.a < q.b and q.b <= p.plain.items.len);
        p.deinit();
        T.allocator.destroy(p);
    }
}
