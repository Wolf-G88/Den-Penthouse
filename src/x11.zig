//! A small X11 client that speaks the wire protocol directly, so the program
//! needs no Xlib, GTK or Qt. Wayland desktops run it through XWayland.
const std = @import("std");
const posix = std.posix;
const gpa = std.heap.smp_allocator;

extern fn shmget(key: c_int, size: usize, flags: c_int) c_int;
extern fn shmat(id: c_int, addr: ?*const anyopaque, flags: c_int) ?*anyopaque;
extern fn shmdt(addr: *const anyopaque) c_int;
extern fn shmctl(id: c_int, cmd: c_int, buf: ?*anyopaque) c_int;

pub const Raw = [32]u8;

pub fn u16At(b: []const u8, o: usize) u16 {
    return std.mem.readInt(u16, b[o..][0..2], .little);
}
pub fn i16At(b: []const u8, o: usize) i16 {
    return @bitCast(u16At(b, o));
}
pub fn u32At(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .little);
}
/// Two 16-bit protocol fields packed in one word.
pub fn pk(a: anytype, b: anytype) u32 {
    const lo: u16 = @truncate(@as(u32, @bitCast(@as(i32, @intCast(a)))));
    const hi: u16 = @truncate(@as(u32, @bitCast(@as(i32, @intCast(b)))));
    return @as(u32, lo) | (@as(u32, hi) << 16);
}

pub const Reply = struct {
    head: Raw,
    data: []u8,
    pub fn deinit(r: Reply) void {
        gpa.free(r.data);
    }
};

pub const Prop = struct { type: u32, format: u8, data: []u8 };

pub const atom_names = [_][:0]const u8{
    "WM_PROTOCOLS",       "WM_DELETE_WINDOW",             "_NET_WM_NAME",       "UTF8_STRING",
    "CLIPBOARD",          "TARGETS",                      "text/uri-list",      "x-special/gnome-copied-files",
    "text/plain",         "text/plain;charset=utf-8",     "PENTHOUSE_SEL",      "INCR",
    "XdndAware",          "XdndSelection",                "XdndEnter",          "XdndPosition",
    "XdndStatus",         "XdndLeave",                    "XdndDrop",           "XdndFinished",
    "XdndActionCopy",     "XdndActionMove",               "XdndTypeList",       "_NET_WM_ICON",
    "_NET_WM_PID",        "application/x-kde-cutselection", "PENTHOUSE_DND",    "_NET_WM_STATE",
    "_NET_WM_STATE_MAXIMIZED_VERT", "_NET_WM_STATE_MAXIMIZED_HORZ", "_NET_WM_STATE_MODAL", "_NET_WM_STATE_ABOVE",
    "_NET_WM_WINDOW_TYPE", "_NET_WM_WINDOW_TYPE_DIALOG",  "_NET_STARTUP_ID",
    "_NET_ACTIVE_WINDOW",
};

/// The name desktops match with the program's launcher.
pub var class: []const u8 = "penthouse\x00Penthouse\x00";

pub const Cursor = enum(u8) { arrow, text, hand, hresize, grab };

fd: posix.fd_t,
seq: u16 = 0,
out: std.ArrayList(u8) = .empty,
in: std.ArrayList(u8) = .empty,
in_head: usize = 0,
events: std.ArrayList(Raw) = .empty,
ev_head: usize = 0,
root: u32 = 0,
visual: u32 = 0,
depth: u8 = 24,
screen_w: u16 = 0,
screen_h: u16 = 0,
id_base: u32 = 0,
id_next: u32 = 1,
min_kc: u8 = 8,
max_kc: u8 = 255,
syms: []u32 = &.{},
per: usize = 0,
atoms: [atom_names.len]u32 = undefined,
cursors: [5]u32 = undefined,
cur_cursor: Cursor = .arrow,
win: u32 = 0,
gc: u32 = 0,
shm_op: u8 = 0,
shm_ev: u8 = 0,
seg: u32 = 0,
shm_ptr: ?*anyopaque = null,
buf: []u32 = &.{},
bw: i32 = 0,
bh: i32 = 0,
/// True while the server still reads the shared buffer.
busy: bool = false,

