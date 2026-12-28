//! Reading folders, sorting, file types, drives and small path helpers.
const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const gfx = @import("gfx.zig");
pub const gpa = std.heap.smp_allocator;

pub const Tm = extern struct { sec: c_int, min: c_int, hour: c_int, mday: c_int, mon: c_int, year: c_int, wday: c_int, yday: c_int, isdst: c_int, gmtoff: c_long, zone: ?[*:0]const u8 };
extern fn localtime_r(t: *const i64, tm: *Tm) ?*Tm;
pub fn localtime(t: i64) Tm {
    var tm: Tm = std.mem.zeroes(Tm);
    _ = localtime_r(&t, &tm);
    return tm;
}

pub fn join(a: std.mem.Allocator, dir: []const u8, name: []const u8) []u8 {
    const sep = if (std.mem.endsWith(u8, dir, "/")) "" else "/";
    return std.mem.concat(a, u8, &.{ dir, sep, name }) catch @panic("oom");
}
pub fn dupe(s: []const u8) []u8 {
    return gpa.dupe(u8, s) catch @panic("oom");
}
pub const base = std.fs.path.basename;
pub fn parent(p: []const u8) []const u8 {
    return std.fs.path.dirname(p) orelse "/";
}
pub fn under(path: []const u8, dir: []const u8) bool {
    if (std.mem.eql(u8, dir, "/")) return true;
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
}

pub fn lstat(path: []const u8) ?linux.Statx {
    return statFlags(path, linux.AT.SYMLINK_NOFOLLOW);
}
pub fn stat(path: []const u8) ?linux.Statx {
    return statFlags(path, 0);
}
fn statFlags(path: []const u8, fl: u32) ?linux.Statx {
    const z = posix.toPosixPath(path) catch return null;
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, &z, fl | linux.AT.NO_AUTOMOUNT, linux.STATX_BASIC_STATS, &st);
    return if (linux.E.init(rc) == .SUCCESS) st else null;
}
pub fn isDirSt(st: linux.Statx) bool {
    return linux.S.ISDIR(st.mode);
}
pub fn isDir(path: []const u8) bool {
    return isDirSt(stat(path) orelse return false);
}
pub fn devOf(st: linux.Statx) u64 {
    return (@as(u64, st.dev_major) << 32) | st.dev_minor;
}

// ---------------------------------------------------------------- entries

pub const Entry = struct {
    name: []const u8,
    /// Set when the entry does not live directly in the tab's folder
    /// (search results, trash).
    full: ?[]const u8 = null,
    /// Trash: where it came from. Search: the folder it is in.
    note: []const u8 = "",
    key: u64 = 0,
    size: u64 = 0,
    mtime: i64 = 0,
    mode: u16 = 0,
    dir: bool = false,
    link: bool = false,
    broken: bool = false,
    stated: bool = false,
    selected: bool = false,
    /// Folder size was calculated and is in `size`.
    sized: bool = false,

    pub fn ext(e: *const Entry) []const u8 {
        if (e.dir) return "";
        const x = std.fs.path.extension(e.name);
        return if (x.len > 1) x[1..] else "";
    }
};

/// First bytes, lower-cased, up to the first digit: settles most comparisons
/// with one integer compare. Digits need the full natural comparison.
pub fn sortKey(name: []const u8) u64 {
    var b: [8]u8 = @splat(0);
    for (name[0..@min(8, name.len)], 0..) |c, i| {
        if (std.ascii.isDigit(c)) {
            b[i] = '0';
            break;
        }
        b[i] = std.ascii.toLower(c);
    }
    return std.mem.readInt(u64, &b, .big);
}

/// "file2" before "file10", ignoring case.
pub fn natural(a: []const u8, b: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[j])) {
            while (i < a.len and a[i] == '0') i += 1;
            while (j < b.len and b[j] == '0') j += 1;
            const si = i;
            const sj = j;
            while (i < a.len and std.ascii.isDigit(a[i])) i += 1;
            while (j < b.len and std.ascii.isDigit(b[j])) j += 1;
            const o = std.math.order(i - si, j - sj);
            if (o != .eq) return o;
            const m = std.mem.order(u8, a[si..i], b[sj..j]);
            if (m != .eq) return m;
            continue;
        }
        const x = std.ascii.toLower(a[i]);
        const y = std.ascii.toLower(b[j]);
        if (x != y) return std.math.order(x, y);
        i += 1;
        j += 1;
    }
    const left = std.math.order(a.len - i, b.len - j);
    return if (left != .eq) left else std.mem.order(u8, a, b);
}

pub const Sort = enum { name, size, kind, date };
pub const Group = enum { none, kind, date };
pub const Order = struct {
    by: Sort = .name,
    desc: bool = false,
    group: Group = .none,
    now: i64 = 0,

    pub fn less(o: Order, a: *const Entry, b: *const Entry) bool {
        if (o.group != .none) {
            const x = groupOf(a, o);
            const y = groupOf(b, o);
            if (x != y) return x < y;
        }
        if (a.dir != b.dir) return a.dir;
        const r: std.math.Order = switch (o.by) {
            .name => .eq,
            .size => std.math.order(a.size, b.size),
            .date => std.math.order(a.mtime, b.mtime),
            .kind => std.ascii.orderIgnoreCase(a.ext(), b.ext()),
        };
        if (r != .eq) return (r == .lt) != o.desc;
        const n = if (a.key != b.key) std.math.order(a.key, b.key) else natural(a.name, b.name);
        if (n == .eq) return false;
        return (n == .lt) != (o.desc and o.by == .name);
    }
};

