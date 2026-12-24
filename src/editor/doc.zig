//! One open file: its text, undo history, and how it is read and written.
//! The text is one piece of UTF-8 in memory plus where every line starts.
//! Whatever the file used on disk (Windows line endings, UTF-16, an old
//! Windows code page) is put back when saving.
const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const fsx = @import("../fsx.zig");
const hl = @import("hl.zig");
const gpa = std.heap.smp_allocator;
const List = std.ArrayList;

pub const Enc = enum { utf8, utf8_bom, utf16le, utf16be, win1252 };
pub const max_size = 1 << 30;

const Step = struct {
    pos: usize,
    old: List(u8) = .empty,
    new: List(u8) = .empty,
    cur: usize, // where the cursor was before
    sel: usize,
    kind: Kind,
    at: i64,
};
pub const Kind = enum { type, erase, other };

pub const Doc = struct {
    id: u32 = 0,
    path: []const u8 = "", // empty until it is saved for the first time
    untitled: u32 = 0,
    buf: List(u8) = .empty,
    /// Where each line starts. There is always at least one.
    lines: List(u32) = .empty,
    cur: usize = 0,
    sel: usize = 0, // other end of the selection
    want_x: f32 = -1, // column kept while moving up and down
    // What is on screen
    top: usize = 0,
    top_row: usize = 0,
    left: i32 = 0,
    read_y: i32 = 0,
    /// Shows the formatted page and not the text itself.
    reading: bool = false,

    lang: *const hl.Lang = &hl.plain,
    /// Highlighter state at the start of each line, as far as it is known.
    states: List(hl.State) = .empty,

    undo: List(Step) = .empty,
    at: usize = 0, // steps applied
    saved: ?usize = 0, // steps applied when last saved
    joinable: bool = false,
    rev: u32 = 0,

    enc: Enc = .utf8,
    crlf: bool = false,
    read_only: bool = false,
    /// Not text. It is shown and never written.
    binary: bool = false,
    /// The user asked to see the text in it all the same.
    as_text: bool = false,
    /// `buf` holds the file's own bytes, shown in rows of `per`. `top` is
    /// then a row, and there are no lines.
    bytes: bool = false,
    per: usize = 16,
    disk: ?Stamp = null,
    /// The change on disk the user already said to ignore.
    ignored: ?Stamp = null,
    backup_rev: u32 = 0,
    backup_due: i64 = 0,

    pub fn init() *Doc {
        const d = gpa.create(Doc) catch @panic("oom");
        d.* = .{};
        d.lines.append(gpa, 0) catch @panic("oom");
        return d;
    }
    pub fn deinit(d: *Doc) void {
        for (d.undo.items) |*s| freeStep(s);
        d.undo.deinit(gpa);
        d.buf.deinit(gpa);
        d.lines.deinit(gpa);
        d.states.deinit(gpa);
        gpa.free(d.path);
        gpa.destroy(d);
    }
    fn freeStep(s: *Step) void {
        s.old.deinit(gpa);
        s.new.deinit(gpa);
    }

    pub fn text(d: *const Doc) []const u8 {
        return d.buf.items;
    }
    pub fn dirty(d: *const Doc) bool {
        return d.saved == null or d.saved.? != d.at;
    }
    pub fn range(d: *const Doc) [2]usize {
        return .{ @min(d.cur, d.sel), @max(d.cur, d.sel) };
    }
    pub fn selected(d: *const Doc) []const u8 {
        const r = d.range();
        return d.buf.items[r[0]..r[1]];
    }

    // ------------------------------------------------------------ lines

    pub fn lineOf(d: *const Doc, pos: usize) usize {
        var lo: usize = 0;
        var hi: usize = d.lines.items.len;
        while (hi - lo > 1) {
            const m = (lo + hi) / 2;
            if (d.lines.items[m] <= pos) lo = m else hi = m;
        }
        return lo;
    }
    /// Without its line break.
    pub fn line(d: *const Doc, i: usize) []const u8 {
        const a = d.lines.items[i];
        return d.buf.items[a..d.lineEnd(i)];
    }
    pub fn lineEnd(d: *const Doc, i: usize) usize {
        return if (i + 1 < d.lines.items.len) d.lines.items[i + 1] - 1 else d.buf.items.len;
    }
    fn index(d: *Doc) void {
        d.lines.clearRetainingCapacity();
        d.lines.append(gpa, 0) catch @panic("oom");
        const b = d.buf.items;
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, b, i, '\n')) |n| {
            i = n + 1;
            d.lines.append(gpa, @intCast(i)) catch @panic("oom");
        }
        d.states.clearRetainingCapacity();
    }
    /// The line around `pos` with its line break, or the row of bytes.
    pub fn lineSpan(d: *const Doc, pos: usize) [2]usize {
        if (d.bytes) {
            const a = pos - pos % d.per;
            return .{ a, @min(a + d.per, d.buf.items.len) };
        }
        const l = d.lineOf(pos);
        return .{ d.lines.items[l], if (l + 1 < d.lines.items.len) d.lines.items[l + 1] else d.buf.items.len };
    }

    // ------------------------------------------------------------ changes

    fn put(d: *Doc, pos: usize, del: usize, ins: []const u8) void {
        d.buf.replaceRange(gpa, pos, del, ins) catch @panic("oom");
        const lo = d.lineOf(pos) + 1; // first line that starts after pos
        var hi = lo;
        const l = &d.lines;
        while (hi < l.items.len and l.items[hi] <= pos + del) hi += 1;
        for (l.items[hi..]) |*v| v.* = @intCast(v.* - del + ins.len);
        var fresh: List(u32) = .empty;
        defer fresh.deinit(gpa);
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, ins, i, '\n')) |n| {
            i = n + 1;
            fresh.append(gpa, @intCast(pos + i)) catch @panic("oom");
        }
        l.replaceRange(gpa, lo, hi - lo, fresh.items) catch @panic("oom");
        if (d.states.items.len > lo) d.states.shrinkRetainingCapacity(lo);
        d.rev +%= 1;
    }

    /// The one way text changes. Typing joins into words that undo together.
    pub fn change(d: *Doc, pos: usize, del: usize, ins: []const u8, kind: Kind, now: i64) void {
        if (del == 0 and ins.len == 0) return;
        if (d.buf.items.len - del + ins.len > max_size) return;
        while (d.undo.items.len > d.at) {
            var s = d.undo.pop().?;
            freeStep(&s);
        }
        if (d.saved) |s| if (s > d.at) {
            d.saved = null;
        };
        const gone = d.buf.items[pos..][0..del];
        const last: ?*Step = if (d.undo.items.len > 0) &d.undo.items[d.undo.items.len - 1] else null;
        const join = d.joinable and last != null and last.?.kind == kind and kind != .other and now - last.?.at < 1500 and
            !(d.saved != null and d.saved.? == d.at);
        const done = join and switch (kind) {
            .type => blk: {
                const s = last.?;
                if (del != 0 or pos != s.pos + s.new.items.len or ins[0] == '\n' or s.new.items.len == 0) break :blk false;
                const p = s.new.items[s.new.items.len - 1];
                if ((p == ' ' and ins[0] != ' ') or p == '\n') break :blk false;
                s.new.appendSlice(gpa, ins) catch @panic("oom");
                break :blk true;
            },
            .erase => blk: {
                const s = last.?;
                if (ins.len != 0 or s.new.items.len != 0) break :blk false;
                if (pos + del == s.pos) {
                    s.old.insertSlice(gpa, 0, gone) catch @panic("oom");
                    s.pos = pos;
                } else if (pos == s.pos) s.old.appendSlice(gpa, gone) catch @panic("oom") else break :blk false;
                break :blk true;
            },
            .other => false,
        };
        if (done) last.?.at = now else {
            var s: Step = .{ .pos = pos, .cur = d.cur, .sel = d.sel, .kind = kind, .at = now };
            s.old.appendSlice(gpa, gone) catch @panic("oom");
            s.new.appendSlice(gpa, ins) catch @panic("oom");
            d.undo.append(gpa, s) catch @panic("oom");
            d.at += 1;
        }
        d.joinable = true;
        d.put(pos, del, ins);
    }
    /// Puts `s` where the selection is.
    pub fn insert(d: *Doc, s: []const u8, kind: Kind, now: i64) void {
        const r = d.range();
        d.change(r[0], r[1] - r[0], s, if (r[0] == r[1]) kind else .other, now);
        d.cur = r[0] + s.len;
        d.sel = d.cur;
        d.want_x = -1;
    }
    pub fn undoStep(d: *Doc) bool {
        if (d.at == 0) return false;
        d.at -= 1;
        const s = &d.undo.items[d.at];
        d.put(s.pos, s.new.items.len, s.old.items);
        d.cur = s.cur;
        d.sel = s.sel;
        d.joinable = false;
        d.want_x = -1;
        return true;
    }
    pub fn redoStep(d: *Doc) bool {
        if (d.at == d.undo.items.len) return false;
        const s = &d.undo.items[d.at];
        d.at += 1;
        d.put(s.pos, s.old.items.len, s.new.items);
        d.cur = s.pos + s.new.items.len;
        d.sel = d.cur;
        d.joinable = false;
        d.want_x = -1;
        return true;
    }

    // ------------------------------------------------------------ moving

    pub fn step(d: *const Doc, from: usize, right: bool, word: bool) usize {
        const b = d.buf.items;
        if (d.bytes) {
            const n: usize = if (word) 4 else 1;
            return if (right) @min(from + n, b.len) else from -| n;
        }
        var i = from;
        var first = true;
        var class: u2 = 0;
        while (true) {
            if (right) {
                if (i >= b.len) return b.len;
                var n = i + 1;
                while (n < b.len and b[n] & 0xc0 == 0x80) n += 1;
                if (!word) return n;
                // A word and the spaces after it.
                const k = kindOf(b[i]);
                if (first) class = k else if (k != 0 and (class == 0 or k != class or kindOf(b[i - 1]) == 0)) return i;
                if (b[i] == '\n') return if (first) n else i;
                i = n;
            } else {
                if (i == 0) return 0;
                var n = i - 1;
                while (n > 0 and b[n] & 0xc0 == 0x80) n -= 1;
                if (!word) return n;
                const k = kindOf(b[n]);
                if (b[n] == '\n') return if (first) n else i;
                if (class == 0) class = k else if (k != class) return i;
                i = n;
            }
            first = false;
        }
    }
    /// 0 space, 1 word, 2 anything else
    pub fn kindOf(c: u8) u2 {
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') return 0;
        return if (std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80) 1 else 2;
    }
    pub fn wordAt(d: *const Doc, pos: usize) [2]usize {
        const b = d.buf.items;
        const l = d.lineOf(pos);
        const s: usize = if (d.bytes) 0 else d.lines.items[l];
        const e = if (d.bytes) b.len else d.lineEnd(l);
        if (s == e) return .{ s, s };
        const at = if (pos >= e) e - 1 else pos;
        const k = kindOf(b[at]);
        var a = at;
        var z = at;
        while (a > s and kindOf(b[a - 1]) == k) a -= 1;
        while (z < e and kindOf(b[z]) == k) z += 1;
        return .{ a, z };
    }

    /// What one press of Tab puts in, going by what the file already does.
    pub fn indent(d: *const Doc) []const u8 {
        var it = std.mem.splitScalar(u8, d.buf.items[0..@min(d.buf.items.len, 100_000)], '\n');
        var least: usize = 9;
        while (it.next()) |l| {
            if (l.len > 0 and l[0] == '\t') return "\t";
            const n = l.len - std.mem.trimLeft(u8, l, " ").len;
            if (n >= 2 and n < l.len and l[n] != '*') least = @min(least, n);
        }
        if (least < 9) return "        "[0..least];
        return if (d.lang.spaces) "    " else "\t";
    }

    // ------------------------------------------------------------ files

    pub fn load(d: *Doc, path: []const u8) !void {
        const f = try std.fs.cwd().openFile(path, .{ .lock = .none });
        defer f.close();
        const st = try f.stat();
        if (st.kind == .directory) return error.IsDir;
        if (st.kind != .file) return error.NotAFile;
        if (st.size > max_size) return error.FileTooBig;
        const raw = try f.readToEndAlloc(gpa, max_size);
        const old = d.path;
        d.path = fsx.dupe(path);
        gpa.free(old);
        d.disk = stamp(path);
        d.ignored = null;
        d.take(raw);
        d.read_only = d.binary or if (posix.access(path, posix.W_OK)) |_| false else |_| true;
        d.lang = hl.of(fsx.base(path), d.buf.items[0..@min(200, d.buf.items.len)]);
    }
    /// Takes over `raw`, the bytes of a file.
    pub fn take(d: *Doc, raw: []u8) void {
        for (d.undo.items) |*s| freeStep(s);
        d.undo.clearRetainingCapacity();
        d.at = 0;
        d.saved = 0;
        d.joinable = false;
        d.rev +%= 1;
        d.buf.deinit(gpa);
        d.binary = isBinary(raw);
        d.bytes = d.binary and !d.as_text;
        if (d.bytes) {
            d.enc = .utf8;
            d.crlf = false;
            d.buf = .{ .items = raw, .capacity = raw.len };
            d.lines.clearRetainingCapacity();
            d.lines.append(gpa, 0) catch @panic("oom");
            d.states.clearRetainingCapacity();
            d.cur = @min(d.cur, raw.len);
            d.sel = d.cur;
            return;
        }
        d.buf = decode(raw, &d.enc);
        d.crlf = false;
        const breaks = std.mem.count(u8, d.buf.items, "\n");
        // Files that mix both kinds stay as they are.
        if (breaks > 0 and !d.binary and std.mem.count(u8, d.buf.items, "\r\n") == breaks) {
            d.crlf = true;
            const n = std.mem.replace(u8, d.buf.items, "\r\n", "\n", d.buf.items);
            d.buf.shrinkRetainingCapacity(d.buf.items.len - n);
        }
        d.index();
        d.cur = @min(d.cur, d.buf.items.len);
        while (d.cur < d.buf.items.len and d.buf.items[d.cur] & 0xc0 == 0x80) d.cur += 1;
        d.sel = d.cur;
        d.top = @min(d.top, d.lines.items.len - 1);
    }

    /// The bytes to write. Changes `enc` to UTF-8 when the old one can't hold
    /// what was typed.
    pub fn encode(d: *Doc) []u8 {
        const b = d.buf.items;
        var out: List(u8) = .empty;
        out.ensureTotalCapacity(gpa, b.len + if (d.crlf) d.lines.items.len else 8) catch @panic("oom");
        if (d.enc == .win1252) {
            if (toWin(b, d.crlf, &out)) return out.toOwnedSlice(gpa) catch @panic("oom");
            out.clearRetainingCapacity();
            d.enc = .utf8;
        }
        switch (d.enc) {
            .utf8, .utf8_bom, .win1252 => {
                if (d.enc == .utf8_bom) out.appendSlice(gpa, "\xef\xbb\xbf") catch @panic("oom");
                if (!d.crlf) out.appendSlice(gpa, b) catch @panic("oom") else for (0..d.lines.items.len) |i| {
                    if (i > 0) out.appendSlice(gpa, "\r\n") catch @panic("oom");
                    out.appendSlice(gpa, d.line(i)) catch @panic("oom");
                }
            },
            .utf16le, .utf16be => {
                const e: std.builtin.Endian = if (d.enc == .utf16le) .little else .big;
                const w = struct {
                    fn w(o: *List(u8), v: u16, en: std.builtin.Endian) void {
                        var t: [2]u8 = undefined;
                        std.mem.writeInt(u16, &t, v, en);
                        o.appendSlice(gpa, &t) catch @panic("oom");
                    }
                }.w;
                w(&out, 0xfeff, e);
                var it = (std.unicode.Utf8View.initUnchecked(b)).iterator();
                while (it.nextCodepoint()) |c| {
                    if (c == '\n' and d.crlf) w(&out, '\r', e);
                    if (c < 0x10000) w(&out, @intCast(c), e) else {
                        w(&out, @intCast(0xd800 + ((c - 0x10000) >> 10)), e);
                        w(&out, @intCast(0xdc00 + ((c - 0x10000) & 0x3ff)), e);
                    }
                }
            },
        }
        return out.toOwnedSlice(gpa) catch @panic("oom");
    }

    pub fn save(d: *Doc, to: []const u8) !void {
        if (d.binary) return error.NotText;
        var rb: [std.fs.max_path_bytes]u8 = undefined;
        const p = std.fs.cwd().realpath(to, &rb) catch to; // write through links
        const data = d.encode();
        defer gpa.free(data);
        try write(p, data);
        if (!std.mem.eql(u8, d.path, to)) {
            const n = fsx.dupe(to);
            gpa.free(d.path);
            d.path = n;
            d.lang = hl.of(fsx.base(n), d.buf.items[0..@min(200, d.buf.items.len)]);
            d.states.clearRetainingCapacity();
        }
        d.disk = stamp(to);
        d.ignored = null;
        d.saved = d.at;
        d.joinable = false;
        d.read_only = false;
    }
    pub fn changedOnDisk(d: *const Doc) enum { no, changed, gone } {
        const was = d.disk orelse return .no;
        const s = stamp(d.path) orelse return .gone;
        if (std.meta.eql(s, was)) return .no;
        if (d.ignored) |g| if (std.meta.eql(s, g)) return .no;
        return .changed;
    }
};

