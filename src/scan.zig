//! Background readers: slow folders, search, duplicates, folder sizes, drives.
//! Each result carries the id it was asked with, so late answers are ignored.
const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const fsx = @import("fsx.zig");
const gpa = std.heap.smp_allocator;
const Entry = fsx.Entry;

pub var wake: *const fn () void = nop;
fn nop() void {}
var mu: std.Thread.Mutex = .{};

fn spawn(comptime f: anytype, args: anytype) bool {
    const t = std.Thread.spawn(.{ .stack_size = 1 << 20 }, f, args) catch return false;
    t.detach();
    return true;
}

// ---------------------------------------------------------------- folders on slow drives

pub const Load = struct {
    id: u32,
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    hidden: bool,
    list: std.ArrayList(Entry) = .empty,
    err: ?anyerror = null,
    pub fn destroy(l: *Load) void {
        l.list.deinit(gpa);
        l.arena.deinit();
        gpa.destroy(l);
    }
};
var loads: std.ArrayList(*Load) = .empty;

/// Lists a network folder on its own thread. If the server is gone that
/// thread waits alone; the window carries on.
pub fn load(id: u32, path: []const u8, hidden: bool) void {
    const l = gpa.create(Load) catch return;
    l.* = .{ .id = id, .arena = .init(gpa), .path = "", .hidden = hidden };
    l.path = l.arena.allocator().dupe(u8, path) catch return;
    _ = spawn(loadThread, .{l});
}
fn loadThread(l: *Load) void {
    fsx.list(l.arena.allocator(), l.path, l.hidden, &l.list) catch |e| {
        l.err = e;
    };
    fsx.fillAll(l.path, l.list.items);
    mu.lock();
    loads.append(gpa, l) catch {};
    mu.unlock();
    wake();
}
pub fn takeLoad() ?*Load {
    mu.lock();
    defer mu.unlock();
    return if (loads.items.len > 0) loads.orderedRemove(0) else null;
}

// ---------------------------------------------------------------- search

pub const Query = struct {
    words: [8][]const u8 = undefined,
    n: usize = 0,
    ext: []const u8 = "",
    text: []const u8 = "",
    min: u64 = 0,
    max: u64 = std.math.maxInt(u64),

    /// Words, wildcards, ext:zig, text:hello, >10mb, <500kb
    pub fn parse(s: []const u8) Query {
        var q: Query = .{};
        var it = std.mem.tokenizeScalar(u8, s, ' ');
        while (it.next()) |w| {
            if (std.mem.startsWith(u8, w, "ext:")) {
                q.ext = std.mem.trimLeft(u8, w[4..], ".");
            } else if (std.mem.startsWith(u8, w, "text:")) {
                // The rest of the line is the text, spaces included.
                q.text = s[@intFromPtr(w.ptr) - @intFromPtr(s.ptr) + 5 ..];
                break;
            } else if (w.len > 1 and (w[0] == '>' or w[0] == '<') and std.ascii.isDigit(w[1])) {
                const v = size(w[1..]);
                if (w[0] == '>') q.min = v else q.max = v;
            } else if (q.n < q.words.len) {
                q.words[q.n] = w;
                q.n += 1;
            }
        }
        return q;
    }
    fn size(s: []const u8) u64 {
        var i: usize = 0;
        while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '.')) i += 1;
        const v = std.fmt.parseFloat(f64, s[0..i]) catch return 0;
        const m: f64 = if (i == s.len) 1 else switch (std.ascii.toLower(s[i])) {
            'k' => 1 << 10,
            'm' => 1 << 20,
            'g' => 1 << 30,
            't' => 1 << 40,
            else => 1,
        };
        return @intFromFloat(@min(v * m, 1e18));
    }
    pub fn empty(q: *const Query) bool {
        return q.n == 0 and q.ext.len == 0 and q.text.len == 0 and !q.sized();
    }
    pub fn sized(q: *const Query) bool {
        return q.min != 0 or q.max != std.math.maxInt(u64);
    }
    pub fn name(q: *const Query, nm: []const u8, dir: bool) bool {
        for (q.words[0..q.n]) |w| {
            const wild = std.mem.indexOfAny(u8, w, "*?") != null;
            if (!(if (wild) glob(w, nm) else has(nm, w))) return false;
        }
        if (q.ext.len > 0) {
            const x = std.fs.path.extension(nm);
            if (dir or x.len < 2 or !std.ascii.eqlIgnoreCase(x[1..], q.ext)) return false;
        }
        return true;
    }
};