pub const group_date = [_][]const u8{ "Today", "Yesterday", "Earlier this week", "Earlier this month", "Earlier this year", "Older" };
pub fn groupOf(e: *const Entry, o: Order) u8 {
    if (o.group == .kind) return if (e.dir) 0 else 1 + @as(u8, @intFromEnum(category(e.name)));
    const midnight = blk: {
        const t = localtime(o.now);
        break :blk o.now - t.hour * 3600 - t.min * 60 - t.sec;
    };
    if (e.mtime >= midnight) return 0;
    const days = @divFloor(midnight - e.mtime, 86400) + 1;
    return if (days <= 1) 1 else if (days < 7) 2 else if (days < 31) 3 else if (days < 365) 4 else 5;
}
pub fn groupName(e: *const Entry, o: Order) []const u8 {
    const g = groupOf(e, o);
    if (o.group == .date) return group_date[g];
    if (g == 0) return "Folders";
    return catInfo(@enumFromInt(g - 1)).name;
}

/// Reads a folder. Only names and kinds are fetched; sizes and dates are
/// filled in later, when a row is drawn or a sort needs them.
pub fn list(a: std.mem.Allocator, path: []const u8, hidden: bool, out: *std.ArrayList(Entry)) !void {
    const fd = try posix.open(path, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    defer posix.close(fd);
    const buf = try gpa.alignedAlloc(u8, .@"8", 256 * 1024);
    defer gpa.free(buf);
    while (true) {
        const rc = linux.getdents64(fd, buf.ptr, buf.len);
        switch (linux.E.init(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => |e| return posix.unexpectedErrno(e),
        }
        if (rc == 0) break;
        var o: usize = 0;
        while (o < rc) {
            const d: *align(1) linux.dirent64 = @ptrCast(&buf[o]);
            o += d.reclen;
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&d.name)));
            if (name[0] == '.' and (!hidden or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, ".."))) continue;
            var e: Entry = .{ .name = try a.dupe(u8, name), .key = sortKey(name), .dir = d.type == linux.DT.DIR, .link = d.type == linux.DT.LNK };
            if (d.type == linux.DT.LNK or d.type == linux.DT.UNKNOWN) fillAt(fd, &e);
            try out.append(gpa, e);
        }
    }
}

