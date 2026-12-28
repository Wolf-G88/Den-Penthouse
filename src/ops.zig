//! File operations. One worker thread runs jobs in order, so the window
//! never waits for a disk. Nothing is ever overwritten without an answer
//! from the user, and copies appear under their real name only when complete.
const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const fsx = @import("fsx.zig");
const gpa = std.heap.smp_allocator;

pub const Kind = enum { copy, move, trash, delete, restore, pairs, extract, zip, targz, sha256, command, mkdir, touch };
pub const Answer = enum(u8) { none, replace, skip, both, cancel };
pub const Move = struct { from: []const u8, to: []const u8 };
/// What reverses a job: move things back, or trash what was created.
pub const Undo = struct {
    arena: std.heap.ArenaAllocator,
    moves: std.ArrayList(Move) = .empty,
    created: std.ArrayList([]const u8) = .empty,
    infos: std.ArrayList([]const u8) = .empty,
    label: []const u8 = "",

    pub fn deinit(u: *Undo) void {
        u.arena.deinit();
        gpa.destroy(u);
    }
};

/// An original to delete, as it was when it was copied.
const Owed = struct { path: []const u8, st: linux.Statx };

pub const Job = struct {
    arena: std.heap.ArenaAllocator,
    kind: Kind,
    src: []const []const u8,
    dst: []const u8 = "",
    pairs: []const Move = &.{},
    argv: []const []const u8 = &.{},
    /// For `command`: text typed for prompts, wiped after use.
    secrets: [3][]u8 = .{ &.{}, &.{}, &.{} },
    host: []const u8 = "",
    timeout_ms: u32 = 0,
    is_undo: bool = false,
    title: []const u8 = "",
    total: std.atomic.Value(u64) = .init(0),
    done: std.atomic.Value(u64) = .init(0),
    cancel: std.atomic.Value(bool) = .init(false),
    policy: Answer = .none,
    errors: u32 = 0,
    skipped: u32 = 0,
    message: []const u8 = "",
    output: []const u8 = "",
    undo: ?*Undo = null,
    started: i64 = 0,
    tag: u32 = 0,
    pace: fsx.Pace = .free,
    /// Copied since the drive last had everything.
    loose: u64 = 0,
    /// The drive that can confirm many moved files at once, or null.
    dev: ?u64 = null,
    /// Moved files and folders whose originals go once the drive has the copies.
    owed: std.ArrayList(Owed) = .empty,
    owed_bytes: u64 = 0,
    /// Everything is copied and the drive is finishing its last writes.
    settling: std.atomic.Value(bool) = .init(false),

    pub fn alloc(j: *Job) std.mem.Allocator {
        return j.arena.allocator();
    }
    pub fn destroy(j: *Job) void {
        for (j.secrets) |s| std.crypto.secureZero(u8, s);
        if (j.undo) |u| u.deinit();
        for (j.owed.items) |o| gpa.free(o.path);
        j.owed.deinit(gpa);
        j.arena.deinit();
        gpa.destroy(j);
    }
    fn fail(j: *Job, path: []const u8, err: anyerror) void {
        j.errors += 1;
        if (j.message.len == 0) j.message = std.fmt.allocPrint(j.alloc(), "{s}: {s}", .{ fsx.base(path), describe(err) }) catch "";
    }
    fn undoLog(j: *Job) *Undo {
        if (j.undo == null) {
            j.undo = gpa.create(Undo) catch @panic("oom");
            j.undo.?.* = .{ .arena = .init(gpa) };
        }
        return j.undo.?;
    }
    fn logMove(j: *Job, from: []const u8, to: []const u8) void {
        const u = j.undoLog();
        const a = u.arena.allocator();
        u.moves.append(a, .{ .from = a.dupe(u8, from) catch return, .to = a.dupe(u8, to) catch return }) catch {};
    }
    fn logNew(j: *Job, p: []const u8) void {
        const u = j.undoLog();
        const a = u.arena.allocator();
        u.created.append(a, a.dupe(u8, p) catch return) catch {};
    }
};

pub fn describe(e: anyerror) []const u8 {
    return switch (e) {
        error.AccessDenied, error.PermissionDenied => "you don't have permission",
        error.NoSpaceLeft, error.DiskQuota => "the disk is full",
        error.FileNotFound => "it no longer exists",
        error.ReadOnlyFileSystem => "the drive is read-only",
        error.PathAlreadyExists => "that name is already taken",
        error.IntoItself => "a folder can't go inside itself",
        error.TypeMismatch => "a file and a folder have the same name",
        error.Changed => "it changed while it was being moved, so the original stays",
        error.Special => "special files can't be copied",
        error.InputOutput => "the drive reported a read or write error",
        error.FileBusy, error.DeviceBusy => "it is in use",
        error.NameTooLong => "the name is too long",
        error.Canceled => "canceled",
        error.FileTooBig => "the file is too big for this drive",
        else => @errorName(e),
    };
}

/// A question the worker is waiting on.
pub const Question = struct { src: []const u8, dst: []const u8, dir: bool };

var mu: std.Thread.Mutex = .{};
var cv: std.Thread.Condition = .{};
var queue: std.ArrayList(*Job) = .empty;
var finished: std.ArrayList(*Job) = .empty;
var current: ?*Job = null;
var question: ?Question = null;
var answer: Answer = .none;
var answer_all = false;
var started = false;
pub var wake: *const fn () void = nop;
fn nop() void {}

pub fn create(kind: Kind) *Job {
    const j = gpa.create(Job) catch @panic("oom");
    j.* = .{ .arena = .init(gpa), .kind = kind, .src = &.{} };
    return j;
}
pub fn dupeList(j: *Job, l: []const []const u8) void {
    const a = j.alloc();
    const s = a.alloc([]const u8, l.len) catch @panic("oom");
    for (l, 0..) |p, i| s[i] = a.dupe(u8, p) catch @panic("oom");
    j.src = s;
}
pub fn submit(j: *Job) void {
    mu.lock();
    defer mu.unlock();
    queue.append(gpa, j) catch @panic("oom");
    if (!started) {
        started = true;
        const t = std.Thread.spawn(.{ .stack_size = 1 << 20 }, worker, .{}) catch @panic("no thread");
        t.detach();
    }
    cv.broadcast();
}
pub fn takeFinished() ?*Job {
    mu.lock();
    defer mu.unlock();
    return if (finished.items.len > 0) finished.orderedRemove(0) else null;
}
pub fn active() struct { job: ?*Job, waiting: usize } {
    mu.lock();
    defer mu.unlock();
    return .{ .job = current, .waiting = queue.items.len };
}
pub fn pending() ?Question {
    mu.lock();
    defer mu.unlock();
    return if (answer == .none) question else null;
}
pub fn reply(a: Answer, all: bool) void {
    mu.lock();
    defer mu.unlock();
    answer = a;
    answer_all = all;
    cv.broadcast();
}
pub fn cancelCurrent() void {
    mu.lock();
    defer mu.unlock();
    if (current) |j| j.cancel.store(true, .release);
    if (question != null) answer = .cancel;
    cv.broadcast();
}

