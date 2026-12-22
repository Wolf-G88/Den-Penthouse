//! Pictures and text for the grid and the preview pane, made on one
//! background thread. Only what is on screen is ever queued.
const std = @import("std");
const posix = std.posix;
const fsx = @import("fsx.zig");
const gpa = std.heap.smp_allocator;

extern fn ph_image(d: [*]const u8, n: c_int, w: *c_int, h: *c_int) ?[*]u8;
extern fn ph_image_info(d: [*]const u8, n: c_int, w: *c_int, h: *c_int) c_int;
extern fn ph_encode(rgba: [*]const u8, w: c_int, h: c_int, alpha: c_int, n: *c_int) ?[*]u8;
extern fn ph_free(p: ?*anyopaque) void;

pub const Req = struct { path: []const u8, mtime: i64, size: u64, px: i32, text: bool = false };
pub const Thumb = struct {
    w: i32 = 0,
    h: i32 = 0,
    /// Size of the original picture, 0 when unknown.
    ow: i32 = 0,
    oh: i32 = 0,
    px: []u32 = &.{},
    text: []u8 = &.{},
    failed: bool = false,
    used: u64 = 0,
    fn bytes(t: *const Thumb) usize {
        return t.px.len * 4 + t.text.len;
    }
};

pub var wake: *const fn () void = nop;
fn nop() void {}
/// Memory for finished pictures. Oldest go first.
const budget = 32 << 20;

var mu: std.Thread.Mutex = .{};
var cv: std.Thread.Condition = .{};
var wanted: std.ArrayList(Req) = .empty;
var map: std.AutoHashMapUnmanaged(u128, *Thumb) = .empty;
var used_bytes: usize = 0;
var frame: u64 = 0;
var running = false;
var asked: std.ArrayList(Req) = .empty; // UI thread only
var cache_dir: ?[]const u8 = null;

fn keyOf(r: Req) u128 {
    var h = std.crypto.hash.Blake3.init(.{});
    h.update(r.path);
    h.update(std.mem.asBytes(&r.mtime));
    h.update(std.mem.asBytes(&r.size));
    h.update(std.mem.asBytes(&r.px));
    h.update(&.{@intFromBool(r.text)});
    var o: [16]u8 = undefined;
    h.final(&o);
    return @bitCast(o);
}

pub fn canPreview(name: []const u8) bool {
    return how(name) != .none;
}
const How = enum { none, native, ffmpeg, pdf, svg };
fn how(name: []const u8) How {
    const x = std.fs.path.extension(name);
    if (x.len < 2) return .none;
    const eq = std.ascii.eqlIgnoreCase;
    for ([_][]const u8{ "png", "jpg", "jpeg", "gif", "bmp" }) |e| if (eq(x[1..], e)) return .native;
    for ([_][]const u8{ "webp", "avif", "tif", "tiff", "tga" }) |e| if (eq(x[1..], e)) return .ffmpeg;
    if (eq(x, ".pdf")) return .pdf;
    if (eq(x, ".svg")) return .svg;
    return if (fsx.category(name) == .video) .ffmpeg else .none;
}

/// Call per visible item while drawing. Null means it is on its way.
/// The result stays valid until the next `begin`.
pub fn get(r: Req) ?*const Thumb {
    const k = keyOf(r);
    mu.lock();
    defer mu.unlock();
    if (map.get(k)) |t| {
        t.used = frame;
        return t;
    }
    asked.append(gpa, .{ .path = fsx.dupe(r.path), .mtime = r.mtime, .size = r.size, .px = r.px, .text = r.text }) catch {};
    return null;
}
/// Start of a frame: evict what has not been on screen lately.
pub fn begin() void {
    mu.lock();
    defer mu.unlock();
    frame += 1;
    while (used_bytes > budget) {
        var old: ?u128 = null;
        var age: u64 = frame - 1;
        var it = map.iterator();
        while (it.next()) |e| if (e.value_ptr.*.used < age) {
            age = e.value_ptr.*.used;
            old = e.key_ptr.*;
        };
        const t = map.fetchRemove(old orelse break).?.value;
        used_bytes -= t.bytes();
        gpa.free(t.px);
        gpa.free(t.text);
        gpa.destroy(t);
    }
}
/// End of a frame: what it missed replaces the old queue, so fast scrolling
/// leaves no backlog.
pub fn end() void {
    mu.lock();
    defer mu.unlock();
    for (wanted.items) |r| gpa.free(r.path);
    wanted.clearRetainingCapacity();
    std.mem.reverse(Req, asked.items); // popped from the back: top row first
    std.mem.swap(std.ArrayList(Req), &wanted, &asked);
    if (wanted.items.len == 0) return;
    if (!running) {
        running = true;
        const t = std.Thread.spawn(.{ .stack_size = 1 << 20 }, worker, .{}) catch return;
        t.detach();
    }
    cv.signal();
}

