//! Program state and everything the user can do. Drawing is in ui.zig, and
//! window events in ../editor.zig.
const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const X = @import("../x11.zig");
const fsx = @import("../fsx.zig");
const dbus = @import("../dbus.zig");
const conf = @import("conf.zig");
const setup = @import("setup.zig");
const doc = @import("doc.zig");
const md = @import("md.zig");
const hl = @import("hl.zig");
const ui = @import("ui.zig");
const edit = @import("../edit.zig");
const gfx = @import("../gfx.zig");
pub const Doc = doc.Doc;
pub const gpa = std.heap.smp_allocator;
const List = std.ArrayList;

pub var x: X = undefined;
pub var now: i64 = 0; // ms
pub var dirty = true;
pub var quitting = false;
/// Freed after every frame.
pub var frame: std.heap.ArenaAllocator = .init(gpa);
pub fn tmp(comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(frame.allocator(), f, args) catch "";
}

pub var docs: List(*Doc) = .empty;
pub var active: usize = 0;
pub fn cur() *Doc {
    return docs.items[active];
}
pub const Focus = enum { text, find, replace, prompt };
pub var focus: Focus = .text;
pub const Overlay = enum { none, menu, ask, prompt };
pub var overlay: Overlay = .none;
/// The cursor moved, so the next frame scrolls to it.
pub var reveal = false;
pub var typed_at: i64 = 0;

pub fn title(d: *const Doc) []const u8 {
    if (d.path.len > 0) return fsx.base(d.path);
    return if (d.untitled < 2) "Untitled" else tmp("Untitled {d}", .{d.untitled});
}
/// Whether closing would lose something.
pub fn unsaved(d: *const Doc) bool {
    return d.dirty() and !(d.path.len == 0 and d.buf.items.len == 0);
}

// ---------------------------------------------------------------- messages

pub var toast: []const u8 = "";
pub var toast_until: i64 = 0;
pub fn say(comptime f: []const u8, args: anytype) void {
    gpa.free(toast);
    toast = std.fmt.allocPrint(gpa, f, args) catch "";
    toast_until = now + 3000 + @as(i64, @intCast(toast.len)) * 40;
    dirty = true;
}

pub const Why = enum { close, changed, overwrite, denied };
pub var ask: struct { why: Why = .close, id: u32 = 0, sel: usize = 0, title: []const u8 = "", body: []const u8 = "", buttons: [3][]const u8 = @splat("") } = .{};
fn question(reason: Why, d: *Doc, comptime t: []const u8, body: []const u8, buttons: [3][]const u8) void {
    gpa.free(ask.title);
    ask = .{ .why = reason, .id = d.id, .title = std.fmt.allocPrint(gpa, t, .{title(d)}) catch "", .body = body, .buttons = buttons };
    overlay = .ask;
    dirty = true;
}
fn byId(id: u32) ?*Doc {
    for (docs.items) |d| if (d.id == id) return d;
    return null;
}
/// What happens once the question of a save is settled.
var closing: enum { no, tab, all } = .no;

pub fn answer(b: usize) void {
    const reason = ask.why;
    overlay = .none;
    dirty = true;
    const d = byId(ask.id) orelse return;
    const last = b >= 2 or ask.buttons[b + 1].len == 0; // the last button always cancels
    switch (reason) {
        .close => switch (b) {
            0 => save(d),
            1 => {
                drop(d);
                goOn();
            },
            else => closing = .no,
        },
        .changed => if (b == 0) reload(d) else {
            d.ignored = doc.stamp(d.path);
        },
        .overwrite => if (last) {
            closing = .no;
        } else if (b == 0) write(d, d.path) else pick(.save, d),
        .denied => if (b == 0) pick(.save, d) else {
            closing = .no;
        },
    }
}

// ---------------------------------------------------------------- opening and closing

var next_id: u32 = 1;
fn add(d: *Doc) void {
    d.id = next_id;
    next_id += 1;
    docs.append(gpa, d) catch @panic("oom");
    show(docs.items.len - 1);
}
pub fn show(i: usize) void {
    active = i;
    focus = .text;
    typed_at = now;
    dirty = true;
    retitle();
    checkDisk();
}
pub fn blank() void {
    const d = Doc.init();
    var n: u32 = 1;
    while (for (docs.items) |o| {
        if (o.path.len == 0 and o.untitled == n) break true;
    } else false) n += 1;
    d.untitled = n;
    add(d);
}
var titled: []const u8 = "";
pub fn retitle() void {
    if (docs.items.len == 0) return;
    const t = std.fmt.allocPrint(gpa, "{s}{s} - Den Text Editor", .{ if (unsaved(cur())) "• " else "", title(cur()) }) catch return;
    if (std.mem.eql(u8, t, titled)) return gpa.free(t);
    gpa.free(titled);
    titled = t;
    x.setTitle(t);
}
pub fn why(e: anyerror) []const u8 {
    return switch (e) {
        error.FileNotFound => "it doesn't exist",
        error.AccessDenied, error.PermissionDenied => "you don't have permission",
        error.IsDir => "it is a folder",
        error.NotAFile => "it is not a regular file",
        error.NotText => "it is not a text file",
        error.FileTooBig => "it is larger than 1 GB",
        error.NoSpaceLeft, error.DiskQuota => "the drive is full",
        error.ReadOnlyFileSystem => "the drive is read-only",
        error.InputOutput => "the drive reported an error",
        else => @errorName(e),
    };
}
/// Opens a file, or shows it when it is open already.
pub fn open(path: []const u8) bool {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const real = std.fs.cwd().realpath(path, &b) catch path;
    for (docs.items, 0..) |d, i| {
        if (d.path.len == 0) continue;
        var b2: [std.fs.max_path_bytes]u8 = undefined;
        if (std.mem.eql(u8, std.fs.cwd().realpath(d.path, &b2) catch d.path, real)) {
            show(i);
            return true;
        }
    }
    const d = Doc.init();
    d.load(path) catch |e| {
        if (e == error.FileNotFound and fsx.isDir(fsx.parent(path))) {
            // Like other editors: naming a new file starts it.
            d.path = fsx.dupe(path);
            d.lang = hl.of(fsx.base(path), "");
            d.saved = null;
        } else {
            say("Couldn't open {s}: {s}", .{ fsx.base(path), why(e) });
            d.deinit();
            return false;
        }
    };
    d.reading = d.lang.kind == .markdown and conf.s.read_first and d.buf.items.len > 0 and d.buf.items.len < md_max;
    makeWay();
    add(d);
    if (d.binary) say("This is not a text file, so its bytes are shown and can't be changed", .{});
    return true;
}
/// An untouched empty tab goes when something real opens.
fn makeWay() void {
    if (docs.items.len != 1) return;
    const o = docs.items[0];
    if (o.path.len == 0 and !unsaved(o)) remove(0);
}
pub const md_max = 4 << 20;