fn has(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > hay.len) return false;
    const c = std.ascii.toLower(needle[0]);
    for (hay[0 .. hay.len - needle.len + 1], 0..) |h, i| {
        if (std.ascii.toLower(h) == c and std.ascii.eqlIgnoreCase(hay[i..][0..needle.len], needle)) return true;
    }
    return false;
}
pub fn glob(p: []const u8, s: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (j < s.len) {
        if (i < p.len and p[i] == '*') {
            star = i;
            i += 1;
            mark = j;
        } else if (i < p.len and (p[i] == '?' or std.ascii.toLower(p[i]) == std.ascii.toLower(s[j]))) {
            i += 1;
            j += 1;
        } else if (star) |st| {
            i = st + 1;
            mark += 1;
            j = mark;
        } else return false;
    }
    while (i < p.len and p[i] == '*') i += 1;
    return i == p.len;
}

pub const max_results = 50_000;

/// Shared by the tab showing the results and the thread finding them.
pub const Search = struct {
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    text: []const u8,
    q: Query,
    dups: bool,
    hidden: bool,
    refs: std.atomic.Value(u8) = .init(2),
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    scanned: std.atomic.Value(u64) = .init(0),
    lock: std.Thread.Mutex = .{},
    found: std.ArrayList(Entry) = .empty,
    total: usize = 0,
    skip: std.StringHashMapUnmanaged(void) = .empty,
    last_wake: i64 = 0,

    pub fn drop(s: *Search) void {
        if (s.refs.fetchSub(1, .acq_rel) != 1) return;
        s.found.deinit(gpa);
        s.arena.deinit();
        gpa.destroy(s);
    }
    pub fn stop(s: *Search) void {
        s.cancel.store(true, .release);
        s.drop();
    }
    /// Moves what was found since the last call into `out`.
    pub fn take(s: *Search, out: *std.ArrayList(Entry)) bool {
        s.lock.lock();
        defer s.lock.unlock();
        if (s.found.items.len == 0) return false;
        out.appendSlice(gpa, s.found.items) catch return false;
        s.found.clearRetainingCapacity();
        return true;
    }
    fn emit(s: *Search, e: Entry) void {
        s.lock.lock();
        s.found.append(gpa, e) catch {};
        s.lock.unlock();
        s.total += 1;
        if (s.total >= max_results) s.cancel.store(true, .release);
        const now = std.time.milliTimestamp();
        if (now - s.last_wake > 60) {
            s.last_wake = now;
            wake();
        }
    }
};

pub fn search(root: []const u8, text: []const u8, dups: bool, hidden: bool) ?*Search {
    const s = gpa.create(Search) catch return null;
    s.* = .{ .arena = .init(gpa), .root = "", .text = "", .q = .{}, .dups = dups, .hidden = hidden };
    const a = s.arena.allocator();
    s.root = a.dupe(u8, root) catch return null;
    s.text = a.dupe(u8, text) catch return null;
    s.q = .parse(s.text);
    // Never wander into kernel folders or onto the network from a local search.
    const ms = fsx.mounts(a);
    const home = fsx.mountOf(ms, root);
    for (ms) |m| {
        const virtual = std.mem.eql(u8, m.fs, "proc") or std.mem.eql(u8, m.fs, "sysfs") or std.mem.startsWith(u8, m.fs, "cgroup") or std.mem.startsWith(u8, m.fs, "dev") or std.mem.eql(u8, m.fs, "autofs");
        if ((virtual or m.remote) and !(home != null and std.mem.eql(u8, home.?.path, m.path))) s.skip.put(a, m.path, {}) catch {};
    }
    if (!spawn(searchThread, .{s})) {
        s.drop();
        s.drop();
        return null;
    }
    return s;
}