fn worker() void {
    _ = std.os.linux.syscall3(.setpriority, 0, 0, 10);
    prune();
    while (true) {
        mu.lock();
        while (wanted.items.len == 0) cv.wait(&mu);
        const r = wanted.pop().?;
        const known = map.contains(keyOf(r));
        mu.unlock();
        defer gpa.free(r.path);
        if (known) continue;
        const t = gpa.create(Thumb) catch continue;
        t.* = .{};
        if (r.text) makeText(r, t) else make(r, t) catch {
            t.failed = true;
        };
        mu.lock();
        t.used = frame;
        used_bytes += t.bytes();
        map.put(gpa, keyOf(r), t) catch {};
        mu.unlock();
        wake();
    }
}

fn makeText(r: Req, t: *Thumb) void {
    const fd = posix.open(r.path, .{ .CLOEXEC = true, .NONBLOCK = true }, 0) catch {
        t.failed = true;
        return;
    };
    defer posix.close(fd);
    var b: [24 << 10]u8 = undefined;
    const n = posix.read(fd, &b) catch 0;
    if (n == 0 or std.mem.indexOfScalar(u8, b[0..n], 0) != null) {
        t.failed = true;
        return;
    }
    t.text = gpa.dupe(u8, b[0..n]) catch &.{};
}

fn cacheDir() []const u8 {
    if (cache_dir) |d| return d;
    const x = posix.getenv("XDG_CACHE_HOME") orelse "";
    const root = if (x.len > 0) fsx.dupe(x) else fsx.join(gpa, posix.getenv("HOME") orelse "/tmp", ".cache");
    const d = fsx.join(gpa, root, "penthouse/thumbs");
    std.fs.cwd().makePath(d) catch {};
    cache_dir = d;
    return d;
}

/// Keeps the disk cache under 200 MB by dropping the oldest files.
fn prune() void {
    var d = std.fs.cwd().openDir(cacheDir(), .{ .iterate = true }) catch return;
    defer d.close();
    const F = struct { n: []const u8, s: u64, t: i128 };
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    var l: std.ArrayList(F) = .empty;
    var sum: u64 = 0;
    var it = d.iterate();
    while (it.next() catch null) |e| {
        const st = d.statFile(e.name) catch continue;
        sum += st.size;
        l.append(ar.allocator(), .{ .n = ar.allocator().dupe(u8, e.name) catch return, .s = st.size, .t = st.mtime }) catch return;
    }
    if (sum < 200 << 20) return;
    std.mem.sort(F, l.items, {}, struct {
        fn lt(_: void, a: F, b: F) bool {
            return a.t < b.t;
        }
    }.lt);
    for (l.items) |f| {
        if (sum < 150 << 20) break;
        d.deleteFile(f.n) catch {};
        sum -|= f.s;
    }
}

const Image = struct {
    p: [*]u8,
    w: c_int,
    h: c_int,
    fn free(i: Image) void {
        ph_free(i.p);
    }
};
fn decode(path: []const u8, max: u64) !Image {
    const f = try std.fs.cwd().openFile(path, .{});
    defer f.close();
    const st = try f.stat();
    if (st.kind != .file or st.size == 0 or st.size > max) return error.TooBig;
    const m = try gpa.alloc(u8, @intCast(st.size));
    defer gpa.free(m);
    const n = try f.readAll(m);
    var w: c_int = 0;
    var h: c_int = 0;
    if (ph_image_info(m.ptr, @intCast(n), &w, &h) == 0) return error.BadImage;
    if (@as(i64, w) * h > 120_000_000) return error.TooBig;
    return .{ .p = ph_image(m.ptr, @intCast(n), &w, &h) orelse return error.BadImage, .w = w, .h = h };
}

