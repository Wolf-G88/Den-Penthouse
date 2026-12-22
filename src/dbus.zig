//! Just enough D-Bus to answer other programs: connect to the session bus,
//! read calls, send replies. No library and no background thread.
const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const gpa = std.heap.smp_allocator;

pub const max_message = 16 << 20;

/// Builds message bodies. Every value is padded to its own size.
pub const Writer = struct {
    a: std.mem.Allocator,
    b: std.ArrayList(u8) = .empty,

    pub fn pad(w: *Writer, n: usize) void {
        while (w.b.items.len % n != 0) w.byte(0);
    }
    pub fn byte(w: *Writer, v: u8) void {
        w.b.append(w.a, v) catch @panic("oom");
    }
    pub fn u32_(w: *Writer, v: u32) void {
        w.pad(4);
        w.b.appendSlice(w.a, &std.mem.toBytes(v)) catch @panic("oom");
    }
    pub fn str(w: *Writer, s: []const u8) void {
        w.u32_(@intCast(s.len));
        w.b.appendSlice(w.a, s) catch @panic("oom");
        w.byte(0);
    }
    pub fn sig(w: *Writer, s: []const u8) void {
        w.byte(@intCast(s.len));
        w.b.appendSlice(w.a, s) catch @panic("oom");
        w.byte(0);
    }
    /// Starts an array of items aligned to `n`; pass the result to `end`.
    pub fn begin(w: *Writer, n: usize) [2]usize {
        w.u32_(0);
        const at = w.b.items.len - 4;
        w.pad(n);
        return .{ at, w.b.items.len };
    }
    pub fn end(w: *Writer, s: [2]usize) void {
        std.mem.writeInt(u32, w.b.items[s[0]..][0..4], @intCast(w.b.items.len - s[1]), .little);
    }
    /// Starts one a{sv} entry; the value follows.
    pub fn entry(w: *Writer, key: []const u8, s: []const u8) void {
        w.pad(8);
        w.str(key);
        w.sig(s);
    }
};

/// Reads message bodies. Anything out of bounds is an error, never a crash.
pub const Reader = struct {
    d: []const u8,
    i: usize = 0,
    pub const Error = error{Bad};

    pub fn pad(r: *Reader, n: usize) Error!void {
        r.i = std.mem.alignForward(usize, r.i, n);
        if (r.i > r.d.len) return error.Bad;
    }
    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.d.len - r.i) return error.Bad;
        defer r.i += n;
        return r.d[r.i..][0..n];
    }
    pub fn u32_(r: *Reader) Error!u32 {
        try r.pad(4);
        return std.mem.readInt(u32, (try r.take(4))[0..4], .little);
    }
    pub fn boolean(r: *Reader) Error!bool {
        return try r.u32_() != 0;
    }
    pub fn str(r: *Reader) Error![]const u8 {
        const s = try r.take(try r.u32_());
        _ = try r.take(1);
        return s;
    }
    pub fn sig(r: *Reader) Error![]const u8 {
        const s = try r.take((try r.take(1))[0]);
        _ = try r.take(1);
        return s;
    }
    /// Returns where the array ends.
    pub fn array(r: *Reader, n: usize) Error!usize {
        const l = try r.u32_();
        try r.pad(n);
        if (l > r.d.len - r.i) return error.Bad;
        return r.i + l;
    }
    /// A byte array holding a path; the closing NUL is dropped.
    pub fn bytes(r: *Reader) Error![]const u8 {
        const e = try r.array(1);
        const s = try r.take(e - r.i);
        return s[0 .. std.mem.indexOfScalar(u8, s, 0) orelse s.len];
    }
    /// Steps over one value of the signature's first type; returns the rest of it.
    pub fn skip(r: *Reader, s: []const u8, depth: u8) Error![]const u8 {
        if (s.len == 0 or depth > 32) return error.Bad;
        switch (s[0]) {
            'y' => _ = try r.take(1),
            'n', 'q' => {
                try r.pad(2);
                _ = try r.take(2);
            },
            'b', 'i', 'u', 'h' => _ = try r.u32_(),
            'x', 't', 'd' => {
                try r.pad(8);
                _ = try r.take(8);
            },
            's', 'o' => _ = try r.str(),
            'g' => _ = try r.sig(),
            'v' => _ = try r.skip(try r.sig(), depth + 1),
            '(', '{' => |open| {
                try r.pad(8);
                var rest = s[1..];
                while (rest.len > 0 and rest[0] != @as(u8, if (open == '(') ')' else '}')) rest = try r.skip(rest, depth + 1);
                if (rest.len == 0) return error.Bad;
                return rest[1..];
            },
            'a' => {
                const l = try one(s[1..], 0);
                const e = try r.array(switch (s[1]) {
                    'x', 't', 'd', '(', '{' => 8,
                    'y', 'g', 'v' => 1,
                    'n', 'q' => 2,
                    else => 4,
                });
                r.i = e;
                return s[1 + l ..];
            },
            else => return error.Bad,
        }
        return s[1..];
    }
};
/// Length of the first complete type in a signature.
fn one(s: []const u8, depth: u8) Reader.Error!usize {
    if (s.len == 0 or depth > 32) return error.Bad;
    if (s[0] == 'a') return 1 + try one(s[1..], depth + 1);
    if (s[0] != '(' and s[0] != '{') return 1;
    const close: u8 = if (s[0] == '(') ')' else '}';
    var i: usize = 1;
    while (i < s.len and s[i] != close) i += try one(s[i..], depth + 1);
    return if (i < s.len) i + 1 else error.Bad;
}