var closed: List([]const u8) = .empty;
fn remove(i: usize) void {
    const d = docs.orderedRemove(i);
    if (d.path.len > 0) closed.append(gpa, fsx.dupe(d.path)) catch {};
    ui.forget(d.id);
    forgetBackup(d);
    d.deinit();
    if (active > i or active >= docs.items.len) active -|= 1;
    dirty = true;
}
fn drop(d: *Doc) void {
    for (docs.items, 0..) |o, i| if (o == d) return remove(i);
}
pub fn closeTab(i: usize) void {
    closing = .tab;
    const d = docs.items[i];
    if (unsaved(d)) {
        show(i);
        return askClose(d);
    }
    remove(i);
    goOn();
}
fn askClose(d: *Doc) void {
    question(.close, d, "Save changes to {s}?", "Changes you don't save are lost.", .{ "Save", "Don't save", "Cancel" });
}
pub fn quit() void {
    closing = .all;
    goOn();
}
/// Carries on closing after a tab is dealt with.
fn goOn() void {
    const c = closing;
    closing = .no;
    if (c == .all) {
        for (docs.items, 0..) |d, i| if (unsaved(d)) {
            show(i);
            closing = .all;
            return askClose(d);
        };
        for (docs.items) |d| forgetBackup(d);
        quitting = true;
        return;
    }
    if (docs.items.len == 0) {
        if (c == .tab) quitting = true else blank();
        return;
    }
    show(active);
}

// ---------------------------------------------------------------- saving

pub fn save(d: *Doc) void {
    if (d.path.len == 0) return pick(.save, d);
    if ((d.disk == null or d.changedOnDisk() != .no) and doc.stamp(d.path) != null) {
        return question(.overwrite, d, "{s} was changed by another program", "Saving now replaces those changes with yours.", .{ "Save anyway", "Save as...", "Cancel" });
    }
    write(d, d.path);
}
fn write(d: *Doc, to: []const u8) void {
    const enc = d.enc;
    d.save(to) catch |e| switch (e) {
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => return question(.denied, d, "You can't save {s} there", "You don't have permission to change it. You can save a copy somewhere else.", .{ "Save as...", "Cancel", "" }),
        else => {
            closing = .no;
            return say("Couldn't save {s}: {s}. Your text is still here", .{ fsx.base(to), why(e) });
        },
    };
    forgetBackup(d);
    retitle();
    if (closing != .no) {
        if (closing == .tab) drop(d);
        return goOn();
    }
    if (enc != d.enc) say("Saved {s} as UTF-8, because its old format can't hold every character in it", .{title(d)}) else say("Saved {s}", .{title(d)});
}
fn reload(d: *Doc) void {
    const p = fsx.dupe(d.path);
    defer gpa.free(p);
    d.load(p) catch |e| return say("Couldn't read {s} again: {s}", .{ title(d), why(e) });
    reveal = false;
    retitle();
}
/// Another program may have changed the file while we weren't looking.
pub fn checkDisk() void {
    if (overlay != .none or docs.items.len == 0) return;
    const d = cur();
    switch (d.changedOnDisk()) {
        .no => {},
        .gone => {
            say("{s} was moved or deleted. Save to put it back", .{title(d)});
            d.disk = null;
            d.saved = null;
            retitle();
        },
        .changed => if (unsaved(d)) question(.changed, d, "{s} was changed by another program", "Load its version, or keep the text you have here?", .{ "Load it", "Keep mine", "" }) else reload(d),
    }
}

// ---------------------------------------------------------------- unsaved text survives a crash