fn worker() void {
    while (true) {
        mu.lock();
        while (queue.items.len == 0) cv.wait(&mu);
        const j = queue.orderedRemove(0);
        j.started = std.time.milliTimestamp();
        current = j;
        mu.unlock();
        wake();
        run(j);
        mu.lock();
        current = null;
        finished.append(gpa, j) catch @panic("oom");
        mu.unlock();
        wake();
    }
}

fn ask(j: *Job, src: []const u8, dst: []const u8, dir: bool) Answer {
    if (j.policy != .none) return j.policy;
    if (!started) return .skip; // tests call run() directly
    mu.lock();
    defer mu.unlock();
    if (j.cancel.load(.acquire)) return .cancel;
    answer = .none;
    question = .{ .src = src, .dst = dst, .dir = dir };
    wake();
    while (answer == .none) cv.wait(&mu);
    question = null;
    const a = answer;
    answer = .none;
    if (a == .cancel) j.cancel.store(true, .release) else if (answer_all) j.policy = a;
    return a;
}

fn check(j: *Job) !void {
    if (j.cancel.load(.acquire)) return error.Canceled;
}

pub fn run(j: *Job) void {
    switch (j.kind) {
        .copy, .move => transfer(j),
        .trash => for (j.src) |s| {
            check(j) catch return;
            const r = trashOne(j, s) catch |e| {
                j.fail(s, e);
                continue;
            };
            j.logMove(s, r.file);
            const u = j.undoLog();
            u.infos.append(u.arena.allocator(), u.arena.allocator().dupe(u8, r.info) catch continue) catch {};
        },
        .delete => {
            for (j.src) |s| _ = j.total.fetchAdd(measure(j, s).files, .monotonic);
            for (j.src) |s| remove(j, s, true) catch |e| {
                if (e == error.Canceled) return;
                j.fail(s, e);
            };
        },
        .restore => for (j.src) |s| restoreOne(j, s) catch |e| j.fail(s, e),
        .pairs => runPairs(j),
        .extract, .zip, .targz => archive(j) catch |e| j.fail(if (j.src.len > 0) j.src[0] else "", e),
        .sha256 => for (j.src) |s| {
            j.output = sha256(j, s) catch |e| {
                j.fail(s, e);
                continue;
            };
        },
        .command => command(j) catch |e| j.fail(j.argv[0], e),
        .mkdir, .touch => makeNew(j) catch |e| j.fail(j.dst, e),
    }
}

/// New folder or empty file. The final name is left in `output`.
fn makeNew(j: *Job) !void {
    const p = uniqueName(j.alloc(), j.dst, j.kind == .mkdir);
    if (j.kind == .mkdir) try posix.mkdir(p, 0o755) else {
        const f = try std.fs.cwd().createFile(p, .{ .exclusive = true });
        f.close();
    }
    j.logNew(p);
    j.output = p;
}

// ---------------------------------------------------------------- measuring

const Size = struct { bytes: u64 = 0, files: u64 = 0 };
fn measure(j: *Job, path: []const u8) Size {
    var r: Size = .{};
    const st = fsx.lstat(path) orelse return r;
    r.files = 1;
    if (!fsx.isDirSt(st)) {
        r.bytes = st.size;
        return r;
    }
    var d = std.fs.cwd().openDir(path, .{ .iterate = true, .no_follow = true }) catch return r;
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |e| {
        if (j.cancel.load(.monotonic)) return r;
        const p = fsx.join(gpa, path, e.name);
        defer gpa.free(p);
        const s = measure(j, p);
        r.bytes += s.bytes;
        r.files += s.files;
    }
    return r;
}

// ---------------------------------------------------------------- copy, move

pub fn uniqueName(a: std.mem.Allocator, dst: []const u8, is_dir: bool) []const u8 {
    if (fsx.lstat(dst) == null) return dst;
    const dir = fsx.parent(dst);
    const name = fsx.base(dst);
    var ext: []const u8 = if (is_dir) "" else std.fs.path.extension(name);
    if (std.ascii.endsWithIgnoreCase(name, ".tar.gz") and !is_dir) ext = name[name.len - 7 ..];
    const stem = name[0 .. name.len - ext.len];
    var n: u32 = 2;
    while (true) : (n += 1) {
        const p = std.fmt.allocPrint(a, "{s}/{s} ({d}){s}", .{ if (dir.len == 1) "" else dir, stem, n, ext }) catch @panic("oom");
        if (fsx.lstat(p) == null) return p;
    }
}

/// Rename that refuses to overwrite.
pub fn renameNew(from: []const u8, to: []const u8) !void {
    const a = try posix.toPosixPath(from);
    const b = try posix.toPosixPath(to);
    switch (linux.E.init(linux.renameat2(linux.AT.FDCWD, &a, linux.AT.FDCWD, &b, 1))) {
        .SUCCESS => return,
        .EXIST => return error.PathAlreadyExists,
        .XDEV => return error.RenameAcrossMountPoints,
        .INVAL, .NOSYS => {
            // Some drives (older FUSE, network) lack the flag.
            if (fsx.under(to, from)) return error.IntoItself;
            if (fsx.lstat(to) != null) return error.PathAlreadyExists;
            return posix.rename(from, to);
        },
        .ACCES, .PERM => return error.AccessDenied,
        .NOENT => return error.FileNotFound,
        .ROFS => return error.ReadOnlyFileSystem,
        .NAMETOOLONG => return error.NameTooLong,
        .BUSY => return error.FileBusy,
        else => |e| return posix.unexpectedErrno(e),
    }
}

