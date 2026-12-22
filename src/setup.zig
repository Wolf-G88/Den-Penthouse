//! Makes Den Penthouse the file manager other programs use, for one user, and
//! puts everything back. It only edits plain text files in the home folder and
//! notes what was there before in the file "integration" beside the settings.
const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const dbus = @import("dbus.zig");
const fsx = @import("fsx.zig");
const cfg = @import("config.zig");
const service = @import("service.zig");
const gpa = std.heap.smp_allocator;
const List = std.ArrayList;

pub const portal_id = "den-penthouse";
const desktop_id = "penthouse.desktop";
const picker_key = "org.freedesktop.impl.portal.FileChooser";
const types = [_][]const u8{ "inode/directory", "x-scheme-handler/trash" };
const mark = "# Written by Den Penthouse. Remove it with: penthouse --unsetup\n";

/// Whether the current user has it switched on.
pub var active = false;

pub fn check() void {
    active = std.mem.eql(u8, get(slurp(cfg.file("integration")), "Integration", "state") orelse "", "on");
}

// ---------------------------------------------------------------- ini files

/// The value of `key` in [section], or null.
pub fn get(data: []const u8, section: []const u8, key: []const u8) ?[]const u8 {
    var in = false;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len > 1 and l[0] == '[') in = std.mem.eql(u8, l[1 .. l.len - 1], section);
        const eq = std.mem.indexOfScalar(u8, l, '=') orelse continue;
        if (in and l[0] != '#' and std.mem.eql(u8, std.mem.trim(u8, l[0..eq], " \t"), key)) return std.mem.trim(u8, l[eq + 1 ..], " \t");
    }
    return null;
}
/// Changes one line and leaves everything else as it is. Null removes it.
pub fn set(a: std.mem.Allocator, data: []const u8, section: []const u8, key: []const u8, value: ?[]const u8) []const u8 {
    var o: List(u8) = .empty;
    var in = false;
    var done = value == null;
    const body = std.mem.trimRight(u8, data, "\n");
    var it = std.mem.splitScalar(u8, body, '\n');
    var gap: usize = 0; // end of the last line with text in the section
    while (it.next()) |raw| {
        if (body.len == 0) break;
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len > 1 and l[0] == '[') {
            if (in and !done) {
                o.insertSlice(a, gap, line(a, key, value.?)) catch @panic("oom");
                done = true;
            }
            in = std.mem.eql(u8, l[1 .. l.len - 1], section);
        } else if (in and l.len > 0 and l[0] != '#') if (std.mem.indexOfScalar(u8, l, '=')) |eq| {
            if (std.mem.eql(u8, std.mem.trim(u8, l[0..eq], " \t"), key)) {
                if (value != null and !done) o.appendSlice(a, line(a, key, value.?)) catch @panic("oom");
                done = true;
                gap = o.items.len;
                continue;
            }
        };
        o.appendSlice(a, raw) catch @panic("oom");
        o.append(a, '\n') catch @panic("oom");
        if (l.len > 0) gap = o.items.len;
    }
    if (!done) {
        if (in) o.insertSlice(a, gap, line(a, key, value.?)) catch @panic("oom") else o.print(a, "{s}[{s}]\n{s}", .{ if (o.items.len > 0) "\n" else "", section, line(a, key, value.?) }) catch @panic("oom");
    }
    return o.items;
}
fn line(a: std.mem.Allocator, key: []const u8, v: []const u8) []const u8 {
    return std.fmt.allocPrint(a, "{s}={s}\n", .{ key, v }) catch @panic("oom");
}

fn slurp(p: []const u8) []const u8 {
    return std.fs.cwd().readFileAlloc(gpa, p, 4 << 20) catch "";
}
/// Writes beside and renames, following a link so dotfile setups keep theirs.
fn put(p_in: []const u8, data: []const u8) !void {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const p = std.fs.cwd().realpath(p_in, &b) catch p_in;
    try std.fs.cwd().makePath(fsx.parent(p));
    const t = try std.mem.concat(gpa, u8, &.{ p, ".penthouse-new" });
    errdefer std.fs.cwd().deleteFile(t) catch {};
    try std.fs.cwd().writeFile(.{ .sub_path = t, .data = data });
    try std.fs.cwd().rename(t, p);
}