pub const Stamp = struct { sec: i64, nsec: u32, size: u64 };
pub fn stamp(path: []const u8) ?Stamp {
    const s = fsx.stat(path) orelse return null;
    return .{ .sec = s.mtime.sec, .nsec = s.mtime.nsec, .size = s.size };
}

/// Writes beside the file and swaps it in, so a crash or a full disk never
/// leaves half a file. Where that would change who owns the file, or isn't
/// allowed, it writes into the file itself.
fn write(p: []const u8, data: []const u8) !void {
    const st = fsx.stat(p);
    if (st) |s| {
        if (s.mode & linux.S.IFMT != linux.S.IFREG) return error.NotAFile;
        try posix.access(p, posix.W_OK); // a swap would get around a write protection
        if (s.nlink == 1 and s.uid == linux.getuid()) swap: {
            swapIn(p, data, @intCast(s.mode & 0o7777), s.gid) catch |e| switch (e) {
                error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem, error.NameTooLong, error.OtherGroup => break :swap,
                else => return e,
            };
            return;
        }
        const f = try std.fs.cwd().openFile(p, .{ .mode = .write_only });
        defer f.close();
        try f.writeAll(data);
        try f.setEndPos(data.len);
        return f.sync();
    }
    swapIn(p, data, null, null) catch |e| switch (e) {
        error.NameTooLong => try std.fs.cwd().writeFile(.{ .sub_path = p, .data = data }),
        else => return e,
    };
}
fn swapIn(p: []const u8, data: []const u8, mode: ?posix.mode_t, gid: ?u32) !void {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const t = std.fmt.bufPrint(&b, "{s}/.{s}.den-{d}", .{ if (fsx.parent(p).len > 1) fsx.parent(p) else "", fsx.base(p), linux.getpid() }) catch return error.NameTooLong;
    const f = try std.fs.cwd().createFile(t, .{ .exclusive = true, .mode = mode orelse 0o666 });
    errdefer std.fs.cwd().deleteFile(t) catch {};
    {
        defer f.close();
        if (gid) |g| if ((try posix.fstat(f.handle)).gid != g) {
            f.chown(null, g) catch return error.OtherGroup;
        };
        // Windows drives have no permissions to set.
        if (mode) |m| f.chmod(m) catch {};
        try f.writeAll(data);
        try f.sync();
    }
    try std.fs.cwd().rename(t, p);
}