/// Linux keeps written data in memory and may start writing it to the drive
/// half a minute later. On a USB stick that makes a copy look finished at once
/// and leaves the whole wait for Eject. This hands each piece to the drive
/// while copying and waits when it falls behind, so the progress shown is what
/// the drive has really taken.
const Flow = struct {
    j: *Job,
    fd: posix.fd_t,
    pos: u64 = 0,
    sent: u64 = 0,
    const piece = 8 << 20;
    const most = 32 << 20;
    const WAIT_BEFORE = 1;
    const WRITE = 2;
    const WAIT_AFTER = 4;

    fn range(f: *Flow, at: u64, len: u64, how: usize) !void {
        while (true) switch (linux.E.init(linux.syscall4(.sync_file_range, @bitCast(@as(isize, f.fd)), at, len, how))) {
            .SUCCESS => return,
            .INTR => continue,
            .IO => return error.InputOutput,
            .NOSPC, .DQUOT => return error.NoSpaceLeft,
            // This file system can't do it. The copy itself is fine.
            else => return,
        };
    }
    fn wrote(f: *Flow, n: u64) !void {
        switch (f.j.pace) {
            .free => {},
            .whole => try loosen(f.j, f.fd, n),
            .ranges => {
                f.pos += n;
                while (f.pos - f.sent >= piece) {
                    try f.range(f.sent, piece, WRITE);
                    if (f.sent >= piece) try f.range(f.sent - piece, piece, WAIT_BEFORE | WRITE | WAIT_AFTER);
                    f.sent += piece;
                }
            },
        }
    }
    /// The end of the file. Small files are gathered: waiting for each one
    /// alone would be slow.
    fn end(f: *Flow) !void {
        if (f.j.pace != .ranges) return;
        if (f.sent == 0) return loosen(f.j, f.fd, f.pos);
        try f.range(f.sent -| piece, 0, WAIT_BEFORE | WRITE | WAIT_AFTER);
    }
    fn loosen(j: *Job, fd: posix.fd_t, n: u64) !void {
        j.loose += n;
        if (j.loose < most) return;
        j.loose = 0;
        try syncDrive(fd);
    }
};
/// Waits until the drive holding `fd` has everything.
fn syncDrive(fd: posix.fd_t) !void {
    // ntfs-3g keeps some of the names itself until it is asked.
    try posix.fsync(fd);
    switch (linux.E.init(linux.syncfs(fd))) {
        .SUCCESS => {},
        .NOSPC, .DQUOT => return error.NoSpaceLeft,
        else => return error.InputOutput,
    }
}
/// The names and the last pieces. Also finds write errors that would otherwise
/// go unnoticed until the drive is unplugged.
fn settle(j: *Job) void {
    j.settling.store(true, .release);
    defer j.settling.store(false, .release);
    confirm(j) catch |e| j.fail(j.dst, e);
}
/// Asks the drive to finish writing. Only then the originals of what was moved
/// are deleted; if it fails, all of them stay.
fn confirm(j: *Job) !void {
    defer {
        for (j.owed.items) |o| gpa.free(o.path);
        j.owed.clearRetainingCapacity();
        j.owed_bytes = 0;
    }
    const fd = try posix.open(j.dst, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    defer posix.close(fd);
    try syncDrive(fd);
    // Folders come after what was in them.
    for (j.owed.items) |o| {
        const p = o.path;
        const z = posix.toPosixPath(p) catch continue;
        const st = fsx.lstat(p) orelse continue;
        // Saved again meanwhile: the copy is the older one, so both stay.
        if (!fsx.isDirSt(o.st) and (st.ino != o.st.ino or st.size != o.st.size or !std.meta.eql(st.mtime, o.st.mtime))) {
            j.fail(p, error.Changed);
            continue;
        }
        switch (linux.E.init(linux.unlink(&z))) {
            .SUCCESS => {},
            .ISDIR, .PERM => posix.rmdir(p) catch |e| {
                // Something new in it, or left because of an earlier error.
                if (e != error.DirNotEmpty) j.fail(p, e);
            },
            .NOENT => {},
            .ACCES => j.fail(p, error.AccessDenied),
            .ROFS => j.fail(p, error.ReadOnlyFileSystem),
            else => |e| j.fail(p, posix.unexpectedErrno(e)),
        }
    }
}
/// Deletes a moved original, now or together with others.
fn drop(j: *Job, src: []const u8, st: linux.Statx) !void {
    const dir = fsx.isDirSt(st);
    if (j.dev == null or (dir and j.owed.items.len == 0)) return if (dir) posix.rmdir(src) else posix.unlink(src);
    try j.owed.append(gpa, .{ .path = fsx.dupe(src), .st = st });
    if (!dir) j.owed_bytes += st.size;
    if (j.owed.items.len >= 1000 or j.owed_bytes >= @as(u64, if (j.pace == .free) 256 << 20 else 64 << 20)) try confirm(j);
}

fn transfer(j: *Job) void {
    const to = fsx.paceOf(j.alloc(), j.dst);
    j.pace = to.pace;
    if (to.drive) if (fsx.stat(j.dst)) |st| {
        j.dev = fsx.devOf(st);
    };
    transferAll(j);
    if (j.owed.items.len > 0 or (j.pace != .free and j.done.load(.monotonic) > 0)) settle(j);
}
fn transferAll(j: *Job) void {
    const move = j.kind == .move;
    const a = j.alloc();
    if (!move) for (j.src) |s| {
        _ = j.total.fetchAdd(measure(j, s).bytes, .monotonic);
    };
    for (j.src) |s| {
        if (j.cancel.load(.acquire)) return;
        transferOne(j, a, s, move) catch |e| {
            if (e == error.Canceled) return;
            j.fail(s, e);
            if (e == error.NoSpaceLeft) return;
        };
    }
}

fn transferOne(j: *Job, a: std.mem.Allocator, s: []const u8, move: bool) !void {
    const st = fsx.lstat(s) orelse return error.FileNotFound;
    const dir = fsx.isDirSt(st);
    var to: []const u8 = fsx.join(a, j.dst, fsx.base(s));
    if (std.mem.eql(u8, s, to)) {
        if (move) return;
        to = uniqueName(a, to, dir);
    }
    if (dir and fsx.under(j.dst, s)) return error.IntoItself;
    const old = fsx.lstat(to);
    // The same file reached by another path must not be "replaced" by itself.
    if (old) |o| if (o.ino == st.ino and fsx.devOf(o) == fsx.devOf(st)) {
        if (move) return;
        to = uniqueName(a, to, dir);
    };
    if (move) {
        if (renameNew(s, to)) {
            j.logMove(s, to);
            return;
        } else |e| switch (e) {
            error.PathAlreadyExists => {},
            error.RenameAcrossMountPoints => _ = j.total.fetchAdd(measure(j, s).bytes, .monotonic),
            else => return e,
        }
    }
    const fresh = fsx.lstat(to) == null;
    const before = j.errors + j.skipped;
    const landed = try copyTree(j, s, to, move, true) orelse return;
    if (fresh or !std.mem.eql(u8, landed, to)) {
        if (!move) j.logNew(landed) else if (j.errors + j.skipped == before) j.logMove(s, landed);
    }
}

/// Copies (or moves) one item. Returns where it ended up, null when skipped.
fn copyTree(j: *Job, src: []const u8, dst_in: []const u8, move: bool, top: bool) anyerror!?[]const u8 {
    try check(j);
    const st = fsx.lstat(src) orelse return error.FileNotFound;
    const dir = fsx.isDirSt(st);
    var dst = dst_in;
    var replace = false;
    var merge = false;
    if (fsx.lstat(dst)) |o| {
        const odir = fsx.isDirSt(o);
        if (dir and odir and !top) {
            merge = true;
        } else switch (ask(j, src, dst, dir and odir)) {
            .replace => {
                if (dir != odir) return error.TypeMismatch;
                if (dir) merge = true else replace = true;
            },
            .both => dst = uniqueName(j.alloc(), dst, dir),
            .skip, .none => {
                j.skipped += 1;
                _ = j.done.fetchAdd(if (dir) 0 else st.size, .monotonic);
                return null;
            },
            .cancel => return error.Canceled,
        }
    }

    if (dir) {
        if (!merge) try posix.mkdir(dst, 0o700);
        const before = j.errors + j.skipped;
        {
            var d = try std.fs.cwd().openDir(src, .{ .iterate = true, .no_follow = true });
            defer d.close();
            var it = d.iterate();
            while (try it.next()) |e| {
                const s = fsx.join(gpa, src, e.name);
                defer gpa.free(s);
                const t = fsx.join(gpa, dst, e.name);
                defer gpa.free(t);
                _ = copyTree(j, s, t, move, false) catch |er| switch (er) {
                    error.Canceled, error.NoSpaceLeft => return er,
                    else => j.fail(s, er),
                };
            }
        }
        if (!merge) {
            const z = try posix.toPosixPath(dst);
            _ = linux.chmod(&z, st.mode & 0o7777);
            setTimes(dst, st);
        }
        // Remove the source folder only when everything in it made it across.
        if (move and j.errors + j.skipped == before) try drop(j, src, st);
        return dst;
    }

    if (move) {
        // Inside a merge on the same drive a plain rename is enough.
        const r = if (replace) posix.rename(src, dst) else renameNew(src, dst);
        if (r) return dst else |e| if (e != error.RenameAcrossMountPoints) return e;
    }
    if (linux.S.ISLNK(st.mode)) {
        var b: [posix.PATH_MAX]u8 = undefined;
        const t = try posix.readlink(src, &b);
        if (replace) try posix.unlink(dst);
        try posix.symlink(t, dst);
    } else if (linux.S.ISREG(st.mode)) {
        try copyFile(j, src, dst, st, replace, move);
    } else return error.Special;
    if (move) try drop(j, src, st);
    return dst;
}

fn setTimes(path: []const u8, st: linux.Statx) void {
    const z = posix.toPosixPath(path) catch return;
    const ts = [2]linux.timespec{ .{ .sec = @intCast(st.atime.sec), .nsec = st.atime.nsec }, .{ .sec = @intCast(st.mtime.sec), .nsec = st.mtime.nsec } };
    _ = linux.utimensat(linux.AT.FDCWD, &z, &ts, linux.AT.SYMLINK_NOFOLLOW);
}

fn copyFile(j: *Job, src: []const u8, dst: []const u8, st: linux.Statx, replace: bool, sync: bool) !void {
    const in = try posix.open(src, .{ .NOFOLLOW = true, .CLOEXEC = true }, 0);
    defer posix.close(in);
    var nb: [posix.PATH_MAX]u8 = undefined;
    const tmp = std.fmt.bufPrint(&nb, "{s}/.penthouse-{x}.part", .{ fsx.parent(dst), std.crypto.random.int(u64) }) catch return error.NameTooLong;
    const out = try posix.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600);
    var open = true;
    errdefer posix.unlink(tmp) catch {};
    defer if (open) posix.close(out);

    // Instant copy-on-write clone where the drive supports it (btrfs, xfs).
    const FICLONE = 0x40049409;
    var left = st.size;
    if (left > 0 and linux.E.init(linux.ioctl(out, FICLONE, @intCast(in))) == .SUCCESS) {
        _ = j.done.fetchAdd(left, .monotonic);
        left = 0;
    } else {
        var kernel = true;
        var flow: Flow = .{ .j = j, .fd = out };
        var buf: ?[]u8 = null;
        defer if (buf) |b| gpa.free(b);
        while (true) {
            try check(j);
            var n: usize = 0;
            if (kernel) {
                const rc = linux.copy_file_range(in, null, out, null, 8 << 20, 0);
                switch (linux.E.init(rc)) {
                    .SUCCESS => {
                        n = rc;
                        // Zero with bytes left means the kernel can't do this pair.
                        if (n == 0 and left > 0) {
                            kernel = false;
                            continue;
                        }
                    },
                    .INTR => continue,
                    .NOSPC, .DQUOT => return error.NoSpaceLeft,
                    .IO => return error.InputOutput,
                    .FBIG => return error.FileTooBig,
                    else => {
                        kernel = false;
                        continue;
                    },
                }
            } else {
                if (buf == null) buf = try gpa.alloc(u8, 1 << 20);
                n = try posix.read(in, buf.?);
                var o: usize = 0;
                while (o < n) o += try posix.write(out, buf.?[o..n]);
            }
            if (n == 0) break;
            left -|= n;
            try flow.wrote(n);
            _ = j.done.fetchAdd(n, .monotonic);
        }
        try flow.end();
    }
    _ = linux.fchmod(out, st.mode & 0o777);
    // The original is deleted next. Waiting for each of many small files takes
    // minutes on a USB stick, so one drive confirms them together, see `drop`.
    if (sync) {
        const there = fsx.stat(fsx.parent(dst));
        if (j.dev == null or there == null or fsx.devOf(there.?) != j.dev.?) try posix.fsync(out);
    }
    posix.close(out);
    open = false;
    setTimes(tmp, st);
    if (replace) try posix.rename(tmp, dst) else try renameNew(tmp, dst);
}