const X = @This();

pub fn atom(x: *const X, comptime name: []const u8) u32 {
    inline for (atom_names, 0..) |n, i| {
        if (comptime std.mem.eql(u8, n, name)) return x.atoms[i];
    }
    @compileError("unknown atom " ++ name);
}

pub fn newId(x: *X) u32 {
    defer x.id_next += 1;
    return x.id_base | x.id_next;
}

fn cookie(display: []const u8, out: *[16]u8) bool {
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = posix.getenv("XAUTHORITY") orelse
        (std.fmt.bufPrint(&pbuf, "{s}/.Xauthority", .{posix.getenv("HOME") orelse return false}) catch return false);
    const data = std.fs.cwd().readFileAlloc(gpa, path, 1 << 20) catch return false;
    defer gpa.free(data);
    var hbuf: [posix.HOST_NAME_MAX]u8 = undefined;
    const host = posix.gethostname(&hbuf) catch "";
    var i: usize = 0;
    var found = false;
    while (i + 2 <= data.len) {
        const family = std.mem.readInt(u16, data[i..][0..2], .big);
        i += 2;
        var f: [4][]const u8 = undefined;
        for (&f) |*s| {
            if (i + 2 > data.len) return found;
            const n = std.mem.readInt(u16, data[i..][0..2], .big);
            i += 2;
            if (i + n > data.len) return found;
            s.* = data[i..][0..n];
            i += n;
        }
        if (!std.mem.eql(u8, f[2], "MIT-MAGIC-COOKIE-1") or f[3].len != 16) continue;
        if (f[1].len != 0 and !std.mem.eql(u8, f[1], display)) continue;
        const exact = family == 65535 or (family == 256 and std.mem.eql(u8, f[0], host));
        if (exact or !found) @memcpy(out, f[3][0..16]);
        found = true;
        if (exact) return true;
    }
    return found;
}

pub fn connect() !X {
    const disp = posix.getenv("DISPLAY") orelse return error.NoDisplay;
    const colon = std.mem.lastIndexOfScalar(u8, disp, ':') orelse return error.NoDisplay;
    var num: []const u8 = disp[colon + 1 ..];
    if (std.mem.indexOfScalar(u8, num, '.')) |d| num = num[0..d];
    const n = std.fmt.parseInt(u16, num, 10) catch return error.NoDisplay;

    var fd: posix.fd_t = -1;
    if (colon == 0 or std.mem.startsWith(u8, disp, "unix")) {
        var pb: [64]u8 = undefined;
        for ([_][]const u8{ "/tmp/.X11-unix/X", "\x00/tmp/.X11-unix/X" }) |pre| {
            const p = std.fmt.bufPrint(&pb, "{s}{d}", .{ pre, n }) catch unreachable;
            var sa: posix.sockaddr.un = .{ .path = @splat(0) };
            @memcpy(sa.path[0..p.len], p);
            const s = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
            posix.connect(s, @ptrCast(&sa), @intCast(2 + p.len + @intFromBool(pre[0] != 0))) catch {
                posix.close(s);
                continue;
            };
            fd = s;
            break;
        }
    } else {
        const st = try std.net.tcpConnectToHost(gpa, disp[0..colon], 6000 + n);
        fd = st.handle;
    }
    if (fd < 0) return error.CannotConnect;
    var x: X = .{ .fd = fd };

    var ck: [16]u8 = undefined;
    const have = cookie(num, &ck);
    const name = "MIT-MAGIC-COOKIE-1";
    var hello: [48]u8 = @splat(0);
    hello[0] = 'l';
    hello[2] = 11;
    var hl: usize = 12;
    if (have) {
        hello[6] = name.len;
        hello[8] = 16;
        @memcpy(hello[12..][0..name.len], name);
        @memcpy(hello[32..48], &ck);
        hl = 48;
    }
    try x.out.appendSlice(gpa, hello[0..hl]);
    try x.flush();
    var h: [8]u8 = undefined;
    try x.readExact(&h);
    const body = try gpa.alloc(u8, @as(usize, u16At(&h, 6)) * 4);
    defer gpa.free(body);
    try x.readExact(body);
    if (h[0] != 1) return error.Refused;
    x.id_base = u32At(body, 4);
    x.min_kc = body[26];
    x.max_kc = body[27];
    const vlen = std.mem.alignForward(usize, u16At(body, 16), 4);
    const scr = body[32 + vlen + @as(usize, body[21]) * 8 ..];
    x.root = u32At(scr, 0);
    x.screen_w = u16At(scr, 20);
    x.screen_h = u16At(scr, 22);
    x.visual = u32At(scr, 32);
    x.depth = scr[38];
    if (x.depth != 24 and x.depth != 32) return error.UnsupportedDepth;

    // Ask for every atom first and read the answers afterwards: one round trip.
    var seqs: [atom_names.len]u16 = undefined;
    for (atom_names, 0..) |a, i| {
        x.req(16, 0, &.{pk(a.len, 0)}, a);
        seqs[i] = x.seq;
    }
    x.req(98, 0, &.{pk(7, 0)}, "MIT-SHM");
    const shm_seq = x.seq;
    x.req(101, 0, &.{@as(u32, x.min_kc) | (@as(u32, x.max_kc - x.min_kc + 1) << 8)}, "");
    const km_seq = x.seq;
    for (seqs, 0..) |s, i| {
        const r = try x.wait(s);
        defer r.deinit();
        x.atoms[i] = u32At(&r.head, 8);
    }
    {
        const r = try x.wait(shm_seq);
        defer r.deinit();
        if (r.head[8] != 0) {
            x.shm_op = r.head[9];
            x.shm_ev = r.head[10];
        }
    }
    const r = try x.wait(km_seq);
    defer r.deinit();
    try x.setKeymap(r);
    return x;
}