const Cand = struct { path: []const u8, size: u64, ino: u64, dev: u64 };

fn searchThread(s: *Search) void {
    defer {
        s.done.store(true, .release);
        wake();
        s.drop();
    }
    var cands: std.ArrayList(Cand) = .empty;
    defer cands.deinit(gpa);
    var stack: std.ArrayList([]const u8) = .empty;
    defer {
        for (stack.items) |p| gpa.free(p);
        stack.deinit(gpa);
    }
    stack.append(gpa, fsx.dupe(s.root)) catch return;
    const buf = gpa.alignedAlloc(u8, .@"8", 64 << 10) catch return;
    defer gpa.free(buf);
    const a = s.arena.allocator();
    const need_stat = s.q.sized() or s.q.text.len > 0 or s.dups;
    while (stack.pop()) |dir| {
        defer gpa.free(dir);
        if (s.cancel.load(.monotonic)) return;
        if (s.skip.contains(dir)) continue;
        const fd = posix.open(dir, .{ .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = !std.mem.eql(u8, dir, s.root) }, 0) catch continue;
        defer posix.close(fd);
        var note: ?[]const u8 = null;
        while (true) {
            const rc = linux.getdents64(fd, buf.ptr, buf.len);
            if (linux.E.init(rc) != .SUCCESS or rc == 0) break;
            var o: usize = 0;
            while (o < rc) {
                const d: *align(1) linux.dirent64 = @ptrCast(&buf[o]);
                o += d.reclen;
                const nz: [*:0]const u8 = @ptrCast(&d.name);
                const name = std.mem.span(nz);
                if (name[0] == '.' and (!s.hidden or name.len == 1 or (name.len == 2 and name[1] == '.'))) continue;
                _ = s.scanned.fetchAdd(1, .monotonic);
                var is_dir = d.type == linux.DT.DIR;
                var is_reg = d.type == linux.DT.REG;
                const hit = !s.dups and s.q.name(name, is_dir);
                if ((need_stat and (hit or s.dups)) or d.type == linux.DT.UNKNOWN) {
                    var st: linux.Statx = undefined;
                    if (linux.E.init(linux.statx(fd, nz, linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT, linux.STATX_BASIC_STATS, &st)) != .SUCCESS) continue;
                    is_dir = linux.S.ISDIR(st.mode);
                    is_reg = linux.S.ISREG(st.mode);
                    if (s.dups) {
                        if (is_reg and st.size > 0) cands.append(gpa, .{ .path = fsx.join(a, dir, name), .size = st.size, .ino = st.ino, .dev = fsx.devOf(st) }) catch return;
                    } else if (hit and need_stat) {
                        if (is_dir) {
                            if (hit) stack.append(gpa, fsx.join(gpa, dir, name)) catch return;
                            continue;
                        }
                        if (st.size < s.q.min or st.size > s.q.max or !is_reg) continue;
                        if (s.q.text.len > 0 and !fileHas(fd, nz, s.q.text, &s.cancel)) continue;
                    }
                }
                if (hit) {
                    if (note == null) note = a.dupe(u8, dir) catch return;
                    s.emit(.{ .name = a.dupe(u8, name) catch return, .full = fsx.join(a, dir, name), .note = note.?, .key = fsx.sortKey(name), .dir = is_dir, .link = d.type == linux.DT.LNK });
                }
                if (is_dir) stack.append(gpa, fsx.join(gpa, dir, name)) catch return;
            }
        }
    }
    if (s.dups) findDups(s, cands.items);
}

