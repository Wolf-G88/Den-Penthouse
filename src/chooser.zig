//! The file picker other programs see. It is the normal window with a bar at
//! the bottom; this file holds the request, its file types and the answer.
const std = @import("std");
const posix = std.posix;
const dbus = @import("dbus.zig");
const fsx = @import("fsx.zig");
const ops = @import("ops.zig");
const app = @import("app.zig");
const cfg = @import("config.zig");
const gpa = std.heap.smp_allocator;
const List = std.ArrayList;

pub const Mode = enum { open, folder, save, save_many };
pub const Rule = struct { mime: bool, text: []const u8 };
pub const Filter = struct { name: []const u8, rules: []Rule, globs: []const []const u8 = &.{}, all: bool = false };
pub const Option = struct { id: []const u8, label: []const u8 };
/// An extra setting the program asks for. No options means on or off.
pub const Choice = struct { id: []const u8, label: []const u8, options: []Option, value: []const u8 };

pub var on = false;
pub var mode: Mode = .open;
pub var multiple = false;
pub var title: []const u8 = "";
pub var accept_label: []const u8 = "";
pub var parent_window: []const u8 = "";
pub var filters: List(Filter) = .empty;
pub var filter: usize = 0;
pub var choices: List(Choice) = .empty;
/// The name being saved.
pub var name: app.Edit = .{};
pub var folder: []const u8 = "";
var names: List([]const u8) = .empty;
var had_filters = false;

pub fn saving() bool {
    return on and mode == .save;
}
pub fn shows(n: []const u8, dir: bool) bool {
    if (!on or dir) return true;
    if (mode == .folder) return false;
    if (filter >= filters.items.len) return true;
    const f = &filters.items[filter];
    if (f.all) return true;
    for (f.globs) |g| if (match(g, n)) return true;
    return false;
}

/// Shell patterns with [abc] sets, as portals send them. Case never matters.
pub fn match(p: []const u8, s: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (j < s.len) {
        if (i < p.len and p[i] == '*') {
            i += 1;
            star = i;
            mark = j;
            continue;
        }
        if (i < p.len) if (single(p[i..], s[j])) |n| {
            i += n;
            j += 1;
            continue;
        };
        i = star orelse return false;
        mark += 1;
        j = mark;
    }
    while (i < p.len and p[i] == '*') i += 1;
    return i == p.len;
}
/// Length of the pattern part that matches `ch`, or null.
fn single(p: []const u8, ch: u8) ?usize {
    const c = std.ascii.toLower(ch);
    if (p[0] == '?') return 1;
    if (p[0] == '[') if (std.mem.indexOfScalarPos(u8, p, @min(2, p.len), ']')) |e| {
        var i: usize = 1;
        const not = p[i] == '!' or p[i] == '^';
        if (not) i += 1;
        var hit = false;
        while (i < e) : (i += 1) {
            const lo = std.ascii.toLower(p[i]);
            if (i + 2 < e and p[i + 1] == '-') {
                hit = hit or (c >= lo and c <= std.ascii.toLower(p[i + 2]));
                i += 2;
            } else hit = hit or c == lo;
        }
        return if (hit != not) e + 1 else null;
    };
    return if (std.ascii.toLower(p[0]) == c) 1 else null;
}

// ---------------------------------------------------------------- the request

fn filterFrom(r: *dbus.Reader) !Filter {
    try r.pad(8);
    var f: Filter = .{ .name = try r.str(), .rules = &.{} };
    var l: List(Rule) = .empty;
    const e = try r.array(8);
    while (r.i < e) {
        try r.pad(8);
        const kind = try r.u32_();
        try l.append(gpa, .{ .mime = kind == 1, .text = try r.str() });
    }
    f.rules = l.items;
    return f;
}
fn same(a: Filter, b: Filter) bool {
    if (!std.mem.eql(u8, a.name, b.name) or a.rules.len != b.rules.len) return false;
    for (a.rules, b.rules) |x, y| if (x.mime != y.mime or !std.mem.eql(u8, x.text, y.text)) return false;
    return true;
}