fn fillAt(dirfd: i32, e: *Entry) void {
    e.stated = true;
    const z = posix.toPosixPath(e.full orelse e.name) catch return;
    var st: linux.Statx = undefined;
    const mask = linux.STATX_TYPE | linux.STATX_MODE | linux.STATX_SIZE | linux.STATX_MTIME;
    if (linux.E.init(linux.statx(dirfd, &z, linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT, mask, &st)) != .SUCCESS) return;
    e.link = linux.S.ISLNK(st.mode);
    if (e.link) {
        var t: linux.Statx = undefined;
        if (linux.E.init(linux.statx(dirfd, &z, linux.AT.NO_AUTOMOUNT, mask, &t)) == .SUCCESS) st = t else e.broken = true;
    }
    e.dir = linux.S.ISDIR(st.mode);
    e.mode = st.mode;
    if (!e.sized) e.size = if (e.dir) 0 else st.size;
    e.mtime = st.mtime.sec;
}
pub fn fill(dir: []const u8, e: *Entry) void {
    if (e.stated) return;
    var b: [posix.PATH_MAX]u8 = undefined;
    if (e.full == null) {
        const p = std.fmt.bufPrint(&b, "{s}/{s}", .{ dir, e.name }) catch return;
        const keep = e.name;
        e.full = p;
        fillAt(linux.AT.FDCWD, e);
        e.full = null;
        e.name = keep;
    } else fillAt(linux.AT.FDCWD, e);
}
pub fn fillAll(dir: []const u8, es: []Entry) void {
    const fd = posix.open(dir, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch linux.AT.FDCWD;
    defer if (fd >= 0) posix.close(fd);
    for (es) |*e| if (!e.stated) fillAt(fd, e);
}

// ---------------------------------------------------------------- file types

pub const Cat = enum(u8) { picture, video, music, document, archive, code, app, other };
const CatInfo = struct { name: []const u8, one: []const u8, icon: gfx.Icon, col: u32, ext: []const u8 };
pub fn catInfo(c: Cat) CatInfo {
    return switch (c) {
        .picture => .{ .name = "Pictures", .one = "picture", .icon = .picture, .col = 0x4fa3c7, .ext = " png jpg jpeg gif bmp webp svg ico tif tiff heic avif psd kra xcf raw cr2 nef arw dng jxl tga exr hdr " },
        .video => .{ .name = "Videos", .one = "video", .icon = .video, .col = 0xb876c9, .ext = " mp4 mkv webm avi mov m4v wmv flv mpg mpeg ogv 3gp mts m2ts " },
        .music => .{ .name = "Music", .one = "audio", .icon = .music, .col = 0xd9738a, .ext = " mp3 flac ogg opus wav m4a aac wma mid midi aiff ape " },
        .document => .{ .name = "Documents", .one = "document", .icon = .document, .col = 0x7d9ad6, .ext = " pdf txt md doc docx odt rtf xls xlsx ods csv ppt pptx odp epub log tex " },
        .archive => .{ .name = "Archives", .one = "archive", .icon = .archive, .col = 0xc79a5b, .ext = " zip tar gz tgz xz bz2 zst 7z rar iso img deb rpm txz tbz2 tzst unitypackage " },
        .code => .{ .name = "Code", .one = "source", .icon = .code, .col = 0x6bb58a, .ext = " zig c h cpp hpp cs rs go py js ts tsx jsx java kt rb php lua sh bash html css json toml yaml yml xml ini conf cfg sql asm s zon patch diff cmake shader hlsl glsl " },
        .app => .{ .name = "Programs", .one = "program", .icon = .app, .col = 0x9aa3b2, .ext = " appimage desktop exe msi run so bin flatpakref jar apk vrm blend fbx " },
        .other => .{ .name = "Other files", .one = "file", .icon = .document, .col = 0x8d95a3, .ext = "" },
    };
}
pub fn category(name: []const u8) Cat {
    const x = std.fs.path.extension(name);
    if (x.len < 2 or x.len > 14) return .other;
    var b: [16]u8 = undefined;
    b[0] = ' ';
    _ = std.ascii.lowerString(b[1..], x[1..]);
    b[x.len] = ' ';
    inline for (std.meta.fields(Cat)) |f| {
        const c: Cat = @enumFromInt(f.value);
        if (std.mem.indexOf(u8, comptime catInfo(c).ext, b[0 .. x.len + 1]) != null) return c;
    }
    return .other;
}
pub fn typeName(e: *const Entry, b: []u8) []const u8 {
    if (e.broken) return "Broken link";
    if (e.dir) return if (e.link) "Link to folder" else "Folder";
    const x = e.ext();
    if (x.len == 0 or x.len > 12) return if (e.mode & 0o111 != 0) "Program" else "File";
    var u: [12]u8 = undefined;
    return std.fmt.bufPrint(b, "{s} {s}", .{ std.ascii.upperString(&u, x), catInfo(category(e.name)).one }) catch "File";
}

pub fn human(n: u64, b: []u8) []const u8 {
    const units = [_][]const u8{ "KB", "MB", "GB", "TB", "PB" };
    if (n < 1024) return std.fmt.bufPrint(b, "{d} B", .{n}) catch "";
    var v = @as(f64, @floatFromInt(n)) / 1024;
    var i: usize = 0;
    while (v >= 999.5 and i + 1 < units.len) : (i += 1) v /= 1024;
    return (if (v < 9.95) std.fmt.bufPrint(b, "{d:.1} {s}", .{ v, units[i] }) else std.fmt.bufPrint(b, "{d:.0} {s}", .{ v, units[i] })) catch "";
}
pub fn date(t: i64, b: []u8) []const u8 {
    if (t == 0) return "";
    const m = localtime(t);
    return std.fmt.bufPrint(b, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ @as(u32, @intCast(@max(0, m.year + 1900))), @as(u8, @intCast(m.mon + 1)), @as(u8, @intCast(m.mday)), @as(u8, @intCast(m.hour)), @as(u8, @intCast(m.min)) }) catch "";
}

pub fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    return std.ascii.indexOfIgnoreCase(hay, needle) != null;
}

// ---------------------------------------------------------------- URIs

pub fn uriEncode(a: std.mem.Allocator, out: *std.ArrayList(u8), path: []const u8) void {
    for (path) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "/-_.~", c) != null) {
            out.append(a, c) catch @panic("oom");
        } else out.print(a, "%{X:0>2}", .{c}) catch @panic("oom");
    }
}
pub fn uriDecode(a: std.mem.Allocator, s: []const u8) []u8 {
    const b = a.dupe(u8, s) catch @panic("oom");
    return std.Uri.percentDecodeInPlace(b);
}
/// file:// lines from a clipboard or a drop, as plain paths.
pub fn parseUris(a: std.mem.Allocator, data: []const u8) [][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, data, "\r\n\x00");
    while (it.next()) |l| {
        if (!std.mem.startsWith(u8, l, "file://")) continue;
        const rest = l[7..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse continue;
        const p = uriDecode(a, rest[slash..]);
        const t = std.mem.trimRight(u8, p, "/");
        out.append(a, if (t.len == 0) "/" else t) catch @panic("oom");
    }
    return out.items;
}

// ---------------------------------------------------------------- drives

pub const Mount = struct { dev: []const u8, path: []const u8, fs: []const u8, remote: bool, read_only: bool = false };