// ---------------------------------------------------------------- deleting

fn remove(j: *Job, path: []const u8, count: bool) !void {
    try check(j);
    const st = fsx.lstat(path) orelse return error.FileNotFound;
    if (fsx.isDirSt(st)) {
        // no_follow: a link swapped in must never lead outside the folder.
        var d = try std.fs.cwd().openDir(path, .{ .iterate = true, .no_follow = true });
        defer d.close();
        try removeIn(j, d, count);
        try posix.rmdir(path);
    } else try posix.unlink(path);
    if (count) _ = j.done.fetchAdd(1, .monotonic);
}
fn removeIn(j: *Job, d: std.fs.Dir, count: bool) anyerror!void {
    var it = d.iterate();
    while (try it.next()) |e| {
        try check(j);
        d.deleteFile(e.name) catch |er| {
            if (er != error.IsDir and er != error.AccessDenied and er != error.PermissionDenied) return er;
            var s = d.openDir(e.name, .{ .iterate = true, .no_follow = true }) catch return er;
            defer s.close();
            try removeIn(j, s, count);
            try d.deleteDir(e.name);
        };
        if (count) _ = j.done.fetchAdd(1, .monotonic);
    }
}

// ---------------------------------------------------------------- trash (freedesktop.org layout, shared with other desktops)

pub fn homeTrash(a: std.mem.Allocator) []const u8 {
    if (posix.getenv("XDG_DATA_HOME")) |d| if (d.len > 0) return fsx.join(a, d, "Trash");
    return fsx.join(a, posix.getenv("HOME") orelse "/", ".local/share/Trash");
}