/// Reads the arguments of the portal call. `body` must stay in memory.
pub fn read(method: []const u8, body: []const u8) !void {
    mode = if (std.mem.eql(u8, method, "SaveFile")) .save else if (std.mem.eql(u8, method, "SaveFiles")) .save_many else .open;
    var r: dbus.Reader = .{ .d = body };
    _ = try r.str(); // handle
    _ = try r.str(); // app
    parent_window = try r.str();
    title = try r.str();
    var chosen: ?Filter = null;
    var file: []const u8 = "";
    const e = try r.array(8);
    while (r.i < e) {
        try r.pad(8);
        const k = try r.str();
        const s = try r.sig();
        const is = struct {
            fn is(key: []const u8, sig: []const u8, a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, key, a) and std.mem.eql(u8, sig, b);
            }
        }.is;
        if (is(k, s, "accept_label", "s")) {
            accept_label = try r.str();
        } else if (is(k, s, "multiple", "b")) {
            multiple = try r.boolean();
        } else if (is(k, s, "directory", "b")) {
            if (try r.boolean() and mode == .open) mode = .folder;
        } else if (is(k, s, "current_name", "s")) {
            name.set(try r.str());
        } else if (is(k, s, "current_folder", "ay")) {
            folder = try r.bytes();
        } else if (is(k, s, "current_file", "ay")) {
            file = try r.bytes();
        } else if (is(k, s, "files", "aay")) {
            const z = try r.array(4);
            while (r.i < z) try names.append(gpa, fsx.base(try r.bytes()));
        } else if (is(k, s, "filters", "a(sa(us))")) {
            const z = try r.array(8);
            while (r.i < z) try filters.append(gpa, try filterFrom(&r));
        } else if (is(k, s, "current_filter", "(sa(us))")) {
            chosen = try filterFrom(&r);
        } else if (is(k, s, "choices", "a(ssa(ss)s)")) {
            const z = try r.array(8);
            while (r.i < z) {
                try r.pad(8);
                var c: Choice = .{ .id = try r.str(), .label = try r.str(), .options = &.{}, .value = "" };
                var l: List(Option) = .empty;
                const y = try r.array(8);
                while (r.i < y) {
                    try r.pad(8);
                    try l.append(gpa, .{ .id = try r.str(), .label = try r.str() });
                }
                c.options = l.items;
                c.value = try r.str();
                if (c.value.len == 0) c.value = if (l.items.len > 0) l.items[0].id else "false";
                try choices.append(gpa, c);
            }
        } else _ = try r.skip(s, 0);
    }
    if (chosen) |c| {
        for (filters.items, 0..) |f, i| {
            if (same(f, c)) {
                filter = i;
                break;
            }
        } else {
            // A type outside the list is the only one on offer.
            filter = filters.items.len;
            try filters.append(gpa, c);
        }
    }
    had_filters = filters.items.len > 0;
    if (file.len > 0 and mode == .save) {
        folder = fsx.parent(file);
        name.set(fsx.base(file));
    }
    // Suggested names come from web pages, so they never get to pick a folder.
    if (std.mem.indexOfScalar(u8, name.text(), '/') != null) name.set(app.gpa.dupe(u8, fsx.base(name.text())) catch "");
    if (title.len == 0) title = switch (mode) {
        .open => if (multiple) "Open files" else "Open a file",
        .folder => "Choose a folder",
        .save => "Save as",
        .save_many => "Choose where to save",
    };
    if (accept_label.len == 0) accept_label = switch (mode) {
        .open => "Open",
        .folder => "Choose",
        .save, .save_many => "Save",
    };
    accept_label = std.mem.replaceOwned(u8, gpa, accept_label, "_", "") catch accept_label;
    on = true;
    resolveTypes();
}

/// Turns media types into file name patterns with the system's own list.
fn resolveTypes() void {
    var need = false;
    for (filters.items) |f| for (f.rules) |r| {
        need = need or r.mime;
    };
    var types: []const u8 = "";
    var kinds: []const u8 = "";
    if (need) {
        types = std.fs.cwd().readFileAlloc(gpa, "/usr/share/mime/globs2", 8 << 20) catch "";
        kinds = std.fs.cwd().readFileAlloc(gpa, "/usr/share/mime/subclasses", 2 << 20) catch "";
    }
    for (filters.items) |*f| {
        var l: List([]const u8) = .empty;
        for (f.rules) |r| {
            if (!r.mime) {
                if (std.mem.eql(u8, r.text, "*") or std.mem.eql(u8, r.text, "*.*")) f.all = true;
                l.append(gpa, r.text) catch return;
                continue;
            }
            // Without the list, showing everything beats showing nothing.
            if (types.len == 0 or std.mem.eql(u8, r.text, "*/*") or std.mem.eql(u8, r.text, "application/octet-stream")) f.all = true;
            globsFor(r.text, types, kinds, &l);
        }
        f.globs = l.items;
    }
}
fn globsFor(mime: []const u8, types: []const u8, kinds: []const u8, out: *List([]const u8)) void {
    // text/plain also means every kind of text, such as source code.
    var set: std.StringHashMapUnmanaged(void) = .empty;
    defer set.deinit(gpa);
    var grew = true;
    while (grew) {
        grew = false;
        var it = std.mem.tokenizeScalar(u8, kinds, '\n');
        while (it.next()) |line| {
            const sp = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
            const up = line[sp + 1 ..];
            if (set.contains(line[0..sp]) or (!match(mime, up) and !set.contains(up))) continue;
            set.put(gpa, line[0..sp], {}) catch return;
            grew = true;
        }
    }
    var it = std.mem.tokenizeScalar(u8, types, '\n');
    while (it.next()) |line| {
        if (line[0] == '#') continue;
        var p = std.mem.splitScalar(u8, line, ':');
        _ = p.next();
        const m = p.next() orelse continue;
        const g = p.next() orelse continue;
        if (match(mime, m) or set.contains(m)) out.append(gpa, g) catch return;
    }
}