fn unescape(a: std.mem.Allocator, s: []const u8) []const u8 {
    const b = a.alloc(u8, s.len) catch @panic("oom");
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) : (n += 1) {
        if (s[i] == '\\' and i + 3 < s.len) {
            b[n] = std.fmt.parseInt(u8, s[i + 1 ..][0..3], 8) catch '?';
            i += 4;
        } else {
            b[n] = s[i];
            i += 1;
        }
    }
    return b[0..n];
}

/// Everything mounted, from the kernel's own table. Never touches the drives.
pub fn mounts(a: std.mem.Allocator) []Mount {
    var out: std.ArrayList(Mount) = .empty;
    const data = std.fs.cwd().readFileAlloc(a, "/proc/self/mountinfo", 4 << 20) catch return &.{};
    var it = std.mem.tokenizeScalar(u8, data, '\n');
    while (it.next()) |l| {
        const dash = std.mem.indexOf(u8, l, " - ") orelse continue;
        var left = std.mem.tokenizeScalar(u8, l[0..dash], ' ');
        for (0..4) |_| _ = left.next();
        const path = unescape(a, left.next() orelse continue);
        const mopts = left.next() orelse "";
        var right = std.mem.tokenizeScalar(u8, l[dash + 3 ..], ' ');
        const fs = right.next() orelse continue;
        const dev = unescape(a, right.next() orelse "");
        const remote = std.mem.startsWith(u8, fs, "nfs") or std.mem.startsWith(u8, fs, "cifs") or std.mem.startsWith(u8, fs, "smb") or
            std.mem.startsWith(u8, fs, "9p") or std.mem.startsWith(u8, fs, "ceph") or std.mem.startsWith(u8, fs, "autofs") or
            (std.mem.startsWith(u8, fs, "fuse") and !std.mem.eql(u8, fs, "fuseblk"));
        out.append(a, .{ .dev = dev, .path = path, .fs = fs, .remote = remote, .read_only = std.mem.eql(u8, mopts, "ro") or std.mem.startsWith(u8, mopts, "ro,") }) catch @panic("oom");
    }
    return out.items;
}
/// Longest mount point containing `path`, decided by text only, so a dead
/// network share can not block the caller.
pub fn mountOf(ms: []const Mount, path: []const u8) ?Mount {
    var best: ?Mount = null;
    for (ms) |m| {
        if (under(path, m.path) and (best == null or m.path.len >= best.?.path.len)) best = m;
    }
    return best;
}

pub const Drive = struct {
    label: []const u8,
    dev: []const u8 = "", // /dev/sdb1
    path: []const u8 = "", // empty when not mounted
    removable: bool = false,
    remote: bool = false,
    phone: bool = false,
    ntfs: bool = false,
    fs: []const u8 = "",
    model: []const u8 = "",
    read_only: bool = false,
    total: u64 = 0,
    free: u64 = 0,
};

fn sys(a: std.mem.Allocator, comptime f: []const u8, args: anytype) []const u8 {
    const p = std.fmt.allocPrint(a, f, args) catch return "";
    return std.mem.trim(u8, std.fs.cwd().readFileAlloc(a, p, 4096) catch return "", " \n");
}

/// What udev already knows about a partition. Reading this never spins up
/// or touches the device.
fn udev(a: std.mem.Allocator, majmin: []const u8, key: []const u8) []const u8 {
    const data = sys(a, "/run/udev/data/b{s}", .{majmin});
    var it = std.mem.tokenizeScalar(u8, data, '\n');
    while (it.next()) |l| {
        if (!std.mem.startsWith(u8, l, "E:")) continue;
        const eq = std.mem.indexOfScalar(u8, l, '=') orelse continue;
        if (std.mem.eql(u8, l[2..eq], key)) return l[eq + 1 ..];
    }
    return "";
}
fn unhex(a: std.mem.Allocator, s: []const u8) []const u8 {
    // udev writes spaces as \x20
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (i + 3 < s.len and s[i] == '\\' and s[i + 1] == 'x') {
            out.append(a, std.fmt.parseInt(u8, s[i + 2 ..][0..2], 16) catch '?') catch {};
            i += 4;
        } else {
            out.append(a, s[i]) catch {};
            i += 1;
        }
    }
    return out.items;
}

/// Product name the kernel read when the drive was plugged in. Encrypted and
/// LVM volumes are followed down to the disk they sit on.
fn modelOf(a: std.mem.Allocator, dev: []const u8) []const u8 {
    const real = std.fs.cwd().realpathAlloc(a, dev) catch return "";
    var name: []const u8 = base(real);
    for (0..4) |_| {
        const p = std.fs.cwd().realpathAlloc(a, std.fmt.allocPrint(a, "/sys/class/block/{s}", .{name}) catch return "") catch return "";
        const disk = if (sys(a, "{s}/partition", .{p}).len > 0) parent(p) else p;
        const m = sys(a, "{s}/device/model", .{disk});
        if (m.len > 0) return m;
        var d = std.fs.cwd().openDir(join(a, p, "slaves"), .{ .iterate = true }) catch return "";
        defer d.close();
        var it = d.iterate();
        const e = (it.next() catch null) orelse return "";
        name = a.dupe(u8, e.name) catch return "";
    }
    return "";
}