fn fileHas(dirfd: i32, name: [*:0]const u8, needle: []const u8, cancel: *std.atomic.Value(bool)) bool {
    const fd = posix.openatZ(dirfd, name, .{ .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, 0) catch return false;
    defer posix.close(fd);
    var b: [64 << 10]u8 = undefined;
    var keep: usize = 0;
    var first = true;
    if (needle.len > 1024) return false;
    while (!cancel.load(.monotonic)) {
        const n = posix.read(fd, b[keep..]) catch return false;
        if (n == 0) return false;
        const all = b[0 .. keep + n];
        if (first and std.mem.indexOfScalar(u8, all[0..@min(all.len, 1024)], 0) != null) return false; // binary
        first = false;
        if (has(all, needle)) return true;
        keep = @min(needle.len - 1, all.len);
        std.mem.copyForwards(u8, b[0..keep], all[all.len - keep ..]);
    }
    return false;
}

const Hash = [32]u8;
fn hashFile(path: []const u8, limit: u64, cancel: *std.atomic.Value(bool)) ?Hash {
    const fd = posix.open(path, .{ .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, 0) catch return null;
    defer posix.close(fd);
    var h = std.crypto.hash.Blake3.init(.{});
    var b: [128 << 10]u8 = undefined;
    var left = limit;
    while (left > 0) {
        if (cancel.load(.monotonic)) return null;
        const n = posix.read(fd, b[0..@min(b.len, left)]) catch return null;
        if (n == 0) break;
        h.update(b[0..n]);
        left -= n;
    }
    var out: Hash = undefined;
    h.final(&out);
    return out;
}

/// Same size, then same first 16 KB, then same whole content.
fn findDups(s: *Search, c: []Cand) void {
    std.mem.sort(Cand, c, {}, struct {
        fn lt(_: void, x: Cand, y: Cand) bool {
            return x.size > y.size;
        }
    }.lt);
    const Item = struct { h: Hash, c: Cand };
    const byHash = struct {
        fn lt(_: void, x: Item, y: Item) bool {
            const o = std.mem.order(u8, &x.h, &y.h);
            return if (o == .eq) std.mem.lessThan(u8, x.c.path, y.c.path) else o == .lt;
        }
    }.lt;
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(gpa);
    var set: u32 = 0;
    const a = s.arena.allocator();
    var i: usize = 0;
    while (i < c.len) {
        var j = i + 1;
        while (j < c.len and c[j].size == c[i].size) j += 1;
        defer i = j;
        if (j - i < 2) continue;
        items.clearRetainingCapacity();
        for (c[i..j], i..) |x, k| {
            // Hard links are one file with two names, not wasted space.
            for (c[i..k]) |y| {
                if (x.ino == y.ino and x.dev == y.dev) break;
            } else if (hashFile(x.path, 16 << 10, &s.cancel)) |h| items.append(gpa, .{ .h = h, .c = x }) catch return;
        }
        if (s.cancel.load(.monotonic)) return;
        std.mem.sort(Item, items.items, {}, byHash);
        if (c[i].size > 16 << 10) {
            var n: usize = 0;
            for (items.items, 0..) |x, k| {
                const same = (k > 0 and std.mem.eql(u8, &x.h, &items.items[k - 1].h)) or (k + 1 < items.items.len and std.mem.eql(u8, &x.h, &items.items[k + 1].h));
                if (!same) continue;
                items.items[n].c = x.c;
                n += 1;
            }
            items.shrinkRetainingCapacity(n);
            n = 0;
            for (items.items) |x| {
                const h = hashFile(x.c.path, std.math.maxInt(u64), &s.cancel) orelse continue;
                items.items[n] = .{ .h = h, .c = x.c };
                n += 1;
            }
            items.shrinkRetainingCapacity(n);
            std.mem.sort(Item, items.items, {}, byHash);
        }
        var k: usize = 0;
        while (k < items.items.len) {
            var m = k + 1;
            while (m < items.items.len and std.mem.eql(u8, &items.items[m].h, &items.items[k].h)) m += 1;
            defer k = m;
            if (m - k < 2) continue;
            set += 1;
            for (items.items[k..m]) |x| {
                s.emit(.{ .name = fsx.base(x.c.path), .full = x.c.path, .size = x.c.size, .key = set, .note = std.fmt.allocPrint(a, "Set {d}: {s}", .{ set, fsx.parent(x.c.path) }) catch return });
            }
        }
    }
}

// ---------------------------------------------------------------- folder sizes

/// What was counted for one path. A partial result is that path's count so far
/// and replaces the partial one before it; the full result comes once, at the end.
pub const Sized = struct {
    id: u32,
    path: []u8,
    bytes: u64 = 0,
    files: u64 = 0,
    dirs: u64 = 0,
    /// Folders and files that couldn't be read, so they are missing above.
    lost_dirs: u64 = 0,
    lost_files: u64 = 0,
    partial: bool = false,
    last: bool = false,
};
var sizes: std.ArrayList(Sized) = .empty;

/// The sizes in a list and the Properties window count independently.
pub const Counter = enum { list, props };
var size_gen: [2]std.atomic.Value(u32) = .{ .init(0), .init(0) };
const live_ms = 200;

/// Measures each path; a new call replaces the previous one of the same kind.
/// Properties also gets partial results. False when it couldn't start.
pub fn measure(kind: Counter, id: u32, paths: []const []const u8) bool {
    const l = gpa.alloc([]u8, paths.len) catch return false;
    for (paths, 0..) |p, i| l[i] = fsx.dupe(p);
    size_gen[@intFromEnum(kind)].store(id, .release);
    if (spawn(sizeThread, .{ kind, id, l })) return true;
    for (l) |p| gpa.free(p);
    gpa.free(l);
    return false;
}
pub fn stopMeasure(kind: Counter) void {
    size_gen[@intFromEnum(kind)].store(0, .release);
}
fn sizeThread(kind: Counter, id: u32, l: [][]u8) void {
    defer gpa.free(l);
    var n: Count = .{ .gen = &size_gen[@intFromEnum(kind)], .live = kind == .props, .r = undefined, .shown = coarse() };
    for (l, 0..) |p, i| {
        n.r = .{ .id = id, .path = p, .last = i + 1 == l.len };
        if (!n.stopped()) n.tree(p);
        if (n.stopped()) {
            gpa.free(p);
            continue;
        }
        putSize(n.r);
    }
}
fn putSize(r: Sized) void {
    mu.lock();
    defer wake();
    defer mu.unlock();
    // Only the newest partial result matters, so the list can't pile up.
    if (sizes.items.len > 0) {
        const e = &sizes.items[sizes.items.len - 1];
        if (e.partial and e.id == r.id) {
            e.* = r;
            return;
        }
    }
    sizes.append(gpa, r) catch if (!r.partial) gpa.free(r.path);
}

/// Milliseconds from the kernel's cheap clock, good to a few of them.
fn coarse() i64 {
    const t = posix.clock_gettime(.MONOTONIC_COARSE) catch return 0;
    return @as(i64, t.sec) * 1000 + @divTrunc(t.nsec, 1_000_000);
}
const Count = struct {
    gen: *std.atomic.Value(u32),
    live: bool,
    r: Sized,
    shown: i64,

    fn stopped(n: *const Count) bool {
        return n.gen.load(.acquire) != n.r.id;
    }
    /// Shows the count so far, a few times a second.
    fn tick(n: *Count) void {
        if (!n.live) return;
        const now = coarse();
        if (now - n.shown < live_ms) return;
        n.shown = now;
        var p = n.r;
        p.path = &.{};
        p.partial = true;
        p.last = false;
        putSize(p);
    }
    fn tree(n: *Count, root: []const u8) void {
        const r = &n.r;
        const st = fsx.lstat(root) orelse {
            r.lost_files += 1;
            return;
        };
        if (!fsx.isDirSt(st)) {
            r.bytes = st.size;
            r.files = 1;
            return;
        }
        const dev = fsx.devOf(st);
        var stack: std.ArrayList([]u8) = .empty;
        defer {
            for (stack.items) |p| gpa.free(p);
            stack.deinit(gpa);
        }
        const buf = gpa.alignedAlloc(u8, .@"8", 64 << 10) catch {
            r.lost_dirs += 1;
            return;
        };
        defer gpa.free(buf);
        stack.append(gpa, fsx.dupe(root)) catch return;
        while (stack.pop()) |dir| {
            defer gpa.free(dir);
            if (n.stopped()) return;
            n.tick();
            const fd = posix.open(dir, .{ .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true }, 0) catch |e| {
                // Deleted since it was listed: nothing is missing.
                if (e != error.FileNotFound) r.lost_dirs += 1;
                continue;
            };
            defer posix.close(fd);
            while (true) {
                const rc = linux.getdents64(fd, buf.ptr, buf.len);
                const err = linux.E.init(rc);
                if (err != .SUCCESS and err != .NOENT) r.lost_dirs += 1;
                if (err != .SUCCESS or rc == 0) break;
                var o: usize = 0;
                while (o < rc) {
                    const d: *align(1) linux.dirent64 = @ptrCast(&buf[o]);
                    o += d.reclen;
                    const nz: [*:0]const u8 = @ptrCast(&d.name);
                    const name = std.mem.span(nz);
                    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                    // For every name, because one can take a second on a struggling drive.
                    if (n.stopped()) return;
                    n.tick();
                    var s: linux.Statx = undefined;
                    switch (linux.E.init(linux.statx(fd, nz, linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT, linux.STATX_BASIC_STATS, &s))) {
                        .SUCCESS => {},
                        .NOENT => continue,
                        else => {
                            if (d.type == linux.DT.DIR) r.lost_dirs += 1 else r.lost_files += 1;
                            continue;
                        },
                    }
                    if (fsx.isDirSt(s)) {
                        if (fsx.devOf(s) != dev) continue; // another drive's space
                        r.dirs += 1;
                        stack.append(gpa, fsx.join(gpa, dir, name)) catch {
                            r.lost_dirs += 1;
                        };
                    } else {
                        r.files += 1;
                        r.bytes += s.size;
                    }
                }
            }
        }
    }
};
pub fn takeSize() ?Sized {
    mu.lock();
    defer mu.unlock();
    return if (sizes.items.len > 0) sizes.orderedRemove(0) else null;
}

// ---------------------------------------------------------------- drives

pub const Drives = struct {
    arena: std.heap.ArenaAllocator,
    mounts: []fsx.Mount = &.{},
    list: []fsx.Drive = &.{},
};
var drives_new: ?*Drives = null;
var drives_busy = std.atomic.Value(bool).init(false);
var drives_again = std.atomic.Value(bool).init(false);

pub fn refreshDrives() void {
    if (drives_busy.swap(true, .acq_rel)) {
        drives_again.store(true, .release);
        return;
    }
    if (!spawn(drivesThread, .{})) drives_busy.store(false, .release);
}
fn drivesThread() void {
    while (true) {
        drives_again.store(false, .release);
        const d = gpa.create(Drives) catch break;
        d.* = .{ .arena = .init(gpa) };
        const a = d.arena.allocator();
        d.mounts = fsx.mounts(a);
        d.list = fsx.drives(a, d.mounts);
        mu.lock();
        if (drives_new) |o| {
            o.arena.deinit();
            gpa.destroy(o);
        }
        drives_new = d;
        mu.unlock();
        wake();
        if (!drives_again.load(.acquire)) break;
    }
    drives_busy.store(false, .release);
}
pub fn takeDrives() ?*Drives {
    mu.lock();
    defer mu.unlock();
    defer drives_new = null;
    return drives_new;
}

// ---------------------------------------------------------------- tests

test "query and wildcards" {
    const t = std.testing;
    const q = Query.parse("cat ext:.jpg >10kb <2mb");
    try t.expect(q.name("My Cat.JPG", false));
    try t.expect(!q.name("My Cat.png", false));
    try t.expectEqual(10 << 10, q.min);
    try t.expectEqual(2 << 20, q.max);
    try t.expectEqualStrings("hello big world", Query.parse("ext:c text:hello big world").text);
    try t.expect(glob("*.tar.*", "a.TAR.gz"));
    try t.expect(!glob("a?c", "ac"));
    try t.expect(glob("*", ""));
}
test "search by name, text and duplicates" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.makePath("a/b");
    const big: [40 << 10]u8 = @splat('z');
    var big2 = big;
    big2[39 << 10] = 'y';
    try tmp.dir.writeFile(.{ .sub_path = "a/one.txt", .data = "find the Needle here" });
    try tmp.dir.writeFile(.{ .sub_path = "a/b/two.txt", .data = &big });
    try tmp.dir.writeFile(.{ .sub_path = "a/three.bin", .data = &big });
    try tmp.dir.writeFile(.{ .sub_path = "a/b/almost.bin", .data = &big2 });
    try std.posix.linkat(tmp.dir.fd, "a/three.bin", tmp.dir.fd, "a/hard.bin", 0);
    const root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root);
    for ([_]struct { []const u8, bool, usize }{ .{ "txt", false, 2 }, .{ "text:needle", false, 1 }, .{ ">30kb", false, 4 }, .{ "", true, 2 }, .{ "b", false, 4 } }) |c| {
        const s = search(root, c[0], c[1], false).?;
        while (!s.done.load(.acquire)) std.Thread.sleep(std.time.ns_per_ms);
        var out: std.ArrayList(Entry) = .empty;
        defer out.deinit(gpa);
        _ = s.take(&out);
        try std.testing.expectEqual(c[2], out.items.len);
        s.stop();
    }
}
test "folder sizes: live, complete, stoppable" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath("a/deep/er");
    try tmp.dir.makePath("empty");
    for (0..300) |i| {
        var b: [32]u8 = undefined;
        try tmp.dir.writeFile(.{ .sub_path = try std.fmt.bufPrint(&b, "a/deep/{d}", .{i}), .data = "12345" });
    }
    try tmp.dir.writeFile(.{ .sub_path = "one", .data = "123" });
    const root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root);
    var paths: [4][]const u8 = undefined;
    for (&paths, [_][]const u8{ "a", "empty", "one", "gone" }) |*p, n| p.* = fsx.join(gpa, root, n);
    defer for (paths) |p| gpa.free(p);

    try t.expect(measure(.props, 7, &paths));
    try t.expect(measure(.list, 8, paths[0..1])); // neither replaces the other
    var got: [2]Sized = .{ .{ .id = 7, .path = &.{} }, .{ .id = 8, .path = &.{} } };
    const end = std.time.milliTimestamp() + 10_000;
    while (!got[0].last or !got[1].last) {
        try t.expect(std.time.milliTimestamp() < end);
        const r = takeSize() orelse {
            std.Thread.sleep(std.time.ns_per_ms);
            continue;
        };
        defer gpa.free(r.path);
        if (r.partial) continue;
        const g = &got[r.id - 7];
        g.bytes += r.bytes;
        g.files += r.files;
        g.dirs += r.dirs;
        g.lost_files += r.lost_files;
        g.last = r.last;
    }
    try t.expectEqual(1503, got[0].bytes);
    try t.expectEqual(301, got[0].files);
    try t.expectEqual(2, got[0].dirs);
    try t.expectEqual(1, got[0].lost_files);
    try t.expectEqual(1500, got[1].bytes);

    // A partial result replaces the one before it and gives way to the full one.
    putSize(.{ .id = 9, .path = &.{}, .files = 1, .partial = true });
    putSize(.{ .id = 9, .path = &.{}, .files = 2, .partial = true });
    putSize(.{ .id = 9, .path = &.{}, .files = 3, .last = true });
    try t.expectEqual(3, takeSize().?.files);
    try t.expect(takeSize() == null);

    // A stopped count ends without a result.
    var gen: std.atomic.Value(u32) = .init(0);
    var n: Count = .{ .gen = &gen, .live = false, .r = .{ .id = 5, .path = &.{} }, .shown = 0 };
    n.tree(paths[0]);
    try t.expectEqual(0, n.r.files);
}
