//! Program state and everything the user can do. Drawing is in ui.zig and
//! events in main.zig.
const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const X = @import("x11.zig");
const fsx = @import("fsx.zig");
const ops = @import("ops.zig");
const scan = @import("scan.zig");
const cfg = @import("config.zig");
const setup = @import("setup.zig");
const assoc = @import("assoc.zig");
const gfx = @import("gfx.zig");
const chooser = @import("chooser.zig");
pub const gpa = std.heap.smp_allocator;
pub const Entry = fsx.Entry;
const List = std.ArrayList;

pub var x: X = undefined;
pub var headless = false;
pub var dirty = true;
pub var quitting = false;
pub var now: i64 = 0; // ms
/// Freed after every frame.
pub var frame: std.heap.ArenaAllocator = .init(gpa);
pub fn tmp(comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(frame.allocator(), f, args) catch "";
}

// ---------------------------------------------------------------- text fields

pub const Edit = @import("edit.zig").Edit;
pub const K = @import("edit.zig").K;

// ---------------------------------------------------------------- tabs

pub const Kind = enum { dir, search, trash, recent };
pub const Block = struct { start: usize, end: usize, y: i32 = 0, name: []const u8 = "" };
pub const Loc = struct { kind: Kind, path: []const u8 };

pub const Tab = struct {
    kind: Kind = .dir,
    path: []const u8,
    remote: bool = false,
    back: List(Loc) = .empty,
    fwd: List(Loc) = .empty,
    arena: std.heap.ArenaAllocator = .init(gpa),
    all: List(Entry) = .empty,
    vis: List(u32) = .empty,
    blocks: List(Block) = .empty,
    order: fsx.Order,
    view: cfg.View,
    scroll: i32 = 0,
    cursor: usize = 0,
    anchor: usize = 0,
    filter: Edit = .{},
    search: ?*scan.Search = null,
    query: []const u8 = "",
    dups: bool = false,
    load_id: u32 = 0,
    loading: i64 = 0, // since when, 0 = no
    err: []const u8 = "",
    want: []const u8 = "", // name to select once it shows up
    want_rename: bool = false,
    also: List([]const u8) = .empty, // more names to select along with `want`
    nsel: usize = 0,
    sel_bytes: u64 = 0,
    /// Selected folders whose size nobody asked for, so sel_bytes misses them.
    sel_unknown: usize = 0,
    reload_at: i64 = 0,
    cost: i64 = 0,
    // Set while drawing
    cols: i32 = 1,
    cw: i32 = 1,
    ch: i32 = 1,
    area: gfx.Rect = .{},
    total_h: i32 = 0,
    reveal: bool = false,

    pub fn at(t: *Tab, i: usize) *Entry {
        return &t.all.items[t.vis.items[i]];
    }
    pub fn full(t: *Tab, a: std.mem.Allocator, e: *const Entry) []const u8 {
        return if (e.full) |f| a.dupe(u8, f) catch @panic("oom") else fsx.join(a, t.path, e.name);
    }
    pub fn title(t: *const Tab) []const u8 {
        return switch (t.kind) {
            .dir => if (std.mem.eql(u8, t.path, home)) "Home" else if (t.path.len == 1) "System" else fsx.base(t.path),
            .search => if (t.dups) "Duplicates" else tmp("Search: {s}", .{t.query}),
            .trash => "Trash",
            .recent => "Recent",
        };
    }
};

pub const Pane = struct { tabs: List(*Tab) = .empty, active: usize = 0, wd: i32 = -1 };
pub var panes: [2]Pane = .{ .{}, .{} };
pub var side: usize = 0; // active pane
pub var home: []const u8 = "/";
pub var closed: List(Loc) = .empty;
pub var mounts: []fsx.Mount = &.{};
pub var drives: ?*scan.Drives = null;
pub var ino: i32 = -1;
var ids: u32 = 0;

pub fn cur() *Tab {
    return panes[side].tabs.items[panes[side].active];
}
pub fn tabOf(p: usize) *Tab {
    return panes[p].tabs.items[panes[p].active];
}

/// Follows links one step at a time, so a shortcut to a network folder is
/// recognised without ever touching the network.
pub fn isRemote(path: []const u8) bool {
    var b: [2][posix.PATH_MAX]u8 = undefined;
    var p = path;
    var hops: usize = 0;
    var i: usize = 1;
    while (i <= p.len) {
        const e = std.mem.indexOfScalarPos(u8, p, i, '/') orelse p.len;
        const part = p[0..e];
        if (onRemote(part)) return true;
        var lb: [posix.PATH_MAX]u8 = undefined;
        const l = posix.readlink(part, &lb) catch {
            i = e + 1;
            continue;
        };
        hops += 1;
        if (hops > 20) return false;
        const dir = if (l.len > 0 and l[0] == '/') "" else fsx.parent(part);
        const raw = std.fmt.allocPrint(gpa, "{s}/{s}{s}", .{ dir, l, p[e..] }) catch return false;
        defer gpa.free(raw);
        const r = std.fs.path.resolvePosix(gpa, &.{raw}) catch return false;
        defer gpa.free(r);
        if (r.len > posix.PATH_MAX) return false;
        const to = b[hops % 2][0..r.len];
        @memcpy(to, r);
        p = to;
        i = 1;
    }
    return onRemote(p);
}
fn onRemote(path: []const u8) bool {
    const m = fsx.mountOf(mounts, path) orelse return false;
    if (std.mem.endsWith(u8, m.path, "/gvfs") and path.len <= m.path.len) return false;
    return m.remote;
}

pub fn newTab(p: usize, loc: Loc, show: bool) void {
    const s = &cfg.s;
    const t = gpa.create(Tab) catch return;
    t.* = .{ .path = fsx.dupe(loc.path), .kind = loc.kind, .order = .{ .by = s.sort, .desc = s.descending, .group = s.group }, .view = s.view };
    const pn = &panes[p];
    const pos = if (pn.tabs.items.len == 0) 0 else pn.active + 1;
    pn.tabs.insert(gpa, pos, t) catch return;
    if (show or pn.tabs.items.len == 1) pn.active = pos;
    load(t);
    tabsChanged();
}

fn freeEntries(t: *Tab) void {
    t.all.clearRetainingCapacity();
    t.vis.clearRetainingCapacity();
    t.blocks.clearRetainingCapacity();
    t.nsel = 0;
    _ = t.arena.reset(.free_all);
    if (t.search) |s| s.stop();
    t.search = null;
}

pub fn closeTab(p: usize, i: usize) void {
    const pn = &panes[p];
    const t = pn.tabs.items[i];
    if (pn.tabs.items.len == 1) {
        if (cfg.s.dual) {
            cfg.s.dual = false;
            if (p == 0) std.mem.swap(Pane, &panes[0], &panes[1]);
            side = 0;
            tabsChanged();
        } else quitting = true;
        return;
    }
    if (t.kind != .search) closed.append(gpa, .{ .kind = t.kind, .path = fsx.dupe(t.path) }) catch {};
    freeEntries(t);
    t.all.deinit(gpa);
    t.vis.deinit(gpa);
    t.blocks.deinit(gpa);
    t.arena.deinit();
    gpa.destroy(t);
    _ = pn.tabs.orderedRemove(i);
    if (pn.active > i or pn.active >= pn.tabs.items.len) pn.active -= 1;
    stopRename();
    tabsChanged();
}

/// Rewatches folders, updates the title and remembers tabs if wanted.
pub fn tabsChanged() void {
    dirty = true;
    for (&panes, 0..) |*pn, i| {
        if (pn.wd >= 0) _ = linux.inotify_rm_watch(ino, pn.wd);
        pn.wd = -1;
        if (pn.tabs.items.len == 0 or (i == 1 and !cfg.s.dual)) continue;
        const t = tabOf(i);
        if (t.remote or ino < 0) continue;
        const p = switch (t.kind) {
            .dir => t.path,
            .trash => fsx.join(frame.allocator(), ops.homeTrash(frame.allocator()), "files"),
            else => continue,
        };
        const z = posix.toPosixPath(p) catch continue;
        const IN = linux.IN;
        const rc = linux.inotify_add_watch(ino, &z, IN.CREATE | IN.DELETE | IN.MOVED_FROM | IN.MOVED_TO | IN.CLOSE_WRITE | IN.ATTRIB | IN.MODIFY | IN.ONLYDIR);
        if (linux.E.init(rc) == .SUCCESS) pn.wd = @intCast(rc);
    }
    if (headless or panes[side].tabs.items.len == 0) return;
    if (chooser.on) return;
    x.setTitle(tmp("{s} - Den Penthouse", .{cur().title()}));
    if (cfg.s.restore_tabs) saveTabs();
}
pub fn saveTabs() void {
    var o: List(u8) = .empty;
    const a = frame.allocator();
    for (panes, 0..) |pn, i| for (pn.tabs.items, 0..) |t, k| {
        if (t.kind != .dir or std.mem.indexOfScalar(u8, t.path, '\n') != null) continue;
        o.print(a, "{d}{s} {s}\n", .{ i, if (k == pn.active) "*" else " ", t.path }) catch {};
    };
    cfg.write("tabs", o.items);
}

/// A newer version replaced the program file while this window was open.
pub var updated = false;