fn backupPath(a: std.mem.Allocator, d: *const Doc) []const u8 {
    return std.fmt.allocPrint(a, "{s}/{d}-{d}", .{ conf.stateDir(), linux.getpid(), d.id }) catch "";
}
fn forgetBackup(d: *Doc) void {
    if (d.backup_rev != 0) std.fs.cwd().deleteFile(backupPath(frame.allocator(), d)) catch {};
    d.backup_rev = 0;
    d.backup_due = 0;
}
fn backup(d: *Doc) void {
    d.backup_due = 0;
    d.backup_rev = d.rev;
    const data = std.fmt.allocPrint(gpa, "{s}\n{d}\n{s}", .{ d.path, d.cur, d.text() }) catch return;
    defer gpa.free(data);
    std.fs.cwd().makePath(conf.stateDir()) catch return;
    const p = backupPath(frame.allocator(), d);
    const t = tmp("{s}.new", .{p});
    std.fs.cwd().writeFile(.{ .sub_path = t, .data = data, .flags = .{ .mode = 0o600 } }) catch return;
    std.fs.cwd().rename(t, p) catch {};
}
/// Writes what is due. Returns when to come back.
pub fn backups(all: bool) i64 {
    var next: i64 = std.math.maxInt(i64);
    for (docs.items) |d| {
        if (!unsaved(d)) {
            if (d.backup_rev != 0) forgetBackup(d);
            continue;
        }
        if (d.backup_rev == d.rev or d.buf.items.len > 64 << 20) continue;
        if (d.backup_due == 0) d.backup_due = now + 2000;
        if (all or now >= d.backup_due) backup(d) else next = @min(next, d.backup_due);
    }
    return next;
}
pub fn recover() void {
    var dir = std.fs.cwd().openDir(conf.stateDir(), .{ .iterate = true }) catch return;
    defer dir.close();
    var it = dir.iterate();
    var n: usize = 0;
    var last: []const u8 = "";
    while (it.next() catch null) |e| {
        const dash = std.mem.indexOfScalar(u8, e.name, '-') orelse continue;
        const pid = std.fmt.parseInt(i32, e.name[0..dash], 10) catch continue;
        if (std.mem.endsWith(u8, e.name, ".new")) continue;
        // Another window that is still running looks after its own.
        var b: [std.fs.max_path_bytes]u8 = undefined;
        const who = posix.readlink(tmp("/proc/{d}/exe", .{pid}), &b) catch "";
        if (pid == linux.getpid() or std.mem.indexOf(u8, fsx.base(who), "den-text-editor") != null) continue;
        const data = dir.readFileAlloc(gpa, e.name, doc.max_size) catch continue;
        defer gpa.free(data);
        const l1 = std.mem.indexOfScalar(u8, data, '\n') orelse continue;
        const l2 = std.mem.indexOfScalarPos(u8, data, l1 + 1, '\n') orelse continue;
        const d = Doc.init();
        if (l1 > 0) d.load(data[0..l1]) catch {
            d.path = fsx.dupe(data[0..l1]);
            d.lang = hl.of(fsx.base(d.path), "");
        };
        if (d.path.len == 0) d.untitled = 1 + @as(u32, @intCast(n));
        d.change(0, d.buf.items.len, data[l2 + 1 ..], .other, now);
        d.cur = @min(d.buf.items.len, std.fmt.parseInt(usize, data[l1 + 1 .. l2], 10) catch 0);
        while (d.cur < d.buf.items.len and d.buf.items[d.cur] & 0xc0 == 0x80) d.cur += 1;
        d.sel = d.cur;
        makeWay();
        add(d);
        backup(d);
        dir.deleteFile(e.name) catch {};
        last = title(d);
        n += 1;
    }
    if (n == 1) say("Brought back unsaved changes to {s}", .{last});
    if (n > 1) say("Brought back unsaved changes in {d} files", .{n});
}

// ---------------------------------------------------------------- choosing files

/// Den Penthouse's own picker, or a line to type a path when it isn't here.
pub var picking: struct { fd: i32 = -1, pid: i32 = 0, id: u32 = 0, save: bool = false, got: List(u8) = .empty } = .{};
pub var prompt: edit.Edit = .{};
pub var prompt_for: enum { open, save, line } = .open;
var prompt_id: u32 = 0;