fn setKeymap(x: *X, r: Reply) !void {
    const s = try gpa.alloc(u32, r.data.len / 4);
    for (s, 0..) |*v, i| v.* = u32At(r.data, i * 4);
    gpa.free(x.syms);
    x.syms = s;
    x.per = r.head[1];
}

pub fn reloadKeymap(x: *X) !void {
    x.req(101, 0, &.{@as(u32, x.min_kc) | (@as(u32, x.max_kc - x.min_kc + 1) << 8)}, "");
    const r = try x.wait(x.seq);
    defer r.deinit();
    try x.setKeymap(r);
}

pub fn req(x: *X, op: u8, data: u8, body: []const u32, tail: []const u8) void {
    const tw = (tail.len + 3) / 4;
    const len: u16 = @intCast(1 + body.len + tw);
    x.out.ensureUnusedCapacity(gpa, @as(usize, len) * 4) catch @panic("oom");
    x.out.appendSliceAssumeCapacity(&.{ op, data, @truncate(len), @truncate(len >> 8) });
    x.out.appendSliceAssumeCapacity(std.mem.sliceAsBytes(body));
    x.out.appendSliceAssumeCapacity(tail);
    x.out.appendNTimesAssumeCapacity(0, tw * 4 - tail.len);
    x.seq +%= 1;
}

pub fn flush(x: *X) !void {
    var o: usize = 0;
    while (o < x.out.items.len) o += try posix.write(x.fd, x.out.items[o..]);
    x.out.clearRetainingCapacity();
    if (x.out.capacity > 1 << 20) x.out.clearAndFree(gpa);
}

fn fill(x: *X) !void {
    if (x.in_head == x.in.items.len) {
        x.in.clearRetainingCapacity();
        x.in_head = 0;
    }
    var b: [16384]u8 = undefined;
    const n = try posix.read(x.fd, &b);
    if (n == 0) return error.Disconnected;
    try x.in.appendSlice(gpa, b[0..n]);
}
fn readExact(x: *X, out: []u8) !void {
    while (x.in.items.len - x.in_head < out.len) try x.fill();
    @memcpy(out, x.in.items[x.in_head..][0..out.len]);
    x.in_head += out.len;
}