extern fn statvfs(path: [*:0]const u8, buf: *Statvfs) c_int;
const Statvfs = extern struct { bsize: c_ulong, frsize: c_ulong, blocks: u64, bfree: u64, bavail: u64, files: u64, ffree: u64, favail: u64, fsid: c_ulong, flag: c_ulong, namemax: c_ulong, type: c_uint, spare: [5]c_int };
pub fn space(path: []const u8) ?struct { total: u64, free: u64 } {
    const z = posix.toPosixPath(path) catch return null;
    var s: Statvfs = undefined;
    if (statvfs(&z, &s) != 0) return null;
    return .{ .total = s.blocks * s.frsize, .free = s.bavail * s.frsize };
}

/// How to keep the memory between a copy and the drive small, see ops.Flow.
pub const Pace = enum { free, ranges, whole };
/// USB drives and memory cards are paced. On those handled by a helper program
/// (ntfs-3g) only the whole drive can be told to write. `drive` is false for
/// network folders and the like, which can't be told at all.
pub fn paceOf(a: std.mem.Allocator, path: []const u8) struct { pace: Pace = .free, drive: bool = false } {
    const real = std.fs.cwd().realpathAlloc(a, path) catch return .{};
    const m = mountOf(mounts(a), real) orelse return .{};
    if (m.remote or !std.mem.startsWith(u8, m.dev, "/dev/")) return .{};
    const dev = std.fs.cwd().realpathAlloc(a, m.dev) catch return .{};
    if (!pluggable(a, base(dev), 0)) return .{ .drive = true };
    return .{ .pace = if (std.mem.startsWith(u8, m.fs, "fuse")) .whole else .ranges, .drive = true };
}
fn pluggable(a: std.mem.Allocator, dev: []const u8, depth: u8) bool {
    const link = std.fmt.allocPrint(a, "/sys/class/block/{s}", .{dev}) catch return false;
    const real = std.fs.cwd().realpathAlloc(a, link) catch return false;
    if (std.mem.indexOf(u8, real, "/usb") != null) return true;
    // A partition's parent directory is its disk.
    for ([_][]const u8{ real, parent(real) }) |d| {
        if (std.mem.eql(u8, sysLine(a, d, "removable"), "1") or std.mem.eql(u8, sysLine(a, d, "device/type"), "SD")) return true;
    }
    // An encrypted drive sits on top of the real one.
    if (depth > 3) return false;
    var d = std.fs.cwd().openDir(join(a, real, "slaves"), .{ .iterate = true }) catch return false;
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |e| if (pluggable(a, e.name, depth + 1)) return true;
    return false;
}
fn sysLine(a: std.mem.Allocator, dir: []const u8, name: []const u8) []const u8 {
    return std.mem.trim(u8, std.fs.cwd().readFileAlloc(a, join(a, dir, name), 256) catch "", " \n");
}

/// Zig OS has no udisks. Its own helper, zmount, opens and ejects drives there.
pub fn usesZmount() bool {
    return !have("udisksctl") and have("zmount");
}
/// The disk a partition is on: sdb1 -> sdb. A whole disk is its own.
fn diskName(a: std.mem.Allocator, dev: []const u8) []const u8 {
    const real = std.fs.cwd().realpathAlloc(a, std.fmt.allocPrint(a, "/sys/class/block/{s}", .{dev}) catch return dev) catch return dev;
    return base(if (sys(a, "{s}/partition", .{real}).len > 0) parent(real) else real);
}
/// Whether another partition on the same disk as `dev` (/dev/sdb1) is mounted.
pub fn othersMounted(a: std.mem.Allocator, dev: []const u8) bool {
    const disk = diskName(a, base(dev));
    for (mounts(a)) |m| {
        if (!std.mem.startsWith(u8, m.dev, "/dev/") or std.mem.eql(u8, m.dev, dev)) continue;
        if (std.mem.eql(u8, diskName(a, base(m.dev)), disk)) return true;
    }
    return false;
}
/// The disks a live Zig OS runs from, the same ones zmount leaves alone:
/// those mounted for the system, and those a loop device reads from.
fn liveDisks(a: std.mem.Allocator, ms: []const Mount) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (ms) |m| if (std.mem.startsWith(u8, m.dev, "/dev/") and isLivePath(m.path)) out.append(a, diskName(a, base(m.dev))) catch {};
    var d = std.fs.cwd().openDir("/sys/class/block", .{ .iterate = true }) catch return out.items;
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |e| {
        if (!std.mem.startsWith(u8, e.name, "loop")) continue;
        const f = sys(a, "/sys/class/block/{s}/loop/backing_file", .{e.name});
        if (std.mem.startsWith(u8, f, "/dev/")) out.append(a, diskName(a, base(f))) catch {};
    }
    return out.items;
}
fn isLivePath(p: []const u8) bool {
    return std.mem.startsWith(u8, p, "/run/zigos-media") or std.mem.startsWith(u8, p, "/run/zigos-stick");
}