// ---------------------------------------------------------------- where things are

fn xdg(name: []const u8, fallback: []const u8) []const u8 {
    const v = posix.getenv(name) orelse "";
    return if (v.len > 0 and v[0] == '/') v else fsx.join(gpa, posix.getenv("HOME") orelse "/", fallback);
}
fn configHome() []const u8 {
    return xdg("XDG_CONFIG_HOME", ".config");
}
fn dataHome() []const u8 {
    return xdg("XDG_DATA_HOME", ".local/share");
}

/// Names of the desktop in use, in lower case. An installer has no desktop of
/// its own, so then the user's running programs are asked.
fn desktops() [][]const u8 {
    const v = posix.getenv("XDG_CURRENT_DESKTOP") orelse fromSession("XDG_CURRENT_DESKTOP") orelse "";
    var l: List([]const u8) = .empty;
    const low = std.ascii.allocLowerString(gpa, v) catch return &.{};
    var it = std.mem.tokenizeAny(u8, low, ":;");
    while (it.next()) |d| if (std.mem.indexOfScalar(u8, d, '/') == null) l.append(gpa, d) catch {};
    return l.items;
}
/// A variable from any of the user's running programs that has it.
pub fn fromSession(name: []const u8) ?[]const u8 {
    var d = std.fs.openDirAbsolute("/proc", .{ .iterate = true }) catch return null;
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |e| {
        if (!std.ascii.isDigit(e.name[0])) continue;
        var b: [64]u8 = undefined;
        const p = std.fmt.bufPrint(&b, "/proc/{s}", .{e.name}) catch continue;
        const st = fsx.stat(p) orelse continue;
        if (st.uid != linux.getuid()) continue;
        const env = d.readFileAlloc(gpa, std.fmt.bufPrint(&b, "{s}/environ", .{e.name}) catch continue, 1 << 20) catch continue;
        defer gpa.free(env);
        var vars = std.mem.tokenizeScalar(u8, env, 0);
        while (vars.next()) |v| if (std.mem.startsWith(u8, v, name) and v.len > name.len + 1 and v[name.len] == '=') return fsx.dupe(v[name.len + 1 ..]);
    }
    return null;
}

/// The portal settings in force, searched in the order the portal uses.
fn portalConf(ds: []const []const u8) ?[]const u8 {
    var dirs: List([]const u8) = .empty;
    dirs.append(gpa, configHome()) catch return null;
    var it = std.mem.tokenizeScalar(u8, posix.getenv("XDG_CONFIG_DIRS") orelse "/etc/xdg", ':');
    while (it.next()) |d| dirs.append(gpa, d) catch return null;
    dirs.append(gpa, "/etc") catch return null;
    dirs.append(gpa, dataHome()) catch return null;
    it = std.mem.tokenizeScalar(u8, posix.getenv("XDG_DATA_DIRS") orelse "/usr/local/share:/usr/share", ':');
    while (it.next()) |d| dirs.append(gpa, d) catch return null;
    dirs.append(gpa, "/usr/share") catch return null;
    for (dirs.items) |d| {
        for (ds) |n| {
            const p = std.fmt.allocPrint(gpa, "{s}/xdg-desktop-portal/{s}-portals.conf", .{ d, n }) catch return null;
            if (std.mem.indexOf(u8, slurp(p), "[preferred]") != null) return p;
        }
        const p = std.fmt.allocPrint(gpa, "{s}/xdg-desktop-portal/portals.conf", .{d}) catch return null;
        if (std.mem.indexOf(u8, slurp(p), "[preferred]") != null) return p;
    }
    return null;
}

// ---------------------------------------------------------------- on and off