/// Reads one packet; events are queued, a reply or error is returned.
fn packet(x: *X) !?Reply {
    var h: Raw = undefined;
    try x.readExact(&h);
    const t = h[0] & 0x7f;
    if (t == 1 or t == 35) {
        const d = try gpa.alloc(u8, @as(usize, u32At(&h, 4)) * 4);
        errdefer gpa.free(d);
        try x.readExact(d);
        if (t == 1) return .{ .head = h, .data = d };
        gpa.free(d);
        return null;
    }
    if (t == 0) return .{ .head = h, .data = &.{} };
    try x.events.append(gpa, h);
    return null;
}

pub fn wait(x: *X, seq: u16) !Reply {
    try x.flush();
    while (true) {
        const r = try x.packet() orelse continue;
        if (u16At(&r.head, 2) != seq) {
            r.deinit();
            continue;
        }
        if (r.head[0] == 0) return error.XError;
        return r;
    }
}

/// Next queued event, reading whatever has already arrived without blocking.
pub fn next(x: *X) !?Raw {
    while (true) {
        if (x.ev_head < x.events.items.len) {
            defer x.ev_head += 1;
            return x.events.items[x.ev_head];
        }
        x.events.clearRetainingCapacity();
        x.ev_head = 0;
        if (x.in.items.len - x.in_head < 32) {
            var p = [1]posix.pollfd{.{ .fd = x.fd, .events = posix.POLL.IN, .revents = 0 }};
            if (try posix.poll(&p, 0) == 0) return null;
            try x.fill();
            if (x.in.items.len - x.in_head < 32) continue;
        }
        if (try x.packet()) |r| r.deinit();
    }
}

/// Waits until the server has read the last picture. Drawing into the shared
/// memory any earlier would show a half finished one.
pub fn idle(x: *X) !void {
    if (!x.busy) return;
    try x.flush();
    var i = x.ev_head;
    while (x.busy) {
        while (i < x.events.items.len) : (i += 1) if (x.events.items[i][0] & 0x7f == x.shm_ev) {
            // Taken out, so it can't be mistaken for the answer to a later one.
            _ = x.events.orderedRemove(i);
            x.busy = false;
            return;
        };
        const r = try x.packet() orelse continue;
        defer r.deinit();
        // It refused the picture, so nothing more will come.
        if (r.head[0] == 0 and r.head[10] == x.shm_op) x.busy = false;
    }
}

pub fn getProp(x: *X, w: u32, prop: u32, delete: bool) !?Prop {
    x.req(20, @intFromBool(delete), &.{ w, prop, 0, 0, 1 << 24 }, "");
    const r = x.wait(x.seq) catch |e| switch (e) {
        error.XError => return null,
        else => return e,
    };
    const ty = u32At(&r.head, 8);
    if (ty == 0) {
        r.deinit();
        return null;
    }
    const n: usize = @as(usize, u32At(&r.head, 16)) * (r.head[1] / 8);
    defer r.deinit();
    return .{ .type = ty, .format = r.head[1], .data = try gpa.dupe(u8, r.data[0..@min(n, r.data.len)]) };
}

pub fn setProp(x: *X, w: u32, prop: u32, ty: u32, format: u8, data: []const u8) void {
    // Requests are limited to 256 KB, so longer values are appended in pieces.
    var o: usize = 0;
    while (true) {
        const n = @min(data.len - o, 200_000);
        x.req(18, if (o == 0) 0 else 2, &.{ w, prop, ty, format, @intCast(n / (format / 8)) }, data[o..][0..n]);
        o += n;
        if (o >= data.len) break;
    }
}