const Trashed = struct { file: []const u8, info: []const u8 };
fn trashOne(j: *Job, src: []const u8) !Trashed {
    const a = j.alloc();
    const st = fsx.lstat(src) orelse return error.FileNotFound;
    const home = homeTrash(a);
    if (fsx.under(home, src)) return error.IntoItself;
    try std.fs.cwd().makePath(home);
    var root = home;
    var top: []const u8 = "";
    if (fsx.devOf(fsx.stat(home) orelse return error.FileNotFound) != fsx.devOf(st)) {
        // Other drive: use that drive's own trash so nothing is copied.
        top = fsx.parent(src);
        while (top.len > 1) {
            const up = fsx.lstat(fsx.parent(top)) orelse break;
            if (fsx.devOf(up) != fsx.devOf(st)) break;
            top = fsx.parent(top);
        }
        root = std.fmt.allocPrint(a, "{s}/.Trash-{d}", .{ if (top.len == 1) "" else top, linux.getuid() }) catch @panic("oom");
        if (std.mem.eql(u8, src, root) or std.mem.eql(u8, src, top)) return error.DeviceBusy;
    }
    return trashInto(j, a, src, root, top) catch |e| {
        if (top.len == 0 or (e != error.AccessDenied and e != error.PermissionDenied)) return e;
        return trashInto(j, a, src, home, "");
    };
}

fn trashInto(j: *Job, a: std.mem.Allocator, src: []const u8, root: []const u8, top: []const u8) !Trashed {
    const files = fsx.join(a, root, "files");
    const infos = fsx.join(a, root, "info");
    for ([_][]const u8{ root, files, infos }) |d| posix.mkdir(d, 0o700) catch |e| if (e != error.PathAlreadyExists) return e;
    if (fsx.lstat(root)) |s| if (linux.S.ISLNK(s.mode) or s.uid != linux.getuid()) return error.AccessDenied;

    const name = fsx.base(src);
    const ext = std.fs.path.extension(name);
    var n: u32 = 1;
    const t = fsx.localtime(std.time.timestamp());
    while (true) : (n += 1) {
        const nn = if (n == 1) name else std.fmt.allocPrint(a, "{s} {d}{s}", .{ name[0 .. name.len - ext.len], n, ext }) catch @panic("oom");
        const info = std.fmt.allocPrint(a, "{s}/{s}.trashinfo", .{ infos, nn }) catch @panic("oom");
        const f = std.fs.cwd().createFile(info, .{ .exclusive = true, .mode = 0o600 }) catch |e| {
            if (e == error.PathAlreadyExists) continue;
            return e;
        };
        errdefer posix.unlink(info) catch {};
        defer f.close();
        var body: std.ArrayList(u8) = .empty;
        try body.appendSlice(a, "[Trash Info]\nPath=");
        fsx.uriEncode(a, &body, if (top.len == 0) src else std.mem.trimLeft(u8, src[top.len..], "/"));
        try body.print(a, "\nDeletionDate={d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}\n", .{
            @as(u32, @intCast(t.year + 1900)), @as(u8, @intCast(t.mon + 1)), @as(u8, @intCast(t.mday)), @as(u8, @intCast(t.hour)), @as(u8, @intCast(t.min)), @as(u8, @intCast(t.sec)),
        });
        try f.writeAll(body.items);
        const to = fsx.join(a, files, nn);
        renameNew(src, to) catch |e| switch (e) {
            error.PathAlreadyExists => {
                posix.unlink(info) catch {};
                continue;
            },
            error.RenameAcrossMountPoints => {
                const before = j.errors + j.skipped;
                _ = try copyTree(j, src, to, true, true);
                if (j.errors + j.skipped != before) return error.InputOutput;
            },
            else => return e,
        };
        return .{ .file = to, .info = info };
    }
}

pub fn infoPath(a: std.mem.Allocator, file: []const u8) []const u8 {
    return std.fmt.allocPrint(a, "{s}/info/{s}.trashinfo", .{ fsx.parent(fsx.parent(file)), fsx.base(file) }) catch @panic("oom");
}
/// Where a trashed file came from.
pub fn origin(a: std.mem.Allocator, file: []const u8) ?[]const u8 {
    const data = std.fs.cwd().readFileAlloc(a, infoPath(a, file), 64 << 10) catch return null;
    const i = std.mem.indexOf(u8, data, "\nPath=") orelse return null;
    const rest = data[i + 6 ..];
    const p = fsx.uriDecode(a, rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len]);
    if (p.len == 0) return null;
    if (p[0] == '/') return p;
    return fsx.join(a, fsx.parent(fsx.parent(fsx.parent(file))), p);
}

fn restoreOne(j: *Job, file: []const u8) !void {
    const a = j.alloc();
    const to = origin(a, file) orelse return error.FileNotFound;
    try putBack(j, file, to);
    posix.unlink(infoPath(a, file)) catch {};
}
fn putBack(j: *Job, from: []const u8, to_in: []const u8) !void {
    const a = j.alloc();
    const st = fsx.lstat(from) orelse return error.FileNotFound;
    try std.fs.cwd().makePath(fsx.parent(to_in));
    const to = uniqueName(a, to_in, fsx.isDirSt(st));
    renameNew(from, to) catch |e| {
        if (e != error.RenameAcrossMountPoints) return e;
        _ = try copyTree(j, from, to, true, true);
    };
}

// ---------------------------------------------------------------- renaming many, undo

fn runPairs(j: *Job) void {
    const a = j.alloc();
    if (j.is_undo) {
        var i = j.pairs.len;
        while (i > 0) {
            i -= 1;
            putBack(j, j.pairs[i].from, j.pairs[i].to) catch |e| j.fail(j.pairs[i].from, e);
        }
        // Undoing a copy puts the copies in the trash rather than deleting them.
        for (j.src) |s| if (fsx.lstat(s) != null) {
            _ = trashOne(j, s) catch |e| j.fail(s, e);
        };
        for (j.argv) |info| posix.unlink(info) catch {};
        return;
    }
    // Two steps, so that swaps and shifts (1 to 2, 2 to 3) work.
    const Step = struct { orig: []const u8, tmp: []const u8, to: []const u8 };
    var steps: std.ArrayList(Step) = .empty;
    for (j.pairs) |p| {
        const tmp = std.fmt.allocPrint(a, "{s}/.penthouse-{x}.rename", .{ fsx.parent(p.from), std.crypto.random.int(u64) }) catch @panic("oom");
        renameNew(p.from, tmp) catch |e| {
            j.fail(p.from, e);
            continue;
        };
        steps.append(a, .{ .orig = p.from, .tmp = tmp, .to = p.to }) catch @panic("oom");
    }
    for (steps.items) |s| {
        renameNew(s.tmp, s.to) catch |e| {
            j.fail(s.orig, e);
            renameNew(s.tmp, uniqueName(a, s.orig, false)) catch {};
            continue;
        };
        j.logMove(s.orig, s.to);
    }
}

/// Turns a finished job's log into the job that reverses it.
pub fn undoJob(u: *Undo) *Job {
    const j = create(.pairs);
    const a = j.alloc();
    j.is_undo = true;
    j.title = "Undoing";
    const p = a.alloc(Move, u.moves.items.len) catch @panic("oom");
    for (u.moves.items, 0..) |m, i| p[i] = .{ .from = a.dupe(u8, m.to) catch @panic("oom"), .to = a.dupe(u8, m.from) catch @panic("oom") };
    j.pairs = p;
    dupeList(j, u.created.items);
    const inf = a.alloc([]const u8, u.infos.items.len) catch @panic("oom");
    for (u.infos.items, 0..) |s, i| inf[i] = a.dupe(u8, s) catch @panic("oom");
    j.argv = inf;
    return j;
}