/// Returns a message for the user, empty when there is nothing to say.
/// `auto` is the package installer: it respects a user who switched this off.
pub fn apply(auto: bool) ![]const u8 {
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const note = cfg.file("integration");
    const before = slurp(note);
    const state = get(before, "Integration", "state") orelse "";
    if (auto and std.mem.eql(u8, state, "off")) return "";
    // Asking twice must not record our own settings as the previous ones.
    var old = if (std.mem.eql(u8, state, "on")) before else "";
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const exe = try a.dupe(u8, try std.fs.selfExePath(&b));
    const data = dataHome();
    if (fsx.lstat(fsx.join(a, data, "applications/" ++ desktop_id)) == null and fsx.lstat("/usr/share/applications/" ++ desktop_id) == null and fsx.lstat("/usr/local/share/applications/" ++ desktop_id) == null)
        return "Install Den Penthouse first, with the package or install.sh";
    const ds = desktops();
    old = set(a, old, "Integration", "state", "on");

    // Folders open here. A desktop's own list, if it has one, goes first.
    var lists: List([]const u8) = .empty;
    for (ds) |d| {
        const p = try std.fmt.allocPrint(a, "{s}/{s}-mimeapps.list", .{ configHome(), d });
        if (get(slurp(p), "Default Applications", types[0]) != null) try lists.append(a, p);
    }
    try lists.append(a, fsx.join(a, configHome(), "mimeapps.list"));
    for (lists.items) |p| {
        var d = slurp(p);
        for (types) |t| {
            const was = get(d, "Default Applications", t) orelse "";
            if (std.mem.startsWith(u8, was, desktop_id)) continue;
            old = set(a, old, p, t, was);
            d = set(a, d, "Default Applications", t, desktop_id);
        }
        try put(p, d);
    }

    // "Show in folder", and the picker. Services in the home folder win over
    // the ones other file managers install for everyone.
    const services = fsx.join(a, data, "dbus-1/services");
    try put(fsx.join(a, services, service.show_name ++ ".service"), try unit(a, exe, service.show_name, "--show-service"));
    const packaged = fsx.lstat("/usr/share/xdg-desktop-portal/portals/" ++ portal_id ++ ".portal") != null and std.mem.eql(u8, exe, "/usr/bin/penthouse");
    if (!packaged) {
        try put(fsx.join(a, services, service.picker_name ++ ".service"), try unit(a, exe, service.picker_name, "--portal"));
        try put(fsx.join(a, data, "xdg-desktop-portal/portals/" ++ portal_id ++ ".portal"), mark ++ portal_file);
    }

    // The portal reads one settings file only, so ours starts as a copy of the
    // one in force and changes a single line.
    const mine = fsx.join(a, configHome(), "xdg-desktop-portal");
    const from = portalConf(ds);
    const conf = if (from) |f| slurp(f) else "";
    const was = get(conf, "preferred", picker_key) orelse "";
    var changed = false;
    if (!std.mem.startsWith(u8, was, portal_id)) {
        const p = fsx.join(a, mine, if (from) |f| fsx.base(f) else "portals.conf");
        const created = from == null or !std.mem.eql(u8, from.?, p);
        old = set(a, old, "Portal", "file", p);
        old = set(a, old, "Portal", "created", if (created) "yes" else "no");
        old = set(a, old, "Portal", "was", was);
        const v = if (was.len > 0) try std.fmt.allocPrint(a, "{s};{s}", .{ portal_id, was }) else portal_id;
        const text = set(a, conf, "preferred", picker_key, v);
        try put(p, if (created) try std.mem.concat(a, u8, &.{ mark, text }) else text);
        changed = true;
    }
    try put(note, old);
    active = true;
    const taken = refresh(changed or !std.mem.eql(u8, state, "on"));
    return if (taken) "Done. Another file manager is still running, so log out and in once for \"show in folder\"" else "Done. Den Penthouse now opens folders and picks files for other programs";
}