pub fn go(t: *Tab, loc: Loc) void {
    if (t.kind == loc.kind and std.mem.eql(u8, t.path, loc.path) and t.kind != .search) return reload(t);
    if (t.kind != .search) t.back.append(gpa, .{ .kind = t.kind, .path = t.path }) catch {};
    t.fwd.clearRetainingCapacity();
    jump(t, loc);
}
fn jump(t: *Tab, loc: Loc) void {
    stopRename();
    t.kind = loc.kind;
    t.dups = false;
    t.path = fsx.dupe(loc.path);
    t.scroll = 0;
    t.cursor = 0;
    t.anchor = 0;
    t.filter.set("");
    load(t);
    tabsChanged();
}
pub fn goDir(path: []const u8) void {
    go(cur(), .{ .kind = .dir, .path = path });
}
pub fn history(t: *Tab, fwd: bool) void {
    const from = if (fwd) &t.fwd else &t.back;
    const to = if (fwd) &t.back else &t.fwd;
    const l = from.pop() orelse return;
    if (t.kind != .search) to.append(gpa, .{ .kind = t.kind, .path = t.path }) catch {};
    const child = if (t.kind == .dir) t.path else "";
    jump(t, l);
    if (fsx.under(child, l.path) and child.len > l.path.len) want(t, firstPart(child, l.path));
}
fn firstPart(child: []const u8, dir: []const u8) []const u8 {
    const r = std.mem.trimLeft(u8, child[dir.len..], "/");
    return r[0 .. std.mem.indexOfScalar(u8, r, '/') orelse r.len];
}
pub fn goUp(t: *Tab) void {
    if (t.kind != .dir) return history(t, false);
    if (t.path.len <= 1) return;
    const child = t.path;
    go(t, .{ .kind = .dir, .path = fsx.parent(child) });
    want(t, fsx.base(child));
}
/// Selects `name` now or as soon as it appears.
pub fn want(t: *Tab, name: []const u8) void {
    t.want = fsx.dupe(name);
    findWanted(t);
}
fn findWanted(t: *Tab) void {
    if (t.want.len == 0) return;
    for (t.vis.items, 0..) |k, i| {
        if (!std.mem.eql(u8, t.all.items[k].name, t.want)) continue;
        t.want = "";
        selectOnly(t, i);
        if (t.also.items.len > 0) {
            for (t.also.items) |n| for (t.all.items) |*e| if (std.mem.eql(u8, e.name, n)) {
                e.selected = true;
            };
            t.also.clearRetainingCapacity();
            count(t);
        }
        if (t.want_rename) {
            t.want_rename = false;
            startRename();
        }
        return;
    }
}

// ---------------------------------------------------------------- filling a tab

pub fn load(t: *Tab) void {
    t.err = "";
    t.loading = 0;
    t.remote = t.kind == .dir and isRemote(t.path);
    ids += 1;
    t.load_id = ids;
    if (t.remote) {
        freeEntries(t);
        t.loading = now;
        scan.load(t.load_id, t.path, cfg.s.hidden);
        return;
    }
    const t0 = std.time.milliTimestamp();
    freeEntries(t);
    const a = t.arena.allocator();
    switch (t.kind) {
        .dir => fsx.list(a, t.path, cfg.s.hidden, &t.all) catch |e| {
            t.err = ops.describe(e);
        },
        .trash => listTrash(t, a),
        .recent => for (recent.items) |p| {
            const st = if (isRemote(p)) null else fsx.lstat(p);
            if (st == null) continue;
            t.all.append(gpa, .{ .name = a.dupe(u8, fsx.base(p)) catch return, .full = a.dupe(u8, p) catch return, .note = a.dupe(u8, fsx.parent(p)) catch return, .key = t.all.items.len }) catch return;
        },
        .search => {},
    }
    arrange(t);
    t.cost = std.time.milliTimestamp() - t0;
}

/// The trash in the home folder and those on mounted drives.
fn trashRoots(a: std.mem.Allocator) [][]const u8 {
    var roots: List([]const u8) = .empty;
    roots.append(a, ops.homeTrash(a)) catch return &.{};
    for (mounts) |m| {
        if (m.remote or !std.mem.startsWith(u8, m.dev, "/dev/")) continue;
        roots.append(a, std.fmt.allocPrint(a, "{s}/.Trash-{d}", .{ if (m.path.len == 1) "" else m.path, linux.getuid() }) catch continue) catch {};
    }
    return roots.items;
}
/// Everything in the trash, without the tab that shows it.
fn trashed(a: std.mem.Allocator) [][]const u8 {
    var l: List([]const u8) = .empty;
    var es: List(Entry) = .empty;
    defer es.deinit(gpa);
    for (trashRoots(a)) |r| {
        const files = fsx.join(a, r, "files");
        es.clearRetainingCapacity();
        fsx.list(a, files, true, &es) catch continue;
        for (es.items) |e| l.append(a, fsx.join(a, files, e.name)) catch {};
    }
    return l.items;
}
fn listTrash(t: *Tab, a: std.mem.Allocator) void {
    for (trashRoots(a)) |r| {
        const files = fsx.join(a, r, "files");
        const n = t.all.items.len;
        fsx.list(a, files, true, &t.all) catch continue;
        for (t.all.items[n..]) |*e| {
            e.full = fsx.join(a, files, e.name);
            e.stated = false;
            if (ops.origin(a, e.full.?)) |o| {
                e.note = fsx.parent(o);
                e.name = fsx.base(o);
                e.key = fsx.sortKey(e.name);
            }
        }
    }
}

/// Reads the folder again, keeping selection, cursor and scroll position.
pub fn reload(t: *Tab) void {
    t.reload_at = 0;
    if (t.kind == .search) {
        // Results stay, minus what was moved or deleted since.
        if (isRemote(t.path)) return;
        var n: usize = 0;
        for (t.all.items) |e| if (fsx.lstat(e.full.?) != null) {
            t.all.items[n] = e;
            n += 1;
        };
        if (n == t.all.items.len) return;
        t.all.shrinkRetainingCapacity(n);
        return arrange(t);
    }
    if (t.remote) return load(t);
    const a = frame.allocator();
    var keep: std.StringHashMapUnmanaged(void) = .empty;
    var sized: std.StringHashMapUnmanaged(u64) = .empty;
    for (t.all.items) |*e| {
        if (e.selected) keep.put(a, a.dupe(u8, e.full orelse e.name) catch return, {}) catch {};
        if (e.sized) sized.put(a, a.dupe(u8, e.name) catch return, e.size) catch {};
    }
    const at = if (t.cursor < t.vis.items.len) a.dupe(u8, t.at(t.cursor).name) catch "" else "";
    const wanted = t.want.len > 0;
    load(t);
    if (wanted and t.want.len == 0) return; // a new item took over the selection
    for (t.all.items) |*e| {
        if (keep.contains(e.full orelse e.name)) e.selected = true;
        if (sized.get(e.name)) |s| {
            e.size = s;
            e.sized = true;
        }
    }
    if (at.len > 0) for (t.vis.items, 0..) |k, i| if (std.mem.eql(u8, t.all.items[k].name, at)) {
        t.cursor = i;
        break;
    };
    t.anchor = t.cursor;
    count(t);
    dirty = true;
}
pub fn reloadAll() void {
    for (panes) |p| for (p.tabs.items) |t| reload(t);
}

/// Applies filter, sort and grouping.
pub fn arrange(t: *Tab) void {
    dirty = true;
    const q = scan.Query.parse(t.filter.text());
    t.order.now = std.time.timestamp();
    if (t.order.by == .size or t.order.by == .date or t.order.group == .date or q.sized()) fsx.fillAll(t.path, t.all.items);
    t.vis.clearRetainingCapacity();
    t.vis.ensureTotalCapacity(gpa, t.all.items.len) catch return;
    for (t.all.items, 0..) |*e, i| {
        if (!chooser.shows(e.name, e.dir) or !q.name(e.name, e.dir) or (q.sized() and (e.dir or e.size < q.min or e.size > q.max))) {
            e.selected = false;
            continue;
        }
        t.vis.appendAssumeCapacity(@intCast(i));
    }
    const C = struct { es: []Entry, o: fsx.Order };
    // Recent files and duplicate sets arrive in the order that matters.
    const natural = (t.kind == .recent or t.dups) and t.order.by == .name;
    if (!natural) std.sort.pdq(u32, t.vis.items, C{ .es = t.all.items, .o = t.order }, struct {
        fn lt(c: C, a: u32, b: u32) bool {
            return c.o.less(&c.es[a], &c.es[b]);
        }
    }.lt);
    t.blocks.clearRetainingCapacity();
    if (t.order.group == .none or t.vis.items.len == 0 or natural) {
        t.blocks.append(gpa, .{ .start = 0, .end = t.vis.items.len }) catch {};
    } else {
        var s: usize = 0;
        for (t.vis.items, 0..) |_, i| {
            if (i + 1 < t.vis.items.len and fsx.groupOf(t.at(i), t.order) == fsx.groupOf(t.at(i + 1), t.order)) continue;
            t.blocks.append(gpa, .{ .start = s, .end = i + 1, .name = fsx.groupName(t.at(s), t.order) }) catch {};
            s = i + 1;
        }
    }
    t.cursor = @min(t.cursor, t.vis.items.len -| 1);
    t.anchor = @min(t.anchor, t.vis.items.len -| 1);
    count(t);
    findWanted(t);
}

pub fn count(t: *Tab) void {
    t.nsel = 0;
    t.sel_bytes = 0;
    t.sel_unknown = 0;
    for (t.all.items) |*e| if (e.selected) {
        t.nsel += 1;
        if (!e.stated and !t.remote) fsx.fill(t.path, e);
        if (e.dir and !e.sized) t.sel_unknown += 1 else t.sel_bytes += e.size;
    };
    dirty = true;
}
pub fn clearSel(t: *Tab) void {
    for (t.all.items) |*e| e.selected = false;
}
pub fn selectOnly(t: *Tab, i: usize) void {
    clearSel(t);
    if (i < t.vis.items.len) t.at(i).selected = true;
    t.cursor = i;
    t.anchor = i;
    t.reveal = true;
    count(t);
    // Clicking a file while saving takes over its name.
    if (chooser.saving() and i < t.vis.items.len and !t.at(i).dir) chooser.name.set(t.at(i).name);
}
pub fn selectTo(t: *Tab, i: usize, add: bool) void {
    if (!add) clearSel(t);
    if (t.vis.items.len == 0) return;
    for (@min(i, t.anchor)..@max(i, t.anchor) + 1) |k| t.at(k).selected = true;
    t.cursor = i;
    t.reveal = true;
    count(t);
}
/// Full paths of the selection, valid until the frame ends.
pub fn chosen() [][]const u8 {
    const t = cur();
    const a = frame.allocator();
    var o: List([]const u8) = .empty;
    for (t.vis.items) |k| {
        const e = &t.all.items[k];
        if (e.selected) o.append(a, t.full(a, e)) catch {};
    }
    return o.items;
}
pub fn one() ?*Entry {
    const t = cur();
    if (t.nsel != 1) return null;
    for (t.all.items) |*e| if (e.selected) return e;
    return null;
}

// ---------------------------------------------------------------- messages, overlays

pub const Focus = enum { list, address, search, rename, pick, field, name };
pub var focus: Focus = .list;
pub var address: Edit = .{};
pub var rename: Edit = .{};
pub var rename_tab: ?*Tab = null;
/// Full path of what is being renamed; the list may change meanwhile.
var rename_from: []const u8 = "";
pub var fields: [3]Edit = .{ .{}, .{}, .{} };
pub var field: usize = 0;