// ---------------------------------------------------------------- archives, checksum, commands

fn sha256(j: *Job, path: []const u8) ![]const u8 {
    const f = try std.fs.cwd().openFile(path, .{});
    defer f.close();
    j.total.store((try f.stat()).size, .monotonic);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    const b = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(b);
    while (true) {
        try check(j);
        const n = try f.read(b);
        if (n == 0) break;
        h.update(b[0..n]);
        _ = j.done.fetchAdd(n, .monotonic);
    }
    const hex = std.fmt.bytesToHex(h.finalResult(), .lower);
    return j.alloc().dupe(u8, &hex);
}

pub fn isArchive(name: []const u8) bool {
    for ([_][]const u8{ ".zip", ".tar", ".tar.gz", ".tgz", ".tar.xz", ".txz", ".tar.bz2", ".tbz2", ".tar.zst", ".tzst", ".7z", ".rar" }) |x| {
        if (std.ascii.endsWithIgnoreCase(name, x)) return true;
    }
    return false;
}

fn archive(j: *Job) !void {
    const a = j.alloc();
    if (j.kind == .extract) {
        for (j.src) |s| {
            const name = fsx.base(s);
            var stem = name[0 .. name.len - std.fs.path.extension(name).len];
            if (std.ascii.endsWithIgnoreCase(stem, ".tar")) stem = stem[0 .. stem.len - 4];
            // Always into its own new folder, so an archive can't scatter files.
            const out = uniqueName(a, fsx.join(a, j.dst, if (stem.len == 0) "Extracted" else stem), true);
            try posix.mkdir(out, 0o755);
            errdefer posix.rmdir(out) catch {};
            const zip = std.ascii.endsWithIgnoreCase(name, ".zip");
            const seven = std.ascii.endsWithIgnoreCase(name, ".7z") or std.ascii.endsWithIgnoreCase(name, ".rar");
            if (zip and fsx.have("unzip")) {
                try exec(j, &.{ "unzip", "-q", "-o", s, "-d", out }, j.dst);
            } else if (zip) {
                try unzip(s, out);
            } else if (seven) {
                const z = for ([_][]const u8{ "7z", "7zz", "7za", "bsdtar" }) |p| {
                    if (fsx.have(p)) break p;
                } else {
                    j.errors += 1;
                    j.message = "Install 7zip to open this archive";
                    return error.Canceled;
                };
                if (z[0] == 'b') try exec(j, &.{ z, "-xf", s, "-C", out }, j.dst) else try exec(j, &.{ z, "x", "-y", try std.fmt.allocPrint(a, "-o{s}", .{out}), s }, j.dst);
            } else try exec(j, &.{ "tar", "--no-same-owner", "-xf", s, "-C", out }, j.dst);
            j.logNew(out);
        }
        return;
    }
    const first = fsx.base(j.src[0]);
    const name = if (j.src.len == 1) first else fsx.base(j.dst);
    const ext = if (j.kind == .zip) ".zip" else ".tar.gz";
    const out = uniqueName(a, try std.fmt.allocPrint(a, "{s}/{s}{s}", .{ j.dst, if (name.len == 0) "Archive" else name, ext }), false);
    var args: std.ArrayList([]const u8) = .empty;
    if (j.kind == .zip) {
        if (fsx.have("zip")) {
            try args.appendSlice(a, &.{ "zip", "-q", "-r", "-y", out, "--" });
        } else if (fsx.have("7z")) {
            try args.appendSlice(a, &.{ "7z", "a", "-tzip", out, "--" });
        } else {
            j.errors += 1;
            j.message = "Install zip to make zip files";
            return;
        }
    } else try args.appendSlice(a, &.{ "tar", "-czf", out, "--" });
    for (j.src) |s| try args.append(a, fsx.base(s));
    errdefer posix.unlink(out) catch {};
    try exec(j, args.items, fsx.parent(j.src[0]));
    j.logNew(out);
}

fn unzip(path: []const u8, out: []const u8) !void {
    const f = try std.fs.cwd().openFile(path, .{});
    defer f.close();
    var d = try std.fs.cwd().openDir(out, .{});
    defer d.close();
    var b: [8192]u8 = undefined;
    var r = f.reader(&b);
    try std.zip.extract(d, &r, .{});
}

fn exec(j: *Job, argv: []const []const u8, cwd: []const u8) !void {
    j.argv = argv;
    j.dst = cwd;
    try command(j);
    if (j.errors > 0) return error.Canceled;
}

/// Is anything listening there? Gives up after two seconds.
fn reachable(host: []const u8, port: u16) bool {
    const Ctx = struct {
        ok: std.atomic.Value(u8) = .init(0),
        refs: std.atomic.Value(u8) = .init(2),
        ev: std.Thread.ResetEvent = .{},
        host: [256]u8 = undefined,
        len: usize,
        port: u16,
        fn drop(c: *@This()) void {
            if (c.refs.fetchSub(1, .acq_rel) == 1) gpa.destroy(c);
        }
        fn go(c: *@This()) void {
            if (std.net.tcpConnectToHost(gpa, c.host[0..c.len], c.port)) |s| {
                s.close();
                c.ok.store(1, .release);
            } else |_| {}
            c.ev.set();
            c.drop();
        }
    };
    if (host.len > 255) return false;
    const c = gpa.create(Ctx) catch return false;
    c.* = .{ .len = host.len, .port = port };
    @memcpy(c.host[0..host.len], host);
    const t = std.Thread.spawn(.{ .stack_size = 256 << 10 }, Ctx.go, .{c}) catch {
        gpa.destroy(c);
        return false;
    };
    t.detach();
    c.ev.timedWait(2 * std.time.ns_per_s) catch {};
    defer c.drop();
    return c.ok.load(.acquire) == 1;
}