pub fn undo(auto: bool) ![]const u8 {
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const note = cfg.file("integration");
    const old = slurp(note);
    if (!std.mem.eql(u8, get(old, "Integration", "state") orelse "", "on")) return "It is not switched on";
    // Each section named after a file holds what stood there before.
    var it = std.mem.tokenizeScalar(u8, old, '\n');
    while (it.next()) |l| {
        if (l.len < 3 or l[0] != '[' or l[1] != '/') continue;
        const p = l[1 .. l.len - 1];
        var d = slurp(p);
        for (types) |t| {
            // Leave it alone if the user has picked something else since.
            if (!std.mem.startsWith(u8, get(d, "Default Applications", t) orelse "", desktop_id)) continue;
            const v = get(old, p, t) orelse continue;
            d = set(a, d, "Default Applications", t, if (v.len > 0) v else null);
        }
        try put(p, d);
    }
    const data = dataHome();
    for ([_][]const u8{ "dbus-1/services/" ++ service.show_name ++ ".service", "dbus-1/services/" ++ service.picker_name ++ ".service", "xdg-desktop-portal/portals/" ++ portal_id ++ ".portal" }) |n| {
        const p = fsx.join(a, data, n);
        if (std.mem.startsWith(u8, slurp(p), mark)) std.fs.cwd().deleteFile(p) catch {};
    }
    if (get(old, "Portal", "file")) |p| {
        const d = slurp(p);
        if (std.mem.eql(u8, get(old, "Portal", "created") orelse "", "yes")) {
            if (std.mem.startsWith(u8, d, mark)) std.fs.cwd().deleteFile(p) catch {};
        } else if (std.mem.startsWith(u8, get(d, "preferred", picker_key) orelse "", portal_id)) {
            const v = get(old, "Portal", "was") orelse "";
            try put(p, set(a, d, "preferred", picker_key, if (v.len > 0) v else null));
        }
    }
    if (auto) std.fs.cwd().deleteFile(note) catch {} else try put(note, "[Integration]\nstate=off\n");
    active = false;
    _ = refresh(true);
    return "Done. Your previous file manager and file picker are back";
}

pub const portal_file = @embedFile("portal");

/// A D-Bus service file. Quotes keep a path with spaces in one piece.
fn unit(a: std.mem.Allocator, exe: []const u8, name: []const u8, arg: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, mark ++ "[D-BUS Service]\nName={s}\nExec=\"{s}\" {s}\n", .{ name, exe, arg });
}

/// Makes running programs notice. Returns whether another file manager holds
/// the "show in folder" name right now.
fn refresh(portal: bool) bool {
    if (fsx.have("kbuildsycoca6")) _ = fsx.launch(&.{"kbuildsycoca6"}, null) else if (fsx.have("kbuildsycoca5")) _ = fsx.launch(&.{"kbuildsycoca5"}, null);
    var bus = dbus.Bus.connect() catch return false;
    defer posix.close(bus.fd);
    bus.reloadConfig();
    // The portal reads its settings once, when it starts.
    if (portal and bus.hasOwner("org.freedesktop.portal.Desktop") and fsx.have("systemctl")) _ = fsx.launch(&.{ "systemctl", "--user", "try-restart", "xdg-desktop-portal.service" }, null);
    return bus.hasOwner(service.show_name);
}

test "ini lines change and the rest stays" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const f = "# note\n[A]\nx=1\ny = 2\n\n[B]\nx=3\n";
    try t.expectEqualStrings("2", get(f, "A", "y").?);
    try t.expect(get(f, "B", "y") == null);
    try t.expectEqualStrings("# note\n[A]\nx=1\ny=9\n\n[B]\nx=3\n", set(a, f, "A", "y", "9"));
    try t.expectEqualStrings("# note\n[A]\nx=1\ny = 2\nz=5\n\n[B]\nx=3\n", set(a, f, "A", "z", "5"));
    try t.expectEqualStrings("# note\n[A]\nx=1\ny = 2\n\n[B]\n", set(a, f, "B", "x", null));
    try t.expectEqualStrings(f ++ "\n[C]\nq=1\n", set(a, f, "C", "q", "1"));
    try t.expectEqualStrings("[C]\nq=1\n", set(a, "", "C", "q", "1"));
    try t.expectEqualStrings(f, set(a, f, "A", "nothing", null));
}