pub const Overlay = enum { none, menu, picker, confirm, props, batch, settings, connect, about, types };
pub var overlay: Overlay = .none;
pub var sel_row: usize = 0;
pub var pick_scroll: usize = 0;
pub var ov_x: i32 = 0;
pub var ov_y: i32 = 0;

pub var toast: []const u8 = "";
pub var toast_until: i64 = 0;
pub var toast_undo = false;
pub fn say(comptime f: []const u8, args: anytype) void {
    gpa.free(toast);
    toast = std.fmt.allocPrint(gpa, f, args) catch "";
    toast_until = now + 5000;
    toast_undo = false;
    dirty = true;
}
pub fn close() void {
    if (overlay == .about) @import("ui.zig").dropAbout();
    if (overlay == .props) scan.stopMeasure(.props);
    overlay = .none;
    if (focus == .pick or focus == .field) focus = .list;
    for (&fields) |*f| std.crypto.secureZero(u8, f.buf.items);
    dirty = true;
}

pub const Confirm = enum { delete, empty, run, replace };
pub var confirm: Confirm = .delete;
pub var confirm_text: []const u8 = "";
pub var confirm_paths: [][]const u8 = &.{};
var confirm_arena: std.heap.ArenaAllocator = .init(gpa);
pub fn askConfirm(k: Confirm, paths: []const []const u8, comptime f: []const u8, args: anytype) void {
    _ = confirm_arena.reset(.free_all);
    const a = confirm_arena.allocator();
    const l = a.alloc([]const u8, paths.len) catch return;
    for (paths, 0..) |p, i| l[i] = a.dupe(u8, p) catch return;
    confirm = k;
    confirm_paths = l;
    confirm_text = std.fmt.allocPrint(a, f, args) catch "";
    overlay = .confirm;
    dirty = true;
}
pub fn confirmed() void {
    close();
    switch (confirm) {
        .delete, .empty => {
            const j = ops.create(.delete);
            j.title = "Deleting";
            var l: List([]const u8) = .empty;
            for (confirm_paths) |p| {
                l.append(j.alloc(), p) catch {};
                // The matching info file goes too when emptying the trash.
                const inf = ops.infoPath(j.alloc(), p);
                if (std.mem.endsWith(u8, fsx.parent(p), "/files") and fsx.lstat(inf) != null) l.append(j.alloc(), inf) catch {};
            }
            ops.dupeList(j, l.items);
            ops.submit(j);
        },
        .run => _ = fsx.launch(confirm_paths, home),
        .replace => chooser.finish(confirm_paths),
    }
}

// ---------------------------------------------------------------- commands

pub const Cmd = enum {
    open, open_tab, open_window, open_other, open_with, new_folder, new_file, cut, copy, paste, link, rename, trash, delete, restore, empty_trash, undo,
    select_all, invert, copy_path, terminal, properties, extract, zip, targz, send_to, copy_other, move_other,
    new_tab, close_tab, reopen_tab, next_tab, prev_tab, back, forward, up, home, refresh, address, find, search_all,
    dual, switch_pane, preview, sidebar, hidden, view_details, view_list, view_icons, bigger, smaller,
    sort_name, sort_size, sort_kind, sort_date, group_none, group_kind, group_date, sizes, dups, pin, theme, settings, connect, about, palette, quit,
    // For the place in the sidebar that was right-clicked.
    side_open, side_tab, side_window, side_other, side_terminal, side_copy_path, side_pin, side_properties, side_eject, side_empty,

    /// Only makes sense in the sidebar's own menu.
    pub fn ofSide(c: Cmd) bool {
        return @intFromEnum(c) >= @intFromEnum(Cmd.side_open);
    }
};
pub const Info = struct { label: []const u8, keys: []const u8 = "", icon: ?gfx.Icon = null };
pub fn info(c: Cmd) Info {
    return switch (c) {
        .open => .{ .label = "Open", .keys = "Enter" },
        .open_tab => .{ .label = "Open in new tab", .keys = "Ctrl+Enter" },
        .open_window => .{ .label = "Open in new window" },
        .open_other => .{ .label = "Open in other pane" },
        .open_with => .{ .label = "Open with…", .icon = .app },
        .new_folder => .{ .label = "New folder", .keys = "Ctrl+Shift+N", .icon = .folder },
        .new_file => .{ .label = "New file", .keys = "Ctrl+Alt+N", .icon = .document },
        .cut => .{ .label = "Cut", .keys = "Ctrl+X", .icon = .cut },
        .copy => .{ .label = "Copy", .keys = "Ctrl+C", .icon = .copy },
        .paste => .{ .label = "Paste", .keys = "Ctrl+V", .icon = .paste },
        .link => .{ .label = "Create link here from clipboard", .icon = .link },
        .rename => .{ .label = "Rename", .keys = "F2", .icon = .rename },
        .trash => .{ .label = "Move to trash", .keys = "Delete", .icon = .trash },
        .delete => .{ .label = "Delete permanently", .keys = "Shift+Delete" },
        .restore => .{ .label = "Restore", .icon = .undo },
        .empty_trash => .{ .label = "Empty trash", .icon = .trash },
        .undo => .{ .label = "Undo", .keys = "Ctrl+Z", .icon = .undo },
        .select_all => .{ .label = "Select all", .keys = "Ctrl+A" },
        .invert => .{ .label = "Invert selection", .keys = "Ctrl+I" },
        .copy_path => .{ .label = "Copy path", .keys = "Ctrl+Shift+C" },
        .terminal => .{ .label = "Terminal here", .keys = "F4", .icon = .code },
        .properties => .{ .label = "Properties", .keys = "Alt+Enter" },
        .extract => .{ .label = "Extract here", .icon = .archive },
        .zip => .{ .label = "Compress to zip", .icon = .archive },
        .targz => .{ .label = "Compress to tar.gz", .icon = .archive },
        .send_to => .{ .label = "Send to…", .icon = .forward },
        .copy_other => .{ .label = "Copy to other pane", .keys = "F7" },
        .move_other => .{ .label = "Move to other pane", .keys = "F8" },
        .new_tab => .{ .label = "New tab", .keys = "Ctrl+T", .icon = .plus },
        .close_tab => .{ .label = "Close tab", .keys = "Ctrl+W" },
        .reopen_tab => .{ .label = "Reopen closed tab", .keys = "Ctrl+Shift+T" },
        .next_tab => .{ .label = "Next tab", .keys = "Ctrl+Tab" },
        .prev_tab => .{ .label = "Previous tab", .keys = "Ctrl+Shift+Tab" },
        .back => .{ .label = "Back", .keys = "Alt+Left", .icon = .back },
        .forward => .{ .label = "Forward", .keys = "Alt+Right", .icon = .forward },
        .up => .{ .label = "Up", .keys = "Alt+Up", .icon = .up },
        .home => .{ .label = "Go home", .keys = "Alt+Home", .icon = .home },
        .refresh => .{ .label = "Refresh", .keys = "F5", .icon = .refresh },
        .address => .{ .label = "Type a path", .keys = "Ctrl+L" },
        .find => .{ .label = "Find", .keys = "Ctrl+F", .icon = .search },
        .search_all => .{ .label = "Search in subfolders", .keys = "Ctrl+Shift+F", .icon = .search },
        .dual => .{ .label = "Two panes", .keys = "F3", .icon = .dual },
        .switch_pane => .{ .label = "Switch pane", .keys = "Tab" },
        .preview => .{ .label = "Preview", .keys = "Space", .icon = .preview },
        .sidebar => .{ .label = "Sidebar", .keys = "Ctrl+B" },
        .hidden => .{ .label = "Hidden files", .keys = "Ctrl+H", .icon = .eye },
        .view_details => .{ .label = "Details view", .keys = "Ctrl+1", .icon = .details },
        .view_list => .{ .label = "List view", .keys = "Ctrl+2", .icon = .list },
        .view_icons => .{ .label = "Icon view", .keys = "Ctrl+3", .icon = .grid },
        .bigger => .{ .label = "Bigger icons", .keys = "Ctrl++" },
        .smaller => .{ .label = "Smaller icons", .keys = "Ctrl+-" },
        .sort_name => .{ .label = "Sort by name" },
        .sort_size => .{ .label = "Sort by size" },
        .sort_kind => .{ .label = "Sort by type" },
        .sort_date => .{ .label = "Sort by date" },
        .group_none => .{ .label = "No groups" },
        .group_kind => .{ .label = "Group by type" },
        .group_date => .{ .label = "Group by date" },
        .sizes => .{ .label = "Calculate folder sizes", .keys = "Ctrl+Shift+S" },
        .dups => .{ .label = "Find duplicate files here" },
        .pin => .{ .label = "Add or remove favorite", .keys = "Ctrl+D", .icon = .star },
        .theme => .{ .label = "Dark or light", .icon = .sun },
        .settings => .{ .label = "Settings", .keys = "Ctrl+," },
        .connect => .{ .label = "Connect to server…", .icon = .net },
        .about => .{ .label = "About Den Penthouse" },
        .palette => .{ .label = "All commands", .keys = "Ctrl+Shift+P", .icon = .menu },
        .side_open => .{ .label = if (target.dev.len > 0 and target.path.len == 0) "Mount and open" else "Open", .icon = .folder },
        .side_tab => .{ .label = "Open in new tab", .icon = .plus },
        .side_window => .{ .label = "Open in new window", .icon = .app },
        .side_other => .{ .label = "Open in other pane", .icon = .dual },
        .side_terminal => .{ .label = "Terminal here", .icon = .code },
        .side_copy_path => .{ .label = "Copy path", .icon = .copy },
        .side_pin => .{ .label = if (pinned(target.path)) "Remove from favorites" else "Add to favorites", .icon = .star },
        .side_properties => .{ .label = "Properties" },
        .side_eject => .{ .label = if (target.removable) "Eject" else if (target.remote) "Disconnect" else "Unmount", .icon = .eject },
        .side_empty => .{ .label = "Empty trash", .icon = .trash },
        .quit => .{ .label = "Quit", .keys = "Ctrl+Q" },
    };
}

