//! Which program opens which kind of file. The choices are kept where the
//! whole desktop looks for them, in mimeapps.list in the user's settings, so
//! KDE and other programs follow them too.
const std = @import("std");
const posix = std.posix;
const fsx = @import("fsx.zig");
const ini = @import("ini.zig");
const setup = @import("setup.zig");
const Alloc = std.mem.Allocator;

const chosen = "Default Applications";
const own_prefix = "application/x-extension-";

pub const Kind = struct {
    /// What a choice is saved under, or null when it can't be told apart from
    /// other files.
    key: ?[]const u8,
    /// The names it may already have been saved under, best first.
    names: []const []const u8,
    ext: []const u8,
};

/// Goes by the name, with the desktop's own table. A file that isn't in it
/// gets a kind of its own by its ending, so choosing a program for one unknown
/// kind doesn't change all others. `read` allows a look inside.
pub fn kindOf(a: Alloc, path: []const u8, read: bool) Kind {
    const tables = [_][]const u8{ mime(a, setup.dataHome(), "globs2"), mime(a, "/usr/local/share", "globs2"), mime(a, "/usr/share", "globs2") };
    const name = fsx.base(path);
    const types = byName(a, &tables, name);
    const ext = ending(a, name);
    const own: ?[]const u8 = if (ext.len > 0) std.mem.concat(a, u8, &.{ own_prefix, ext }) catch null else null;
    var names: std.ArrayList([]const u8) = .empty;
    if (own) |o| names.append(a, o) catch {};
    // Two kinds can share an ending (.ts is video and code): then it's by ending.
    if (types.len == 1) {
        names.append(a, types[0]) catch {};
        aliases(a, types[0], &names);
        return .{ .key = types[0], .names = names.items, .ext = ext };
    }
    const plain = types.len == 0 and read and isText(path);
    if (plain) names.append(a, "text/plain") catch {};
    return .{ .key = own orelse if (plain) "text/plain" else null, .names = names.items, .ext = ext };
}

fn mime(a: Alloc, base: []const u8, file: []const u8) []const u8 {
    return slurp(a, std.fmt.allocPrint(a, "{s}/mime/{s}", .{ base, file }) catch return "");
}
fn slurp(a: Alloc, p: []const u8) []const u8 {
    return std.fs.cwd().readFileAlloc(a, p, 8 << 20) catch "";
}
/// The part after the last dot, in lower case, if it can be used as a key.
fn ending(a: Alloc, name: []const u8) []const u8 {
    const x = std.fs.path.extension(name);
    if (x.len < 2 or x.len > 32) return "";
    for (x[1..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '+') return "";
    return std.ascii.allocLowerString(a, x[1..]) catch "";
}
fn byName(a: Alloc, tables: []const []const u8, name: []const u8) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var best: struct { exact: bool = false, weight: u32 = 0, len: usize = 0 } = .{};
    for (tables) |data| {
        var it = std.mem.tokenizeScalar(u8, data, '\n');
        while (it.next()) |l| {
            if (l[0] == '#') continue;
            var f = std.mem.splitScalar(u8, l, ':');
            const w = std.fmt.parseInt(u32, f.next().?, 10) catch continue;
            const t = f.next() orelse continue;
            const g = f.next() orelse continue;
            const exact = std.mem.eql(u8, f.next() orelse "", "cs");
            if (w < best.weight or (w == best.weight and g.len < best.len)) continue;
            if (!matches(g, name, exact)) continue;
            // .C is C++ and .c is C: the right case beats the rest.
            const same = w == best.weight and g.len == best.len;
            if (same and best.exact and !exact) continue;
            if (!same or (exact and !best.exact)) out.clearRetainingCapacity();
            best = .{ .exact = exact, .weight = w, .len = g.len };
            for (out.items) |o| {
                if (std.mem.eql(u8, o, t)) break;
            } else out.append(a, t) catch return &.{};
        }
    }
    return out.items;
}
fn matches(g: []const u8, name: []const u8, exact: bool) bool {
    if (g.len > 1 and g[0] == '*' and std.mem.indexOfAny(u8, g[1..], "*?[") == null) {
        return if (exact) std.mem.endsWith(u8, name, g[1..]) else std.ascii.endsWithIgnoreCase(name, g[1..]);
    }
    if (std.mem.indexOfAny(u8, g, "*?[") == null) return if (exact) std.mem.eql(u8, g, name) else std.ascii.eqlIgnoreCase(g, name);
    return @import("scan.zig").glob(g, name);
}
fn aliases(a: Alloc, t: []const u8, out: *std.ArrayList([]const u8)) void {
    var it = std.mem.tokenizeScalar(u8, mime(a, "/usr/share", "aliases"), '\n');
    while (it.next()) |l| {
        const sp = std.mem.indexOfScalar(u8, l, ' ') orelse continue;
        if (std.mem.eql(u8, l[sp + 1 ..], t)) out.append(a, l[0..sp]) catch return;
        if (std.mem.eql(u8, l[0..sp], t)) out.append(a, l[sp + 1 ..]) catch return;
    }
}
fn isText(path: []const u8) bool {
    // Not blocking, so a pipe can't hold up the window.
    const fd = posix.open(path, .{ .CLOEXEC = true, .NONBLOCK = true }, 0) catch return false;
    defer posix.close(fd);
    const st = posix.fstat(fd) catch return false;
    if (!posix.S.ISREG(st.mode)) return false;
    var b: [4096]u8 = undefined;
    const n = posix.read(fd, &b) catch return false;
    for (b[0..n]) |c| if (c < 7 or (c > 13 and c < 32 and c != 27)) return false;
    return true;
}