fn make(r: Req, t: *Thumb) !void {
    const kind = how(fsx.base(r.path));
    if (kind == .none) return error.Unsupported;
    const bucket: i32 = if (r.px <= 256) 256 else 1024;
    var nb: [posix.PATH_MAX]u8 = undefined;
    var kr = r;
    kr.px = bucket;
    const cached = try std.fmt.bufPrint(&nb, "{s}/{x:0>32}", .{ cacheDir(), keyOf(kr) });
    // Small previews of big pictures are read from the original once only.
    if (decode(cached, 16 << 20)) |im| {
        defer im.free();
        shrink(im, r.px, t);
        return;
    } else |_| {}
    if (kind == .native) {
        const im = try decode(r.path, 100 << 20);
        defer im.free();
        t.ow = im.w;
        t.oh = im.h;
        shrink(im, r.px, t);
        if (bucket == 256 and (im.w > 512 or im.h > 512)) {
            var s: Thumb = .{};
            shrink(im, 256, &s);
            defer gpa.free(s.px);
            save(cached, &s);
        }
        return;
    }
    var tb: [posix.PATH_MAX]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tb, "{s}/tmp-{d}", .{ cacheDir(), std.os.linux.getpid() });
    var tj: [posix.PATH_MAX]u8 = undefined;
    const png = try std.fmt.bufPrint(&tj, "{s}.png", .{tmp});
    defer posix.unlink(png) catch {};
    var sb: [16]u8 = undefined;
    const px = try std.fmt.bufPrint(&sb, "{d}", .{bucket});
    var fb: [128]u8 = undefined;
    const scale = try std.fmt.bufPrint(&fb, "scale='min({d},iw)':'min({d},ih)':force_original_aspect_ratio=decrease", .{ bucket, bucket });
    switch (kind) {
        .pdf => try tool(&.{ "pdftoppm", "-png", "-singlefile", "-scale-to", px, r.path, tmp }),
        .svg => try tool(&.{ "rsvg-convert", "-a", "-w", px, "-h", px, "-o", png, r.path }),
        else => {
            const video = fsx.category(r.path) == .video;
            if (video and fsx.have("ffmpegthumbnailer")) {
                try tool(&.{ "ffmpegthumbnailer", "-i", r.path, "-o", png, "-s", px, "-c", "png" });
            } else {
                const in = [_][]const u8{ "-protocol_whitelist", "file", "-i", r.path, "-frames:v", "1", "-vf", scale, png };
                const head = [_][]const u8{ "ffmpeg", "-nostdin", "-v", "error", "-y" };
                tool(&(head ++ (if (video) [_][]const u8{ "-ss", "3" } else [_][]const u8{ "-threads", "1" }) ++ in)) catch {};
                // Shorter than three seconds: take the first frame.
                if (fsx.lstat(png) == null) try tool(&(head ++ in));
            }
        },
    }
    const im = try decode(png, 64 << 20);
    defer im.free();
    shrink(im, r.px, t);
    var s: Thumb = .{};
    shrink(im, bucket, &s);
    defer gpa.free(s.px);
    save(cached, &s);
}

fn save(path: []const u8, s: *const Thumb) void {
    var alpha = false;
    const rgba = gpa.alloc(u8, s.px.len * 4) catch return;
    defer gpa.free(rgba);
    for (s.px, 0..) |p, i| {
        rgba[i * 4 ..][0..4].* = .{ @truncate(p >> 16), @truncate(p >> 8), @truncate(p), @truncate(p >> 24) };
        if (p >> 24 != 255) alpha = true;
    }
    var n: c_int = 0;
    const d = ph_encode(rgba.ptr, s.w, s.h, @intFromBool(alpha), &n) orelse return;
    defer ph_free(d);
    std.fs.cwd().writeFile(.{ .sub_path = path, .data = d[0..@intCast(n)], .flags = .{ .mode = 0o600 } }) catch {};
}