/// Whether a command makes sense right now.
pub fn can(c: Cmd) bool {
    const t = cur();
    const n = t.nsel;
    const plain = t.kind == .dir;
    // The picker keeps to finding and naming things.
    if (chooser.on) switch (c) {
        .open, .new_folder, .rename, .undo, .copy_path, .properties, .back, .forward, .up, .home, .refresh, .address, .find, .search_all => {},
        .preview, .sidebar, .hidden, .view_details, .view_list, .view_icons, .bigger, .smaller, .quit => {},
        .sort_name, .sort_size, .sort_kind, .sort_date, .group_none, .group_kind, .group_date => {},
        .select_all, .invert => return chooser.multiple,
        else => return false,
    };
    return switch (c) {
        .open, .copy, .copy_path, .copy_other, .send_to => n > 0,
        .properties => n > 0 or plain,
        .open_tab, .open_window, .open_other => n > 0 and t.kind != .trash and blk: {
            const e = one() orelse break :blk n > 1;
            break :blk e.dir;
        },
        .open_with, .cut, .trash, .rename, .move_other => n > 0 and t.kind != .trash,
        .delete => n > 0,
        .zip, .targz => n > 0 and plain,
        .extract => t.kind != .trash and if (one()) |e| ops.isArchive(e.name) else false,
        .restore => n > 0 and t.kind == .trash,
        .empty_trash => t.kind == .trash and t.all.items.len > 0,
        .new_folder, .new_file, .paste, .link, .terminal, .sizes, .dups, .up => plain,
        .undo => undos.items.len > 0,
        .back => t.back.items.len > 0,
        .forward => t.fwd.items.len > 0,
        .reopen_tab => closed.items.len > 0,
        .pin => plain,
        .side_open => target.path.len > 0 or target.dev.len > 0 or target.phone,
        .side_tab, .side_window => target.path.len > 0 or target.dev.len > 0,
        .side_other, .side_terminal, .side_copy_path, .side_pin, .side_properties => target.kind == .dir and target.path.len > 0,
        .side_eject => target.path.len > 1,
        .side_empty => target.full,
        else => true,
    };
}

fn destDir() ?[]const u8 {
    const t = cur();
    if (t.kind == .dir) return t.path;
    say("Open a folder first", .{});
    return null;
}
fn setView(v: cfg.View) void {
    cur().view = v;
    cfg.s.view = v;
    cur().reveal = true;
}
fn setSort(b: fsx.Sort) void {
    const t = cur();
    t.order.desc = if (t.order.by == b) !t.order.desc else b == .size or b == .date;
    t.order.by = b;
    cfg.s.sort = b;
    cfg.s.descending = t.order.desc;
    arrange(t);
}
fn setGroup(g: fsx.Group) void {
    cur().order.group = g;
    cfg.s.group = g;
    arrange(cur());
}

pub fn run(c: Cmd) void {
    dirty = true;
    if (!can(c)) return;
    const t = cur();
    const a = frame.allocator();
    switch (c) {
        .open => {
            const l = chosen();
            if (chooser.on and !(l.len == 1 and one().?.dir)) return chooser.accept();
            if (l.len > 12) return say("Select 12 or fewer items to open at once", .{});
            const e = one();
            if (e != null and e.?.dir) return openDir(t, e.?);
            for (l) |p| openFile(p);
        },
        .open_tab, .open_other => for (t.vis.items) |k| {
            const e = t.all.items[k];
            if (!e.selected or !e.dir) continue;
            if (c == .open_other) {
                if (!cfg.s.dual) run(.dual);
                go(tabOf(1 - side), .{ .kind = .dir, .path = t.full(a, &e) });
                break;
            }
            newTab(side, .{ .kind = .dir, .path = t.full(a, &e) }, false);
        },
        .open_window => for (chosen(), 0..) |p, i| {
            if (i == 12) break;
            if (fsx.isDir(p)) newWindow(p);
        },
        .open_with => startPicker(.apps),
        .new_folder, .new_file => {
            const j = ops.create(if (c == .new_folder) .mkdir else .touch);
            j.dst = fsx.join(j.alloc(), t.path, if (c == .new_folder) "New folder" else "New file.txt");
            ops.submit(j);
        },
        .cut, .copy => {
            setClip(chosen(), c == .cut);
            say("{s} {d} item{s}", .{ if (c == .cut) "Cut" else "Copied", t.nsel, if (t.nsel == 1) "" else "s" });
        },
        .paste, .link => {
            paste_link = c == .link;
            if (owns_clip) return pasteFiles(clip.items, clip_cut);
            paste_for = .files;
            x.convert(x.atom("CLIPBOARD"), x.atom("TARGETS"), x.atom("PENTHOUSE_SEL"), 0);
        },
        .rename => if (t.nsel == 1) startRename() else {
            overlay = .batch;
            focus = .field;
            field = 2;
            fields[0].set("");
            fields[1].set("");
            fields[2].set("{name}");
            fields[2].all();
        },
        .trash => trashPaths(chosen()),
        .delete => {
            const l = chosen();
            if (l.len == 1) askConfirm(.delete, l, "Permanently delete \"{s}\"? This can't be undone.", .{one().?.name}) else askConfirm(.delete, l, "Permanently delete {d} items? This can't be undone.", .{l.len});
        },
        .restore => {
            const j = ops.create(.restore);
            j.title = "Restoring";
            ops.dupeList(j, chosen());
            ops.submit(j);
        },
        .empty_trash => {
            var l: List([]const u8) = .empty;
            for (t.all.items) |e| l.append(a, e.full.?) catch {};
            askConfirm(.empty, l.items, "Permanently delete all {d} items in the trash? This can't be undone.", .{l.items.len});
        },
        .undo => {
            const u = undos.pop().?;
            const j = ops.undoJob(u);
            u.deinit();
            ops.submit(j);
        },
        .select_all => {
            for (t.vis.items) |k| t.all.items[k].selected = true;
            count(t);
        },
        .invert => {
            for (t.vis.items) |k| t.all.items[k].selected = !t.all.items[k].selected;
            count(t);
        },
        .copy_path => {
            setClipText(std.mem.join(a, "\n", chosen()) catch return);
            say("Path copied", .{});
        },
        .terminal => openTerminal(if (one()) |e| (if (e.dir) t.full(a, e) else t.path) else t.path),
        .properties => openProps(),
        .extract, .zip, .targz => {
            const l = chosen();
            const j = ops.create(switch (c) {
                .extract => .extract,
                .zip => .zip,
                else => .targz,
            });
            j.title = if (c == .extract) "Extracting" else "Compressing";
            ops.dupeList(j, l);
            j.dst = j.alloc().dupe(u8, if (t.kind == .dir) t.path else fsx.parent(l[0])) catch return;
            ops.submit(j);
        },
        .send_to => startPicker(.send),
        .copy_other, .move_other => {
            if (!cfg.s.dual or tabOf(1 - side).kind != .dir) return say("Open two panes first (F3)", .{});
            transfer(chosen(), tabOf(1 - side).path, c == .move_other);
        },
        .new_tab => newTab(side, .{ .kind = .dir, .path = if (t.kind == .dir) t.path else home }, true),
        .close_tab => closeTab(side, panes[side].active),
        .reopen_tab => newTab(side, closed.pop().?, true),
        .next_tab, .prev_tab => {
            const n = panes[side].tabs.items.len;
            panes[side].active = (panes[side].active + (if (c == .next_tab) 1 else n - 1)) % n;
            stopRename();
            reload(cur());
            tabsChanged();
        },
        .back => history(t, false),
        .forward => history(t, true),
        .up => goUp(t),
        .home => goDir(home),
        .refresh => {
            reload(t);
            scan.refreshDrives();
        },
        .address => {
            address.set(if (t.kind == .dir) t.path else home);
            address.all();
            focus = .address;
        },
        .find => {
            focus = .search;
            t.filter.all();
        },
        .search_all => if (t.filter.buf.items.len > 0) startSearch(false) else {
            focus = .search;
            say("Type what to look for, then press Enter to search subfolders", .{});
        },
        .dual => {
            cfg.s.dual = !cfg.s.dual;
            if (cfg.s.dual and panes[1].tabs.items.len == 0) newTab(1, .{ .kind = .dir, .path = if (t.kind == .dir) t.path else home }, true);
            side = 0;
            reload(tabOf(0));
            if (cfg.s.dual) reload(tabOf(1));
            tabsChanged();
        },
        .switch_pane => if (cfg.s.dual) setSide(1 - side),
        .preview => cfg.s.preview = !cfg.s.preview,
        .sidebar => cfg.s.sidebar = !cfg.s.sidebar,
        .hidden => {
            cfg.s.hidden = !cfg.s.hidden;
            reloadAll();
        },
        .view_details => setView(.details),
        .view_list => setView(.list),
        .view_icons => setView(.icons),
        .bigger, .smaller => {
            cfg.s.icon_size = std.math.clamp(cfg.s.icon_size + if (c == .bigger) @as(i32, 16) else -16, 32, 256);
            if (t.view != .icons) setView(.icons);
        },
        .sort_name => setSort(.name),
        .sort_size => setSort(.size),
        .sort_kind => setSort(.kind),
        .sort_date => setSort(.date),
        .group_none => setGroup(.none),
        .group_kind => setGroup(.kind),
        .group_date => setGroup(.date),
        .sizes => {
            var l: List([]const u8) = .empty;
            for (t.all.items) |*e| if (e.dir and !e.link) l.append(a, t.full(a, e)) catch {};
            if (l.items.len == 0) return;
            ids += 1;
            size_id = ids;
            size_lost = 0;
            if (!scan.measure(.list, size_id, l.items)) return say("Couldn't start counting", .{});
            say("Calculating sizes of {d} folders", .{l.items.len});
        },
        .dups => startSearch(true),
        .pin => togglePin(if (one()) |e| (if (e.dir) t.full(a, e) else t.path) else t.path),
        .theme => cfg.s.dark = !cfg.s.dark,
        .settings => overlay = .settings,
        .connect => {
            overlay = .connect;
            focus = .field;
            field = 0;
            fields[0].set("smb://");
            fields[1].set("");
            fields[2].set("");
        },
        .about => overlay = .about,
        .palette => startPicker(.commands),
        .quit => quitting = true,
        .side_open => openTarget(.here),
        .side_tab => openTarget(.tab),
        .side_window => openTarget(.window),
        .side_other => {
            if (!cfg.s.dual) run(.dual);
            go(tabOf(1 - side), target.loc());
        },
        .side_terminal => openTerminal(target.path),
        .side_copy_path => {
            setClipText(target.path);
            say("Path copied", .{});
        },
        .side_pin => togglePin(target.path),
        .side_properties => showProps(&.{target.path}, true),
        .side_eject => if (targetDrive()) |d| eject(d),
        .side_empty => {
            const l = trashed(a);
            if (l.len == 0) return say("The trash is already empty", .{});
            if (l.len == 1) return askConfirm(.empty, l, "Permanently delete the one item in the trash? This can't be undone.", .{});
            askConfirm(.empty, l, "Permanently delete all {d} items in the trash? This can't be undone.", .{l.len});
        },
    }
}