// ---------------------------------------------------------------- encodings

const win_high = [32]u16{
    0x20ac, 0x81,   0x201a, 0x0192, 0x201e, 0x2026, 0x2020, 0x2021, 0x02c6, 0x2030, 0x0160, 0x2039, 0x0152, 0x8d,   0x017d, 0x8f,
    0x90,   0x2018, 0x2019, 0x201c, 0x201d, 0x2022, 0x2013, 0x2014, 0x02dc, 0x2122, 0x0161, 0x203a, 0x0153, 0x9d,   0x017e, 0x0178,
};

/// Whether a file is something else than text, going by how it begins: text
/// has no zero bytes, and only text in UTF-8 has other control characters.
fn isBinary(raw: []const u8) bool {
    const head = raw[0..@min(raw.len, 64 << 10)];
    for ([_]std.builtin.Endian{ .little, .big }, [_][]const u8{ "\xff\xfe", "\xfe\xff" }) |e, mark| {
        if (raw.len % 2 != 0 or !std.mem.startsWith(u8, raw, mark)) continue;
        var i: usize = 2;
        while (i < head.len) : (i += 2) if (std.mem.readInt(u16, head[i..][0..2], e) == 0) return true;
        return false;
    }
    var odd = false;
    for (head) |c| switch (c) {
        0 => return true,
        1...7, 0x0e...0x1a, 0x1c...0x1f, 0x7f => odd = true,
        else => {},
    };
    return odd and !std.unicode.utf8ValidateSlice(raw);
}

