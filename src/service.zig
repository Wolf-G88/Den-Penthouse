//! What other programs reach over D-Bus: the file picker they show through
//! the desktop portal, and "show in folder". The session bus starts this when
//! something calls it, and it ends again right after. Nothing stays running.
const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const dbus = @import("dbus.zig");
const fsx = @import("fsx.zig");
const gpa = std.heap.smp_allocator;

pub const picker_name = "org.freedesktop.impl.portal.desktop.penthouse";
pub const show_name = "org.freedesktop.FileManager1";
const chooser = "org.freedesktop.impl.portal.FileChooser";
const request = "org.freedesktop.impl.portal.Request";
const idle_ms = 5000;

const show_xml =
    \\<interface name="org.freedesktop.FileManager1">
    \\<method name="ShowFolders"><arg type="as" direction="in"/><arg type="s" direction="in"/></method>
    \\<method name="ShowItems"><arg type="as" direction="in"/><arg type="s" direction="in"/></method>
    \\<method name="ShowItemProperties"><arg type="as" direction="in"/><arg type="s" direction="in"/></method>
    \\</interface>
;
const args_xml =
    \\<arg type="o" direction="in"/><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="a{sv}" direction="in"/><arg type="u" direction="out"/><arg type="a{sv}" direction="out"/></method>
;
const picker_xml = "<interface name=\"" ++ chooser ++ "\"><method name=\"OpenFile\">" ++ args_xml ++ "<method name=\"SaveFile\">" ++ args_xml ++ "<method name=\"SaveFiles\">" ++ args_xml ++ "</interface>";

/// One open picker window. It runs as its own process, so a slow disk in one
/// can't hold up another.
const Dialog = struct { call: dbus.Msg, handle: []const u8, pid: posix.pid_t, out: i32, got: std.ArrayList(u8) = .empty };
var dialogs: std.ArrayList(Dialog) = .empty;
/// Windows to open: arguments for this program.
var windows: std.ArrayList([]const []const u8) = .empty;

pub fn run(picker: bool) !void {
    const name = if (picker) picker_name else show_name;
    var bus = try dbus.Bus.connect();
    if (!try bus.requestName(name)) return error.NameTaken;
    var last = std.time.milliTimestamp();
    var leaving = false;
    while (true) {
        while (try bus.next()) |m| {
            last = std.time.milliTimestamp();
            handle(&bus, m, picker) catch |e| switch (e) {
                error.Bad => {
                    bus.fail(&m, "org.freedesktop.DBus.Error.InvalidArgs", "The arguments could not be read") catch {};
                    m.deinit();
                },
                else => return e,
            };
        }
        if (leaving) break;
        const left = last + idle_ms - std.time.milliTimestamp();
        if (windows.items.len > 0 or (dialogs.items.len == 0 and left <= 0)) {
            // Give the name back first, then answer whatever still came in.
            // Later calls start a new copy.
            try bus.releaseName(name);
            leaving = true;
            continue;
        }
        var p: std.ArrayList(posix.pollfd) = .empty;
        defer p.deinit(gpa);
        try p.append(gpa, .{ .fd = bus.fd, .events = posix.POLL.IN, .revents = 0 });
        for (dialogs.items) |d| try p.append(gpa, .{ .fd = d.out, .events = posix.POLL.IN, .revents = 0 });
        _ = try posix.poll(p.items, if (dialogs.items.len > 0) -1 else @intCast(left));
        var i = dialogs.items.len;
        while (i > 0) {
            i -= 1;
            if (p.items[i + 1].revents != 0 and try finished(&bus, &dialogs.items[i])) {
                _ = dialogs.orderedRemove(i);
                last = std.time.milliTimestamp();
            }
        }
        if (p.items[0].revents != 0) bus.fill() catch |e| {
            // The session ended, and the pickers with it.
            for (dialogs.items) |d| posix.kill(d.pid, posix.SIG.TERM) catch {};
            return if (e == error.Closed) {} else e;
        };
    }
    // Dialogs asked for in the last instant still get their answer.
    while (dialogs.items.len > 0) if (try finished(&bus, &dialogs.items[0])) {
        _ = dialogs.orderedRemove(0);
    };
    if (windows.items.len == 0) return;
    posix.close(bus.fd);
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const exe = try std.fs.selfExePath(&b);
    for (windows.items[1..]) |w| {
        const argv = try std.mem.concat(gpa, []const u8, &.{ &.{exe}, w });
        _ = fsx.launch(argv, null);
    }
    // This process turns into the first window. Some buses end everything a
    // service started when the service itself ends.
    const w = windows.items[0];
    const av = try gpa.allocSentinel(?[*:0]const u8, w.len + 1, null);
    av[0] = try gpa.dupeZ(u8, exe);
    for (w, 1..) |s, i| av[i] = try gpa.dupeZ(u8, s);
    return posix.execveZ(av[0].?, av, @ptrCast(std.c.environ));
}