fn tool(argv: []const []const u8) !void {
    if (!fsx.have(argv[0])) return error.Missing;
    var c = std.process.Child.init(argv, gpa);
    c.stdin_behavior = .Ignore;
    c.stdout_behavior = .Ignore;
    c.stderr_behavior = .Ignore;
    try c.spawn();
    // A broken video must not stall the queue.
    const Dog = struct {
        fn watch(pid: posix.pid_t, ev: *std.Thread.ResetEvent) void {
            ev.timedWait(8 * std.time.ns_per_s) catch posix.kill(pid, posix.SIG.KILL) catch {};
        }
    };
    var ev: std.Thread.ResetEvent = .{};
    const t = try std.Thread.spawn(.{ .stack_size = 64 << 10 }, Dog.watch, .{ c.id, &ev });
    // Wait without reaping, so the watchdog can never hit a reused pid.
    var info: std.os.linux.siginfo_t = undefined;
    _ = std.os.linux.waitid(.PID, c.id, &info, std.os.linux.W.EXITED | std.os.linux.W.NOWAIT);
    ev.set();
    t.join();
    const term = try c.wait();
    if (term != .Exited or term.Exited != 0) return error.Failed;
}

/// Averages source pixels down to fit in a px by px box. Never enlarges.
fn shrink(im: Image, px: i32, t: *Thumb) void {
    const big = @max(im.w, im.h);
    const w: i32 = if (big <= px) im.w else @max(1, @divTrunc(im.w * px, big));
    const h: i32 = if (big <= px) im.h else @max(1, @divTrunc(im.h * px, big));
    const out = gpa.alloc(u32, @intCast(w * h)) catch return;
    const sw: usize = @intCast(im.w);
    var y: i32 = 0;
    while (y < h) : (y += 1) {
        const y0: usize = @intCast(@divTrunc(@as(i64, y) * im.h, h));
        const y1: usize = @max(y0 + 1, @as(usize, @intCast(@divTrunc(@as(i64, y + 1) * im.h, h))));
        var x: i32 = 0;
        while (x < w) : (x += 1) {
            const x0: usize = @intCast(@divTrunc(@as(i64, x) * im.w, w));
            const x1: usize = @max(x0 + 1, @as(usize, @intCast(@divTrunc(@as(i64, x + 1) * im.w, w))));
            var s: [4]u64 = @splat(0);
            for (y0..y1) |yy| for (x0..x1) |xx| {
                const p = im.p[(yy * sw + xx) * 4 ..][0..4];
                const a: u64 = p[3];
                s[0] += p[0] * a;
                s[1] += p[1] * a;
                s[2] += p[2] * a;
                s[3] += a;
            };
            const n: u64 = (y1 - y0) * (x1 - x0);
            const d = @max(1, s[3]);
            out[@intCast(y * w + x)] = @intCast(((s[3] / n) << 24) | ((s[0] / d) << 16) | ((s[1] / d) << 8) | (s[2] / d));
        }
    }
    t.w = w;
    t.h = h;
    t.px = out;
}

test "make a thumbnail and read it back from the cache" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(gpa, ".");
    cache_dir = root;
    const px = try gpa.alloc(u32, 800 * 600);
    for (px, 0..) |*p, i| p.* = 0xff000000 | @as(u32, @intCast(i % 800 / 4)) << 16;
    save(fsx.join(gpa, root, "pic.jpg"), &.{ .w = 800, .h = 600, .px = px });
    const r: Req = .{ .path = fsx.join(gpa, root, "pic.jpg"), .mtime = 1, .size = 2, .px = 100 };
    for (0..2) |round| {
        var t: Thumb = .{};
        try make(r, &t);
        try std.testing.expectEqual(100, t.w);
        try std.testing.expectEqual(75, t.h);
        try std.testing.expectEqual(@as(i32, if (round == 0) 800 else 0), t.ow);
        const red: i32 = @intCast((t.px[37 * 100 + 50] >> 16) & 0xff);
        try std.testing.expect(@abs(red - 100) < 8);
    }
}