pub fn createWindow(x: *X, w: i32, h: i32, title: []const u8) !void {
    x.win = x.newId();
    // KeyPress ButtonPress ButtonRelease Leave PointerMotion Exposure StructureNotify Focus PropertyChange
    const mask: u32 = 1 | 4 | 8 | 0x20 | 0x40 | 0x8000 | 0x20000 | 0x200000 | 0x400000;
    x.req(1, x.depth, &.{ x.win, x.root, 0, pk(w, h), pk(0, 1), x.visual, 0x800, mask }, "");
    x.gc = x.newId();
    x.req(55, 0, &.{ x.gc, x.win, 0 }, "");
    x.setProp(x.win, 67, 31, 8, class); // WM_CLASS
    x.setTitle(title);
    x.setProp(x.win, x.atom("WM_PROTOCOLS"), 4, 32, std.mem.asBytes(&x.atom("WM_DELETE_WINDOW")));
    const ver: u32 = 5;
    x.setProp(x.win, x.atom("XdndAware"), 4, 32, std.mem.asBytes(&ver));
    var hints: [18]u32 = @splat(0);
    hints[0] = 1 << 4; // PMinSize
    hints[5] = 480;
    hints[6] = 320;
    x.setProp(x.win, 40, 41, 32, std.mem.sliceAsBytes(&hints));

    const font = x.newId();
    x.req(45, 0, &.{ font, pk(6, 0) }, "cursor");
    for ([_]u16{ 68, 152, 60, 108, 52 }, 0..) |g, i| {
        x.cursors[i] = x.newId();
        x.req(94, 0, &.{ x.cursors[i], font, font, pk(g, g + 1), 0, pk(0, 0xffff), pk(0xffff, 0xffff) }, "");
    }
}

pub fn map(x: *X) void {
    x.req(8, 0, &.{x.win}, "");
}
pub fn setTitle(x: *X, t: []const u8) void {
    x.setProp(x.win, x.atom("_NET_WM_NAME"), x.atom("UTF8_STRING"), 8, t);
    x.setProp(x.win, 39, 31, 8, t);
}
pub fn setCursor(x: *X, c: Cursor) void {
    if (x.cur_cursor == c) return;
    x.cur_cursor = c;
    x.req(2, 0, &.{ x.win, 1 << 14, if (c == .arrow) 0 else x.cursors[@intFromEnum(c)] }, "");
}

fn dropBuffer(x: *X) void {
    if (x.shm_ptr) |p| {
        x.req(x.shm_op, 2, &.{x.seg}, "");
        _ = shmdt(p);
        x.shm_ptr = null;
    } else gpa.free(x.buf);
    x.buf = &.{};
}

pub fn resize(x: *X, w: i32, h: i32) !void {
    if (w == x.bw and h == x.bh) return;
    x.dropBuffer();
    x.bw = w;
    x.bh = h;
    x.busy = false;
    const n: usize = @intCast(w * h);
    if (x.shm_op != 0) shm: {
        const id = shmget(0, n * 4, 0o1600);
        if (id < 0) break :shm;
        defer _ = shmctl(id, 0, null); // freed once both sides detach
        const p = shmat(id, null, 0) orelse break :shm;
        if (@intFromPtr(p) == std.math.maxInt(usize)) break :shm;
        x.seg = x.newId();
        x.req(x.shm_op, 1, &.{ x.seg, @intCast(id), 0 }, "");
        if (!try x.succeeded(x.seq)) {
            // Remote or sandboxed server: fall back to sending pixels.
            _ = shmdt(p);
            x.shm_op = 0;
            break :shm;
        }
        x.shm_ptr = p;
        x.buf = @as([*]u32, @ptrCast(@alignCast(p)))[0..n];
        return;
    }
    x.buf = try gpa.alloc(u32, n);
}

/// Round trip that reports whether request `s` succeeded.
fn succeeded(x: *X, s: u16) !bool {
    x.req(43, 0, &.{}, "");
    const mark = x.seq;
    try x.flush();
    var ok = true;
    while (true) {
        const r = try x.packet() orelse continue;
        defer r.deinit();
        const got = u16At(&r.head, 2);
        if (got == s and r.head[0] == 0) ok = false;
        if (got == mark) return ok;
    }
}