pub fn drives(a: std.mem.Allocator, ms: []const Mount) []Drive {
    var out: std.ArrayList(Drive) = .empty;
    const zm = usesZmount();
    const live = if (zm) liveDisks(a, ms) else &.{};
    if (space("/")) |s| {
        const m: Mount = mountOf(ms, "/") orelse .{ .dev = "", .path = "/", .fs = "", .remote = false };
        out.append(a, .{ .label = "System", .path = "/", .dev = m.dev, .fs = m.fs, .read_only = m.read_only, .model = if (std.mem.startsWith(u8, m.dev, "/dev/")) modelOf(a, m.dev) else "", .total = s.total, .free = s.free }) catch {};
    }
    var d = std.fs.cwd().openDir("/sys/class/block", .{ .iterate = true }) catch return out.items;
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |e| {
        const n = a.dupe(u8, e.name) catch continue;
        if (std.mem.startsWith(u8, n, "loop") or std.mem.startsWith(u8, n, "ram") or std.mem.startsWith(u8, n, "zram")) continue;
        const majmin = sys(a, "/sys/class/block/{s}/dev", .{n});
        const fstype = udev(a, majmin, "ID_FS_TYPE");
        if (!std.mem.eql(u8, udev(a, majmin, "ID_FS_USAGE"), "filesystem")) continue;
        const dev = std.fmt.allocPrint(a, "/dev/{s}", .{n}) catch continue;
        // A partition's parent directory is its disk.
        const real = std.fs.cwd().realpathAlloc(a, std.fmt.allocPrint(a, "/sys/class/block/{s}", .{n}) catch continue) catch continue;
        const disk = if (sys(a, "{s}/partition", .{real}).len > 0) parent(real) else real;
        if (for (live) |l| {
            if (std.mem.eql(u8, l, base(disk))) break true;
        } else false) continue;
        const rem = std.mem.eql(u8, sys(a, "{s}/removable", .{disk}), "1") or std.mem.indexOf(u8, real, "/usb") != null or (zm and pluggable(a, n, 0));
        var where: []const u8 = "";
        var dm: []const u8 = "";
        if (std.mem.startsWith(u8, n, "dm-")) dm = std.fmt.allocPrint(a, "/dev/mapper/{s}", .{sys(a, "/sys/class/block/{s}/dm/name", .{n})}) catch "";
        for (ms) |m| {
            if ((std.mem.eql(u8, m.dev, dev) or (dm.len > 0 and std.mem.eql(u8, m.dev, dm))) and (where.len == 0 or m.path.len < where.len)) where = m.path;
        }
        if (std.mem.eql(u8, where, "/") or std.mem.startsWith(u8, where, "/boot") or std.mem.startsWith(u8, where, "/efi")) continue;
        // zmount never opens built-in disks, so don't offer it.
        if (zm and where.len == 0 and (!rem or dm.len > 0)) continue;
        const parttype = udev(a, majmin, "ID_PART_ENTRY_TYPE");
        if (std.mem.startsWith(u8, parttype, "c12a7328") or std.mem.startsWith(u8, parttype, "de94bba4")) continue; // EFI, Windows recovery
        var label = unhex(a, udev(a, majmin, "ID_FS_LABEL_ENC"));
        const sectors = std.fmt.parseInt(u64, sys(a, "/sys/class/block/{s}/size", .{n}), 10) catch 0;
        if (label.len == 0) {
            var hb: [32]u8 = undefined;
            label = std.fmt.allocPrint(a, "{s} {s}", .{ human(sectors * 512, &hb), if (rem) "USB drive" else "drive" }) catch "Drive";
        }
        var r: Drive = .{ .label = label, .dev = dev, .path = where, .removable = rem, .total = sectors * 512, .ntfs = std.mem.eql(u8, fstype, "ntfs"), .fs = fstype, .model = modelOf(a, dev) };
        for (ms) |m| if (where.len > 0 and std.mem.eql(u8, m.path, where)) {
            r.read_only = m.read_only;
            // Which of the drivers for Windows drives is in use matters.
            if (r.ntfs) r.fs = if (std.mem.eql(u8, m.fs, "fuseblk")) "ntfs (ntfs-3g)" else std.fmt.allocPrint(a, "ntfs ({s} in the kernel)", .{m.fs}) catch m.fs;
        };
        if (where.len > 0) if (space(where)) |s| {
            r.total = s.total;
            r.free = s.free;
        };
        out.append(a, r) catch {};
    }
    for (ms) |m| {
        if (!m.remote or std.mem.startsWith(u8, m.path, "/run/user/") or std.mem.startsWith(u8, m.fs, "autofs") or std.mem.startsWith(u8, m.path, "/proc") or std.mem.startsWith(u8, m.path, "/sys")) continue;
        if (std.mem.eql(u8, m.fs, "fuse.portal") or std.mem.eql(u8, m.fs, "fuse.lxcfs")) continue;
        out.append(a, .{ .label = base(m.path), .path = m.path, .remote = true, .dev = m.dev, .fs = m.fs, .read_only = m.read_only }) catch {};
    }
    // Shares and phones connected through gio live in one local folder.
    var gb: [64]u8 = undefined;
    const gv = std.fmt.bufPrint(&gb, "/run/user/{d}/gvfs", .{linux.getuid()}) catch unreachable;
    for (ms) |m| {
        if (!std.mem.eql(u8, m.path, gv)) continue;
        // The gvfs root is a local daemon that lists its own connections.
        var gd = std.fs.cwd().openDir(gv, .{ .iterate = true }) catch break;
        defer gd.close();
        var gi = gd.iterate();
        while (gi.next() catch null) |e| {
            out.append(a, .{ .label = gvfsLabel(a, e.name), .path = join(a, gv, e.name), .remote = true, .phone = std.mem.startsWith(u8, e.name, "mtp") }) catch {};
        }
        break;
    }
    // Phones and headsets announce an "MTP" interface on USB.
    var ud = std.fs.cwd().openDir("/sys/bus/usb/devices", .{ .iterate = true }) catch return out.items;
    defer ud.close();
    var ui = ud.iterate();
    while (ui.next() catch null) |e| {
        const colon = std.mem.indexOfScalar(u8, e.name, ':') orelse continue;
        if (!std.mem.eql(u8, sys(a, "/sys/bus/usb/devices/{s}/interface", .{e.name}), "MTP")) continue;
        for (out.items) |o| {
            if (o.phone) break;
        } else out.append(a, .{ .label = sys(a, "/sys/bus/usb/devices/{s}/product", .{e.name[0..colon]}), .phone = true }) catch {};
    }
    return out.items;
}