// ---------------------------------------------------------------- the sidebar's menu

/// What was right-clicked in the sidebar. Drives come and go while the menu is
/// open, so this holds copies and never a position in a list.
pub const Target = struct {
    kind: Kind = .dir,
    path: []const u8 = "",
    dev: []const u8 = "",
    removable: bool = false,
    remote: bool = false,
    phone: bool = false,
    /// There is something in the trash.
    full: bool = false,

    fn loc(t: Target) Loc {
        return .{ .kind = t.kind, .path = t.path };
    }
};
pub var target: Target = .{};
var target_arena: std.heap.ArenaAllocator = .init(gpa);
pub fn aim(t: Target) void {
    _ = target_arena.reset(.free_all);
    const a = target_arena.allocator();
    target = t;
    target.path = a.dupe(u8, t.path) catch "";
    target.dev = a.dupe(u8, t.dev) catch "";
    if (t.kind == .trash) target.full = trashed(frame.allocator()).len > 0;
}
pub fn aimDrive(d: fsx.Drive) void {
    aim(.{ .path = d.path, .dev = d.dev, .removable = d.removable, .remote = d.remote or d.phone, .phone = d.phone });
}
/// The drive as it is now, or null when it is gone.
fn targetDrive() ?fsx.Drive {
    const d = drives orelse return null;
    for (d.list) |v| {
        if (target.dev.len > 0 and std.mem.eql(u8, v.dev, target.dev) and std.mem.eql(u8, v.path, target.path)) return v;
        if (target.dev.len == 0 and v.phone == target.phone and std.mem.eql(u8, v.path, target.path)) return v;
    }
    say("It is no longer connected", .{});
    return null;
}
const Where = enum(u32) { here, tab, window };
fn openAt(l: Loc, w: Where) void {
    switch (w) {
        .here => go(cur(), l),
        .tab => newTab(side, l, false),
        .window => newWindow(switch (l.kind) {
            .trash => "trash:///",
            .recent => "recent:///",
            else => l.path,
        }),
    }
}
fn openTarget(w: Where) void {
    if (target.path.len > 0) return openAt(target.loc(), w);
    if (targetDrive()) |d| mountDrive(d, w);
}
fn newWindow(what: []const u8) void {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    var exe: []const u8 = posix.readlink("/proc/self/exe", &b) catch return;
    // An update puts a new file in place of ours.
    if (std.mem.endsWith(u8, exe, " (deleted)")) exe = exe[0 .. exe.len - 10];
    if (fsx.lstat(exe) == null or !fsx.launch(&.{ exe, what }, home)) say("Couldn't open a new window", .{});
}

pub fn setSide(p: usize) void {
    if (side == p) return;
    stopRename();
    side = p;
    tabsChanged();
}

// ---------------------------------------------------------------- opening things

pub fn openDir(t: *Tab, e: *const Entry) void {
    if (t.kind == .trash) return say("Restore this folder to open it", .{});
    go(t, .{ .kind = .dir, .path = t.full(frame.allocator(), e) });
}

pub fn openFile(p: []const u8) void {
    const a = frame.allocator();
    if (cur().kind == .trash) return say("Restore this file to open it", .{});
    if (std.ascii.endsWithIgnoreCase(p, ".appimage") and !isRemote(p)) {
        const st = fsx.stat(p) orelse return say("It no longer exists", .{});
        if (st.mode & 0o111 == 0) return say("To run it, allow running it in Properties", .{});
        return askConfirm(.run, &.{p}, "Run the program \"{s}\"?", .{fsx.base(p)});
    }
    addRecent(p);
    // Asked here first: xdg-open doesn't find the choice on every desktop.
    if (assoc.programFor(a, assoc.kindOf(a, p, !isRemote(p)))) |ap| if (startApp(ap, &.{p})) return;
    const argv: []const []const u8 = if (fsx.have("xdg-open")) &.{ "xdg-open", p } else if (fsx.have("gio")) &.{ "gio", "open", p } else {
        return startPicker(.apps);
    };
    if (!fsx.launch(a.dupe([]const u8, argv) catch return, fsx.parent(p))) say("Couldn't open {s}", .{fsx.base(p)});
}

fn startApp(ap: fsx.App, files: []const []const u8) bool {
    const a = frame.allocator();
    var argv: List([]const u8) = .empty;
    if (ap.terminal) argv.appendSlice(a, &.{ "x-terminal-emulator", "-e" }) catch return false;
    argv.appendSlice(a, fsx.execArgs(a, ap.exec, files)) catch return false;
    return fsx.launch(argv.items, fsx.parent(files[0]));
}

fn openTerminal(dir: []const u8) void {
    const a = frame.allocator();
    if (cfg.s.terminal.len > 0) {
        if (!fsx.launch(fsx.execArgs(a, cfg.s.terminal, &.{}), dir)) say("{s} is not installed", .{cfg.s.terminal});
        return;
    }
    if (posix.getenv("TERMINAL")) |t| if (t.len > 0 and fsx.have(t)) {
        _ = fsx.launch(&.{t}, dir);
        return;
    };
    for ([_][]const u8{ "konsole", "ptyxis", "kgx", "gnome-terminal", "xfce4-terminal", "kitty", "alacritty", "foot", "wezterm", "zterm", "mate-terminal", "lxterminal", "x-terminal-emulator", "xterm" }) |t| {
        if (!fsx.have(t)) continue;
        // Some of these hand over to a running copy, which ignores our folder.
        const argv: []const []const u8 = if (std.mem.eql(u8, t, "konsole")) &.{ t, "--workdir", dir } else if (std.mem.eql(u8, t, "gnome-terminal")) &.{ t, tmp("--working-directory={s}", .{dir}) } else if (std.mem.eql(u8, t, "ptyxis")) &.{ t, "--new-window", "--working-directory", dir } else &.{t};
        _ = fsx.launch(argv, dir);
        return;
    }
    say("No terminal found. Set one in the settings file", .{});
}

pub var recent: List([]const u8) = .empty;
fn addRecent(p: []const u8) void {
    if (!cfg.s.recent) return;
    for (recent.items, 0..) |r, i| if (std.mem.eql(u8, r, p)) {
        _ = recent.orderedRemove(i);
        break;
    };
    recent.insert(gpa, 0, fsx.dupe(p)) catch return;
    if (recent.items.len > 100) recent.shrinkRetainingCapacity(100);
    cfg.write("recent", std.mem.join(frame.allocator(), "\n", recent.items) catch return);
}
pub fn loadRecent() void {
    const d = std.fs.cwd().readFileAlloc(gpa, cfg.file("recent"), 1 << 20) catch return;
    var it = std.mem.tokenizeScalar(u8, d, '\n');
    while (it.next()) |l| recent.append(gpa, l) catch return;
}
pub fn setRecent(on: bool) void {
    cfg.s.recent = on;
    if (!on) {
        recent.clearRetainingCapacity();
        std.fs.cwd().deleteFile(cfg.file("recent")) catch {};
    }
}

fn pinned(p: []const u8) bool {
    for (cfg.pins.items) |q| if (std.mem.eql(u8, p, q)) return true;
    return false;
}
fn togglePin(p: []const u8) void {
    for (cfg.pins.items, 0..) |q, i| if (std.mem.eql(u8, p, q)) {
        _ = cfg.pins.orderedRemove(i);
        say("Removed from favorites", .{});
        return cfg.save();
    };
    cfg.pins.append(gpa, fsx.dupe(p)) catch return;
    say("Added {s} to favorites", .{fsx.base(p)});
    cfg.save();
}

pub fn submitAddress() void {
    focus = .list;
    var p: []const u8 = std.mem.trim(u8, address.text(), " ");
    const a = frame.allocator();
    if (p.len == 0) return;
    if (std.mem.indexOf(u8, p, "://")) |i| {
        if (std.mem.startsWith(u8, p, "file://")) {
            p = fsx.uriDecode(a, p[7..]);
        } else if (i > 0) return connect(p, "", "");
    }
    if (p[0] == '~') p = std.mem.concat(a, u8, &.{ home, p[1..] }) catch return;
    if (p[0] != '/') p = fsx.join(a, if (cur().kind == .dir) cur().path else home, p);
    p = std.fs.path.resolvePosix(a, &.{p}) catch return;
    if (isRemote(p)) return goDir(p);
    const st = fsx.stat(p) orelse return say("{s} was not found", .{p});
    if (fsx.isDirSt(st)) return goDir(p);
    goDir(fsx.parent(p));
    want(cur(), fsx.base(p));
}

// ---------------------------------------------------------------- moving files

pub fn transfer(paths: []const []const u8, dst: []const u8, move: bool) void {
    if (paths.len == 0) return;
    const j = ops.create(if (move) .move else .copy);
    j.title = if (move) "Moving" else "Copying";
    ops.dupeList(j, paths);
    j.dst = j.alloc().dupe(u8, dst) catch return;
    ops.submit(j);
}
pub fn trashPaths(paths: []const []const u8) void {
    if (paths.len == 0) return;
    const j = ops.create(.trash);
    j.title = "Moving to trash";
    ops.dupeList(j, paths);
    ops.submit(j);
}

pub fn startRename() void {
    const t = cur();
    const e = one() orelse return;
    if (t.kind == .trash) return;
    for (t.vis.items, 0..) |k, i| if (&t.all.items[k] == e) {
        t.cursor = i;
    };
    rename.set(e.name);
    gpa.free(rename_from);
    rename_from = t.full(gpa, e);
    const ext = if (e.dir) "" else std.fs.path.extension(e.name);
    rename.sel = 0;
    rename.cur = e.name.len - ext.len;
    rename_tab = t;
    focus = .rename;
    t.reveal = true;
    dirty = true;
}
pub fn stopRename() void {
    if (focus == .rename) focus = .list;
    rename_tab = null;
}
pub fn badName(n: []const u8) bool {
    return n.len == 0 or n.len > 255 or std.mem.indexOfAny(u8, n, "/\x00") != null or std.mem.eql(u8, n, ".") or std.mem.eql(u8, n, "..");
}
pub fn finishRename() void {
    const t = rename_tab orelse return;
    stopRename();
    dirty = true;
    const n = rename.text();
    if (std.mem.eql(u8, n, fsx.base(rename_from))) return;
    if (badName(n)) return say("That name can't be used", .{});
    const j = ops.create(.pairs);
    const a = j.alloc();
    const from = a.dupe(u8, rename_from) catch return;
    const p = a.alloc(ops.Move, 1) catch return;
    p[0] = .{ .from = from, .to = fsx.join(a, fsx.parent(from), n) };
    j.pairs = p;
    j.title = "Renaming";
    t.want = fsx.dupe(n);
    ops.submit(j);
}