// ---------------------------------------------------------------- the user's choices

/// The settings files that count, the current desktop's own one first.
fn lists(a: Alloc) []const []const u8 {
    var l: std.ArrayList([]const u8) = .empty;
    const low = std.ascii.allocLowerString(a, posix.getenv("XDG_CURRENT_DESKTOP") orelse "") catch "";
    var it = std.mem.tokenizeAny(u8, low, ":;/");
    while (it.next()) |d| l.append(a, std.fmt.allocPrint(a, "{s}/{s}-mimeapps.list", .{ setup.configHome(), d }) catch continue) catch {};
    l.append(a, fsx.join(a, setup.configHome(), "mimeapps.list")) catch {};
    l.append(a, fsx.join(a, setup.dataHome(), "applications/mimeapps.list")) catch {};
    return l.items;
}
/// The program the user chose for this kind of file, if it is still installed.
pub fn programFor(a: Alloc, k: Kind) ?fsx.App {
    const ls = lists(a);
    const data = a.alloc([]const u8, ls.len) catch return null;
    for (ls, data) |p, *d| d.* = slurp(a, p);
    for (k.names) |n| for (data) |d| {
        var ids = std.mem.tokenizeScalar(u8, ini.get(d, chosen, n) orelse continue, ';');
        while (ids.next()) |id| if (fsx.appById(a, std.mem.trim(u8, id, " "))) |p| return p;
    };
    return null;
}