/// Takes over `m`, except when it returns error.Bad.
fn handle(bus: *dbus.Bus, m: dbus.Msg, picker: bool) !void {
    if (m.kind != 1) return m.deinit();
    if (picker and (m.is(chooser, "OpenFile") or m.is(chooser, "SaveFile") or m.is(chooser, "SaveFiles"))) {
        if (!std.mem.eql(u8, m.sig, "osssa{sv}")) return error.Bad;
        var r: dbus.Reader = .{ .d = m.body };
        const h = try r.str();
        const d = open(m, h) catch {
            try answer(bus, &m, 2);
            return m.deinit();
        };
        return dialogs.append(gpa, d);
    }
    if (picker and m.is(request, "Close")) {
        for (dialogs.items) |d| if (std.mem.eql(u8, d.handle, m.path)) posix.kill(d.pid, posix.SIG.TERM) catch {};
        try bus.reply(&m, "", "");
        return m.deinit();
    }
    if (!picker and (m.is(show_name, "ShowFolders") or m.is(show_name, "ShowItems") or m.is(show_name, "ShowItemProperties"))) {
        if (!std.mem.eql(u8, m.sig, "ass")) return error.Bad;
        var r: dbus.Reader = .{ .d = m.body };
        const e = try r.array(4);
        var l: std.ArrayList([]const u8) = .empty;
        if (!m.is(show_name, "ShowFolders")) try l.append(gpa, if (m.is(show_name, "ShowItems")) "--select" else "--properties");
        const flags = l.items.len;
        while (r.i < e) {
            const u = try r.str();
            // Only addresses, so nobody can slip in an option.
            if (std.mem.indexOf(u8, u, ":/") != null and u[0] != '-' and l.items.len < 200) try l.append(gpa, fsx.dupe(u));
        }
        const id = try r.str();
        if (id.len > 0) try l.insert(gpa, 0, try std.fmt.allocPrint(gpa, "--startup-id={s}", .{id}));
        if (l.items.len > flags + @intFromBool(id.len > 0)) try windows.append(gpa, l.items);
        try bus.reply(&m, "", "");
        return m.deinit();
    }
    defer m.deinit();
    if (m.is("org.freedesktop.DBus.Peer", "Ping")) return bus.reply(&m, "", "");
    var w: dbus.Writer = .{ .a = gpa };
    defer w.b.deinit(gpa);
    if (m.is("org.freedesktop.DBus.Introspectable", "Introspect")) {
        w.str(if (picker) "<node>" ++ picker_xml ++ "</node>" else "<node>" ++ show_xml ++ "</node>");
        return bus.reply(&m, "s", w.b.items);
    }
    if (m.is("org.freedesktop.DBus.Properties", "GetAll")) {
        w.end(w.begin(8));
        return bus.reply(&m, "a{sv}", w.b.items);
    }
    try bus.fail(&m, "org.freedesktop.DBus.Error.UnknownMethod", "Den Penthouse does not offer this");
}

fn answer(bus: *dbus.Bus, m: *const dbus.Msg, code: u32) !void {
    var w: dbus.Writer = .{ .a = gpa };
    defer w.b.deinit(gpa);
    w.u32_(code);
    w.end(w.begin(8));
    try bus.reply(m, "ua{sv}", w.b.items);
}

/// Starts a picker window. It reads the request as it came from the bus and
/// writes the reply the same way, see chooser.zig.
fn open(m: dbus.Msg, h: []const u8) !Dialog {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const exe = try gpa.dupeZ(u8, try std.fs.selfExePath(&b));
    defer gpa.free(exe);
    const what = try gpa.dupeZ(u8, m.member);
    defer gpa.free(what);
    // The request goes through a file in memory: a pipe could fill up.
    const in = try posix.memfd_create("request", linux.MFD.CLOEXEC);
    defer posix.close(in);
    const f: std.fs.File = .{ .handle = in };
    try f.writeAll(m.body);
    try f.seekTo(0);
    const out = try posix.pipe2(.{ .CLOEXEC = true });
    defer posix.close(out[1]);
    errdefer posix.close(out[0]);
    const av = [_:null]?[*:0]const u8{ exe, "--pick", what };
    const pid = try posix.fork();
    if (pid == 0) {
        posix.dup2(in, 0) catch linux.exit(1);
        posix.dup2(out[1], 1) catch linux.exit(1);
        // The window never outlives the request.
        _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), posix.SIG.TERM, 0, 0, 0);
        posix.execveZ(exe, &av, @ptrCast(std.c.environ)) catch {};
        linux.exit(1);
    }
    return .{ .call = m, .handle = h, .pid = pid, .out = out[0] };
}

fn finished(bus: *dbus.Bus, d: *Dialog) !bool {
    try d.got.ensureUnusedCapacity(gpa, 8192);
    const n = posix.read(d.out, d.got.unusedCapacitySlice()) catch 0;
    d.got.items.len += n;
    if (n > 0) return false;
    posix.close(d.out);
    const st = posix.waitpid(d.pid, 0).status;
    // 0 is chosen, 1 is cancelled by the user, 2 is anything else.
    if (d.got.items.len >= 8) try bus.reply(&d.call, "ua{sv}", d.got.items) else try answer(bus, &d.call, if (st == 0) 1 else 2);
    d.got.deinit(gpa);
    d.call.deinit();
    return true;
}