/// Runs a helper program without a shell. Cancel and timeout both kill it.
fn command(j: *Job) !void {
    const a = j.alloc();
    if (j.host.len > 0) {
        const colon = std.mem.lastIndexOfScalar(u8, j.host, ':').?;
        if (!reachable(j.host[0..colon], std.fmt.parseInt(u16, j.host[colon + 1 ..], 10) catch 0)) {
            j.errors += 1;
            j.message = std.fmt.allocPrint(a, "{s} did not answer within 2 seconds", .{j.host[0..colon]}) catch "";
            return;
        }
    }
    if (!fsx.have(j.argv[0])) {
        j.errors += 1;
        j.message = std.fmt.allocPrint(a, "{s} is not installed", .{j.argv[0]}) catch "";
        return;
    }
    var env = try std.process.getEnvMap(a);
    try env.put("LC_ALL", "C.UTF-8");
    var ch = std.process.Child.init(j.argv, a);
    ch.env_map = &env;
    ch.stdin_behavior = .Pipe;
    ch.stdout_behavior = .Pipe;
    ch.stderr_behavior = .Pipe;
    ch.pgid = 0;
    if (j.dst.len > 0) ch.cwd = j.dst;
    try ch.spawn();
    const t0 = std.time.milliTimestamp();
    var out: std.ArrayList(u8) = .empty;
    var err: std.ArrayList(u8) = .empty;
    var fds = [2]posix.pollfd{ .{ .fd = ch.stdout.?.handle, .events = posix.POLL.IN, .revents = 0 }, .{ .fd = ch.stderr.?.handle, .events = posix.POLL.IN, .revents = 0 } };
    var killed: ?[]const u8 = null;
    var answered: usize = 0;
    while (fds[0].fd >= 0 or fds[1].fd >= 0) {
        _ = posix.poll(&fds, 100) catch 0;
        for (&fds, [_]*std.ArrayList(u8){ &out, &err }) |*p, l| {
            if (p.fd < 0 or p.revents == 0) continue;
            var b: [4096]u8 = undefined;
            const n = posix.read(p.fd, &b) catch 0;
            if (n == 0) p.fd = -1 else if (l.items.len < 1 << 20) try l.appendSlice(a, b[0..n]);
        }
        // gio asks for a name, a domain and a password, in that order.
        const tail = out.items[answered..];
        const which: ?usize = if (std.mem.endsWith(u8, tail, ": ")) blk: {
            const line = tail[if (std.mem.lastIndexOfScalar(u8, tail, '\n')) |i| i + 1 else 0..];
            if (std.mem.startsWith(u8, line, "User")) break :blk 0;
            if (std.mem.startsWith(u8, line, "Domain")) break :blk 1;
            if (std.mem.startsWith(u8, line, "Password")) break :blk 2;
            break :blk null;
        } else null;
        if (which) |w| {
            answered = out.items.len;
            if (w != 1 and j.secrets[w].len == 0 and killed == null) {
                killed = "a user name and password are needed";
            } else {
                ch.stdin.?.writeAll(j.secrets[w]) catch {};
                ch.stdin.?.writeAll("\n") catch {};
            }
        }
        if (std.mem.indexOf(u8, out.items, "Choice") != null and killed == null)
            killed = "this server's key is new to you; connect once with ssh in a terminal to check it";
        if (j.cancel.load(.acquire) and killed == null) killed = "canceled";
        if (j.timeout_ms > 0 and std.time.milliTimestamp() - t0 > j.timeout_ms and killed == null) killed = "no answer in time";
        if (killed != null) {
            posix.kill(-ch.id, posix.SIG.KILL) catch {};
            break;
        }
    }
    const term = ch.wait() catch std.process.Child.Term{ .Unknown = 0 };
    j.output = out.items;
    const ok = term == .Exited and term.Exited == 0;
    if (killed) |k| {
        j.errors += 1;
        j.message = k;
    } else if (!ok) {
        j.errors += 1;
        const e = std.mem.trim(u8, if (err.items.len > 0) err.items else out.items, " \r\n");
        j.message = e[0..@min(e.len, 300)];
        if (j.message.len == 0) j.message = std.fmt.allocPrint(a, "{s} failed", .{j.argv[0]}) catch "";
    }
}

// ---------------------------------------------------------------- tests

const T = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,
    arena: std.heap.ArenaAllocator,

    fn init() !T {
        var t: T = .{ .tmp = std.testing.tmpDir(.{ .iterate = true }), .root = "", .arena = .init(gpa) };
        t.root = try t.tmp.dir.realpathAlloc(t.arena.allocator(), ".");
        return t;
    }
    fn deinit(t: *T) void {
        t.tmp.cleanup();
        t.arena.deinit();
    }
    fn p(t: *T, s: []const u8) []const u8 {
        return fsx.join(t.arena.allocator(), t.root, s);
    }
    fn put(t: *T, s: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(s)) |d| try t.tmp.dir.makePath(d);
        try t.tmp.dir.writeFile(.{ .sub_path = s, .data = data });
    }
    fn expect(t: *T, s: []const u8, data: ?[]const u8) !void {
        const got = t.tmp.dir.readFileAlloc(t.arena.allocator(), s, 1 << 24) catch |e| {
            if (data == null and e == error.FileNotFound) return;
            return e;
        };
        try std.testing.expectEqualStrings(data orelse return error.ShouldBeGone, got);
    }
    fn job(t: *T, k: Kind, src: []const []const u8, dst: []const u8, pol: Answer) !*Job {
        const j = create(k);
        j.src = src;
        j.dst = dst;
        j.policy = pol;
        _ = t;
        run(j);
        return j;
    }
    fn noParts(t: *T) !void {
        var w = try t.tmp.dir.walk(gpa);
        defer w.deinit();
        while (try w.next()) |e| try std.testing.expect(std.mem.indexOf(u8, e.basename, ".penthouse-") == null);
    }
};