fn startDir(d: *Doc) []const u8 {
    if (d.path.len > 0) return fsx.parent(d.path);
    for (docs.items) |o| if (o.path.len > 0) return fsx.parent(o.path);
    const h = posix.getenv("HOME") orelse "/";
    const docs_dir = tmp("{s}/Documents", .{h});
    return if (fsx.isDir(docs_dir)) docs_dir else h;
}
fn pick(what: enum { open, save }, d: *Doc) void {
    if (picking.fd >= 0) return say("A file window is open already", .{});
    const a = frame.allocator();
    const dir = startDir(d);
    const name = if (d.path.len > 0) fsx.base(d.path) else tmp("{s}.txt", .{title(d)});
    if (fsx.have("penthouse")) {
        var w: dbus.Writer = .{ .a = a };
        w.str("/");
        w.str("den-text-editor");
        w.str(tmp("x11:{x}", .{x.win}));
        w.str(if (what == .open) "Open files" else "Save as");
        const l = w.begin(8);
        if (what == .open) {
            w.entry("multiple", "b");
            w.u32_(1);
        } else {
            w.entry("current_name", "s");
            w.str(name);
        }
        w.entry("current_folder", "ay");
        const b = w.begin(1);
        w.b.appendSlice(a, dir) catch return;
        w.byte(0);
        w.end(b);
        w.end(l);
        if (startPicker(if (what == .open) "OpenFile" else "SaveFile", w.b.items)) {
            picking.id = d.id;
            picking.save = what == .save;
            return;
        } else |_| {}
    }
    prompt_for = if (what == .open) .open else .save;
    prompt_id = d.id;
    prompt.set(if (what == .open) tmp("{s}/", .{dir}) else tmp("{s}/{s}", .{ dir, name }));
    overlay = .prompt;
    focus = .prompt;
}
fn startPicker(method: [:0]const u8, body: []const u8) !void {
    const in = try posix.memfd_create("request", linux.MFD.CLOEXEC);
    defer posix.close(in);
    const f: std.fs.File = .{ .handle = in };
    try f.writeAll(body);
    try f.seekTo(0);
    const out = try posix.pipe2(.{ .CLOEXEC = true });
    defer posix.close(out[1]);
    errdefer posix.close(out[0]);
    const av = [_:null]?[*:0]const u8{ "penthouse", "--pick", method };
    const pid = try posix.fork();
    if (pid == 0) {
        posix.dup2(in, 0) catch linux.exit(1);
        posix.dup2(out[1], 1) catch linux.exit(1);
        const none = posix.sigemptyset();
        posix.sigprocmask(posix.SIG.SETMASK, &none, null);
        _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), posix.SIG.TERM, 0, 0, 0);
        posix.execvpeZ("penthouse", &av, @ptrCast(std.c.environ)) catch {};
        linux.exit(1);
    }
    picking.fd = out[0];
    picking.pid = pid;
    picking.got.clearRetainingCapacity();
}
/// The picker wrote something or is done.
pub fn pickerNews() void {
    var b: [8192]u8 = undefined;
    const n = posix.read(picking.fd, &b) catch 0;
    if (n > 0) return picking.got.appendSlice(gpa, b[0..n]) catch {};
    posix.close(picking.fd);
    picking.fd = -1;
    _ = posix.waitpid(picking.pid, 0);
    const paths = readAnswer(picking.got.items) catch &.{};
    if (!picking.save) {
        for (paths) |p| _ = open(p);
        return;
    }
    const d = byId(picking.id) orelse return;
    if (paths.len == 0) {
        closing = .no;
        return;
    }
    write(d, paths[0]); // the picker has asked about replacing
}
fn readAnswer(d: []const u8) ![][]const u8 {
    var r: dbus.Reader = .{ .d = d };
    if (try r.u32_() != 0) return &.{};
    const e = try r.array(8);
    while (r.i < e) {
        try r.pad(8);
        const k = try r.str();
        const s = try r.sig();
        if (!std.mem.eql(u8, k, "uris")) {
            _ = try r.skip(s, 0);
            continue;
        }
        const z = try r.array(4);
        var all: List(u8) = .empty;
        while (r.i < z) try all.print(frame.allocator(), "{s}\n", .{try r.str()});
        return fsx.parseUris(frame.allocator(), all.items);
    }
    return &.{};
}
pub fn submitPrompt() void {
    const s = std.mem.trim(u8, prompt.text(), " ");
    if (s.len == 0) return cancelPrompt();
    if (prompt_for == .line) {
        cancelPrompt();
        const d = cur();
        if (d.bytes) {
            const n = std.fmt.parseInt(usize, s, 0) catch return say("Type a number, like 512 or 0x200", .{});
            return moveTo(@min(n, d.buf.items.len -| 1), false);
        }
        var it = std.mem.tokenizeAny(u8, s, ":, ");
        const l = std.fmt.parseInt(usize, it.next() orelse return, 10) catch return say("Type a line number", .{});
        const at = @min(l -| 1, d.lines.items.len - 1);
        var p: usize = d.lines.items[at];
        var c = (std.fmt.parseInt(usize, it.next() orelse "1", 10) catch 1) -| 1;
        while (c > 0 and p < d.lineEnd(at)) : (c -= 1) p = d.step(p, true, false);
        moveTo(p, false);
        return;
    }
    const a = frame.allocator();
    const h = posix.getenv("HOME") orelse "/";
    const p = std.fs.path.resolvePosix(a, &.{ h, if (std.mem.startsWith(u8, s, "~/")) s[2..] else s }) catch return;
    if (prompt_for == .open) {
        if (open(p)) cancelPrompt();
        return;
    }
    const d = byId(prompt_id) orelse return cancelPrompt();
    if (!std.mem.eql(u8, p, d.path) and fsx.lstat(p) != null) return say("{s} exists already. Choose another name", .{fsx.base(p)});
    overlay = .none;
    focus = .text;
    write(d, p);
}
pub fn cancelPrompt() void {
    overlay = .none;
    focus = .text;
    closing = .no;
    dirty = true;
}

// ---------------------------------------------------------------- editing