/// New name for item `i` of a batch: {name}, {n}, {nn}, {nnn}, {date}. The
/// extension stays.
pub fn batchName(a: std.mem.Allocator, e: *const Entry, i: usize) []const u8 {
    const ext = if (e.dir) "" else std.fs.path.extension(e.name);
    var stem: []const u8 = e.name[0 .. e.name.len - ext.len];
    if (fields[0].text().len > 0) stem = std.mem.replaceOwned(u8, a, stem, fields[0].text(), fields[1].text()) catch return e.name;
    var o: List(u8) = .empty;
    const f = fields[2].text();
    var k: usize = 0;
    var db: [32]u8 = undefined;
    while (k < f.len) {
        const rest = f[k..];
        if (std.mem.startsWith(u8, rest, "{name}")) {
            o.appendSlice(a, stem) catch {};
            k += 6;
        } else if (std.mem.startsWith(u8, rest, "{nnn}")) {
            o.print(a, "{d:0>3}", .{i + 1}) catch {};
            k += 5;
        } else if (std.mem.startsWith(u8, rest, "{nn}")) {
            o.print(a, "{d:0>2}", .{i + 1}) catch {};
            k += 4;
        } else if (std.mem.startsWith(u8, rest, "{n}")) {
            o.print(a, "{d}", .{i + 1}) catch {};
            k += 3;
        } else if (std.mem.startsWith(u8, rest, "{date}")) {
            const d = fsx.date(e.mtime, &db);
            o.appendSlice(a, d[0..@min(10, d.len)]) catch {};
            k += 6;
        } else {
            o.append(a, f[k]) catch {};
            k += 1;
        }
    }
    o.appendSlice(a, ext) catch {};
    return o.items;
}
/// Why the current batch can't run, or null when it can.
pub fn batchProblem() ?[]const u8 {
    const t = cur();
    const a = frame.allocator();
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var olds: std.StringHashMapUnmanaged(void) = .empty;
    for (t.vis.items) |k| if (t.all.items[k].selected) olds.put(a, t.full(a, &t.all.items[k]), {}) catch {};
    var i: usize = 0;
    for (t.vis.items) |k| {
        const e = &t.all.items[k];
        if (!e.selected) continue;
        defer i += 1;
        const n = batchName(a, e, i);
        if (badName(n)) return "Some names would be empty or not allowed";
        const p = fsx.join(a, fsx.parent(t.full(a, e)), n);
        if ((seen.fetchPut(a, p, {}) catch null) != null) return "Two items would get the same name. Add {n} to number them";
        if (!olds.contains(p) and !t.remote and fsx.lstat(p) != null) return tmp("\"{s}\" already exists", .{n});
    }
    return null;
}
pub fn runBatch() void {
    if (batchProblem()) |p| return say("{s}", .{p});
    const t = cur();
    const j = ops.create(.pairs);
    const a = j.alloc();
    j.title = "Renaming";
    var l: List(ops.Move) = .empty;
    var i: usize = 0;
    for (t.vis.items) |k| {
        const e = &t.all.items[k];
        if (!e.selected) continue;
        defer i += 1;
        const from = t.full(a, e);
        const n = batchName(a, e, i);
        if (!std.mem.eql(u8, n, e.name)) l.append(a, .{ .from = from, .to = fsx.join(a, fsx.parent(from), n) }) catch return;
    }
    j.pairs = l.items;
    close();
    ops.submit(j);
}

// ---------------------------------------------------------------- clipboard

pub var clip: List([]const u8) = .empty;
pub var clip_cut = false;
pub var clip_text: []const u8 = "";
pub var owns_clip = false;
pub var paste_for: enum { none, files, text } = .none;
var paste_link = false;

fn setClip(l: []const []const u8, cut: bool) void {
    for (clip.items) |p| gpa.free(p);
    clip.clearRetainingCapacity();
    for (l) |p| clip.append(gpa, fsx.dupe(p)) catch {};
    clip_cut = cut;
    gpa.free(clip_text);
    clip_text = std.mem.join(gpa, "\n", l) catch "";
    owns_clip = true;
    if (!headless) x.own(x.atom("CLIPBOARD"), 0);
}
pub fn setClipText(s: []const u8) void {
    setClip(&.{}, false);
    gpa.free(clip_text);
    clip_text = fsx.dupe(s);
}
pub fn pasteFiles(l: []const []const u8, cut: bool) void {
    const d = destDir() orelse return;
    if (l.len == 0) return say("There are no files to paste", .{});
    if (paste_link) {
        paste_link = false;
        for (l) |p| {
            const to = ops.uniqueName(frame.allocator(), fsx.join(frame.allocator(), d, fsx.base(p)), true);
            posix.symlink(p, to) catch |e| return say("Couldn't create the link: {s}", .{ops.describe(e)});
        }
        return;
    }
    transfer(l, d, cut);
    if (cut and owns_clip) setClip(&.{}, false);
}

// ---------------------------------------------------------------- search

pub fn startSearch(dups: bool) void {
    const t = cur();
    const root = if (t.kind == .dir) t.path else if (t.search) |s| s.root else home;
    const text = t.filter.text();
    if (!dups and scan.Query.parse(text).empty()) return;
    if (dups and t.kind != .dir) return;
    const s = scan.search(root, text, dups, cfg.s.hidden) orelse return;
    const q = fsx.dupe(text);
    if (t.kind != .search) t.back.append(gpa, .{ .kind = t.kind, .path = t.path }) catch {};
    freeEntries(t);
    t.path = fsx.dupe(root);
    t.kind = .search;
    t.query = q;
    t.dups = dups;
    t.search = s;
    t.err = "";
    t.scroll = 0;
    t.cursor = 0;
    if (dups) t.order.by = .name;
    if (t.view == .icons) t.view = .details;
    t.filter.set("");
    if (focus == .search) focus = .list;
    tabsChanged();
}

// ---------------------------------------------------------------- pickers

pub const Pick = struct { label: []const u8, detail: []const u8 = "", icon: gfx.Icon, act: union(enum) { cmd: Cmd, dir: []const u8, app: usize, send: []const u8 } };
pub const PickKind = enum { commands, apps, send };
pub var pick_kind: PickKind = .commands;
pub var pick_edit: Edit = .{};
pub var picks: List(Pick) = .empty;
var pick_arena: std.heap.ArenaAllocator = .init(gpa);
var apps: []fsx.App = &.{};
/// "Open with" keeps the choice for these kinds of files.
pub var pick_always = true;
pub var pick_keys: []const []const u8 = &.{};
pub var pick_what: []const u8 = "";
/// The program that opens them now.
var pick_current: []const u8 = "";

pub fn startPicker(k: PickKind) void {
    pick_kind = k;
    pick_edit.set("");
    overlay = .picker;
    focus = .pick;
    _ = pick_arena.reset(.free_all);
    if (k == .apps) {
        apps = fsx.apps(pick_arena.allocator());
        findKinds(pick_arena.allocator());
    }
    fillPicker();
}

fn findKinds(a: std.mem.Allocator) void {
    pick_always = true;
    pick_what = "";
    pick_current = "";
    var keys: List([]const u8) = .empty;
    var first: assoc.Kind = undefined;
    var same = true;
    const t = cur();
    for (t.all.items) |*e| {
        // Never for folders: those belong to the file manager.
        if (!e.selected or e.dir) continue;
        const p = t.full(a, e);
        const k = assoc.kindOf(a, p, !isRemote(p));
        const key = k.key orelse continue;
        if (keys.items.len == 0) first = k else if (!std.mem.eql(u8, first.ext, k.ext)) same = false;
        for (keys.items) |o| {
            if (std.mem.eql(u8, o, key)) break;
        } else keys.append(a, key) catch return;
    }
    pick_keys = keys.items;
    if (pick_keys.len == 0) return;
    pick_what = if (!same) "these kinds of files" else if (first.ext.len > 0) (std.fmt.allocPrint(a, ".{s} files", .{first.ext}) catch return) else "files like this one";
    if (pick_keys.len == 1) if (assoc.programFor(a, first)) |ap| {
        pick_current = ap.id;
    };
}

pub const Place = struct { label: []const u8, path: []const u8, icon: gfx.Icon };
/// Home and the standard folders, using the names the desktop configured.
pub var places: List(Place) = .empty;
pub fn findPlaces() void {
    const a = gpa;
    const conf = std.fs.cwd().readFileAlloc(a, fsx.join(a, posix.getenv("XDG_CONFIG_HOME") orelse fsx.join(a, home, ".config"), "user-dirs.dirs"), 1 << 16) catch "";
    places.append(a, .{ .label = "Home", .path = home, .icon = .home }) catch return;
    for ([_]struct { []const u8, []const u8, gfx.Icon }{
        .{ "DESKTOP", "Desktop", .desktop },    .{ "DOWNLOAD", "Downloads", .download }, .{ "DOCUMENTS", "Documents", .document },
        .{ "MUSIC", "Music", .music },          .{ "PICTURES", "Pictures", .picture },   .{ "VIDEOS", "Videos", .video },
    }) |d| {
        var p = fsx.join(a, home, d[1]);
        var it = std.mem.tokenizeScalar(u8, conf, '\n');
        while (it.next()) |l| {
            if (!std.mem.startsWith(u8, l, "XDG_") or !std.mem.startsWith(u8, l[4..], d[0]) or !std.mem.startsWith(u8, l[4 + d[0].len ..], "_DIR=\"")) continue;
            const v = std.mem.trimRight(u8, l[4 + d[0].len + 6 ..], "\" \r/");
            p = if (std.mem.startsWith(u8, v, "$HOME")) std.mem.concat(a, u8, &.{ home, v[5..] }) catch p else fsx.dupe(v);
        }
        if (!std.mem.eql(u8, p, home) and fsx.isDir(p)) places.append(a, .{ .label = d[1], .path = p, .icon = d[2] }) catch return;
    }
}