/// Where the picker starts.
pub fn start() []const u8 {
    if (folder.len > 0 and folder[0] == '/' and (app.isRemote(folder) or fsx.isDir(folder))) return folder;
    if (mode == .save or mode == .save_many) for (app.places.items) |p| if (std.mem.eql(u8, p.label, "Downloads")) return p.path;
    return app.home;
}

// ---------------------------------------------------------------- the answer

/// The button at the bottom right, Enter in the name field, or opening a file.
pub fn accept() void {
    const a = app.frame.allocator();
    const t = app.cur();
    const picked = app.chosen();
    switch (mode) {
        .open => {
            if (picked.len == 0) return app.say("Select a file first", .{});
            if (app.one()) |e| if (e.dir) return app.openDir(t, e);
            if (picked.len > 1 and !multiple) return app.say("Only one file can be opened here", .{});
            var l: List([]const u8) = .empty;
            for (t.vis.items) |k| {
                const e = &t.all.items[k];
                if (e.selected and !e.dir) l.append(a, t.full(a, e)) catch return;
            }
            if (l.items.len == 0) return app.say("Select files, not folders", .{});
            finish(l.items);
        },
        .folder => {
            if (picked.len > 1 and !multiple) return app.say("Only one folder can be chosen here", .{});
            if (picked.len > 0) return finish(picked);
            if (t.kind != .dir) return app.say("Open a folder first", .{});
            finish(&.{t.path});
        },
        .save => {
            var p = std.mem.trim(u8, name.text(), " ");
            if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return app.say("Type a name first", .{});
            if (std.mem.startsWith(u8, p, "~/")) p = fsx.join(a, app.home, p[2..]);
            if (p[0] != '/') {
                if (t.kind != .dir) return app.say("Open a folder first", .{});
                p = fsx.join(a, t.path, p);
            }
            p = std.fs.path.resolvePosix(a, &.{p}) catch return;
            const dir = fsx.parent(p);
            if (!app.isRemote(p)) {
                if (fsx.isDir(p)) {
                    // Typing a folder goes there.
                    app.goDir(p);
                    return name.set("");
                }
                if (!fsx.isDir(dir)) return app.say("The folder {s} doesn't exist", .{dir});
                if (!writable(dir)) return app.say("You can't save in this folder", .{});
            }
            if (fsx.lstat(p) != null) return app.askConfirm(.replace, &.{p}, "\"{s}\" already exists here. Replace it?", .{fsx.base(p)});
            finish(&.{p});
        },
        .save_many => {
            const dir = if (app.one()) |e| (if (e.dir) t.full(a, e) else t.path) else t.path;
            if (t.kind != .dir) return app.say("Open a folder first", .{});
            if (!app.isRemote(dir) and !writable(dir)) return app.say("You can't save in this folder", .{});
            var l: List([]const u8) = .empty;
            for (names.items) |n| {
                var p = ops.uniqueName(a, fsx.join(a, dir, n), false);
                // Two files of the same name in one request.
                var k: u32 = 2;
                while (has(l.items, p)) : (k += 1) p = std.fmt.allocPrint(a, "{s}/{d} {s}", .{ dir, k, n }) catch return;
                l.append(a, p) catch return;
            }
            finish(l.items);
        },
    }
}
fn has(l: []const []const u8, p: []const u8) bool {
    for (l) |x| if (std.mem.eql(u8, x, p)) return true;
    return false;
}
fn writable(dir: []const u8) bool {
    posix.access(dir, posix.W_OK) catch return false;
    return true;
}