pub fn present(x: *X) void {
    if (x.shm_ptr != null) {
        x.req(x.shm_op, 3, &.{
            x.win,             x.gc, pk(x.bw, x.bh), 0, pk(x.bw, x.bh), 0,
            @as(u32, x.depth) | (2 << 8) | (1 << 16), x.seg, 0,
        }, "");
        x.busy = true;
        return;
    }
    const bpl: i32 = x.bw * 4;
    const rows = @max(1, @divTrunc(200_000, bpl));
    var y: i32 = 0;
    while (y < x.bh) : (y += rows) {
        const n = @min(rows, x.bh - y);
        const s: usize = @intCast(y * x.bw);
        x.req(72, 2, &.{ x.win, x.gc, pk(x.bw, n), pk(0, y), @as(u32, x.depth) << 8 }, std.mem.sliceAsBytes(x.buf[s..][0..@intCast(n * x.bw)]));
    }
}

pub fn clientMsg(x: *X, dest: u32, window: u32, ty: u32, d: [5]u32) void {
    x.req(25, 0, &.{ dest, 0, 33 | (32 << 8), window, ty, d[0], d[1], d[2], d[3], d[4] }, "");
}

pub fn own(x: *X, sel: u32, time: u32) void {
    x.req(22, 0, &.{ x.win, sel, time }, "");
}
pub fn convert(x: *X, sel: u32, target: u32, prop: u32, time: u32) void {
    x.req(24, 0, &.{ x.win, sel, target, prop, time }, "");
}
pub fn selNotify(x: *X, requestor: u32, sel: u32, target: u32, prop: u32, time: u32) void {
    x.req(25, 0, &.{ requestor, 0, 31, time, requestor, sel, target, prop, 0, 0 }, "");
}

/// The window under the pointer that accepts drops, if any.
pub fn dropTarget(x: *X, rx: i32, ry: i32) !u32 {
    var w = x.root;
    var hops: u8 = 0;
    while (hops < 12) : (hops += 1) {
        x.req(40, 0, &.{ x.root, w, pk(rx, ry) }, "");
        const r = x.wait(x.seq) catch return 0;
        defer r.deinit();
        const child = u32At(&r.head, 8);
        if (w != x.root) {
            if (try x.getProp(w, x.atom("XdndAware"), false)) |p| {
                gpa.free(p.data);
                return w;
            }
        }
        if (child == 0) return 0;
        w = child;
    }
    return 0;
}

pub fn keysym(x: *const X, code: u8, state: u16) u32 {
    if (code < x.min_kc or x.per == 0) return 0;
    const base = @as(usize, code - x.min_kc) * x.per;
    if (base + x.per > x.syms.len) return 0;
    const s = x.syms[base..][0..x.per];
    const group: usize = (state >> 13) & 3;
    const lvl3 = state & 0x80 != 0;
    var o: usize = if (lvl3 and x.per > 4) 4 else if (group == 1 and x.per > 3) 2 else 0;
    if (s[o] == 0) o = 0;
    const shift = state & 1 != 0;
    const caps = state & 2 != 0;
    const num = state & 0x10 != 0;
    const a = s[o];
    const b = if (o + 1 < s.len and s[o + 1] != 0) s[o + 1] else a;
    if (b >= 0xff80 and b <= 0xffbd) return if (num != shift) b else a; // keypad
    const u = std.math.cast(u21, unicodeOf(a)) orelse 0;
    const letter = a != b and (u < 128 and std.ascii.isAlphabetic(@intCast(u)) or u >= 0xc0);
    return if (shift != (caps and letter)) b else a;
}

const cyr = "юабцдефгхийклмнопярстужвьызшэщчъЮАБЦДЕФГХИЙКЛМНОПЯРСТУЖВЬЫЗШЭЩЧЪ";
pub fn unicodeOf(k: u32) u32 {
    if (k >= 0x20 and k <= 0x7e or k >= 0xa0 and k <= 0xff) return k;
    if (k & 0xff000000 == 0x01000000) return k & 0xffffff;
    if (k >= 0x6c0 and k <= 0x6ff) {
        const i = (k - 0x6c0) * 2;
        return std.unicode.utf8Decode2(cyr[i..][0..2].*) catch 0;
    }
    if (k >= 0xffaa and k <= 0xffb9) return k - 0xff80; // keypad digits and signs
    if (k == 0x20ac) return 0x20ac;
    return 0;
}