pub fn fillPicker() void {
    picks.clearRetainingCapacity();
    sel_row = 0;
    pick_scroll = 0;
    dirty = true;
    const a = pick_arena.allocator();
    const q = pick_edit.text();
    const add = struct {
        fn f(qq: []const u8, p: Pick) void {
            var it = std.mem.tokenizeScalar(u8, qq, ' ');
            while (it.next()) |w| if (!fsx.containsIgnoreCase(p.label, w) and !fsx.containsIgnoreCase(p.detail, w)) return;
            picks.append(gpa, p) catch {};
        }
    }.f;
    switch (pick_kind) {
        .commands => {
            for (std.enums.values(Cmd)) |c| if (c != .palette and !c.ofSide() and can(c)) {
                const i = info(c);
                add(q, .{ .label = i.label, .detail = i.keys, .icon = i.icon orelse .chevron, .act = .{ .cmd = c } });
            };
            if (q.len > 0) {
                for (places.items) |p| add(q, .{ .label = p.label, .detail = p.path, .icon = p.icon, .act = .{ .dir = p.path } });
                for (cfg.pins.items) |p| add(q, .{ .label = fsx.base(p), .detail = p, .icon = .star, .act = .{ .dir = p } });
            }
        },
        .apps => for (apps, 0..) |p, i| add(q, .{ .label = p.name, .detail = if (std.mem.eql(u8, p.id, pick_current)) "Opens them now" else "", .icon = .app, .act = .{ .app = i } }),
        .send => {
            for (places.items) |p| add(q, .{ .label = p.label, .detail = p.path, .icon = p.icon, .act = .{ .send = p.path } });
            for (cfg.pins.items) |p| add(q, .{ .label = fsx.base(p), .detail = p, .icon = .star, .act = .{ .send = p } });
            if (drives) |d| for (d.list) |v| if (v.path.len > 1) add(q, .{ .label = a.dupe(u8, v.label) catch return, .detail = a.dupe(u8, v.path) catch return, .icon = .usb, .act = .{ .send = a.dupe(u8, v.path) catch return } });
        },
    }
}
pub fn pickNow(i: usize) void {
    if (i >= picks.items.len) return;
    const p = picks.items[i];
    const l = chosen();
    close();
    switch (p.act) {
        .cmd => |c| run(c),
        .dir => |d| goDir(d),
        .send => |d| transfer(l, d, false),
        .app => |k| {
            const ap = apps[k];
            for (l) |f| addRecent(f);
            if (!startApp(ap, l)) return say("Couldn't start {s}", .{ap.name});
            if (!pick_always or pick_keys.len == 0) return;
            assoc.choose(frame.allocator(), pick_keys, ap.id) catch return say("Opened it, but couldn't save {s} for next time", .{ap.name});
            setup.refreshKde();
            say("From now on {s} open with {s}", .{ pick_what, ap.name });
        },
    }
}

// ---------------------------------------------------------------- properties

pub const Props = struct {
    paths: [][]const u8 = &.{},
    id: u32 = 0,
    dir: bool = false,
    /// The paths that are finished, and the one being counted now.
    sum: Total = .{},
    now: Total = .{},
    done: bool = false,
    /// When the count last moved.
    heard: i64 = 0,
    st: ?linux.Statx = null,
    owner: []const u8 = "",
    hash: []const u8 = "",
    hashing: bool = false,
    target: []const u8 = "",
};
pub var props: Props = .{};
var props_arena: std.heap.ArenaAllocator = .init(gpa);
var size_id: u32 = 0;
var size_lost: u64 = 0;

/// When the open Properties window should say that the drive isn't answering.
pub fn stallAt() ?i64 {
    return if (overlay == .props and !props.done) props.heard + 5000 else null;
}

pub const Total = struct {
    bytes: u64 = 0,
    files: u64 = 0,
    dirs: u64 = 0,
    lost_dirs: u64 = 0,
    lost_files: u64 = 0,

    fn of(r: scan.Sized) Total {
        return .{ .bytes = r.bytes, .files = r.files, .dirs = r.dirs, .lost_dirs = r.lost_dirs, .lost_files = r.lost_files };
    }
    pub fn plus(a: Total, b: Total) Total {
        return .{ .bytes = a.bytes + b.bytes, .files = a.files + b.files, .dirs = a.dirs + b.dirs, .lost_dirs = a.lost_dirs + b.lost_dirs, .lost_files = a.lost_files + b.lost_files };
    }
};

fn openProps() void {
    const l = chosen();
    if (l.len == 0) return showProps(&.{cur().path}, true);
    const t = cur();
    const dir = for (t.all.items) |*e| {
        if (e.selected) break e.dir;
    } else false;
    showProps(l, dir);
}
/// `dir` says what a single path is, for network folders that can't be asked here.
fn showProps(l: []const []const u8, dir: bool) void {
    _ = props_arena.reset(.free_all);
    const a = props_arena.allocator();
    const own = a.alloc([]const u8, l.len) catch return;
    for (l, 0..) |p, i| own[i] = a.dupe(u8, p) catch return;
    ids += 1;
    props = .{ .paths = own, .id = ids, .dir = dir, .heard = std.time.milliTimestamp() };
    overlay = .props;
    if (!isRemote(own[0])) refreshStat();
    if (!scan.measure(.props, ids, own)) props.done = true;
}
fn refreshStat() void {
    const a = props_arena.allocator();
    if (props.paths.len != 1) return;
    props.st = fsx.lstat(props.paths[0]);
    const st = props.st orelse return;
    if (linux.S.ISLNK(st.mode)) {
        var b: [posix.PATH_MAX]u8 = undefined;
        props.target = a.dupe(u8, posix.readlink(props.paths[0], &b) catch "") catch "";
    }
    props.owner = std.fmt.allocPrint(a, "{s} / {s}", .{ idName(a, "/etc/passwd", st.uid), idName(a, "/etc/group", st.gid) }) catch "";
}
fn idName(a: std.mem.Allocator, f: []const u8, id: u32) []const u8 {
    const num = std.fmt.allocPrint(a, "{d}", .{id}) catch return "";
    const d = std.fs.cwd().readFileAlloc(a, f, 1 << 20) catch return num;
    var it = std.mem.tokenizeScalar(u8, d, '\n');
    while (it.next()) |l| {
        var p = std.mem.splitScalar(u8, l, ':');
        const n = p.next() orelse continue;
        _ = p.next();
        if (std.mem.eql(u8, p.next() orelse "", num)) return n;
    }
    return num;
}
pub fn toggleMode(bit: u4) void {
    const st = props.st orelse return;
    const z = posix.toPosixPath(props.paths[0]) catch return;
    const rc = linux.chmod(&z, (st.mode ^ (@as(u32, 1) << bit)) & 0o7777);
    if (linux.E.init(rc) != .SUCCESS) say("You can't change permissions here", .{});
    refreshStat();
}
pub fn startHash() void {
    if (props.hashing or props.paths.len != 1) return;
    const j = ops.create(.sha256);
    j.title = "Calculating SHA-256";
    j.tag = props.id;
    ops.dupeList(j, props.paths);
    props.hashing = true;
    ops.submit(j);
}

// ---------------------------------------------------------------- drives and servers

const Tag = struct {
    const unmount = 2;
    const power = 3;
    const gio_mount = 4;
    const gio_info = 5;
    const phone = 6;
    /// Plus where to open it, see Where.
    const mount_at = 10;
};
fn cmdJob(tag: u32, title: []const u8, argv: []const []const u8, timeout: u32) *ops.Job {
    const j = ops.create(.command);
    j.tag = tag;
    j.title = title;
    j.timeout_ms = timeout;
    const a = j.alloc();
    const l = a.alloc([]const u8, argv.len) catch @panic("oom");
    for (argv, 0..) |s, i| l[i] = a.dupe(u8, s) catch @panic("oom");
    j.argv = l;
    return j;
}
/// The desktop may ask for a password first, as it does for drives listed in
/// /etc/fstab, so leave time to type it. The work can be canceled meanwhile.
const asks_ms = 5 * 60_000;
pub fn openDrive(d: fsx.Drive) void {
    if (d.path.len > 0) return goDir(d.path);
    mountDrive(d, .here);
}
fn mountDrive(d: fsx.Drive, w: Where) void {
    if (d.path.len > 0) return openAt(.{ .kind = .dir, .path = d.path }, w);
    if (d.phone) return ops.submit(cmdJob(Tag.phone, "Looking for the phone", &.{ "gio", "mount", "-li" }, 2000));
    // It picks the driver itself, and opens a Windows drive that wasn't shut
    // down properly read-only.
    if (fsx.usesZmount()) return ops.submit(cmdJob(Tag.mount_at + @intFromEnum(w), "Mounting", &.{ "zmount", "mount", d.dev }, asks_ms));
    if (d.ntfs and !fsx.have("ntfs-3g")) return say("Install ntfs-3g to open Windows drives safely", .{});
    // "ntfs" selects ntfs-3g, which refuses to write to a drive Windows left
    // unclean, instead of the kernel driver.
    const j = if (d.ntfs) cmdJob(Tag.mount_at + @intFromEnum(w), "Mounting", &.{ "udisksctl", "mount", "-b", d.dev, "-t", "ntfs" }, asks_ms) else cmdJob(Tag.mount_at + @intFromEnum(w), "Mounting", &.{ "udisksctl", "mount", "-b", d.dev }, asks_ms);
    ops.submit(j);
}
pub fn eject(d: fsx.Drive) void {
    // Step out first, or our own tabs would keep the drive busy.
    for (panes) |p| for (p.tabs.items) |t| if (fsx.under(t.path, d.path)) go(t, .{ .kind = .dir, .path = home });
    if (d.dev.len > 0) {
        const argv: []const []const u8 = if (fsx.usesZmount()) &.{ "zmount", "unmount", d.dev } else &.{ "udisksctl", "unmount", "-b", d.dev };
        const j = cmdJob(Tag.unmount, "Writing the last data", argv, 0);
        j.dst = "/";
        ops.submit(j);
    } else ops.submit(cmdJob(0, "Disconnecting", &.{ "gio", "mount", "-u", d.path }, 10_000));
}
pub fn connect(url: []const u8, user: []const u8, pass: []const u8) void {
    const u = std.Uri.parse(url) catch return say("That address isn't valid", .{});
    const port: u16 = u.port orelse if (std.mem.eql(u8, u.scheme, "smb")) 445 else if (std.mem.eql(u8, u.scheme, "sftp") or std.mem.eql(u8, u.scheme, "ssh")) 22 else if (std.mem.eql(u8, u.scheme, "ftp")) 21 else if (std.mem.eql(u8, u.scheme, "dav")) 80 else if (std.mem.eql(u8, u.scheme, "davs")) 443 else {
        return say("Use an address like smb://server/share or sftp://server", .{});
    };
    const h = u.host orelse return say("The address needs a server name", .{});
    const j = cmdJob(Tag.gio_mount, "Connecting", &.{ "gio", "mount", url }, 15_000);
    const a = j.alloc();
    j.host = std.fmt.allocPrint(a, "{s}:{d}", .{ std.mem.trim(u8, h.percent_encoded, "[]"), port }) catch return;
    j.secrets[0] = a.dupe(u8, user) catch return;
    j.secrets[2] = a.dupe(u8, pass) catch return;
    ops.submit(j);
}