fn gvfsLabel(a: std.mem.Allocator, n: []const u8) []const u8 {
    // smb-share:server=nas,share=media  sftp:host=box,user=me  mtp:host=Quest_3
    var server: []const u8 = "";
    var share: []const u8 = "";
    const c = std.mem.indexOfScalar(u8, n, ':') orelse return a.dupe(u8, n) catch "";
    var it = std.mem.tokenizeScalar(u8, n[c + 1 ..], ',');
    while (it.next()) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        const v = uriDecode(a, kv[eq + 1 ..]);
        std.mem.replaceScalar(u8, v, '_', ' ');
        if (std.mem.eql(u8, kv[0..eq], "share")) share = v;
        if (std.mem.eql(u8, kv[0..eq], "server") or std.mem.eql(u8, kv[0..eq], "host")) server = v;
    }
    if (share.len == 0) return server;
    return std.fmt.allocPrint(a, "{s} on {s}", .{ share, server }) catch share;
}

// ---------------------------------------------------------------- programs

pub const App = struct { id: []const u8, name: []const u8 = "", exec: []const u8 = "", terminal: bool = false, mime: []const u8 = "", hidden: bool = false, removed: bool = false };

fn appDirs(a: std.mem.Allocator) [6][]const u8 {
    const home = posix.getenv("HOME") orelse "";
    return .{
        join(a, home, ".local/share/applications"),    join(a, home, ".local/share/flatpak/exports/share/applications"),
        "/var/lib/flatpak/exports/share/applications", "/usr/local/share/applications",
        "/usr/share/applications",                     "/var/lib/snapd/desktop/applications",
    };
}
pub fn apps(a: std.mem.Allocator) []App {
    var out: std.ArrayList(App) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (appDirs(a)) |dn| {
        var d = std.fs.cwd().openDir(dn, .{ .iterate = true }) catch continue;
        defer d.close();
        var it = d.iterate();
        while (it.next() catch null) |e| {
            if (!std.mem.endsWith(u8, e.name, ".desktop") or seen.contains(e.name)) continue;
            const id = a.dupe(u8, e.name) catch continue;
            seen.put(a, id, {}) catch {};
            const r = parseApp(id, d.readFileAlloc(a, id, 1 << 20) catch continue);
            if (!r.hidden and !r.removed and r.name.len > 0 and r.exec.len > 0) out.append(a, r) catch {};
        }
    }
    std.mem.sort(App, out.items, {}, struct {
        fn lt(_: void, x: App, y: App) bool {
            return std.ascii.lessThanIgnoreCase(x.name, y.name);
        }
    }.lt);
    return out.items;
}
/// The installed program with this desktop file, also when menus don't show it.
pub fn appById(a: std.mem.Allocator, id: []const u8) ?App {
    if (id.len == 0 or std.mem.indexOfScalar(u8, id, '/') != null) return null;
    for (appDirs(a)) |dn| {
        const data = std.fs.cwd().readFileAlloc(a, join(a, dn, id), 1 << 20) catch continue;
        const r = parseApp(a.dupe(u8, id) catch return null, data);
        if (r.removed or r.exec.len == 0) return null;
        const argv = execArgs(a, r.exec, &.{});
        if (argv.len == 0) return null;
        const there = if (argv[0].len > 0 and argv[0][0] == '/') stat(argv[0]) != null else have(argv[0]);
        return if (there) r else null;
    }
    return null;
}
fn parseApp(id: []const u8, data: []const u8) App {
    var r: App = .{ .id = id };
    var main = false;
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |l| {
        if (l[0] == '[') {
            main = std.mem.startsWith(u8, l, "[Desktop Entry]");
            continue;
        }
        if (!main) continue;
        const eq = std.mem.indexOfScalar(u8, l, '=') orelse continue;
        const k = std.mem.trim(u8, l[0..eq], " ");
        const v = std.mem.trim(u8, l[eq + 1 ..], " \r");
        const yes = std.mem.eql(u8, v, "true");
        if (std.mem.eql(u8, k, "Name")) r.name = v;
        if (std.mem.eql(u8, k, "Exec")) r.exec = v;
        if (std.mem.eql(u8, k, "MimeType")) r.mime = v;
        if (std.mem.eql(u8, k, "Terminal")) r.terminal = yes;
        if (std.mem.eql(u8, k, "NoDisplay")) r.hidden = yes;
        if (std.mem.eql(u8, k, "Hidden")) r.removed = yes;
    }
    return r;
}