pub fn locked(d: *Doc) bool {
    if (d.binary) {
        say("This is not a text file, so it can't be changed here", .{});
        return true;
    }
    if (d.reading) {
        say("Press Edit to change the text", .{});
        return true;
    }
    return false;
}
/// After any change or move.
pub fn touched() void {
    typed_at = now;
    reveal = true;
    dirty = true;
    retitle();
}
pub fn typeText(s: []const u8, kind: doc.Kind) void {
    const d = cur();
    if (locked(d)) return;
    d.insert(s, kind, now);
    touched();
}
pub fn moveTo(p: usize, extend: bool) void {
    const d = cur();
    d.cur = p;
    if (!extend) d.sel = p;
    d.want_x = -1;
    d.joinable = false;
    touched();
}
pub fn erase(right: bool, word: bool) void {
    const d = cur();
    if (locked(d)) return;
    if (d.cur == d.sel) {
        d.sel = d.step(d.cur, right, word);
        // Backspace in leading spaces goes back one level.
        const ls = d.lines.items[d.lineOf(d.cur)];
        const u = d.indent();
        if (!right and !word and u[0] == ' ' and d.cur - ls >= u.len and std.mem.indexOfNone(u8, d.text()[ls..d.cur], " ") == null)
            d.sel = d.cur - ((d.cur - ls - 1) % u.len + 1);
        if (d.sel == d.cur) return;
        const r = d.range();
        const back = d.cur;
        d.cur = back;
        d.change(r[0], r[1] - r[0], "", .erase, now);
        d.cur = r[0];
        d.sel = r[0];
        d.want_x = -1;
    } else d.insert("", .other, now);
    touched();
}
pub fn enter() void {
    const d = cur();
    if (locked(d)) return;
    const r = d.range();
    const l = d.lineOf(r[0]);
    const s = d.text()[d.lines.items[l]..r[0]];
    const ws = s[0 .. s.len - std.mem.trimLeft(u8, s, " \t").len];
    d.insert(tmp("\n{s}", .{ws}), .type, now);
    touched();
}
/// First and last line the selection touches.
fn span(d: *Doc) [2]usize {
    const r = d.range();
    const a = d.lineOf(r[0]);
    var b = d.lineOf(r[1]);
    if (b > a and r[1] == d.lines.items[b]) b -= 1;
    return .{ a, b };
}
/// Rewrites the selected lines and keeps them selected.
fn rewrite(d: *Doc, comptime f: fn (*List(u8), []const u8) void) void {
    if (locked(d)) return;
    const l = span(d);
    const a = d.lines.items[l[0]];
    const e = d.lineEnd(l[1]);
    var out: List(u8) = .empty;
    for (l[0]..l[1] + 1) |i| {
        if (i > l[0]) out.append(frame.allocator(), '\n') catch return;
        f(&out, d.line(i));
    }
    if (std.mem.eql(u8, out.items, d.text()[a..e])) return;
    const one = d.cur == d.sel;
    const from_end = d.buf.items.len - d.cur;
    d.change(a, e - a, out.items, .other, now);
    if (one) {
        d.cur = @max(a, d.buf.items.len -| from_end);
        d.sel = d.cur;
    } else {
        d.sel = a;
        d.cur = a + out.items.len;
    }
    d.want_x = -1;
    touched();
}
var unit: []const u8 = "";
pub fn tab(back: bool) void {
    const d = cur();
    if (locked(d)) return;
    unit = d.indent();
    if (back) return rewrite(d, struct {
        fn f(o: *List(u8), l: []const u8) void {
            var n: usize = 0;
            if (l.len > 0 and l[0] == '\t') n = 1 else while (n < l.len and l[n] == ' ' and n < @max(unit.len, @as(usize, if (unit[0] == '\t') 4 else 1))) n += 1;
            o.appendSlice(frame.allocator(), l[n..]) catch {};
        }
    }.f);
    const s = span(d);
    if (s[0] != s[1]) return rewrite(d, struct {
        fn f(o: *List(u8), l: []const u8) void {
            if (l.len > 0) o.appendSlice(frame.allocator(), unit) catch {};
            o.appendSlice(frame.allocator(), l) catch {};
        }
    }.f);
    const col = d.range()[0] - d.lines.items[s[0]];
    typeText(if (unit[0] == ' ') unit[0 .. unit.len - col % unit.len] else unit, .type);
}
var mark_line: []const u8 = "";
var mark_off = false;
fn comment(d: *Doc) void {
    if (d.lang.line.len == 0) return say("{s} has no comment lines", .{d.lang.name});
    mark_line = d.lang.line[0];
    const s = span(d);
    mark_off = true;
    for (s[0]..s[1] + 1) |i| {
        const t = std.mem.trimLeft(u8, d.line(i), " \t");
        if (t.len > 0 and !std.mem.startsWith(u8, t, mark_line)) mark_off = false;
    }
    rewrite(d, struct {
        fn f(o: *List(u8), l: []const u8) void {
            const a = frame.allocator();
            const t = std.mem.trimLeft(u8, l, " \t");
            o.appendSlice(a, l[0 .. l.len - t.len]) catch {};
            if (t.len == 0) return;
            if (mark_off) {
                const r = t[@min(mark_line.len, t.len)..];
                o.appendSlice(a, if (r.len > 0 and r[0] == ' ') r[1..] else r) catch {};
            } else o.print(a, "{s}{s}{s}", .{ mark_line, if (mark_line[mark_line.len - 1] == ' ') "" else " ", t }) catch {};
        }
    }.f);
}
fn duplicate(d: *Doc) void {
    if (locked(d)) return;
    const r = d.range();
    if (r[0] != r[1]) {
        const s = frame.allocator().dupe(u8, d.selected()) catch return;
        d.change(r[1], 0, s, .other, now);
        d.sel = r[1];
        d.cur = r[1] + s.len;
    } else {
        const l = d.lineOf(d.cur);
        const s = tmp("\n{s}", .{d.line(l)});
        d.change(d.lineEnd(l), 0, s, .other, now);
        d.cur += s.len;
        d.sel = d.cur;
    }
    touched();
}
fn moveLines(d: *Doc, up: bool) void {
    if (locked(d)) return;
    const l = span(d);
    if (if (up) l[0] == 0 else l[1] + 1 >= d.lines.items.len) return;
    const a = d.lines.items[if (up) l[0] - 1 else l[0]];
    const e = d.lineEnd(if (up) l[1] else l[1] + 1);
    const block = d.text()[d.lines.items[l[0]]..d.lineEnd(l[1])];
    const other = d.line(if (up) l[0] - 1 else l[1] + 1);
    const s = if (up) tmp("{s}\n{s}", .{ block, other }) else tmp("{s}\n{s}", .{ other, block });
    const by = other.len + 1;
    d.change(a, e - a, s, .other, now);
    if (up) {
        d.cur -= by;
        d.sel -= by;
    } else {
        d.cur = @min(d.cur + by, d.buf.items.len);
        d.sel = @min(d.sel + by, d.buf.items.len);
    }
    touched();
}

// ---------------------------------------------------------------- clipboard

pub var clip: []const u8 = "";
pub var owns_clip = false;
pub fn setClip(s: []const u8) void {
    const n = fsx.dupe(s);
    gpa.free(clip);
    clip = n;
    owns_clip = true;
    x.own(x.atom("CLIPBOARD"), 0);
}
pub fn picked() []const u8 {
    const d = cur();
    return if (d.reading) ui.pageSelection() else d.selected();
}
pub fn paste(s: []const u8) void {
    const a = frame.allocator();
    const clean = if (std.unicode.utf8ValidateSlice(s)) s else std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf8(s)}) catch return;
    if (field()) |e| {
        const t = std.mem.trim(u8, clean, "\r\n");
        e.insert(t[0 .. std.mem.indexOfAny(u8, t, "\r\n") orelse t.len]);
        return fieldChanged();
    }
    const t = a.dupe(u8, clean) catch return;
    const n = std.mem.replace(u8, t, "\r\n", "\n", t);
    typeText(t[0 .. t.len - n], .other);
}
/// The one-line field being typed in, if any.
pub fn field() ?*edit.Edit {
    return switch (focus) {
        .text => null,
        .find => &find,
        .replace => &repl,
        .prompt => &prompt,
    };
}