pub var undos: List(*ops.Undo) = .empty;

fn after(s: []const u8, key: []const u8) ?[]const u8 {
    const i = std.mem.indexOf(u8, s, key) orelse return null;
    const r = s[i + key.len ..];
    return std.mem.trim(u8, r[0 .. std.mem.indexOfScalar(u8, r, '\n') orelse r.len], " \r.");
}

/// Shows results of finished jobs. Called when a worker wakes the window.
pub fn drain() void {
    while (ops.takeFinished()) |j| {
        dirty = true;
        const took = std.time.milliTimestamp() - j.started;
        if (j.kind == .command) commandDone(j) else if (j.cancel.load(.acquire)) {
            say("{s} was canceled", .{j.title});
        } else if (j.errors > 0) {
            if (j.errors > 1) say("{d} items failed. {s}", .{ j.errors, j.message }) else say("{s}", .{j.message});
        } else if (j.is_undo) {
            say("Undone", .{});
        } else switch (j.kind) {
            .copy, .move => if (took > 1500 or j.skipped > 0) say("{s} {d} item{s}{s}", .{ if (j.kind == .move) "Moved" else "Copied", j.src.len, if (j.src.len == 1) "" else "s", if (j.skipped > 0) tmp(", skipped {d}", .{j.skipped}) else "" }) else if (j.kind == .move) say("Moved {d} item{s}", .{ j.src.len, if (j.src.len == 1) "" else "s" }),
            .trash => say("Moved {d} item{s} to trash", .{ j.src.len, if (j.src.len == 1) "" else "s" }),
            .zip, .targz => say("Compressed", .{}),
            .extract => say("Extracted", .{}),
            .pairs => if (j.pairs.len > 1) say("Renamed {d} items", .{j.pairs.len}),
            else => {},
        }
        if (j.kind == .sha256 and j.tag == props.id) {
            props.hashing = false;
            props.hash = props_arena.allocator().dupe(u8, j.output) catch "";
        }
        if (j.undo) |u| if (!j.is_undo) {
            undos.append(gpa, u) catch {};
            j.undo = null;
            if (undos.items.len > 50) undos.orderedRemove(0).deinit();
            toast_undo = j.kind != .mkdir and j.kind != .touch and toast.len > 0 and toast_until > now;
        };
        if ((j.kind == .mkdir or j.kind == .touch) and j.errors == 0) {
            const t = cur();
            if (t.kind == .dir and std.mem.eql(u8, t.path, fsx.parent(j.output))) {
                t.want = fsx.dupe(fsx.base(j.output));
                t.want_rename = true;
            }
        }
        if (j.kind != .sha256 and j.kind != .command) for (0..2) |i| {
            if (panes[i].tabs.items.len == 0 or (i == 1 and !cfg.s.dual)) continue;
            if (focus == .rename and rename_tab == tabOf(i)) continue;
            reload(tabOf(i));
            findWanted(tabOf(i));
        };
        j.destroy();
    }
    while (scan.takeLoad()) |l| {
        for (panes) |p| for (p.tabs.items) |t| {
            if (t.load_id != l.id) continue;
            dirty = true;
            t.loading = 0;
            t.arena.deinit();
            t.arena = l.arena;
            l.arena = .init(gpa);
            std.mem.swap(List(Entry), &t.all, &l.list);
            if (l.err) |e| t.err = fsx.dupe(ops.describe(e));
            arrange(t);
        };
        l.destroy();
    }
    while (scan.takeSize()) |r| {
        defer gpa.free(r.path);
        dirty = true;
        if (r.id == props.id) {
            props.heard = std.time.milliTimestamp();
            if (r.partial) {
                props.now = .of(r);
                continue;
            }
            props.sum = props.sum.plus(.of(r));
            props.now = .{};
            props.done = r.last;
            continue;
        }
        if (r.id != size_id) continue;
        size_lost += r.lost_dirs + r.lost_files;
        for (panes) |p| for (p.tabs.items) |t| {
            if (t.kind != .dir or !std.mem.eql(u8, t.path, fsx.parent(r.path))) continue;
            for (t.all.items) |*e| if (std.mem.eql(u8, e.name, fsx.base(r.path))) {
                fsx.fill(t.path, e);
                // Nothing in it could be read: no size is better than a wrong 0.
                if (r.files + r.dirs == 0 and r.lost_dirs + r.lost_files > 0) continue;
                e.size = r.bytes;
                e.sized = true;
            };
            if (r.last and t.order.by == .size) arrange(t);
        };
        if (r.last and size_lost > 0) {
            say("Folder sizes are ready, without {d} item{s} that couldn't be read", .{ size_lost, if (size_lost == 1) "" else "s" });
        } else if (r.last) say("Folder sizes are ready", .{});
    }
    for (panes) |p| for (p.tabs.items) |t| if (t.search) |s| {
        const done = s.done.load(.acquire);
        if (s.take(&t.all)) arrange(t);
        if (done) {
            // Names stay in the search arena, so it is kept until the tab moves on.
            dirty = true;
        }
    };
    if (scan.takeDrives()) |d| {
        if (drives) |o| {
            o.arena.deinit();
            gpa.destroy(o);
        } else {
            var ar = first_mounts;
            ar.deinit();
        }
        drives = d;
        mounts = d.mounts;
        dirty = true;
        // A drive pulled out while open: go home rather than show ghosts.
        for (panes) |p| for (p.tabs.items) |t| if (t.kind == .dir and !t.remote and !fsx.isDir(t.path)) {
            if (std.mem.startsWith(u8, t.path, "/media/") or std.mem.startsWith(u8, t.path, "/run/media/") or std.mem.startsWith(u8, t.path, "/mnt/")) go(t, .{ .kind = .dir, .path = home });
        };
    }
}
var first_mounts: std.heap.ArenaAllocator = .init(gpa);
pub fn firstMounts() void {
    mounts = fsx.mounts(first_mounts.allocator());
}

/// What udisks and gio print, without the names meant for programs.
pub fn plainError(m: []const u8) []const u8 {
    if (std.mem.indexOf(u8, m, "Error.NotAuthorized") != null) return "the password wasn't entered, so nothing changed";
    if (std.mem.indexOf(u8, m, "Error.DeviceBusy") != null or std.mem.indexOf(u8, m, "target is busy") != null) return "a program is still using this drive";
    if (std.mem.startsWith(u8, m, "zmount: ")) return if (std.mem.startsWith(u8, m[8..], "busy")) "a program is still using this drive" else m[8..];
    const i = std.mem.indexOf(u8, m, "GDBus.Error:") orelse return m;
    const e = std.mem.indexOfPos(u8, m, i + 12, ": ") orelse return m;
    return m[e + 2 ..];
}

/// Where a drive was mounted. zmount prints only the folder.
pub fn mountedAt(prog: []const u8, output: []const u8) ?[]const u8 {
    if (!std.mem.eql(u8, prog, "zmount")) return after(output, " at ");
    const p = std.mem.trimRight(u8, output, "\r\n");
    return if (p.len > 0 and p[0] == '/') p else null;
}

fn commandDone(j: *ops.Job) void {
    defer scan.refreshDrives();
    const a = frame.allocator();
    if (j.tag == Tag.power) return say("{s}", .{if (j.errors == 0) "Safe to unplug" else if (std.mem.indexOf(u8, j.message, "NotAuthorized") != null) "Unmounted, but the drive is still powered on" else "Unmounted. Other parts of this drive are still in use"});
    if (j.errors > 0) {
        if (fsx.containsIgnoreCase(j.message, "already mounted")) return;
        return say("{s}: {s}", .{ j.title, plainError(j.message) });
    }
    switch (j.tag) {
        Tag.mount_at...Tag.mount_at + 2 => if (mountedAt(j.argv[0], j.output)) |p| openAt(.{ .kind = .dir, .path = a.dupe(u8, p) catch return }, @enumFromInt(j.tag - Tag.mount_at)),
        Tag.unmount => {
            const dev = j.argv[j.argv.len - 1];
            const zm = std.mem.eql(u8, j.argv[0], "zmount");
            // zmount's eject closes every part of the drive, even ones in use.
            if (zm and fsx.othersMounted(a, dev)) return say("Unmounted. Other parts of this drive are still in use", .{});
            say("Unmounted", .{});
            if (drives) |d| for (d.list) |v| {
                if (v.removable and std.mem.eql(u8, v.dev, dev)) ops.submit(cmdJob(Tag.power, "Ejecting", if (zm) &.{ "zmount", "eject", dev } else &.{ "udisksctl", "power-off", "-b", dev }, asks_ms));
            };
        },
        Tag.phone => {
            const u = std.mem.indexOf(u8, j.output, "mtp://") orelse return say("Unlock the phone and allow file transfer, then try again", .{});
            const r = j.output[u..];
            ops.submit(cmdJob(Tag.gio_mount, "Connecting to the phone", &.{ "gio", "mount", r[0 .. std.mem.indexOfAny(u8, r, "\r\n \t") orelse r.len] }, 15_000));
        },
        Tag.gio_mount => ops.submit(cmdJob(Tag.gio_info, "Connecting", &.{ "gio", "info", j.argv[2] }, 10_000)),
        Tag.gio_info => {
            firstMountsAgain();
            if (after(j.output, "local path: ")) |p| goDir(a.dupe(u8, p) catch return) else say("Connected. Install gvfs-fuse to browse it here", .{});
        },
        else => {},
    }
}
/// The mount table must know a new share before we decide how to read it.
fn firstMountsAgain() void {
    const d = drives orelse return;
    d.mounts = fsx.mounts(d.arena.allocator());
    mounts = d.mounts;
}