test "copy a tree with links, modes and times" {
    var t = try T.init();
    defer t.deinit();
    try t.put("a/x.txt", "hello");
    try t.put("a/sub/y", "deep");
    try t.put("a/empty", "");
    try t.tmp.dir.symLink("x.txt", "a/ln", .{});
    try t.tmp.dir.symLink("nowhere", "a/dead", .{});
    try t.tmp.dir.makeDir("out");
    const z = try posix.toPosixPath(t.p("a/x.txt"));
    _ = linux.chmod(&z, 0o751);
    const j = try t.job(.copy, &.{t.p("a")}, t.p("out"), .none);
    defer j.destroy();
    try std.testing.expectEqual(0, j.errors);
    try t.expect("out/a/x.txt", "hello");
    try t.expect("out/a/sub/y", "deep");
    try t.expect("out/a/empty", "");
    const s0 = fsx.lstat(t.p("a/x.txt")).?;
    const s1 = fsx.lstat(t.p("out/a/x.txt")).?;
    try std.testing.expectEqual(s0.mode, s1.mode);
    try std.testing.expectEqual(s0.mtime.sec, s1.mtime.sec);
    try std.testing.expect(linux.S.ISLNK(fsx.lstat(t.p("out/a/ln")).?.mode));
    try std.testing.expect(linux.S.ISLNK(fsx.lstat(t.p("out/a/dead")).?.mode));
    try t.noParts();
}
test "conflicts: skip, replace, keep both" {
    var t = try T.init();
    defer t.deinit();
    try t.put("a.txt", "new");
    try t.put("out/a.txt", "old");
    (try t.job(.copy, &.{t.p("a.txt")}, t.p("out"), .skip)).destroy();
    try t.expect("out/a.txt", "old");
    (try t.job(.copy, &.{t.p("a.txt")}, t.p("out"), .both)).destroy();
    try t.expect("out/a.txt", "old");
    try t.expect("out/a (2).txt", "new");
    (try t.job(.copy, &.{t.p("a.txt")}, t.p("out"), .replace)).destroy();
    try t.expect("out/a.txt", "new");
    try t.noParts();
}
test "copy onto itself makes a second copy, folder into itself is refused" {
    var t = try T.init();
    defer t.deinit();
    try t.put("a.txt", "one");
    try t.put("d/f", "1");
    (try t.job(.copy, &.{t.p("a.txt")}, t.root, .replace)).destroy();
    try t.expect("a.txt", "one");
    try t.expect("a (2).txt", "one");
    for ([_]Kind{ .copy, .move }) |k| {
        const j = try t.job(k, &.{t.p("d")}, t.p("d"), .replace);
        defer j.destroy();
        try std.testing.expectEqual(1, j.errors);
    }
    try t.expect("d/f", "1");
}
test "a folder never replaces a file, nor a file a folder" {
    var t = try T.init();
    defer t.deinit();
    try t.put("x", "file");
    try t.put("out/x/keep", "k");
    const j = try t.job(.move, &.{t.p("x")}, t.p("out"), .replace);
    defer j.destroy();
    try std.testing.expectEqual(1, j.errors);
    try t.expect("x", "file");
    try t.expect("out/x/keep", "k");
}
test "move merges folders and keeps what was skipped" {
    var t = try T.init();
    defer t.deinit();
    try t.put("d/a", "new-a");
    try t.put("d/b", "b");
    try t.put("out/d/a", "old-a");
    try t.put("out/d/c", "c");
    const j = try t.job(.move, &.{t.p("d")}, t.p("out"), .replace);
    defer j.destroy();
    try std.testing.expectEqual(0, j.errors);
    try t.expect("out/d/a", "new-a");
    try t.expect("out/d/b", "b");
    try t.expect("out/d/c", "c");
    try std.testing.expect(fsx.lstat(t.p("d")) == null);
}
test "move across drives, then undo" {
    var t = try T.init();
    defer t.deinit();
    var b: [64]u8 = undefined;
    const shm = try std.fmt.bufPrint(&b, "/dev/shm/penthouse-test-{x}", .{std.crypto.random.int(u64)});
    posix.mkdir(shm, 0o700) catch return error.SkipZigTest;
    defer std.fs.cwd().deleteTree(shm) catch {};
    const big = try gpa.alloc(u8, 3 << 20);
    defer gpa.free(big);
    std.crypto.random.bytes(big);
    try t.put("m/big", big);
    try t.put("m/s/small", "s");
    const j = try t.job(.move, &.{t.p("m")}, shm, .none);
    defer j.destroy();
    try std.testing.expectEqual(0, j.errors);
    try std.testing.expect(fsx.lstat(t.p("m")) == null);
    const u = undoJob(j.undo.?);
    defer u.destroy();
    run(u);
    try std.testing.expectEqual(0, u.errors);
    try t.expect("m/big", big);
    try t.expect("m/s/small", "s");
}
test "moved originals go only after the drive has them, and not if they changed" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath("from/in");
    try tmp.dir.makePath("to");
    for ([_][]const u8{ "from/in/a", "from/in/b", "from/c" }) |n| try tmp.dir.writeFile(.{ .sub_path = n, .data = "old" });
    const root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root);
    const j = create(.move);
    defer j.destroy();
    j.dst = fsx.join(j.alloc(), root, "to");
    j.dev = 1;
    for ([_][]const u8{ "from/in/a", "from/in/b", "from/in", "from/c", "from" }) |n| {
        const p = fsx.join(j.alloc(), root, n);
        try drop(j, p, fsx.lstat(p).?);
    }
    try tmp.dir.access("from/in/a", .{}); // nothing is deleted yet
    try tmp.dir.writeFile(.{ .sub_path = "from/c", .data = "newer" });
    try confirm(j);
    try t.expectError(error.FileNotFound, tmp.dir.access("from/in", .{}));
    try tmp.dir.access("from/c", .{});
    try t.expectEqual(1, j.errors);
    try t.expectEqual(0, j.owed.items.len);
}
test "trash, restore, undo" {
    var t = try T.init();
    defer t.deinit();
    // The temp folder may be on another drive than home; either way it must return.
    try t.put("bye é%.txt", "data");
    const src = t.p("bye é%.txt");
    const j = try t.job(.trash, &.{src}, "", .none);
    defer j.destroy();
    try std.testing.expectEqual(0, j.errors);
    try std.testing.expect(fsx.lstat(src) == null);
    const at = j.undo.?.moves.items[0].to;
    try std.testing.expectEqualStrings(src, origin(t.arena.allocator(), at).?);
    const r = try t.job(.restore, &.{at}, "", .none);
    defer r.destroy();
    try t.expect("bye é%.txt", "data");
    try std.testing.expect(fsx.lstat(j.undo.?.infos.items[0]) == null);
    const j2 = try t.job(.trash, &.{src}, "", .none);
    defer j2.destroy();
    const u = undoJob(j2.undo.?);
    defer u.destroy();
    run(u);
    try t.expect("bye é%.txt", "data");
}
test "delete does not follow links" {
    var t = try T.init();
    defer t.deinit();
    try t.put("keep/me", "safe");
    try t.put("d/x/y", "1");
    try t.tmp.dir.symLink(t.p("keep"), "d/ln", .{ .is_directory = true });
    const j = try t.job(.delete, &.{t.p("d")}, "", .none);
    defer j.destroy();
    try std.testing.expectEqual(0, j.errors);
    try t.expect("keep/me", "safe");
    try std.testing.expect(fsx.lstat(t.p("d")) == null);
}
test "batch rename can swap names" {
    var t = try T.init();
    defer t.deinit();
    try t.put("1", "one");
    try t.put("2", "two");
    const j = create(.pairs);
    defer j.destroy();
    j.pairs = &.{ .{ .from = t.p("1"), .to = t.p("2") }, .{ .from = t.p("2"), .to = t.p("1") } };
    run(j);
    try std.testing.expectEqual(0, j.errors);
    try t.expect("1", "two");
    try t.expect("2", "one");
}
test "archives round trip" {
    var t = try T.init();
    defer t.deinit();
    try t.put("-odd name/f.txt", "zip me");
    const kinds = [_]struct { Kind, []const u8 }{ .{ .targz, "-odd name.tar.gz" }, .{ .zip, "-odd name.zip" } };
    for (kinds) |c| {
        if (c[0] == .zip and !fsx.have("zip")) continue;
        const j = try t.job(c[0], &.{t.p("-odd name")}, t.root, .none);
        defer j.destroy();
        try std.testing.expectEqualStrings("", j.message);
        try t.tmp.dir.makePath("ex");
        const e = try t.job(.extract, &.{t.p(c[1])}, t.p("ex"), .none);
        defer e.destroy();
        try std.testing.expectEqualStrings("", e.message);
        try t.expect("ex/-odd name/-odd name/f.txt", "zip me");
        try t.tmp.dir.deleteTree("ex");
    }
}
test "unreachable host gives up in two seconds" {
    const t0 = std.time.milliTimestamp();
    try std.testing.expect(!reachable("10.255.255.1", 445));
    try std.testing.expect(std.time.milliTimestamp() - t0 < 2600);
}