pub fn reply(a: std.mem.Allocator, paths: []const []const u8) []const u8 {
    var w: dbus.Writer = .{ .a = a };
    w.u32_(0);
    const l = w.begin(8);
    w.entry("uris", "as");
    const u = w.begin(4);
    for (paths) |p| {
        var s: List(u8) = .empty;
        s.appendSlice(a, "file://") catch @panic("oom");
        fsx.uriEncode(a, &s, p);
        w.str(s.items);
    }
    w.end(u);
    if (choices.items.len > 0) {
        w.entry("choices", "a(ss)");
        const c = w.begin(8);
        for (choices.items) |x| {
            w.pad(8);
            w.str(x.id);
            w.str(x.value);
        }
        w.end(c);
    }
    if (had_filters) {
        const f = &filters.items[filter];
        w.entry("current_filter", "(sa(us))");
        w.pad(8);
        w.str(f.name);
        const r = w.begin(8);
        for (f.rules) |x| {
            w.pad(8);
            w.u32_(@intFromBool(x.mime));
            w.str(x.text);
        }
        w.end(r);
    }
    if (mode == .open) {
        w.entry("writable", "b");
        w.u32_(1);
    }
    w.end(l);
    return w.b.items;
}
pub fn finish(paths: []const []const u8) void {
    const out: std.fs.File = .{ .handle = 1 };
    out.writeAll(reply(app.frame.allocator(), paths)) catch {};
    app.quitting = true;
}

/// Steps an extra setting to its next value.
pub fn nextChoice(i: usize) void {
    const c = &choices.items[i];
    if (c.options.len == 0) {
        c.value = if (std.mem.eql(u8, c.value, "true")) "false" else "true";
        return;
    }
    for (c.options, 0..) |o, k| if (std.mem.eql(u8, o.id, c.value)) {
        c.value = c.options[(k + 1) % c.options.len].id;
        return;
    };
    c.value = c.options[0].id;
}
pub fn choiceLabel(c: *const Choice) []const u8 {
    for (c.options) |o| if (std.mem.eql(u8, o.id, c.value)) return o.label;
    return "";
}

test "portal patterns" {
    const t = std.testing;
    try t.expect(match("*.[pP][nN][gG]", "photo.PNG"));
    try t.expect(match("*.[pP][nN][gG]", "a.b.png"));
    try t.expect(!match("*.[pP][nN][gG]", "photo.pngx"));
    try t.expect(match("[!a]b?", "xbc") and !match("[!a]b?", "abc"));
    try t.expect(match("[a-c]*", "Bell") and !match("[a-c]*", "dog"));
    try t.expect(match("*", "") and !match("[", "x") and match("[", "["));
}
test "types from the system list" {
    var l: List([]const u8) = .empty;
    defer l.deinit(gpa);
    const types = "# x\n50:image/png:*.png\n50:image/jpeg:*.jpg\n50:text/x-csrc:*.c\n50:text/plain:*.txt\n50:text/x-c++src:*.cpp\n";
    const kinds = "text/x-c++src text/x-csrc\ntext/x-csrc text/plain\n";
    globsFor("image/*", types, kinds, &l);
    try std.testing.expectEqual(@as(usize, 2), l.items.len);
    l.clearRetainingCapacity();
    globsFor("text/plain", types, kinds, &l);
    try std.testing.expectEqual(@as(usize, 3), l.items.len);
}
test "a save request is read and answered" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    var w: dbus.Writer = .{ .a = ar.allocator() };
    for ([_][]const u8{ "/h", "app", "x11:1f", "" }) |s| w.str(s);
    const l = w.begin(8);
    w.entry("current_name", "s");
    w.str("../../evil.txt");
    w.entry("mystery", "a{sv}");
    w.end(w.begin(8));
    w.entry("current_folder", "ay");
    w.u32_(5);
    w.b.appendSlice(w.a, "/tmp\x00") catch unreachable;
    w.entry("filters", "a(sa(us))");
    const f = w.begin(8);
    w.pad(8);
    w.str("Text");
    const g = w.begin(8);
    w.pad(8);
    w.u32_(0);
    w.str("*.txt");
    w.end(g);
    w.end(f);
    w.end(l);
    try read("SaveFile", w.b.items);
    defer on = false;
    try std.testing.expectEqualStrings("evil.txt", name.text());
    try std.testing.expectEqualStrings("/tmp", folder);
    try std.testing.expect(mode == .save and shows("a.txt", false) and !shows("a.png", false) and shows("dir", true));
    const out = reply(ar.allocator(), &.{"/tmp/a b"});
    var r: dbus.Reader = .{ .d = out };
    try std.testing.expectEqual(@as(u32, 0), try r.u32_());
    _ = try r.array(8);
    try r.pad(8);
    try std.testing.expectEqualStrings("uris", try r.str());
    _ = try r.sig();
    _ = try r.array(4);
    try std.testing.expectEqualStrings("file:///tmp/a%20b", try r.str());
    // Cut short anywhere, it is refused and nothing breaks.
    for (0..w.b.items.len) |n| read("SaveFile", w.b.items[0..n]) catch {};
}