pub const Msg = struct {
    raw: []u8,
    kind: u8 = 0, // 1 call, 2 reply, 3 error, 4 signal
    no_reply: bool = false,
    serial: u32 = 0,
    reply_to: u32 = 0,
    path: []const u8 = "",
    iface: []const u8 = "",
    member: []const u8 = "",
    sender: []const u8 = "",
    sig: []const u8 = "",
    body: []const u8 = "",

    pub fn deinit(m: Msg) void {
        gpa.free(m.raw);
    }
    pub fn is(m: *const Msg, iface: []const u8, member: []const u8) bool {
        return (m.iface.len == 0 or std.mem.eql(u8, m.iface, iface)) and std.mem.eql(u8, m.member, member);
    }
};

fn parse(raw: []u8) !Msg {
    var m: Msg = .{ .raw = raw, .kind = raw[1], .no_reply = raw[2] & 1 != 0, .serial = std.mem.readInt(u32, raw[8..12], .little) };
    var r: Reader = .{ .d = raw, .i = 12 };
    const e = try r.array(8);
    while (r.i < e) {
        try r.pad(8);
        const code = (try r.take(1))[0];
        const s = try r.sig();
        if (s.len != 1) {
            _ = try r.skip(s, 0);
            continue;
        }
        switch (s[0]) {
            's', 'o' => {
                const v = try r.str();
                switch (code) {
                    1 => m.path = v,
                    2 => m.iface = v,
                    3 => m.member = v,
                    7 => m.sender = v,
                    else => {},
                }
            },
            'g' => {
                const v = try r.sig();
                if (code == 8) m.sig = v;
            },
            'u' => {
                const v = try r.u32_();
                if (code == 5) m.reply_to = v;
            },
            else => _ = try r.skip(s, 0),
        }
    }
    try r.pad(8);
    m.body = raw[r.i..];
    return m;
}