/// Splits a desktop file's Exec line and puts the files where %f/%u stand.
pub fn execArgs(a: std.mem.Allocator, exec: []const u8, files: []const []const u8) [][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var quoted = false;
    var had = false;
    var placed = false;
    var i: usize = 0;
    while (i <= exec.len) : (i += 1) {
        const c: u8 = if (i < exec.len) exec[i] else ' ';
        if (c == '"') {
            quoted = !quoted;
            had = true;
        } else if (c == ' ' and (!quoted or i == exec.len)) {
            if (cur.items.len > 0 or had) out.append(a, cur.items) catch @panic("oom");
            cur = .empty;
            had = false;
        } else if (c == '\\' and quoted and i + 1 < exec.len) {
            i += 1;
            cur.append(a, exec[i]) catch @panic("oom");
        } else if (c == '%' and i + 1 < exec.len) {
            i += 1;
            switch (exec[i]) {
                '%' => cur.append(a, '%') catch @panic("oom"),
                'f', 'u', 'F', 'U' => |k| {
                    placed = true;
                    const n = if (k == 'f' or k == 'u') @min(1, files.len) else files.len;
                    out.appendSlice(a, files[0..n]) catch @panic("oom");
                },
                else => {},
            }
        } else cur.append(a, c) catch @panic("oom");
    }
    if (!placed) out.appendSlice(a, files) catch @panic("oom");
    return out.items;
}

pub fn have(prog: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, posix.getenv("PATH") orelse "/usr/bin:/bin", ':');
    var b: [posix.PATH_MAX]u8 = undefined;
    while (it.next()) |d| {
        const p = std.fmt.bufPrint(&b, "{s}/{s}", .{ d, prog }) catch continue;
        posix.access(p, posix.X_OK) catch continue;
        return true;
    }
    return false;
}

/// Starts a program fully detached from us, so closing Penthouse leaves it running.
pub fn launch(argv: []const []const u8, cwd: ?[]const u8) bool {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const av = a.allocSentinel(?[*:0]const u8, argv.len, null) catch return false;
    for (argv, 0..) |s, i| av[i] = a.dupeZ(u8, s) catch return false;
    const dir = if (cwd) |c| a.dupeZ(u8, c) catch return false else null;
    const pid = posix.fork() catch return false;
    if (pid == 0) {
        _ = linux.setsid();
        const p2 = posix.fork() catch linux.exit(1);
        if (p2 != 0) linux.exit(0);
        if (dir) |d| _ = linux.chdir(d);
        const nul = posix.openZ("/dev/null", .{ .ACCMODE = .RDWR }, 0) catch linux.exit(1);
        for (0..3) |fd| posix.dup2(nul, @intCast(fd)) catch {};
        posix.execvpeZ(av[0].?, av, @ptrCast(std.c.environ)) catch {};
        linux.exit(127);
    }
    _ = posix.waitpid(pid, 0);
    return have(argv[0]) or argv[0][0] == '/';
}

test "natural order" {
    const t = std.testing;
    try t.expectEqual(.lt, natural("file2", "file10"));
    try t.expectEqual(.lt, natural("A", "b"));
    try t.expectEqual(.gt, natural("img12b", "img12a"));
    try t.expectEqual(.lt, natural("a", "a1"));
}
test "sort key agrees with natural order" {
    const names = [_][]const u8{ "ab2", "ab10", "abc", "ab!", "ab", "AB3", "file", "file 1", "9", "10", "a:1", "a1", "Zebra", "été", "0007", "7", "longername1", "longername2", "a.b", "ab-c" };
    for (names) |a| for (names) |b| {
        const ka = sortKey(a);
        const kb = sortKey(b);
        if (ka != kb) try std.testing.expectEqual(natural(a, b), std.math.order(ka, kb));
    };
}
test "the stick a live Zig OS runs from" {
    try std.testing.expect(isLivePath("/run/zigos-media") and isLivePath("/run/zigos-stick"));
    try std.testing.expect(!isLivePath("/media/ZIGOS") and !isLivePath("/run/media/wolf/x"));
}
test "exec line" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const r = execArgs(ar.allocator(), "env A=1 \"my app\" --open %U", &.{ "/a b", "/c" });
    try std.testing.expectEqual(@as(usize, 6), r.len);
    try std.testing.expectEqualStrings("my app", r[2]);
    try std.testing.expectEqualStrings("/a b", r[4]);
}
test "uri round trip" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var o: std.ArrayList(u8) = .empty;
    o.appendSlice(a, "file://") catch unreachable;
    uriEncode(a, &o, "/tmp/a b%é");
    try std.testing.expectEqualStrings("/tmp/a b%é", parseUris(a, o.items)[0]);
}