/// Takes over `raw`.
fn decode(raw: []u8, enc: *Enc) List(u8) {
    if (raw.len >= 2 and raw.len % 2 == 0 and (std.mem.startsWith(u8, raw, "\xff\xfe") or std.mem.startsWith(u8, raw, "\xfe\xff"))) wide: {
        const e: std.builtin.Endian = if (raw[0] == 0xff) .little else .big;
        var out: List(u8) = .empty;
        out.ensureTotalCapacity(gpa, raw.len) catch @panic("oom");
        var i: usize = 2;
        while (i < raw.len) : (i += 2) {
            var c: u21 = std.mem.readInt(u16, raw[i..][0..2], e);
            if (c >= 0xd800 and c < 0xe000) {
                const lo: u21 = if (c < 0xdc00 and i + 4 <= raw.len) std.mem.readInt(u16, raw[i + 2 ..][0..2], e) else 0;
                if (lo < 0xdc00 or lo >= 0xe000) { // broken: leave every byte alone
                    out.deinit(gpa);
                    break :wide;
                }
                c = 0x10000 + ((c - 0xd800) << 10) + (lo - 0xdc00);
                i += 2;
            }
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(c, &b) catch unreachable;
            out.appendSlice(gpa, b[0..n]) catch @panic("oom");
        }
        enc.* = if (e == .little) .utf16le else .utf16be;
        gpa.free(raw);
        return out;
    }
    var out: List(u8) = .{ .items = raw, .capacity = raw.len };
    if (std.unicode.utf8ValidateSlice(raw)) {
        enc.* = .utf8;
        if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) {
            enc.* = .utf8_bom;
            out.replaceRange(gpa, 0, 3, "") catch unreachable;
        }
        return out;
    }
    // Every byte has a character here, so nothing is lost on the way back.
    enc.* = .win1252;
    var w: List(u8) = .empty;
    w.ensureTotalCapacity(gpa, raw.len + raw.len / 8) catch @panic("oom");
    for (raw) |c| {
        const u: u21 = if (c >= 0x80 and c < 0xa0) win_high[c - 0x80] else c;
        var b: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(u, &b) catch unreachable;
        w.appendSlice(gpa, b[0..n]) catch @panic("oom");
    }
    out.deinit(gpa);
    return w;
}
fn toWin(b: []const u8, crlf: bool, out: *List(u8)) bool {
    var it = (std.unicode.Utf8View.initUnchecked(b)).iterator();
    while (it.nextCodepoint()) |c| {
        if (c == '\n' and crlf) out.append(gpa, '\r') catch @panic("oom");
        const v: u8 = if (c < 0x80 or (c >= 0xa0 and c < 0x100)) @intCast(c) else for (win_high, 0..) |h, i| {
            if (h == c) break @intCast(0x80 + i);
        } else return false;
        out.append(gpa, v) catch @panic("oom");
    }
    return true;
}