/// The selection as other programs get it. Bytes go as the column they were
/// picked in shows them: "7F 45 4C 46" or ".ELF".
pub fn copied() []const u8 {
    const s = picked();
    if (!cur().bytes) return s;
    const a = frame.allocator();
    if (ui.in_chars) {
        const o = a.alloc(u8, s.len) catch return "";
        for (o, s) |*t, b| t.* = if (b >= 0x20 and b < 0x7f) b else '.';
        return o;
    }
    const o = a.alloc(u8, s.len * 3) catch return "";
    for (s, 0..) |b, i| o[i * 3 ..][0..3].* = std.fmt.hex(b) ++ " ".*;
    for (o) |*t| t.* = std.ascii.toUpper(t.*);
    return o[0..o.len -| 1];
}
/// What is typed as "7f 45 4c" or "0x7f454c" looks for those bytes.
fn hexBytes(q: []const u8, out: []u8) ?[]const u8 {
    const marked = std.mem.startsWith(u8, q, "0x");
    if (!marked and (q.len < 5 or q[2] != ' ')) return null;
    var n: usize = 0;
    var i: usize = if (marked) 2 else 0;
    while (i < q.len) {
        if (q[i] == ' ') {
            i += 1;
            continue;
        }
        if (i + 2 > q.len or n == out.len) return null;
        out[n] = std.fmt.parseInt(u8, q[i..][0..2], 16) catch return null;
        n += 1;
        i += 2;
    }
    return if (n > 0) out[0..n] else null;
}

// ---------------------------------------------------------------- find and replace

pub var find_open = false;
pub var repl_open = false;
pub var find: edit.Edit = .{};
pub var repl: edit.Edit = .{};
pub var match_case = false;
pub var hits: List([2]u32) = .empty;
var hits_key: u64 = 0;
var find_from: usize = 0;
const most_hits = 200_000;

/// What is being searched: the text, or the page as shown.
fn haystack() []const u8 {
    const d = cur();
    return if (d.reading) ui.pageText() else d.text();
}
pub fn matches() [][2]u32 {
    var q = find.text();
    if (!find_open or q.len == 0) return &.{};
    const d = cur();
    var raw: [256]u8 = undefined;
    const hex = if (d.bytes) hexBytes(q, &raw) else null;
    if (hex) |b| q = b;
    var h = std.hash.Wyhash.init(@intFromBool(match_case));
    h.update(q);
    h.update(std.mem.asBytes(&[5]u32{ d.id, d.rev, @intFromBool(d.reading), ui.pageStamp(), @intFromBool(hex != null) }));
    const key = h.final();
    if (key == hits_key) return hits.items;
    hits_key = key;
    hits.clearRetainingCapacity();
    const s = haystack();
    var i: usize = 0;
    while (hits.items.len < most_hits) {
        i = (if (match_case or hex != null) std.mem.indexOfPos(u8, s, i, q) else std.ascii.indexOfIgnoreCasePos(s, i, q)) orelse break;
        hits.append(gpa, .{ @intCast(i), @intCast(i + q.len) }) catch break;
        i += q.len;
    }
    return hits.items;
}
/// Index of the first match that starts at or after `p`.
pub fn firstHit(l: []const [2]u32, p: usize) usize {
    var lo: usize = 0;
    var hi = l.len;
    while (lo < hi) {
        const m = (lo + hi) / 2;
        if (l[m][0] < p) lo = m + 1 else hi = m;
    }
    return lo;
}
pub fn fieldChanged() void {
    typed_at = now;
    dirty = true;
    if (focus != .find) return;
    const l = matches();
    if (l.len > 0) select(l[firstHit(l, find_from) % l.len]);
}
fn place() [2]usize {
    return if (cur().reading) ui.pageRange() else cur().range();
}
fn select(m: [2]u32) void {
    const d = cur();
    if (d.reading) ui.pageSelect(m[0], m[1]) else {
        d.sel = m[0];
        d.cur = m[1];
        d.want_x = -1;
        reveal = true;
    }
    dirty = true;
}
fn openFind(with_replace: bool) void {
    const was = find_open;
    const n = picked().len;
    const s = if (n > 0 and n < 200) copied() else "";
    if (s.len > 0 and s.len < 200 and std.mem.indexOfScalar(u8, s, '\n') == null) find.set(s);
    find_open = true;
    if (with_replace) {
        if (cur().reading) read(false);
        repl_open = true;
    } else if (!was) repl_open = false;
    focus = .find;
    find.all();
    find_from = place()[0];
    typed_at = now;
}
pub fn closeFind() void {
    find_open = false;
    focus = .text;
    dirty = true;
}
pub fn findNext(back: bool) void {
    if (find.text().len == 0) return openFind(false);
    if (!find_open) find_open = true;
    const l = matches();
    if (l.len == 0) return say("\"{s}\" isn't in this file", .{find.text()});
    const p = place();
    if (back) {
        const k = firstHit(l, p[0]);
        select(l[if (k == 0) l.len - 1 else k - 1]);
    } else select(l[firstHit(l, @max(p[1], p[0] + @intFromBool(p[0] != p[1]))) % l.len]);
    find_from = place()[0];
}
pub fn replaceOne() void {
    const d = cur();
    if (locked(d)) return;
    const l = matches();
    const r = d.range();
    const k = firstHit(l, r[0]);
    if (k < l.len and l[k][0] == r[0] and l[k][1] == r[1]) {
        d.insert(repl.text(), .other, now);
        retitle();
    }
    if (matches().len > 0) findNext(false);
}
pub fn replaceAll() void {
    const d = cur();
    if (locked(d)) return;
    const l = matches();
    if (l.len == 0) return;
    const n = l.len;
    const a = l[0][0];
    const e = l[n - 1][1];
    var out: List(u8) = .empty;
    defer out.deinit(gpa);
    var at: usize = a;
    for (l) |m| {
        out.appendSlice(gpa, d.text()[at..m[0]]) catch return;
        out.appendSlice(gpa, repl.text()) catch return;
        at = m[1];
    }
    d.change(a, e - a, out.items, .other, now);
    d.cur = a + out.items.len;
    d.sel = d.cur;
    touched();
    say("Replaced {d}{s}", .{ n, if (n == most_hits) ". There may be more, so press it again" else "" });
}