pub const Bus = struct {
    fd: i32,
    in: std.ArrayList(u8) = .empty,
    serial: u32 = 0,

    pub fn connect() !Bus {
        const addr = posix.getenv("DBUS_SESSION_BUS_ADDRESS") orelse "";
        var it = std.mem.tokenizeScalar(u8, addr, ';');
        while (it.next()) |s| return open(s) catch continue;
        var b: [200]u8 = undefined;
        return open(try std.fmt.bufPrint(&b, "unix:path={s}/bus", .{posix.getenv("XDG_RUNTIME_DIR") orelse return error.NoBus}));
    }
    fn open(s: []const u8) !Bus {
        if (!std.mem.startsWith(u8, s, "unix:")) return error.NoBus;
        var un: linux.sockaddr.un = .{ .path = @splat(0) };
        var len: usize = 0;
        var it = std.mem.tokenizeScalar(u8, s[5..], ',');
        while (it.next()) |kv| {
            const abstract = std.mem.startsWith(u8, kv, "abstract=");
            if (!abstract and !std.mem.startsWith(u8, kv, "path=")) continue;
            var b: [200]u8 = undefined;
            const v = kv[if (abstract) 9 else 5..];
            if (v.len > b.len) return error.NoBus;
            const p = std.Uri.percentDecodeBackwards(&b, v);
            if (p.len + 1 >= un.path.len) return error.NoBus;
            @memcpy(un.path[@intFromBool(abstract)..][0..p.len], p);
            len = @offsetOf(linux.sockaddr.un, "path") + 1 + p.len;
        }
        if (len == 0) return error.NoBus;
        const fd = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
        errdefer posix.close(fd);
        try posix.connect(fd, @ptrCast(&un), @intCast(len));
        var bus: Bus = .{ .fd = fd };
        // The bus checks who we are by our user id.
        var id: [16]u8 = undefined;
        const uid = try std.fmt.bufPrint(&id, "{d}", .{linux.getuid()});
        var out: [80]u8 = undefined;
        try bus.sendAll(try std.fmt.bufPrint(&out, "\x00AUTH EXTERNAL {x}\r\n", .{uid}));
        var line: [512]u8 = undefined;
        var n: usize = 0;
        while (n < 2 or line[n - 1] != '\n') {
            if (n == line.len) return error.NoBus;
            try bus.ready(3000);
            if (try posix.read(fd, line[n..][0..1]) == 0) return error.NoBus;
            n += 1;
        }
        if (!std.mem.startsWith(u8, &line, "OK ")) return error.NoBus;
        try bus.sendAll("BEGIN\r\n");
        const r = try bus.ask("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "Hello", "", "");
        r.deinit();
        return bus;
    }
    fn ready(b: *Bus, ms: i32) !void {
        var p = [_]posix.pollfd{.{ .fd = b.fd, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&p, ms) == 0) return error.Timeout;
    }
    fn sendAll(b: *Bus, d: []const u8) !void {
        var i: usize = 0;
        while (i < d.len) i += try posix.send(b.fd, d[i..], posix.MSG.NOSIGNAL);
    }

    const Head = struct { kind: u8, path: []const u8 = "", iface: []const u8 = "", member: []const u8 = "", err: []const u8 = "", dest: []const u8 = "", reply_to: u32 = 0, sig: []const u8 = "" };
    fn send(b: *Bus, h: Head, body: []const u8) !u32 {
        var ar = std.heap.ArenaAllocator.init(gpa);
        defer ar.deinit();
        var w: Writer = .{ .a = ar.allocator() };
        b.serial += 1;
        w.b.appendSlice(w.a, &.{ 'l', h.kind, @intFromBool(h.kind != 1), 1 }) catch @panic("oom");
        w.u32_(@intCast(body.len));
        w.u32_(b.serial);
        const l = w.begin(8);
        for ([_]struct { u8, []const u8, []const u8 }{ .{ 1, "o", h.path }, .{ 2, "s", h.iface }, .{ 3, "s", h.member }, .{ 4, "s", h.err }, .{ 6, "s", h.dest }, .{ 8, "g", h.sig } }) |f| {
            if (f[2].len == 0) continue;
            w.pad(8);
            w.byte(f[0]);
            w.sig(f[1]);
            if (f[1][0] == 'g') w.sig(f[2]) else w.str(f[2]);
        }
        if (h.reply_to != 0) {
            w.pad(8);
            w.byte(5);
            w.sig("u");
            w.u32_(h.reply_to);
        }
        w.end(l);
        w.pad(8);
        w.b.appendSlice(w.a, body) catch @panic("oom");
        try b.sendAll(w.b.items);
        return b.serial;
    }

    /// The next complete message already received, or null.
    pub fn next(b: *Bus) !?Msg {
        const d = b.in.items;
        if (d.len < 16) return null;
        if (d[0] != 'l') return error.Bad;
        const body = std.mem.readInt(u32, d[4..8], .little);
        const head = std.mem.readInt(u32, d[12..16], .little);
        if (body > max_message or head > max_message) return error.Bad;
        const n = std.mem.alignForward(usize, 16 + @as(usize, head), 8) + body;
        if (d.len < n) return null;
        const raw = try gpa.dupe(u8, d[0..n]);
        b.in.replaceRangeAssumeCapacity(0, n, "");
        errdefer gpa.free(raw);
        return try parse(raw);
    }
    /// Reads what the bus has sent. Call when the socket is readable.
    pub fn fill(b: *Bus) !void {
        try b.in.ensureUnusedCapacity(gpa, 16 << 10);
        const n = try posix.read(b.fd, b.in.unusedCapacitySlice());
        if (n == 0) return error.Closed;
        b.in.items.len += n;
    }

    /// Calls a method and waits for the answer. Only for use before calls to us
    /// can arrive: other messages are put back in line.
    pub fn ask(b: *Bus, dest: []const u8, path: []const u8, iface: []const u8, member: []const u8, sig: []const u8, body: []const u8) !Msg {
        const s = try b.send(.{ .kind = 1, .dest = dest, .path = path, .iface = iface, .member = member, .sig = sig }, body);
        var later: std.ArrayList(u8) = .empty;
        defer later.deinit(gpa);
        while (true) {
            while (try b.next()) |m| {
                if (m.reply_to == s) {
                    try b.in.insertSlice(gpa, 0, later.items);
                    if (m.kind == 2) return m;
                    m.deinit();
                    return error.Refused;
                }
                defer m.deinit();
                try later.appendSlice(gpa, m.raw);
            }
            try b.ready(5000);
            try b.fill();
        }
    }
    fn daemon(b: *Bus, member: []const u8, sig: []const u8, body: []const u8) !Msg {
        return b.ask("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", member, sig, body);
    }
    pub fn requestName(b: *Bus, name: []const u8) !bool {
        var w: Writer = .{ .a = gpa };
        defer w.b.deinit(gpa);
        w.str(name);
        w.u32_(2 | 4); // replace the owner if it allows that, do not queue
        const m = try b.daemon("RequestName", "su", w.b.items);
        defer m.deinit();
        var r: Reader = .{ .d = m.body };
        const v = try r.u32_();
        return v == 1 or v == 4;
    }
    pub fn releaseName(b: *Bus, name: []const u8) !void {
        var w: Writer = .{ .a = gpa };
        defer w.b.deinit(gpa);
        w.str(name);
        (try b.daemon("ReleaseName", "s", w.b.items)).deinit();
    }
    pub fn hasOwner(b: *Bus, name: []const u8) bool {
        var w: Writer = .{ .a = gpa };
        defer w.b.deinit(gpa);
        w.str(name);
        const m = b.daemon("NameHasOwner", "s", w.b.items) catch return false;
        defer m.deinit();
        var r: Reader = .{ .d = m.body };
        return r.boolean() catch false;
    }
    /// Makes the bus look for new service files.
    pub fn reloadConfig(b: *Bus) void {
        (b.daemon("ReloadConfig", "", "") catch return).deinit();
    }
    pub fn reply(b: *Bus, m: *const Msg, sig: []const u8, body: []const u8) !void {
        if (m.no_reply) return;
        _ = try b.send(.{ .kind = 2, .dest = m.sender, .reply_to = m.serial, .sig = sig }, body);
    }
    pub fn fail(b: *Bus, m: *const Msg, name: []const u8, why: []const u8) !void {
        if (m.no_reply or m.kind != 1) return;
        var w: Writer = .{ .a = gpa };
        defer w.b.deinit(gpa);
        w.str(why);
        _ = try b.send(.{ .kind = 3, .dest = m.sender, .reply_to = m.serial, .err = name, .sig = "s" }, w.b.items);
    }
};

test "values survive a round trip and skipping keeps step" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var w: Writer = .{ .a = ar.allocator() };
    const l = w.begin(8);
    w.entry("filters", "a(sa(us))");
    const f = w.begin(8);
    w.pad(8);
    w.str("Images");
    const g = w.begin(8);
    w.pad(8);
    w.u32_(0);
    w.str("*.png");
    w.end(g);
    w.end(f);
    w.entry("n", "(yv)");
    w.pad(8);
    w.byte(7);
    w.sig("s");
    w.str("x");
    w.entry("last", "s");
    w.str("end");
    w.end(l);
    var r: Reader = .{ .d = w.b.items };
    const e = try r.array(8);
    var last: []const u8 = "";
    while (r.i < e) {
        try r.pad(8);
        const k = try r.str();
        const s = try r.sig();
        if (std.mem.eql(u8, k, "last")) last = try r.str() else try t.expectEqual(@as(usize, 0), (try r.skip(s, 0)).len);
    }
    try t.expectEqualStrings("end", last);
}
test "broken messages are refused, not trusted" {
    var rnd = std.Random.DefaultPrng.init(1);
    var b: [64]u8 = undefined;
    for (0..20000) |_| {
        rnd.random().bytes(&b);
        b[3] = 0;
        var r: Reader = .{ .d = &b };
        _ = r.skip("a{sv}", 0) catch {};
        r = .{ .d = &b };
        _ = r.skip("(sa(us)v)", 0) catch {};
        r = .{ .d = &b };
        _ = r.skip("v", 0) catch {};
    }
}