/// From now on these kinds of files open with the program `id`.
pub fn choose(a: Alloc, keys: []const []const u8, id: []const u8) !void {
    const main = fsx.join(a, setup.configHome(), "mimeapps.list");
    try write(a, main, keys, id, true);
    // A desktop's own list wins over the main one, so it must not disagree.
    var d = std.fs.cwd().openDir(setup.configHome(), .{ .iterate = true }) catch return;
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |e| {
        if (std.mem.endsWith(u8, e.name, "-mimeapps.list")) try write(a, fsx.join(a, setup.configHome(), e.name), keys, id, false);
    }
}
fn write(a: Alloc, path: []const u8, keys: []const []const u8, id: []const u8, main: bool) !void {
    const before = std.fs.cwd().readFileAlloc(a, path, 8 << 20) catch |e| switch (e) {
        error.FileNotFound => "",
        // Never replace a file that couldn't be read.
        else => return e,
    };
    const after = edit(a, before, keys, id, main);
    if (!std.mem.eql(u8, before, after)) try setup.put(path, after);
}
fn edit(a: Alloc, before: []const u8, keys: []const []const u8, id: []const u8, main: bool) []const u8 {
    var d = before;
    for (keys) |k| {
        if (main or ini.get(d, chosen, k) != null) d = ini.set(a, d, chosen, k, std.mem.concat(a, u8, &.{ id, ";" }) catch return before);
        if (main) d = ini.set(a, d, "Added Associations", k, with(a, ini.get(d, "Added Associations", k) orelse "", id, true));
        if (ini.get(d, "Removed Associations", k)) |r| {
            const left = with(a, r, id, false);
            d = ini.set(a, d, "Removed Associations", k, if (left.len > 0) left else null);
        }
    }
    return d;
}
/// The list without `id`, or with it in front.
fn with(a: Alloc, list: []const u8, id: []const u8, front: bool) []const u8 {
    var o: std.ArrayList(u8) = .empty;
    if (front) o.print(a, "{s};", .{id}) catch return list;
    var it = std.mem.tokenizeScalar(u8, list, ';');
    while (it.next()) |x| if (!std.mem.eql(u8, std.mem.trim(u8, x, " "), id)) o.print(a, "{s};", .{x}) catch return list;
    return o.items;
}

test "kinds by name" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const g = "# x\n80:text/html:*.html\n50:text/markdown:*.md\n50:text/qt:*.ts\n50:video/mp2t:*.ts\n50:text/x-c++src:*.C:cs\n50:text/x-csrc:*.c\n50:application/gzip:*.gz\n50:application/x-compressed-tar:*.tar.gz\n50:text/x-makefile:makefile\n";
    for ([_]struct { []const u8, []const u8 }{ .{ "A.MD", "text/markdown" }, .{ "a.C", "text/x-c++src" }, .{ "a.c", "text/x-csrc" }, .{ "a.tar.gz", "application/x-compressed-tar" }, .{ "Makefile", "text/x-makefile" } }) |c| {
        const r = byName(a, &.{ g, g }, c[0]);
        try t.expectEqual(1, r.len);
        try t.expectEqualStrings(c[1], r[0]);
    }
    try t.expectEqual(2, byName(a, &.{g}, "a.ts").len);
    try t.expectEqual(0, byName(a, &.{g}, "a.zig").len);
    try t.expectEqualStrings("zig", ending(a, "a.ZIG"));
    try t.expectEqualStrings("", ending(a, "a.b=c"));
    try t.expectEqualStrings("", ending(a, ".bashrc"));
}
test "a chosen program is written once and the rest stays" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const before = "# mine\n[Default Applications]\ntext/plain=kate.desktop;\nimage/png=gwenview.desktop;\n\n[Added Associations]\ntext/plain=kate.desktop;ed.desktop;\n\n[Removed Associations]\ntext/plain=ed.desktop;vi.desktop;\n";
    const want = "# mine\n[Default Applications]\ntext/plain=ed.desktop;\nimage/png=gwenview.desktop;\n\n[Added Associations]\ntext/plain=ed.desktop;kate.desktop;\n\n[Removed Associations]\ntext/plain=vi.desktop;\n";
    const got = edit(a, before, &.{"text/plain"}, "ed.desktop", true);
    try t.expectEqualStrings(want, got);
    try t.expectEqualStrings(want, edit(a, got, &.{"text/plain"}, "ed.desktop", true));
    // A desktop's own list only changes where it says something else.
    try t.expectEqualStrings("[Default Applications]\nx/y=a.desktop\n", edit(a, "[Default Applications]\nx/y=a.desktop\n", &.{"text/plain"}, "ed.desktop", false));
}