// ---------------------------------------------------------------- reading view

pub fn read(on: bool) void {
    const d = cur();
    if (d.reading == on) return;
    if (d.lang.kind != .markdown) return;
    if (on and d.buf.items.len > md_max) return say("This file is too large to show formatted", .{});
    if (on) {
        // Keep the place: where the cursor is, or else the top line.
        const at = d.lines.items[d.top];
        d.reading = true;
        ui.pageScrollTo(at);
    } else {
        const at = ui.pageTop();
        d.reading = false;
        d.top = d.lineOf(@min(at, d.buf.items.len));
        d.top_row = 0;
        if (d.lineOf(d.cur) < d.top or d.lineOf(d.cur) > d.top + 30) {
            d.cur = d.lines.items[d.top];
            d.sel = d.cur;
        }
    }
    focus = .text;
    typed_at = now;
    dirty = true;
}
/// Switches a file that isn't text between its bytes and the text in it.
fn showBytes(d: *Doc) void {
    d.as_text = d.bytes;
    d.cur = 0;
    d.top = 0;
    d.top_row = 0;
    d.left = 0;
    reload(d);
    focus = .text;
    typed_at = now;
}
pub fn follow(url: []const u8) void {
    const a = frame.allocator();
    const d = cur();
    if (std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "mailto:")) {
        if (!fsx.launch(&.{ "xdg-open", url }, null)) say("Couldn't open {s}", .{url});
        return;
    }
    const hash = std.mem.indexOfScalar(u8, url, '#') orelse url.len;
    if (hash == 0) {
        if (!ui.pageAnchor(fsx.uriDecode(a, url[1..]))) say("There is no such heading here", .{});
        return;
    }
    var p: []const u8 = fsx.uriDecode(a, url[0..hash]);
    if (std.mem.startsWith(u8, p, "file://")) p = p[7..];
    if (std.mem.indexOf(u8, p, ":") != null and p[0] != '/' and p[0] != '.') return say("This kind of link isn't opened: {s}", .{url});
    p = std.fs.path.resolvePosix(a, &.{ if (d.path.len > 0) fsx.parent(d.path) else "/", p }) catch return;
    if (fsx.stat(p) == null) return say("{s} isn't there", .{p});
    const dir = fsx.isDir(p);
    const text_file = hl.of(fsx.base(p), "") != &hl.plain or std.ascii.endsWithIgnoreCase(p, ".txt");
    if (!dir and text_file) {
        _ = open(p);
        return;
    }
    // A link must not be able to start a program, so only things to look at open.
    switch (fsx.category(fsx.base(p))) {
        .picture, .video, .music => _ = fsx.launch(&.{ "xdg-open", p }, null),
        else => if (dir or std.ascii.endsWithIgnoreCase(p, ".pdf")) {
            _ = fsx.launch(&.{ "xdg-open", p }, null);
        } else showInFolder(p),
    }
}
fn showInFolder(p: []const u8) void {
    _ = if (fsx.have("penthouse")) fsx.launch(&.{ "penthouse", "--select", p }, null) else fsx.launch(&.{ "xdg-open", fsx.parent(p) }, null);
}

// ---------------------------------------------------------------- commands