// ---------------------------------------------------------------- tests

const T = std.testing;
fn made(s: []const u8) *Doc {
    const d = Doc.init();
    d.take(gpa.dupe(u8, s) catch unreachable);
    return d;
}
test "lines stay right through any change" {
    var rnd = std.Random.DefaultPrng.init(7);
    const r = rnd.random();
    const d = made("one\ntwo\n\nthree");
    defer d.deinit();
    const bits = [_][]const u8{ "", "x", "\n", "ab\ncd", "\n\n", "é" };
    var first: List(u8) = .empty;
    defer first.deinit(gpa);
    try first.appendSlice(gpa, d.text());
    for (0..3000) |i| {
        if (r.uintLessThan(u8, 4) == 0) {
            _ = if (r.boolean()) d.undoStep() else d.redoStep();
        } else {
            const p = r.uintAtMost(usize, d.buf.items.len);
            const n = r.uintAtMost(usize, @min(6, d.buf.items.len - p));
            d.change(p, n, bits[r.uintLessThan(usize, bits.len)], .other, @intCast(i));
        }
        var n: usize = 0;
        for (d.buf.items, 0..) |c, k| if (c == '\n') {
            n += 1;
            try T.expectEqual(k + 1, d.lines.items[n]);
        };
        try T.expectEqual(n + 1, d.lines.items.len);
    }
    while (d.undoStep()) {}
    try T.expectEqualStrings(first.items, d.text());
    try T.expect(!d.dirty());
}
test "typing undoes by the word, saving is remembered" {
    const d = made("");
    defer d.deinit();
    for ("hello big world") |c| d.insert(&.{c}, .type, 0);
    try T.expect(d.dirty());
    _ = d.undoStep();
    try T.expectEqualStrings("hello big ", d.text());
    d.saved = d.at;
    _ = d.redoStep();
    try T.expect(d.dirty());
    _ = d.undoStep();
    try T.expect(!d.dirty());
    _ = d.undoStep();
    d.insert("X", .type, 0);
    // The saved state can't be reached any more.
    try T.expect(d.dirty() and d.saved == null);
    d.cur = d.buf.items.len;
    d.sel = d.cur;
    for (0..3) |_| {
        d.sel = d.step(d.cur, false, false);
        d.insert("", .erase, 0);
    }
    try T.expectEqualStrings("hell", d.text());
    d.cur = 0;
    d.sel = 0;
}
test "every encoding comes back byte for byte" {
    const cases = [_]struct { []const u8, Enc, []const u8 }{
        .{ "plain\ntext", .utf8, "plain\ntext" },
        .{ "a\r\nb\r\n", .utf8, "a\nb\n" },
        .{ "a\r\nb\nc", .utf8, "a\r\nb\nc" },
        .{ "\xef\xbb\xbfhi\r\n", .utf8_bom, "hi\n" },
        .{ "\xff\xfeh\x00\r\x00\n\x00\x3d\xd8\x00\xde", .utf16le, "h\n\u{1f600}" },
        .{ "\xfe\xff\x00h\x20\xac", .utf16be, "h€" },
        .{ "caf\xe9 \x93x\x94 \x81\xff", .win1252, "café “x” \u{81}ÿ" },
        .{ "\xff\xfe\x01\xd8", .win1252, "ÿþ\x01Ø" },
    };
    for (cases) |c| {
        const d = made(c[0]);
        defer d.deinit();
        try T.expectEqual(c[1], d.enc);
        try T.expectEqualStrings(c[2], d.text());
        const out = d.encode();
        defer gpa.free(out);
        try T.expectEqualStrings(c[0], out);
    }
    // What the old code page can't hold moves the file to UTF-8.
    const d = made("caf\xe9");
    defer d.deinit();
    d.insert("→", .type, 0);
    const out = d.encode();
    defer gpa.free(out);
    try T.expect(d.enc == .utf8);
    try T.expectEqualStrings("→café", out);
}
test "a file that isn't text is shown byte for byte and never written" {
    const elf = "\x7fELF\x02\x01\x00\x00\r\n\xff\x80\x80abc def";
    const d = made(elf);
    defer d.deinit();
    try T.expect(d.binary and d.bytes);
    try T.expectEqualStrings(elf, d.text());
    try T.expectEqual(@as(usize, 1), d.lines.items.len);
    // Every byte counts by itself, whatever it would mean in text.
    try T.expectEqual(@as(usize, 12), d.step(11, true, false));
    try T.expectEqual(@as(usize, 11), d.step(12, false, false));
    try T.expectEqual([2]usize{ 0, 16 }, d.lineSpan(9));
    try T.expectEqual([2]usize{ 16, elf.len }, d.lineSpan(17));
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "a.o", .data = elf });
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const p = try tmp.dir.realpath("a.o", &b);
    try T.expectError(error.NotText, d.save(p));
    d.as_text = true;
    try d.load(p);
    try T.expect(d.binary and !d.bytes and d.read_only);
    try T.expectError(error.NotText, d.save(p));
    var is: [99]u8 = undefined;
    try T.expectEqualStrings(elf, try tmp.dir.readFile("a.o", &is));

    for ([_][]const u8{ "\x01\x02\xff\x90", "\xff\xfe\x00\x00\x01\x00", "a\x00b" }) |s| try T.expect(isBinary(s));
    for ([_][]const u8{ "", "\x1b[31mred\x1b[0m \xe9", "caf\xe9\r\n\x0c", "\x01 é", "\xff\xfeh\x00i\x00" }) |s| try T.expect(!isBinary(s));
}
test "saving keeps permissions, links and other names of the file" {
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &b);
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.writeFile(.{ .sub_path = "real", .data = "1", .flags = .{ .mode = 0o755 } });
    try tmp.dir.symLink("real", "link", .{});
    const d = Doc.init();
    defer d.deinit();
    try d.load(fsx.join(a, dir, "link"));
    d.insert("new ", .type, 0);
    try T.expect(d.changedOnDisk() == .no);
    try d.save(d.path);
    try T.expect(!d.dirty() and d.changedOnDisk() == .no);
    try T.expectEqualStrings("new 1", try tmp.dir.readFileAlloc(a, "real", 99));
    try T.expectEqualStrings("real", try tmp.dir.readLink("link", b[4000..]));
    try T.expectEqual(@as(u32, 0o755), (try tmp.dir.statFile("real")).mode & 0o777);
    // A second name keeps pointing at the same file.
    try posix.link(try a.dupeZ(u8, fsx.join(a, dir, "real")), try a.dupeZ(u8, fsx.join(a, dir, "twin")));
    d.insert("x", .type, 0);
    try d.save(d.path);
    try T.expectEqualStrings("new x1", try tmp.dir.readFileAlloc(a, "twin", 99));
    try tmp.dir.writeFile(.{ .sub_path = "real", .data = "someone else" });
    try T.expect(d.changedOnDisk() == .changed);
    try tmp.dir.deleteFile("real");
    try T.expect(d.changedOnDisk() == .gone);
    // Nothing is left lying around.
    var n: usize = 0;
    var it = (try tmp.dir.openDir(".", .{ .iterate = true })).iterate();
    while (try it.next()) |_| n += 1;
    try T.expectEqual(@as(usize, 2), n);
}
test "moving by words" {
    const d = made("foo  bar.baz\nqux");
    defer d.deinit();
    var p: usize = 0;
    for ([_]usize{ 5, 8, 9, 12, 13, 16, 16 }) |w| {
        p = d.step(p, true, true);
        try T.expectEqual(w, p);
    }
    for ([_]usize{ 13, 12, 9, 8, 5, 0, 0 }) |w| {
        p = d.step(p, false, true);
        try T.expectEqual(w, p);
    }
    try T.expectEqual([2]usize{ 5, 8 }, d.wordAt(6));
    try T.expectEqual([2]usize{ 9, 12 }, d.wordAt(12));
}