pub const Cmd = enum {
    new, open, save, save_as, close, reopen, quit, undo, redo, cut, copy, paste, select_all, find, replace, find_next, find_prev, goto, duplicate, line_up, line_down, comment,
    read, bytes, wrap, numbers, dark, bigger, smaller, normal_size, next_tab, prev_tab, read_first, make_default, show_folder, copy_path, menu,
};
pub const Info = struct { label: []const u8, keys: []const u8 = "", icon: ?gfx.Icon = null };
pub fn info(c: Cmd) Info {
    return switch (c) {
        .new => .{ .label = "New", .keys = "Ctrl+N", .icon = .plus },
        .open => .{ .label = "Open...", .keys = "Ctrl+O", .icon = .folder },
        .save => .{ .label = "Save", .keys = "Ctrl+S", .icon = .save },
        .save_as => .{ .label = "Save as...", .keys = "Ctrl+Shift+S" },
        .close => .{ .label = "Close tab", .keys = "Ctrl+W" },
        .reopen => .{ .label = "Reopen closed tab", .keys = "Ctrl+Shift+T" },
        .quit => .{ .label = "Quit", .keys = "Ctrl+Q" },
        .undo => .{ .label = "Undo", .keys = "Ctrl+Z", .icon = .undo },
        .redo => .{ .label = "Redo", .keys = "Ctrl+Y", .icon = .redo },
        .cut => .{ .label = "Cut", .keys = "Ctrl+X", .icon = .cut },
        .copy => .{ .label = "Copy", .keys = "Ctrl+C", .icon = .copy },
        .paste => .{ .label = "Paste", .keys = "Ctrl+V", .icon = .paste },
        .select_all => .{ .label = "Select all", .keys = "Ctrl+A" },
        .find => .{ .label = "Find", .keys = "Ctrl+F", .icon = .search },
        .replace => .{ .label = "Find and replace", .keys = "Ctrl+H" },
        .find_next => .{ .label = "Next match", .keys = "F3" },
        .find_prev => .{ .label = "Previous match", .keys = "Shift+F3" },
        .goto => .{ .label = if (docs.items.len > 0 and cur().bytes) "Go to byte..." else "Go to line...", .keys = "Ctrl+G" },
        .duplicate => .{ .label = "Duplicate line", .keys = "Ctrl+D" },
        .line_up => .{ .label = "Move line up", .keys = "Alt+Up" },
        .line_down => .{ .label = "Move line down", .keys = "Alt+Down" },
        .comment => .{ .label = "Comment on or off", .keys = "Ctrl+/" },
        .read => .{ .label = "Formatted view", .keys = "Ctrl+E", .icon = .book },
        .bytes => .{ .label = "Show as bytes", .keys = "Ctrl+E" },
        .wrap => .{ .label = "Wrap long lines", .keys = "Alt+Z", .icon = .wrap },
        .numbers => .{ .label = "Line numbers" },
        .dark => .{ .label = "Dark colors", .icon = .sun },
        .bigger => .{ .label = "Bigger text", .keys = "Ctrl++", .icon = .plus },
        .smaller => .{ .label = "Smaller text", .keys = "Ctrl+-", .icon = .minus },
        .normal_size => .{ .label = "Normal text size", .keys = "Ctrl+0" },
        .next_tab => .{ .label = "Next tab", .keys = "Ctrl+Tab" },
        .prev_tab => .{ .label = "Previous tab", .keys = "Ctrl+Shift+Tab" },
        .read_first => .{ .label = "Open Markdown formatted" },
        .make_default => .{ .label = "Open text files with this" },
        .show_folder => .{ .label = "Show in folder" },
        .copy_path => .{ .label = "Copy path" },
        .menu => .{ .label = "Everything else", .keys = "F1", .icon = .menu },
    };
}
/// For switches in the menu; null for plain commands.
pub fn checked(c: Cmd) ?bool {
    return switch (c) {
        .wrap => conf.s.wrap,
        .numbers => conf.s.numbers,
        .dark => conf.s.dark,
        .read_first => conf.s.read_first,
        .read => cur().reading,
        .bytes => cur().bytes,
        .make_default => setup.active(),
        else => null,
    };
}
pub fn can(c: Cmd) bool {
    const d = cur();
    const w = !d.reading and !d.binary;
    return switch (c) {
        .undo => w and d.at > 0,
        .redo => w and d.at < d.undo.items.len,
        .cut => w and d.cur != d.sel,
        .copy => picked().len > 0,
        .paste, .duplicate, .line_up, .line_down => w,
        .comment => w and d.lang.line.len > 0,
        .replace => !d.binary,
        .goto => !d.reading,
        .bytes => d.binary,
        .wrap, .numbers => !d.bytes,
        .save => !d.binary and (unsaved(d) or d.path.len == 0),
        .save_as => !d.binary,
        .read => d.lang.kind == .markdown,
        .show_folder, .copy_path => d.path.len > 0,
        .reopen => closed.items.len > 0,
        else => true,
    };
}
fn zoom(v: i32) void {
    conf.s.text_size = std.math.clamp(v, 8, 48);
    reveal = !cur().reading;
}

pub fn run(c: Cmd) void {
    dirty = true;
    if (c == .read and cur().binary) return showBytes(cur());
    if (!can(c)) return switch (c) {
        .read => say("Only Markdown files have a formatted view", .{}),
        .save => {},
        .paste => {
            _ = locked(cur());
        },
        else => {},
    };
    const d = cur();
    switch (c) {
        .new => blank(),
        .open => pick(.open, d),
        .save => save(d),
        .save_as => pick(.save, d),
        .close => closeTab(active),
        .reopen => {
            const p = closed.pop().?;
            defer gpa.free(p);
            _ = open(p);
        },
        .quit => quit(),
        .undo => {
            _ = d.undoStep();
            touched();
        },
        .redo => {
            _ = d.redoStep();
            touched();
        },
        .cut => {
            setClip(d.selected());
            typeText("", .other);
        },
        .copy => if (d.bytes and picked().len > 4 << 20) say("That is too much to copy. Select less than 4 MB", .{}) else setClip(copied()),
        .paste => if (owns_clip) paste(clip) else x.convert(x.atom("CLIPBOARD"), x.atom("UTF8_STRING"), x.atom("PENTHOUSE_SEL"), 0),
        .select_all => if (d.reading) ui.pageSelect(0, ui.pageText().len) else {
            d.sel = 0;
            d.cur = d.buf.items.len;
        },
        .find => openFind(false),
        .replace => openFind(true),
        .find_next => findNext(false),
        .find_prev => findNext(true),
        .goto => {
            prompt_for = .line;
            prompt.set("");
            overlay = .prompt;
            focus = .prompt;
        },
        .duplicate => duplicate(d),
        .line_up => moveLines(d, true),
        .line_down => moveLines(d, false),
        .comment => comment(d),
        .read => read(!d.reading),
        .bytes => showBytes(d),
        .wrap => {
            conf.s.wrap = !conf.s.wrap;
            d.left = 0;
            reveal = !d.reading;
        },
        .numbers => conf.s.numbers = !conf.s.numbers,
        .dark => conf.s.dark = !conf.s.dark,
        .bigger => zoom(conf.s.text_size + 1),
        .smaller => zoom(conf.s.text_size - 1),
        .normal_size => zoom(15),
        .next_tab => show((active + 1) % docs.items.len),
        .prev_tab => show((active + docs.items.len - 1) % docs.items.len),
        .read_first => conf.s.read_first = !conf.s.read_first,
        .make_default => {
            const on = setup.active();
            (if (on) setup.undo(false) else setup.apply(false)) catch |e| return say("Couldn't change that: {s}", .{why(e)});
            say("{s}", .{if (on) "Text files open with the program you had before" else "Text files now open here"});
        },
        .show_folder => showInFolder(d.path),
        .copy_path => {
            setClip(d.path);
            say("Copied {s}", .{d.path});
        },
        .menu => ui.openMenu(&ui.main_menu, -1, -1),
    }
}
