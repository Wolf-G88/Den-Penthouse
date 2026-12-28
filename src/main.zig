//! Den Penthouse: a small, fast file manager.
//! This file turns window events into actions; see app.zig for the actions.
const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const X = @import("x11.zig");
const gfx = @import("gfx.zig");
const text = @import("text.zig");
const fsx = @import("fsx.zig");
const ops = @import("ops.zig");
const scan = @import("scan.zig");
const thumbs = @import("thumbs.zig");
const cfg = @import("config.zig");
const app = @import("app.zig");
const ui = @import("ui.zig");
const chooser = @import("chooser.zig");
const service = @import("service.zig");
const setup = @import("setup.zig");
const K = app.K;
const gpa = app.gpa;

var wake_fd: i32 = -1;
fn wake() void {
    const one: u64 = 1;
    _ = posix.write(wake_fd, std.mem.asBytes(&one)) catch {};
}

const help =
    \\Den Penthouse, a small and fast file manager
    \\
    \\  penthouse [FOLDER or FILE]...   open in tabs
    \\  penthouse --select FILE...      open its folder with the file selected
    \\  penthouse --properties FILE     show its properties
    \\  penthouse --setup               make this the default file manager and file picker
    \\  penthouse --unsetup             put back what was there before
    \\  penthouse --bench FOLDER        time reading and sorting a folder
    \\  penthouse --version
    \\
;

fn print(comptime f: []const u8, args: anytype) void {
    var b: [4096]u8 = undefined;
    const s = std.fmt.bufPrint(&b, f, args) catch return;
    _ = posix.write(1, s) catch {};
}

fn bench(path: []const u8) !void {
    var ar = std.heap.ArenaAllocator.init(gpa);
    var l: std.ArrayList(app.Entry) = .empty;
    var t = try std.time.Timer.start();
    try fsx.list(ar.allocator(), path, true, &l);
    const a = t.lap();
    const o: fsx.Order = .{};
    std.sort.pdq(app.Entry, l.items, o, struct {
        fn lt(c: fsx.Order, x: app.Entry, y: app.Entry) bool {
            return c.less(&x, &y);
        }
    }.lt);
    const b = t.lap();
    fsx.fillAll(path, l.items);
    const c = t.lap();
    print("{d} items: list {d:.2} ms, sort {d:.2} ms, sizes and dates {d:.2} ms\n", .{ l.items.len, @as(f64, @floatFromInt(a)) / 1e6, @as(f64, @floatFromInt(b)) / 1e6, @as(f64, @floatFromInt(c)) / 1e6 });
}

pub fn main() u8 {
    realMain() catch |e| {
        std.debug.print("penthouse: {s}\n", .{switch (e) {
            error.NoDisplay, error.CannotConnect => "no display found. On Wayland, XWayland must be available",
            error.Refused => "the display refused the connection",
            error.NoFont => "no usable font found. Install fonts-dejavu-core or fonts-noto-core",
            error.NoBus => "no session bus found",
            error.NameTaken => "another program already does this job",
            else => @errorName(e),
        }});
        return 1;
    };
    return 0;
}

fn realMain() !void {
    const t0 = std.time.microTimestamp();
    const args = try std.process.argsAlloc(gpa);
    if (args.len > 1) {
        if (std.mem.eql(u8, args[1], "--version")) return print("Den Penthouse {s}\n", .{@import("options").version});
        if (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h")) return print("{s}", .{help});
        if (std.mem.eql(u8, args[1], "--bench") and args.len > 2) return bench(args[2]);
        const auto = args.len > 2 and std.mem.eql(u8, args[2], "--auto");
        if (std.mem.eql(u8, args[1], "--setup")) return setupNow(true, auto);
        if (std.mem.eql(u8, args[1], "--unsetup")) return setupNow(false, auto);
        if (std.mem.eql(u8, args[1], "--portal")) return service.run(true);
        if (std.mem.eql(u8, args[1], "--show-service")) return service.run(false);
        if (std.mem.eql(u8, args[1], "--pick") and args.len > 2) {
            const in: std.fs.File = .{ .handle = 0 };
            try chooser.read(args[2], try in.readToEndAlloc(gpa, 16 << 20));
        }
    }
    // A closed pipe to a helper must not end the program.
    posix.sigaction(posix.SIG.PIPE, &.{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 }, null);
    // Let go of the terminal we were started from. Otherwise udisksctl asks for
    // the password there, where it can't be typed, and not in a window.
    if (linux.syscall1(.getsid, 0) != @as(usize, @intCast(linux.getpid()))) {
        if (posix.open("/dev/tty", .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }, 0)) |t| {
            _ = linux.ioctl(t, linux.T.IOCNOTTY, 0);
            posix.close(t);
        } else |_| {}
    }
    app.home = fsx.dupe(posix.getenv("HOME") orelse "/");
    app.now = std.time.milliTimestamp();
    cfg.load();
    setup.check();
    if (chooser.on) {
        cfg.frozen = true;
        cfg.s.dual = false;
        cfg.s.restore_tabs = false;
        cfg.s.recent = false;
        cfg.s.width = @intFromFloat(960 * @max(1, cfg.s.scale));
        cfg.s.height = @intFromFloat(620 * @max(1, cfg.s.scale));
    }
    findDisplay();
    app.x = try X.connect();
    const x = &app.x;
    try text.init(cfg.s.font);
    ui.scale = if (cfg.s.scale > 0) cfg.s.scale else autoScale(x);

    wake_fd = try posix.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    ops.wake = wake;
    scan.wake = wake;
    thumbs.wake = wake;
    app.ino = posix.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK) catch -1;
    if (!chooser.on and app.ino >= 0) exe_wd = @bitCast(@as(u32, @truncate(linux.inotify_add_watch(app.ino, "/proc/self/exe", linux.IN.ATTRIB))));
    app.findPlaces();
    app.firstMounts();
    if (cfg.s.recent) app.loadRecent();

    const w = @min(cfg.s.width, x.screen_w);
    const h = @min(cfg.s.height, x.screen_h);
    try x.createWindow(w, h, "Den Penthouse");
    windowIcon(x);
    if (chooser.on) startPicking(x) else openFirstTabs(args[1..]);
    try x.resize(w, h);
    x.map();
    // Draw before the window shows, so it never flashes empty.
    render(x);
    try x.flush();
    if (posix.getenv("PENTHOUSE_TRACE") != null) {
        x.req(43, 0, &.{}, "");
        (try x.wait(x.seq)).deinit();
        std.debug.print("ready in {d:.1} ms\n", .{@as(f64, @floatFromInt(std.time.microTimestamp() - t0)) / 1000});
    }
    scan.refreshDrives();
    try loop(x);
    cfg.save();
}

/// Some desktops start services before they say which display is in use.
fn findDisplay() void {
    if ((posix.getenv("DISPLAY") orelse "").len > 0) return;
    for ([_][:0]const u8{ "DISPLAY", "XAUTHORITY" }) |n| {
        const v = setup.fromSession(n) orelse continue;
        _ = setenv(n, gpa.dupeZ(u8, v) catch return, 1);
    }
}
extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, replace: c_int) c_int;

fn autoScale(x: *X) f32 {
    const p = (x.getProp(x.root, 23, false) catch null) orelse return 1; // RESOURCE_MANAGER
    defer gpa.free(p.data);
    const i = std.mem.indexOf(u8, p.data, "Xft.dpi:") orelse return 1;
    const r = p.data[i + 8 ..];
    const v = std.mem.trim(u8, r[0 .. std.mem.indexOfScalar(u8, r, '\n') orelse r.len], " \t");
    return std.math.clamp((std.fmt.parseFloat(f32, v) catch 96) / 96, 1, 4);
}

fn windowIcon(x: *X) void {
    var n: i32 = 0;
    const px = ui.asset(@embedFile("assets/window.png"), &n);
    defer gpa.free(px);
    const out = gpa.alloc(u32, px.len + 2) catch return;
    defer gpa.free(out);
    out[0] = @intCast(n);
    out[1] = @intCast(n);
    @memcpy(out[2..], px);
    x.setProp(x.win, x.atom("_NET_WM_ICON"), 6, 32, std.mem.sliceAsBytes(out));
    const pid: u32 = @intCast(linux.getpid());
    x.setProp(x.win, x.atom("_NET_WM_PID"), 6, 32, std.mem.asBytes(&pid));
}

fn openFirstTabs(args: []const [:0]u8) void {
    var opened = false;
    var select = false;
    var props = false;
    for (args) |arg| {
        var p: []const u8 = arg;
        var ar = std.heap.ArenaAllocator.init(gpa);
        if (std.mem.eql(u8, p, "--properties")) props = true;
        if (std.mem.eql(u8, p, "--select") or props) select = true;
        if (std.mem.startsWith(u8, p, "--startup-id=")) startupId(&app.x, p[13..]);
        if (std.mem.startsWith(u8, p, "file://")) {
            const l = fsx.parseUris(ar.allocator(), p);
            if (l.len == 0) continue;
            p = l[0];
        }
        if (p.len == 0 or p[0] == '-') continue;
        if (std.mem.startsWith(u8, p, "trash:")) {
            app.newTab(0, .{ .kind = .trash, .path = "/" }, true);
            opened = true;
            continue;
        }
        if (std.mem.startsWith(u8, p, "recent:")) {
            app.newTab(0, .{ .kind = .recent, .path = "/" }, true);
            opened = true;
            continue;
        }
        if (std.mem.indexOf(u8, p, "://")) |i| if (i > 0 and std.mem.indexOfScalar(u8, p[0..i], '/') == null) {
            if (!opened) app.newTab(0, .{ .kind = .dir, .path = app.home }, true);
            opened = true;
            app.connect(p, "", "");
            continue;
        };
        const cwd = std.process.getCwdAlloc(ar.allocator()) catch "/";
        p = std.fs.path.resolvePosix(ar.allocator(), &.{ cwd, p }) catch continue;
        if (p.len == 1 or (!select and (app.isRemote(p) or fsx.isDir(p)))) app.newTab(0, .{ .kind = .dir, .path = p }, true) else {
            const dir = fsx.parent(p);
            // Several files from one folder share a tab.
            if (opened and app.cur().kind == .dir and std.mem.eql(u8, app.cur().path, dir)) {
                const t = app.cur();
                for (t.all.items) |*e| if (std.mem.eql(u8, e.name, fsx.base(p))) {
                    e.selected = true;
                };
                if (t.want.len > 0) t.also.append(gpa, fsx.dupe(fsx.base(p))) catch {};
                app.count(t);
            } else {
                app.newTab(0, .{ .kind = .dir, .path = dir }, true);
                app.want(app.cur(), fsx.base(p));
            }
        }
        opened = true;
    }
    const again = args.len == 1 and std.mem.eql(u8, args[0], "--restarted");
    if (!opened and (cfg.s.restore_tabs or again)) {
        const d = std.fs.cwd().readFileAlloc(gpa, cfg.file("tabs"), 1 << 20) catch "";
        var act: [2]usize = .{ 0, 0 };
        var it = std.mem.tokenizeScalar(u8, d, '\n');
        while (it.next()) |l| {
            if (l.len < 4 or (l[0] != '0' and l[0] != '1')) continue;
            const p = l[0] - '0';
            if (!app.isRemote(l[3..]) and !fsx.isDir(l[3..])) continue;
            app.newTab(p, .{ .kind = .dir, .path = l[3..] }, true);
            if (l[1] == '*') act[p] = app.panes[p].tabs.items.len - 1;
        }
        for (&app.panes, act) |*p, a| p.active = a;
        opened = app.panes[0].tabs.items.len > 0;
        if (!cfg.s.restore_tabs) std.fs.cwd().deleteFile(cfg.file("tabs")) catch {};
    }
    if (!opened) app.newTab(0, .{ .kind = .dir, .path = app.home }, true);
    if (cfg.s.dual and app.panes[1].tabs.items.len == 0) app.newTab(1, .{ .kind = .dir, .path = app.home }, true);
    app.tabsChanged();
    if (props and app.cur().nsel > 0) app.run(.properties);
}

/// Tells the desktop which click opened this window, so it comes to the front.
fn startupId(x: *X, id: []const u8) void {
    x.setProp(x.win, x.atom("_NET_STARTUP_ID"), x.atom("UTF8_STRING"), 8, id);
}

/// Turns the window into a dialog that belongs to the program that asked.
fn startPicking(x: *X) void {
    app.newTab(0, .{ .kind = .dir, .path = chooser.start() }, true);
    x.setTitle(chooser.title);
    x.setProp(x.win, x.atom("_NET_WM_WINDOW_TYPE"), 4, 32, std.mem.asBytes(&x.atom("_NET_WM_WINDOW_TYPE_DIALOG")));
    var state = x.atom("_NET_WM_STATE_ABOVE");
    if (std.mem.startsWith(u8, chooser.parent_window, "x11:")) {
        const id = std.fmt.parseInt(u32, std.mem.trimLeft(u8, chooser.parent_window[4..], "0x"), 16) catch 0;
        if (id != 0) {
            x.setProp(x.win, 68, 33, 32, std.mem.asBytes(&id)); // WM_TRANSIENT_FOR
            state = x.atom("_NET_WM_STATE_MODAL");
        }
    }
    // A native Wayland window can't be our parent, so stay above it instead.
    x.setProp(x.win, x.atom("_NET_WM_STATE"), 4, 32, std.mem.asBytes(&state));
    if (chooser.mode == .save) {
        const n = chooser.name.text();
        app.focus = .name;
        if (n.len > 0) {
            if (fsx.lstat(fsx.join(app.frame.allocator(), app.cur().path, n)) != null) app.want(app.cur(), n);
            // Typing replaces the name and keeps the ending.
            chooser.name.sel = 0;
            chooser.name.cur = n.len - std.fs.path.extension(n).len;
        }
    }
}

fn setupNow(yes: bool, auto: bool) !void {
    app.home = fsx.dupe(posix.getenv("HOME") orelse return error.NoHome);
    cfg.load();
    const r = if (yes) try setup.apply(auto) else try setup.undo(auto);
    if (r.len > 0) print("{s}\n", .{r});
}

fn render(x: *X) void {
    app.dirty = false;
    ui.blink = @mod(@divTrunc(app.now - typed_at, 530), 2) == 0;
    ui.draw(x.buf, x.bw, x.bh);
    x.present();
    _ = app.frame.reset(.{ .retain_with_limit = 256 << 10 });
}

/// The kernel says when hardware appears, so nothing has to be polled.
fn hotplug() i32 {
    const s = posix.socket(posix.AF.NETLINK, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK, 15) catch return -1;
    var a: linux.sockaddr.nl = .{ .pid = 0, .groups = 1 | 2 };
    posix.bind(s, @ptrCast(&a), @sizeOf(@TypeOf(a))) catch {
        posix.close(s);
        return -1;
    };
    return s;
}

/// Watches the program's own file. The kernel says when it changes, so this
/// costs nothing meanwhile.
var exe_wd: i32 = -1;
/// The program file that took our place, or null while we are current.
fn newExe() ?[:0]const u8 {
    const S = struct {
        var b: [std.fs.max_path_bytes + 1]u8 = undefined;
    };
    const l = posix.readlink("/proc/self/exe", S.b[0..std.fs.max_path_bytes]) catch return null;
    if (!std.mem.endsWith(u8, l, " (deleted)")) return null;
    const n = l.len - 10;
    S.b[n] = 0;
    const p = S.b[0..n :0];
    posix.access(p, posix.X_OK) catch return null;
    return p;
}
fn restart() void {
    if (ops.active().job != null) return app.say("Wait until the current work is done", .{});
    const p = newExe() orelse return;
    cfg.save();
    app.saveTabs();
    const av = [_:null]?[*:0]const u8{ p, "--restarted" };
    posix.execveZ(p, &av, @ptrCast(std.c.environ)) catch {};
    app.say("Couldn't restart. Close and open Den Penthouse instead", .{});
}

var typed_at: i64 = 0;
var last_reload: i64 = 0;

fn loop(x: *X) !void {
    const usb = hotplug();
    const mnt = posix.open("/proc/self/mountinfo", .{ .CLOEXEC = true }, 0) catch -1;
    var drives_at: i64 = 0;
    var saved = cfg.s;
    var save_at: i64 = 0;
    var tip_was: ?u64 = null;
    var tip_due = false;
    var tip_read: i64 = 0;
    var want_w = x.bw;
    var want_h = x.bh;
    while (!app.quitting) {
        app.now = std.time.milliTimestamp();
        while (try x.next()) |ev| {
            if (ev[0] & 0x7f == 22) { // ConfigureNotify
                want_w = X.u16At(&ev, 20);
                want_h = X.u16At(&ev, 22);
            } else try event(x, &ev);
        }
        if ((want_w != x.bw or want_h != x.bh) and !x.busy and want_w > 0 and want_h > 0) {
            try x.resize(want_w, want_h);
            cfg.s.width = want_w;
            cfg.s.height = want_h;
            app.dirty = true;
        }
        // Timers
        var next: i64 = std.math.maxInt(i64);
        for (0..2) |i| {
            if (app.panes[i].tabs.items.len == 0) continue;
            const t = app.tabOf(i);
            if (t.reload_at > 0 and app.focus != .rename and gesture == .none) {
                if (app.now >= t.reload_at) {
                    app.reload(t);
                    last_reload = std.time.milliTimestamp();
                } else next = @min(next, t.reload_at);
            }
            if (t.loading > 0) {
                if (app.now - t.loading < 2100) next = @min(next, t.loading + 2100) else app.dirty = true;
            }
        }
        if (ui.tip != tip_was) {
            tip_was = ui.tip;
            tip_due = ui.tip != null;
        }
        if (tip_due) {
            const at = ui.tip_since + ui.tipDelay();
            if (app.now >= at) {
                tip_due = false;
                app.dirty = true;
                // Free space may have changed since the drives were last read.
                if (ui.tipIsDrive() and app.now - tip_read > 5000) {
                    tip_read = app.now;
                    scan.refreshDrives();
                }
            } else next = @min(next, at);
        }
        if (drives_at > 0) {
            if (app.now >= drives_at) {
                drives_at = 0;
                scan.refreshDrives();
            } else next = @min(next, drives_at);
        }
        if (app.toast_until > app.now) next = @min(next, app.toast_until + 1) else if (app.toast.len > 0) {
            app.gpa.free(app.toast);
            app.toast = "";
            app.dirty = true;
        }
        if (app.stallAt()) |at| {
            if (app.now < at) next = @min(next, at) else if (app.now - at < 1000) {
                app.dirty = true;
                next = @min(next, at + 1000);
            }
        }
        if (app.focus != .list) {
            const phase = @mod(app.now - typed_at, 530);
            next = @min(next, app.now + 530 - phase);
            if (ui.blink != (@mod(@divTrunc(app.now - typed_at, 530), 2) == 0)) app.dirty = true;
        }
        if (ops.active().job != null) {
            next = @min(next, app.now + 120);
            app.dirty = true;
        }
        if (!std.meta.eql(saved, cfg.s) and gesture == .none) {
            if (save_at == 0) save_at = app.now + 1000;
            if (app.now >= save_at) {
                cfg.save();
                saved = cfg.s;
                save_at = 0;
            } else next = @min(next, save_at);
        }
        if (gesture == .band or gesture == .drag) if (autoScroll()) {
            next = @min(next, app.now + 16);
        };
        if (out_win != 0) {
            if (app.now >= out_beat) askAgain(x);
            next = @min(next, out_beat);
        }
        if (app.dirty and !x.busy) render(x);
        try x.flush();
        if (ui.tip != tip_was) continue;
        if (x.ev_head < x.events.items.len) continue;

        const wait: i32 = if (next == std.math.maxInt(i64)) -1 else @intCast(std.math.clamp(next - std.time.milliTimestamp(), 0, 60_000));
        var p = [_]posix.pollfd{
            .{ .fd = x.fd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = wake_fd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = app.ino, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = usb, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = mnt, .events = posix.POLL.PRI, .revents = 0 },
        };
        _ = try posix.poll(&p, wait);
        app.now = std.time.milliTimestamp();
        var b: [8192]u8 align(8) = undefined;
        if (p[1].revents != 0) {
            _ = posix.read(wake_fd, b[0..8]) catch {};
            app.drain();
            app.dirty = true;
        }
        if (p[2].revents != 0) {
            const n = posix.read(app.ino, &b) catch 0;
            var o: usize = 0;
            while (o + 16 <= n) {
                const wd = std.mem.readInt(i32, b[o..][0..4], .little);
                const len = std.mem.readInt(u32, b[o + 12 ..][0..4], .little);
                o += 16 + len;
                if (wd == exe_wd and newExe() != null) {
                    app.updated = true;
                    app.dirty = true;
                }
                for (0..2) |i| if (app.panes[i].wd == wd and app.panes[i].tabs.items.len > 0) {
                    const t = app.tabOf(i);
                    // Busy folders are reread at most a few times a second.
                    if (t.reload_at == 0) t.reload_at = app.now + @max(120, @min(3000, t.cost * 8));
                };
            }
        }
        if (p[3].revents != 0) {
            while ((posix.read(usb, &b) catch 0) > 0) {}
            drives_at = app.now + 800;
        }
        if (p[4].revents != 0) {
            _ = posix.lseek_SET(mnt, 0) catch {};
            while ((posix.read(mnt, &b) catch 0) > 0) {}
            drives_at = app.now + 50;
        }
    }
}

// ---------------------------------------------------------------- events

fn event(x: *X, ev: *const X.Raw) !void {
    const code = ev[0] & 0x7f;
    if (x.shm_op != 0 and code == x.shm_ev) {
        x.busy = false;
        return;
    }
    switch (code) {
        2 => {
            ctrl_down = X.u16At(ev, 28) & 4 != 0;
            key(x, ev[1], X.u16At(ev, 28));
        },
        4 => press(x, ev),
        5 => release(x, ev),
        6 => {
            while (peekMotion(x)) |newer| return event(x, &newer);
            motion(x, X.i16At(ev, 24), X.i16At(ev, 26), X.i16At(ev, 20), X.i16At(ev, 22), X.u16At(ev, 28), X.u32At(ev, 4));
        },
        8 => if (gesture == .none) {
            ui.mx = -1;
            ui.my = -1;
            app.dirty = true;
        },
        12 => app.dirty = true,
        17 => app.quitting = true,
        28 => try propertyNew(x, ev),
        29 => if (X.u32At(ev, 12) == x.atom("CLIPBOARD")) {
            app.owns_clip = false;
            app.dirty = true;
        },
        30 => sendSelection(x, ev),
        31 => try gotSelection(x, ev),
        33 => try clientMessage(x, ev),
        34 => if (ev[4] != 2) try x.reloadKeymap(),
        else => {},
    }
}
/// Skips to the newest pointer position when several are queued.
fn peekMotion(x: *X) ?X.Raw {
    if (x.ev_head >= x.events.items.len) return null;
    const n = x.events.items[x.ev_head];
    if (n[0] & 0x7f != 6) return null;
    x.ev_head += 1;
    return n;
}

fn focused() ?*app.Edit {
    return switch (app.focus) {
        .list => null,
        .address => &app.address,
        .search => &app.cur().filter,
        .rename => &app.rename,
        .pick => &app.pick_edit,
        .field => &app.fields[app.field],
        .name => &chooser.name,
    };
}
fn edited() void {
    typed_at = app.now;
    if (app.focus == .search) {
        const t = app.cur();
        t.scroll = 0;
        app.arrange(t);
    }
    if (app.focus == .pick) app.fillPicker();
    app.dirty = true;
}

const Bind = struct { k: u32, m: u8 = 0, c: app.Cmd };
const C = 4;
const SH = 1;
const AL = 8;
const binds = [_]Bind{
    .{ .k = K.f1, .c = .palette },                  .{ .k = 'p', .m = C | SH, .c = .palette },          .{ .k = K.f1 + 1, .c = .rename },
    .{ .k = K.f1 + 2, .c = .dual },                 .{ .k = K.f1 + 3, .c = .terminal },                 .{ .k = K.f1 + 4, .c = .refresh },
    .{ .k = 'r', .m = C, .c = .refresh },           .{ .k = K.f1 + 5, .c = .address },                  .{ .k = K.f1 + 6, .c = .copy_other },
    .{ .k = K.f1 + 7, .c = .move_other },           .{ .k = 'l', .m = C, .c = .address },               .{ .k = 'd', .m = AL, .c = .address },
    .{ .k = 'f', .m = C, .c = .find },              .{ .k = 'f', .m = C | SH, .c = .search_all },       .{ .k = 't', .m = C, .c = .new_tab },
    .{ .k = 't', .m = C | SH, .c = .reopen_tab },   .{ .k = 'w', .m = C, .c = .close_tab },             .{ .k = K.tab, .m = C, .c = .next_tab },
    .{ .k = K.back_tab, .m = C | SH, .c = .prev_tab }, .{ .k = K.tab, .m = C | SH, .c = .prev_tab },    .{ .k = K.page_down, .m = C, .c = .next_tab },
    .{ .k = K.page_up, .m = C, .c = .prev_tab },    .{ .k = K.left, .m = AL, .c = .back },              .{ .k = K.right, .m = AL, .c = .forward },
    .{ .k = K.up, .m = AL, .c = .up },              .{ .k = K.home, .m = AL, .c = .home },              .{ .k = 'c', .m = C, .c = .copy },
    .{ .k = 'x', .m = C, .c = .cut },               .{ .k = 'v', .m = C, .c = .paste },                 .{ .k = 'z', .m = C, .c = .undo },
    .{ .k = 'a', .m = C, .c = .select_all },        .{ .k = 'i', .m = C, .c = .invert },                .{ .k = 'c', .m = C | SH, .c = .copy_path },
    .{ .k = 'n', .m = C | SH, .c = .new_folder },   .{ .k = 'n', .m = C | AL, .c = .new_file },         .{ .k = 'h', .m = C, .c = .hidden },
    .{ .k = 'b', .m = C, .c = .sidebar },           .{ .k = 'd', .m = C, .c = .pin },                   .{ .k = '1', .m = C, .c = .view_details },
    .{ .k = '2', .m = C, .c = .view_list },         .{ .k = '3', .m = C, .c = .view_icons },            .{ .k = '+', .m = C, .c = .bigger },
    .{ .k = '=', .m = C, .c = .bigger },            .{ .k = '-', .m = C, .c = .smaller },               .{ .k = 's', .m = C | SH, .c = .sizes },
    .{ .k = ',', .m = C, .c = .settings },          .{ .k = 'q', .m = C, .c = .quit },
    .{ .k = K.enter, .m = AL, .c = .properties },   .{ .k = K.enter, .m = C, .c = .open_tab },          .{ .k = K.delete, .c = .trash },
    .{ .k = K.delete, .m = SH, .c = .delete },
};

var ctrl_down = false;
var ahead: std.ArrayList(u8) = .empty; // type to select
var ahead_at: i64 = 0;

fn key(x: *X, code: u8, state: u16) void {
    app.dirty = true;
    ui.tip_off = ui.tip;
    var k = x.keysym(code, state);
    const shift = state & 1 != 0;
    const ctrl = state & 4 != 0;
    const alt = state & 8 != 0;
    if (k == K.kp_enter) k = K.enter;
    if (k >= 0xff95 and k <= 0xff9f) k = switch (k) { // keypad without num lock
        0xff95 => K.home,
        0xff96 => K.left,
        0xff97 => K.up,
        0xff98 => K.right,
        0xff99 => K.down,
        0xff9a => K.page_up,
        0xff9b => K.page_down,
        0xff9c => K.end,
        0xff9f => K.delete,
        else => k,
    };
    if (k >= 0xffaa and k <= 0xffaf and ctrl) k -= 0xff80;
    const low: u32 = blk: {
        // Shortcuts work by position on non-Latin layouts too.
        if (ctrl or alt) {
            const v = if (X.unicodeOf(k) >= 0x100) x.keysym(code, state & 0x1fff) else k;
            break :blk if (v < 128) std.ascii.toLower(@intCast(v)) else v;
        }
        break :blk k;
    };
    if (k >= 0xffe1 and k <= 0xffee) return; // modifiers alone

    if (ops.pending() != null) {
        if (k == K.esc) ops.reply(.cancel, false);
        return;
    }
    if (gesture == .drag and k == K.esc) return cancelDrag(x);
    if (app.overlay != .none and overlayKey(k, shift)) return;
    if (focused()) |e| {
        switch (k) {
            K.esc => {
                if (app.focus == .name) {
                    app.quitting = true;
                    return;
                }
                if (app.focus == .search) {
                    app.cur().filter.set("");
                    app.arrange(app.cur());
                }
                app.stopRename();
                app.focus = .list;
                return;
            },
            K.enter => return switch (app.focus) {
                .address => app.submitAddress(),
                .search => app.startSearch(false),
                .rename => app.finishRename(),
                .pick => app.pickNow(app.sel_row),
                .field => fieldEnter(),
                .name => chooser.accept(),
                .list => {},
            },
            K.down => if (app.focus == .search) {
                app.focus = .list;
                if (app.cur().vis.items.len > 0) app.selectOnly(app.cur(), 0);
                return;
            },
            K.tab => if (app.focus == .rename) {
                app.finishRename();
                return;
            } else if (app.focus == .name) {
                app.focus = .list;
                return;
            },
            else => {},
        }
        if (ctrl and (low == 'c' or low == 'x')) {
            const r = e.range();
            if (r[0] != r[1] and !(app.overlay == .connect and app.field == 2)) {
                app.setClipText(e.text()[r[0]..r[1]]);
                if (low == 'x') {
                    e.insert("");
                    edited();
                }
            }
            return;
        }
        if (ctrl and low == 'v') {
            if (app.owns_clip) {
                pasteText(app.clip_text);
            } else {
                app.paste_for = .text;
                x.convert(x.atom("CLIPBOARD"), x.atom("UTF8_STRING"), x.atom("PENTHOUSE_SEL"), 0);
            }
            return;
        }
        if (e.key(if (ctrl) low else k, shift, ctrl)) return edited();
        const altgr = state & 0x80 != 0;
        const u = X.unicodeOf(k);
        if (u >= 32 and u != 127 and (!ctrl or altgr) and !alt) {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(@intCast(u), &b) catch return;
            if (app.focus == .rename and u == '/') return;
            e.insert(b[0..n]);
            return edited();
        }
        if (app.overlay != .none or app.focus == .rename) return;
    }
    const m: u8 = @as(u8, if (shift) SH else 0) | @as(u8, if (ctrl) C else 0) | @as(u8, if (alt) AL else 0);
    for (binds) |b| {
        const plus = b.k == '+' and m == (C | SH);
        if (b.k == low and (b.m == m or plus)) {
            if (app.focus != .list and b.m == 0 and b.k < 0xff00) continue;
            if (app.focus != .rename and app.focus != .name) app.focus = .list;
            return app.run(b.c);
        }
    }
    if (app.focus == .list) listKey(k, low, shift, ctrl, alt);
}

fn fieldEnter() void {
    switch (app.overlay) {
        .batch => app.runBatch(),
        .connect => doConnect(),
        else => {},
    }
}
fn doConnect() void {
    const a = app.frame.allocator();
    const u = a.dupe(u8, app.fields[0].text()) catch return;
    const n = a.dupe(u8, app.fields[1].text()) catch return;
    const p = a.dupe(u8, app.fields[2].text()) catch return;
    app.close();
    app.connect(u, n, p);
    std.crypto.secureZero(u8, p);
}

fn overlayKey(k: u32, shift: bool) bool {
    if (k == K.esc) {
        app.close();
        return true;
    }
    switch (app.overlay) {
        .menu => {
            const n = ui.menu_items.items.len;
            switch (k) {
                K.down, K.up => {
                    for (0..n) |_| {
                        app.sel_row = if (k == K.down) app.sel_row % n + 1 else (app.sel_row + n - 2) % n + 1;
                        const c = ui.menu_items.items[app.sel_row - 1];
                        if (c != null and app.can(c.?)) break;
                    }
                },
                K.enter => if (app.sel_row > 0) {
                    const c = ui.menu_items.items[app.sel_row - 1].?;
                    app.close();
                    app.run(c);
                } else app.close(),
                else => {},
            }
            return true;
        },
        .types => switch (k) {
            K.down => app.sel_row = @min(app.sel_row + 1, chooser.filters.items.len - 1),
            K.up => app.sel_row -|= 1,
            K.enter, ' ' => pickType(app.sel_row),
            else => {},
        },
        .picker => switch (k) {
            K.down => app.sel_row = @min(app.sel_row + 1, app.picks.items.len -| 1),
            K.up => app.sel_row -|= 1,
            K.page_down => app.sel_row = @min(app.sel_row + ui.pick_rows, app.picks.items.len -| 1),
            K.page_up => app.sel_row -|= ui.pick_rows,
            K.tab => app.pick_always = !app.pick_always,
            else => return false,
        },
        .batch, .connect => {
            if (k != K.tab and k != K.back_tab) return false;
            app.field = (app.field + (if (shift or k == K.back_tab) @as(usize, 2) else 1)) % 3;
            app.focus = .field;
            app.fields[app.field].all();
        },
        // Enter means the safe choice: deleting for good takes a click or Y.
        .confirm => if (k == 'y' or k == 'Y') app.confirmed() else if (k == K.enter) app.close(),
        else => if (k == K.enter) app.close(),
    }
    return true;
}

fn listKey(k: u32, low: u32, shift: bool, ctrl: bool, alt: bool) void {
    const t = app.cur();
    const n = t.vis.items.len;
    const page: usize = @intCast(@max(1, @divTrunc(t.area.h, t.ch) - 1) * t.cols);
    const cols: usize = @intCast(t.cols);
    const cur = t.cursor;
    var to: ?usize = null;
    switch (k) {
        K.down => to = if (t.nsel == 0 and cur == 0) 0 else if (cur + cols < n) cur + cols else n -| 1,
        K.up => to = if (cur >= cols) cur - cols else 0,
        K.left => if (t.cols > 1) {
            to = cur -| 1;
        } else return app.run(.up),
        K.right => if (t.cols > 1) {
            to = @min(cur + 1, n -| 1);
        } else if (app.one()) |e| {
            if (e.dir) app.run(.open);
            return;
        },
        K.home => to = 0,
        K.end => to = n -| 1,
        K.page_down => to = @min(cur + page, n -| 1),
        K.page_up => to = cur -| page,
        K.enter => return app.run(.open),
        K.backspace => return app.run(.back),
        K.tab => {
            if (chooser.saving()) app.focus = .name;
            return app.run(.switch_pane);
        },
        K.esc => {
            if (chooser.on) app.quitting = true;
            app.clearSel(t);
            app.count(t);
            if (t.filter.buf.items.len > 0) {
                t.filter.set("");
                app.arrange(t);
            }
            return;
        },
        K.menu => return openMenu(ui.cell(t, cur).x + t.area.x + ui.S(60), ui.cell(t, cur).y + t.area.y - t.scroll + ui.S(20)),
        else => {},
    }
    if (to) |i| {
        if (n == 0) return;
        if (shift) app.selectTo(t, i, false) else if (ctrl) {
            t.cursor = i;
            t.reveal = true;
        } else app.selectOnly(t, i);
        return;
    }
    if (low == ' ' and ctrl and cur < n) {
        t.at(cur).selected = !t.at(cur).selected;
        t.anchor = cur;
        return app.count(t);
    }
    if (ctrl or alt) return;
    const u = X.unicodeOf(k);
    if (app.now - ahead_at > 900) ahead.clearRetainingCapacity();
    if (u == ' ' and ahead.items.len == 0) return app.run(.preview);
    if ((u == '/' or (chooser.on and u == '~')) and ahead.items.len == 0) {
        app.run(.address);
        if (u == '~') app.address.set("~");
        return;
    }
    if (u < 33 and u != ' ' or u == 127) return;
    var b: [4]u8 = undefined;
    const l = std.unicode.utf8Encode(@intCast(u), &b) catch return;
    ahead_at = app.now;
    // The same letter again steps to the next match.
    const again = ahead.items.len == l and std.mem.eql(u8, ahead.items, b[0..l]);
    if (!again) ahead.appendSlice(gpa, b[0..l]) catch return;
    const start = if (again or ahead.items.len == l) cur + @intFromBool(t.nsel > 0) else cur;
    for (0..n) |d| {
        const i = (start + d) % n;
        if (std.ascii.startsWithIgnoreCase(t.at(i).name, ahead.items)) return app.selectOnly(t, i);
    }
}

// ---------------------------------------------------------------- mouse

const Gesture = enum { none, maybe_drag, drag, band, scroll, split_side, split_preview, slider, text };
var gesture: Gesture = .none;
var down: ui.Hit = .{ .r = .{}, .act = .none };
var down_x: i32 = 0;
var down_y: i32 = 0;
var last_click: i64 = 0;
var last_act: ui.Act = .none;
var last_i: usize = 0;
var click_clears: ?usize = null; // plain click on one of several selected
var band_base: std.DynamicBitSetUnmanaged = .{};
var grab: i32 = 0;
var last_state: u16 = 0;

/// What is under the pointer now. If something changed since the last frame,
/// positions are worked out again first, so a click never lands on an item
/// that has just moved.
fn hitNow(px: i32, py: i32) ?ui.Hit {
    if (app.dirty) {
        app.x.idle() catch return null;
        ui.draw(app.x.buf, app.x.bw, app.x.bh);
    }
    return ui.hitAt(px, py);
}

fn textClick(e: *app.Edit, px: i32) void {
    if (app.overlay == .connect and app.field == 2) return;
    e.cur = text.hit(e.text(), ui.S(13), px - ui.edit_x);
    typed_at = app.now;
}

fn press(x: *X, ev: *const X.Raw) void {
    const b = ev[1];
    const px = X.i16At(ev, 24);
    const py = X.i16At(ev, 26);
    const state = X.u16At(ev, 28);
    const ctrl = state & 4 != 0;
    const shift = state & 1 != 0;
    ui.mx = px;
    ui.my = py;
    const hit = hitNow(px, py);
    ui.tip_off = ui.tip;
    app.dirty = true;
    const h = hit orelse return;
    if (b == 4 or b == 5) return wheel(px, py, if (b == 4) -1 else 1, ctrl, shift);
    if (b == 8 or b == 9) {
        if (app.overlay == .none) app.run(if (b == 8) .back else .forward);
        return;
    }
    if (b > 3) return;
    if (app.focus == .rename and h.act != .rename) app.finishRename();
    if (app.overlay == .none) switch (h.act) {
        .item, .bg, .tab, .tab_close, .tab_new, .header, .scroll => {
            app.setSide(h.pane);
            app.focus = .list;
        },
        .address, .search, .search_clear, .rename, .cmd, .name, .types, .choice => {},
        else => app.focus = .list,
    };
    const twice = b == 1 and app.now - last_click < 400 and last_act == h.act and last_i == h.i and @abs(px - down_x) < 6 and @abs(py - down_y) < 6;
    last_click = if (twice) 0 else app.now;
    last_act = h.act;
    last_i = h.i;
    down = h;
    down_x = px;
    down_y = py;
    const t = app.cur();
    if (b == 2) {
        switch (h.act) {
            .item => if (t.at(h.i).dir and t.kind != .trash) app.newTab(app.side, .{ .kind = .dir, .path = t.full(app.frame.allocator(), t.at(h.i)) }, false),
            .tab => app.closeTab(h.pane, h.i),
            .crumb => app.newTab(app.side, .{ .kind = .dir, .path = t.path[0..h.i] }, false),
            .place => app.newTab(app.side, .{ .kind = .dir, .path = app.places.items[h.i].path }, false),
            .pin => app.newTab(app.side, .{ .kind = .dir, .path = cfg.pins.items[h.i] }, false),
            .trash => if (!chooser.on) app.newTab(app.side, .{ .kind = .trash, .path = "/" }, false),
            .recent => if (!chooser.on) app.newTab(app.side, .{ .kind = .recent, .path = "/" }, false),
            .drive => if (!chooser.on and app.drives.?.list[h.i].path.len > 0) app.newTab(app.side, .{ .kind = .dir, .path = app.drives.?.list[h.i].path }, false),
            else => {},
        }
        return;
    }
    if (b == 3) {
        switch (h.act) {
            .item => {
                if (!t.at(h.i).selected) app.selectOnly(t, h.i);
                openMenu(px, py);
            },
            .bg => {
                app.clearSel(t);
                app.count(t);
                openMenu(px, py);
            },
            .dismiss => app.close(),
            .place, .pin, .trash, .recent, .drive, .eject => sideMenu(h, px, py),
            else => {},
        }
        return;
    }
    switch (h.act) {
        .none, .overlay => {},
        .dismiss => if (ops.pending() == null) app.close(),
        .tab => {
            const p = &app.panes[h.pane];
            if (p.active != h.i) {
                p.active = h.i;
                app.reload(app.cur());
                app.tabsChanged();
            }
        },
        .tab_close => app.closeTab(h.pane, h.i),
        .tab_new => app.run(.new_tab),
        .crumb => {
            const old = t.path;
            app.goDir(old[0..h.i]);
        },
        .address => if (app.focus == .address) {
            gesture = .text;
            textClick(&app.address, px);
            if (twice) app.address.all() else app.address.sel = app.address.cur;
        } else app.run(.address),
        .search => {
            const was = app.focus == .search;
            app.focus = .search;
            if (was) {
                textClick(&t.filter, px);
                t.filter.sel = t.filter.cur;
                gesture = .text;
            }
        },
        .search_clear => {
            t.filter.set("");
            app.arrange(t);
        },
        .search_go => app.startSearch(false),
        .rename => {
            textClick(&app.rename, px);
            app.rename.sel = app.rename.cur;
            gesture = .text;
        },
        .field => {
            if (app.focus == .field and app.field == h.i) {
                textClick(&app.fields[h.i], px);
                app.fields[h.i].sel = app.fields[h.i].cur;
                gesture = .text;
            } else if (app.overlay != .picker) {
                app.focus = .field;
                app.field = h.i;
            }
        },
        .cmd => {
            const c: app.Cmd = @enumFromInt(h.i);
            app.run(c);
        },
        .place => app.goDir(app.places.items[h.i].path),
        .pin => app.goDir(cfg.pins.items[h.i]),
        .trash => if (!chooser.on) app.go(t, .{ .kind = .trash, .path = "/" }),
        .recent => app.go(t, .{ .kind = .recent, .path = "/" }),
        .drive => app.openDrive(app.drives.?.list[h.i]),
        .eject => app.eject(app.drives.?.list[h.i]),
        .header => app.run(switch (h.i) {
            0 => .sort_name,
            1 => .sort_size,
            2 => .sort_kind,
            else => .sort_date,
        }),
        .item => itemPress(t, h.i, px, ctrl, shift, twice),
        .bg => if (h.i == 1) {
            if (!ctrl) app.clearSel(t);
            app.count(t);
            startBand(t);
        },
        .scroll => {
            gesture = .scroll;
            const hh = thumbH(t);
            const y0 = t.area.y + thumbY(t);
            grab = if (py >= y0 and py < y0 + hh) py - y0 else @divTrunc(hh, 2);
            dragScroll(t, py);
        },
        .split_side => gesture = .split_side,
        .split_preview => gesture = .split_preview,
        .slider, .status_slider => {
            gesture = .slider;
            slide(px);
        },
        .menu_item => {
            const c = ui.menu_items.items[h.i].?;
            app.close();
            app.run(c);
        },
        .pick => app.pickNow(h.i),
        .always => app.pick_always = !app.pick_always,
        .yes => app.confirmed(),
        .no => app.close(),
        .answer => {
            ops.reply(@enumFromInt(h.i), ui.answer_all);
            ui.answer_all = false;
        },
        .answer_all => ui.answer_all = !ui.answer_all,
        .mode => app.toggleMode(@intCast(h.i)),
        .hash => app.startHash(),
        .copy_hash => {
            app.setClipText(app.props.hash);
            app.say("SHA-256 copied", .{});
        },
        .toggle => toggle(h.i),
        .accent => cfg.s.accent = ui.accents[h.i],
        .scale => {
            ui.scale = std.math.clamp(ui.scale + (if (h.i == 1) @as(f32, 0.1) else -0.1), 0.7, 3);
            cfg.s.scale = ui.scale;
        },
        .undo => {
            app.toast_until = 0;
            app.run(.undo);
        },
        .cancel_job => ops.cancelCurrent(),
        .batch => app.runBatch(),
        .connect => doConnect(),
        .name => {
            const was = app.focus == .name;
            app.focus = .name;
            if (was) {
                textClick(&chooser.name, px);
                chooser.name.sel = chooser.name.cur;
                gesture = .text;
            } else chooser.name.all();
        },
        .accept => chooser.accept(),
        .refuse => app.quitting = true,
        .types => {
            app.sel_row = chooser.filter;
            app.overlay = .types;
        },
        .type_pick => pickType(h.i),
        .restart => restart(),
        .choice => chooser.nextChoice(h.i),
        .default_app => {
            const r = (if (setup.active) setup.undo(false) else setup.apply(false)) catch |e| ops.describe(e);
            if (r.len > 0) app.say("{s}", .{r});
        },
    }
    _ = x;
}

fn pickType(i: usize) void {
    app.close();
    chooser.filter = i;
    app.arrange(app.cur());
}
fn toggle(i: usize) void {
    inline for (ui.toggles, 0..) |t, k| if (k == i) {
        const p = &@field(cfg.s, t[0]);
        p.* = !p.*;
        if (comptime std.mem.eql(u8, t[0], "recent")) app.setRecent(p.*);
        if (comptime std.mem.eql(u8, t[0], "hidden")) app.reloadAll();
        if (comptime std.mem.eql(u8, t[0], "restore_tabs")) app.tabsChanged();
    };
    cfg.save();
}

fn itemPress(t: *app.Tab, i: usize, px: i32, ctrl: bool, shift: bool, twice: bool) void {
    const e = t.at(i);
    click_clears = null;
    if (twice and !ctrl and !shift) {
        app.selectOnly(t, i);
        return app.run(.open);
    }
    if (shift) return app.selectTo(t, i, ctrl);
    if (ctrl) {
        e.selected = !e.selected;
        t.cursor = i;
        t.anchor = i;
        return app.count(t);
    }
    // In details view, dragging from the empty part of a row selects.
    if (t.view == .details and !e.selected) {
        const q = ui.cell(t, i);
        const name_end = t.area.x + q.x + ui.S(48) + text.width(e.name, ui.S(13), false);
        if (px > name_end) {
            app.selectOnly(t, i);
            return startBand(t);
        }
    }
    if (!e.selected) app.selectOnly(t, i) else {
        if (t.nsel > 1) click_clears = i;
        t.cursor = i;
    }
    gesture = .maybe_drag;
}

fn thumbH(t: *app.Tab) i32 {
    return @max(ui.S(28), @as(i32, @intCast(@divTrunc(@as(i64, t.area.h) * t.area.h, @max(1, t.total_h)))));
}
fn thumbY(t: *app.Tab) i32 {
    return @intCast(@divTrunc(@as(i64, t.area.h - thumbH(t)) * t.scroll, @max(1, t.total_h - t.area.h)));
}
fn dragScroll(t: *app.Tab, py: i32) void {
    const room = @max(1, t.area.h - thumbH(t));
    const y = std.math.clamp(py - grab - t.area.y, 0, room);
    t.scroll = @intCast(@divTrunc(@as(i64, y) * (t.total_h - t.area.h), room));
}
fn slide(px: i32) void {
    const v = 32 + @divTrunc((px - ui.slide.x) * (256 - 32), @max(1, ui.slide.w));
    cfg.s.icon_size = std.math.clamp(@divTrunc(v + 4, 8) * 8, 32, 256);
}

fn wheel(px: i32, py: i32, dir: i32, ctrl: bool, shift: bool) void {
    _ = shift;
    if (app.overlay == .picker) {
        const n = app.picks.items.len;
        app.sel_row = if (dir < 0) app.sel_row -| 1 else @min(app.sel_row + 1, n -| 1);
        return;
    }
    if (app.overlay != .none) return;
    if (ctrl) return app.run(if (dir < 0) .bigger else .smaller);
    if (cfg.s.sidebar and ui.side_area.has(px, py)) {
        ui.side_scroll += dir * ui.S(60);
        return;
    }
    for (0..2) |i| {
        if (app.panes[i].tabs.items.len == 0 or (i == 1 and !cfg.s.dual)) continue;
        const t = app.tabOf(i);
        if (!t.area.has(px, py)) continue;
        t.scroll += dir * @max(ui.S(84), if (t.view == .icons) @divTrunc(t.ch, 2) else 0);
        if (gesture == .band) updateBand(t);
    }
}

fn openMenu(px: i32, py: i32) void {
    const t = app.cur();
    ui.menu_items.clearRetainingCapacity();
    const sel = [_]?app.Cmd{ .open, .open_tab, .open_window, .open_with, null, .cut, .copy, .paste, null, .copy_path, .send_to, .terminal, null, .extract, .zip, .targz, null, .rename, .trash, .properties };
    const none = [_]?app.Cmd{ .new_folder, .new_file, null, .paste, .link, .undo, null, .select_all, .terminal, .sizes, .dups, null, .group_kind, .group_date, .group_none, null, .pin, .refresh, .properties };
    const trash = [_]?app.Cmd{ .restore, .delete, null, .select_all, .empty_trash };
    const l: []const ?app.Cmd = if (t.kind == .trash) &trash else if (t.nsel > 0) &sel else &none;
    for (l) |c| {
        if (c) |q| if (!app.can(q) and (q == .extract or q == .open_tab or q == .open_window)) continue;
        ui.menu_items.append(gpa, c) catch {};
    }
    showMenu(px, py);
}
/// The menu of a place, favorite or drive in the sidebar, or of the trash.
fn sideMenu(h: ui.Hit, px: i32, py: i32) void {
    if (chooser.on) return; // the picker stays in its one window
    const place = [_]?app.Cmd{ .side_open, .side_tab, .side_window, .side_other, null, .side_terminal, .side_copy_path, .side_pin, null, .side_properties };
    const drive = [_]?app.Cmd{ .side_open, .side_tab, .side_window, .side_other, null, .side_terminal, .side_copy_path, .side_pin, null, .side_eject };
    const trash = [_]?app.Cmd{ .side_open, .side_tab, .side_window, null, .side_empty };
    const recent = [_]?app.Cmd{ .side_open, .side_tab, .side_window };
    const l: []const ?app.Cmd = switch (h.act) {
        .place => blk: {
            app.aim(.{ .path = app.places.items[h.i].path });
            break :blk &place;
        },
        .pin => blk: {
            app.aim(.{ .path = cfg.pins.items[h.i] });
            break :blk &place;
        },
        .trash => blk: {
            app.aim(.{ .kind = .trash, .path = "/" });
            break :blk &trash;
        },
        .recent => blk: {
            app.aim(.{ .kind = .recent, .path = "/" });
            break :blk &recent;
        },
        else => blk: {
            app.aimDrive(app.drives.?.list[h.i]);
            break :blk &drive;
        },
    };
    ui.menu_items.clearRetainingCapacity();
    ui.menu_items.appendSlice(gpa, l) catch {};
    showMenu(px, py);
}
fn showMenu(px: i32, py: i32) void {
    app.ov_x = px;
    app.ov_y = py;
    app.sel_row = 0;
    app.overlay = .menu;
}

// ---------------------------------------------------------------- rubber band

fn startBand(t: *app.Tab) void {
    gesture = .band;
    band_base.resize(gpa, t.vis.items.len, false) catch return;
    band_base.unsetAll();
    for (0..t.vis.items.len) |i| if (t.at(i).selected) band_base.set(i);
    grab = t.scroll;
}
fn updateBand(t: *app.Tab) void {
    const x0 = down_x - t.area.x;
    const y0 = down_y - t.area.y + grab;
    const x1 = std.math.clamp(ui.mx - t.area.x, 0, t.area.w);
    const y1 = std.math.clamp(ui.my, t.area.y, t.area.y + t.area.h) - t.area.y + t.scroll;
    const r: gfx.Rect = .{ .x = @min(x0, x1), .y = @min(y0, y1), .w = @intCast(@abs(x1 - x0) + 1), .h = @intCast(@abs(y1 - y0) + 1) };
    if (ui.band == null and r.w < 5 and r.h < 5) return;
    ui.band = r;
    // The folder may have been re-read since the drag began.
    if (band_base.bit_length != t.vis.items.len) band_base.resize(gpa, t.vis.items.len, false) catch return;
    for (0..t.vis.items.len) |i| t.at(i).selected = band_base.isSet(i);
    const Add = struct {
        t: *app.Tab,
        pub fn add(s: @This(), i: usize) void {
            s.t.at(i).selected = true;
            s.t.cursor = i;
        }
    };
    ui.inBand(t, r, Add{ .t = t });
    app.count(t);
}
fn autoScroll() bool {
    const t = app.cur();
    if (ui.mx < t.area.x or ui.mx > t.area.x + t.area.w) return false;
    const edge = ui.S(24);
    const over = if (ui.my < t.area.y + edge) ui.my - t.area.y - edge else if (ui.my > t.area.y + t.area.h - edge) ui.my - (t.area.y + t.area.h - edge) else return false;
    if (gesture == .band and ui.band == null) return false;
    const to = std.math.clamp(t.scroll + @divTrunc(over, 3), 0, @max(0, t.total_h - t.area.h));
    if (to == t.scroll) return false;
    t.scroll = to;
    if (gesture == .band) updateBand(t);
    app.dirty = true;
    return true;
}

// ---------------------------------------------------------------- pointer motion, dragging files

var dragging: [][]const u8 = &.{};
var drag_arena: std.heap.ArenaAllocator = .init(gpa);
/// Another program's window we are dragging over.
var out_win: u32 = 0;
var out_ok = false;
var out_wait = false;
var out_pos: ?[2]i32 = null;
var out_last: [2]i32 = .{ 0, 0 };
var out_time: u32 = 0;
var out_beat: i64 = 0; // when to ask again
/// The button is up but the other side hasn't said yes yet; wait until then.
var out_until: i64 = 0;
const beat = 60;

fn motion(x: *X, px: i32, py: i32, rx: i32, ry: i32, state: u16, time: u32) void {
    const before = if (ui.hitAt(ui.mx, ui.my)) |h| h.r else gfx.Rect{};
    ui.mx = px;
    ui.my = py;
    last_state = state;
    const hv = hitNow(px, py);
    const after = if (hv) |h| h.r else gfx.Rect{};
    if (!std.meta.eql(before, after) or gesture != .none) app.dirty = true;
    const t = app.cur();
    switch (gesture) {
        .none => if (hv) |h| x.setCursor(switch (h.act) {
            .split_side, .split_preview => .hresize,
            .search, .field, .rename, .name => .text,
            .address => if (app.focus == .address) .text else .arrow,
            else => .arrow,
        }),
        .maybe_drag => if (!chooser.on and @abs(px - down_x) + @abs(py - down_y) > ui.S(6)) startDrag(x, t),
        .drag => dragMove(x, px, py, rx, ry, state, time),
        .band => updateBand(t),
        .scroll => dragScroll(t, py),
        .split_side => cfg.s.sidebar_width = std.math.clamp(unscale(px), 120, 600),
        .split_preview => cfg.s.preview_width = std.math.clamp(unscale(x.bw - px), 160, 1200),
        .slider => slide(px),
        .text => if (focused()) |e| textClick(e, px),
    }
}
fn unscale(v: i32) i32 {
    return @intFromFloat(@as(f32, @floatFromInt(v)) / ui.scale);
}

fn startDrag(x: *X, t: *app.Tab) void {
    if (t.nsel == 0) return;
    leaveOut(x);
    _ = drag_arena.reset(.free_all);
    const a = drag_arena.allocator();
    const l = app.chosen();
    dragging = a.alloc([]const u8, l.len) catch return;
    for (l, 0..) |p, i| dragging[i] = a.dupe(u8, p) catch return;
    gesture = .drag;
    click_clears = null;
    // The list lives in a property: KDE reads the empty places in the short
    // form as a nameless type, and then the drop is refused.
    x.setProp(x.win, x.atom("XdndTypeList"), 4, 32, std.mem.asBytes(&x.atom("text/uri-list")));
    x.own(x.atom("XdndSelection"), 0);
    x.setCursor(.grab);
}

/// Folder under the pointer that would receive a drop.
fn dropAt(hit: ?ui.Hit) ?[]const u8 {
    const h = hit orelse return null;
    if (app.overlay != .none) return null;
    const a = app.frame.allocator();
    return switch (h.act) {
        .item => blk: {
            const t = app.tabOf(h.pane);
            const e = t.at(h.i);
            if (e.dir and t.kind != .trash) break :blk t.full(a, e);
            break :blk if (t.kind == .dir) t.path else null;
        },
        .bg => if (app.tabOf(h.pane).kind == .dir) app.tabOf(h.pane).path else null,
        .tab => blk: {
            const t = app.panes[h.pane].tabs.items[h.i];
            break :blk if (t.kind == .dir) t.path else null;
        },
        .crumb => app.cur().path[0..h.i],
        .place => app.places.items[h.i].path,
        .pin => cfg.pins.items[h.i],
        .trash => "\x00trash",
        .drive => if (app.drives.?.list[h.i].path.len > 0) app.drives.?.list[h.i].path else null,
        else => null,
    };
}
/// Windows rules: move on the same drive, copy to another. Ctrl copies, Shift moves.
fn moves(src: []const u8, dst: []const u8, state: u16) bool {
    if (state & 4 != 0) return false;
    if (state & 1 != 0) return true;
    if (app.isRemote(src) or app.isRemote(dst)) return false;
    const a = fsx.lstat(src) orelse return false;
    const b = fsx.stat(dst) orelse return false;
    return fsx.devOf(a) == fsx.devOf(b);
}
fn canDrop(paths: []const []const u8, d: []const u8) bool {
    if (d[0] == 0) return true;
    for (paths) |p| if (fsx.under(d, p)) return false;
    return true;
}
fn setDrop(d: []const u8) void {
    if (std.mem.eql(u8, d, ui.drop_path)) return;
    app.gpa.free(ui.drop_path);
    ui.drop_path = if (d.len > 0) fsx.dupe(d) else "";
    app.dirty = true;
}

fn dragMove(x: *X, px: i32, py: i32, rx: i32, ry: i32, state: u16, time: u32) void {
    const inside = px >= 0 and py >= 0 and px < x.bw and py < x.bh;
    app.gpa.free(ui.drag_label);
    ui.drag_label = "";
    const n = dragging.len;
    if (inside) {
        leaveOut(x);
        const d = dropAt(ui.hitAt(px, py)); // motion() has just asked
        const ok = d != null and canDrop(dragging, d.?);
        setDrop(if (ok) d.? else "");
        const verb = if (!ok) "" else if (d.?[0] == 0) "Trash " else if (moves(dragging[0], d.?, state)) "Move " else "Copy ";
        ui.drag_label = (if (n == 1) std.fmt.allocPrint(gpa, "{s}{s}", .{ verb, fsx.base(dragging[0]) }) else std.fmt.allocPrint(gpa, "{s}{d} items", .{ verb, n })) catch "";
        return;
    }
    setDrop("");
    const w = x.dropTarget(rx, ry) catch 0;
    if (w != out_win) {
        leaveOut(x);
        if (w != 0 and w != x.win) {
            out_win = w;
            out_ok = false;
            out_wait = false;
            // KDE on Wayland tells the program below which actions we allow at
            // the moment we enter, and only learns them from a position. So its
            // stand-in window gets one first, or browsers refuse every file.
            if (standIn(x, w)) x.clientMsg(w, w, x.atom("XdndPosition"), .{ x.win, 0, X.pk(ry, rx), time, x.atom("XdndActionCopy") });
            x.clientMsg(w, w, x.atom("XdndEnter"), .{ x.win, 5 << 24 | 1, x.atom("text/uri-list"), 0, 0 });
        }
    }
    if (out_win != 0) {
        if (out_wait) {
            out_pos = .{ rx, ry };
            out_time = time;
        } else sendPos(x, rx, ry, time);
    }
}
/// Whether `w` stands in for a Wayland window: it takes drops but carries none
/// of the names a program's own window has.
fn standIn(x: *X, w: u32) bool {
    if (posix.getenv("WAYLAND_DISPLAY") == null) return false;
    const p = (x.getProp(w, 67, false) catch return false) orelse return true; // WM_CLASS
    gpa.free(p.data);
    return false;
}
/// While the pointer rests over another program, ask again now and then: its
/// first answers often come before it has looked at what we carry.
fn askAgain(x: *X) void {
    if (out_until != 0 and app.now >= out_until) return leaveOut(x);
    out_beat = app.now + beat;
    if (!out_wait or out_until != 0) sendPos(x, out_last[0], out_last[1], out_time);
}
fn dropOut(x: *X, time: u32) void {
    x.clientMsg(out_win, out_win, x.atom("XdndDrop"), .{ x.win, 0, time, 0, 0 });
    out_win = 0;
    out_ok = false;
    out_wait = false;
    out_until = 0;
}
fn sendPos(x: *X, rx: i32, ry: i32, time: u32) void {
    out_wait = true;
    out_pos = null;
    out_last = .{ rx, ry };
    out_time = time;
    out_beat = app.now + beat;
    x.clientMsg(out_win, out_win, x.atom("XdndPosition"), .{ x.win, 0, X.pk(ry, rx), time, x.atom("XdndActionCopy") });
}
fn leaveOut(x: *X) void {
    if (out_win != 0) x.clientMsg(out_win, out_win, x.atom("XdndLeave"), .{ x.win, 0, 0, 0, 0 });
    out_win = 0;
    out_ok = false;
    out_wait = false;
    out_until = 0;
}
fn cancelDrag(x: *X) void {
    leaveOut(x);
    endDrag(x);
}
fn endDrag(x: *X) void {
    gesture = .none;
    setDrop("");
    app.gpa.free(ui.drag_label);
    ui.drag_label = "";
    x.setCursor(.arrow);
    app.dirty = true;
}

fn dropped(paths: []const []const u8, d: []const u8, state: u16) void {
    if (paths.len == 0 or !canDrop(paths, d)) return;
    if (d[0] == 0) return app.trashPaths(paths);
    const mv = moves(paths[0], d, state);
    // Dropping back where it came from does nothing.
    if (mv) for (paths) |p| {
        if (!std.mem.eql(u8, fsx.parent(p), d)) break;
    } else return;
    app.transfer(paths, d, mv);
}

fn release(x: *X, ev: *const X.Raw) void {
    if (ev[1] != 1) return;
    app.dirty = true;
    const was = gesture;
    if (was == .drag) {
        if (out_win != 0) {
            if (out_ok) dropOut(x, X.u32At(ev, 4)) else {
                out_until = app.now + 500;
                out_time = X.u32At(ev, 4);
            }
        } else if (ui.drop_path.len > 0) dropped(dragging, app.frame.allocator().dupe(u8, ui.drop_path) catch return, X.u16At(ev, 28));
        return endDrag(x);
    }
    if (was == .maybe_drag) if (click_clears) |i| app.selectOnly(app.cur(), i);
    click_clears = null;
    if (was == .split_side or was == .split_preview or was == .slider) cfg.save();
    ui.band = null;
    gesture = .none;
}

// ---------------------------------------------------------------- clipboard and drops from other programs

var in_src: u32 = 0;
var in_ok = false;
var in_drop: []const u8 = "";
var in_state: u16 = 0;
var origin: [2]i32 = .{ 0, 0 };
var incr: ?std.ArrayList(u8) = null;
var incr_type: u32 = 0;

fn clientMessage(x: *X, ev: *const X.Raw) !void {
    const ty = X.u32At(ev, 8);
    const d0 = X.u32At(ev, 12);
    if (ty == x.atom("WM_PROTOCOLS")) {
        if (d0 == x.atom("WM_DELETE_WINDOW")) app.quitting = true;
    } else if (ty == x.atom("XdndStatus")) {
        if (d0 != out_win) return;
        out_ok = X.u32At(ev, 16) & 1 != 0;
        out_wait = false;
        if (out_until != 0) {
            if (out_ok) dropOut(x, out_time);
        } else if (out_pos) |p| sendPos(x, p[0], p[1], out_time);
    } else if (ty == x.atom("XdndEnter")) {
        in_src = d0;
        in_ok = false;
        const uri = x.atom("text/uri-list");
        if (X.u32At(ev, 16) & 1 != 0) {
            if (try x.getProp(d0, x.atom("XdndTypeList"), false)) |p| {
                defer gpa.free(p.data);
                var i: usize = 0;
                while (i + 4 <= p.data.len) : (i += 4) if (X.u32At(p.data, i) == uri) {
                    in_ok = true;
                };
            }
        } else for ([_]usize{ 20, 24, 28 }) |o| if (X.u32At(ev, o) == uri) {
            in_ok = true;
        };
        // Where our window is, to turn screen positions into ours.
        x.req(40, 0, &.{ x.win, x.root, 0 }, "");
        const r = try x.wait(x.seq);
        defer r.deinit();
        origin = .{ X.i16At(&r.head, 12), X.i16At(&r.head, 14) };
    } else if (ty == x.atom("XdndPosition")) {
        const p = X.u32At(ev, 20);
        ui.mx = @as(i32, @intCast(p >> 16)) - origin[0];
        ui.my = @as(i32, @intCast(p & 0xffff)) - origin[1];
        app.dirty = true;
        const d = if (in_ok) dropAt(hitNow(ui.mx, ui.my)) else null;
        setDrop(d orelse "");
        const want_move = X.u32At(ev, 28) == x.atom("XdndActionMove");
        in_state = if (want_move) 1 else 4;
        x.clientMsg(d0, d0, x.atom("XdndStatus"), .{ x.win, @as(u32, @intFromBool(d != null)) | 2, 0, 0, if (d == null) 0 else if (want_move) x.atom("XdndActionMove") else x.atom("XdndActionCopy") });
    } else if (ty == x.atom("XdndLeave")) {
        setDrop("");
    } else if (ty == x.atom("XdndDrop")) {
        gpa.free(in_drop);
        in_drop = fsx.dupe(ui.drop_path);
        setDrop("");
        if (in_drop.len > 0) x.convert(x.atom("XdndSelection"), x.atom("text/uri-list"), x.atom("PENTHOUSE_DND"), X.u32At(ev, 20)) else finishIn(x, false);
    }
}
fn finishIn(x: *X, ok: bool) void {
    x.clientMsg(in_src, in_src, x.atom("XdndFinished"), .{ x.win, @intFromBool(ok), if (!ok) 0 else if (in_state == 1) x.atom("XdndActionMove") else x.atom("XdndActionCopy"), 0, 0 });
}

fn pasteText(s: []const u8) void {
    const e = focused() orelse return;
    // Names and paths are one line.
    const t = std.mem.trim(u8, s, "\r\n");
    e.insert(t[0 .. std.mem.indexOfAny(u8, t, "\r\n") orelse t.len]);
    edited();
}

fn gotSelection(x: *X, ev: *const X.Raw) !void {
    const sel = X.u32At(ev, 12);
    const target = X.u32At(ev, 16);
    const prop = X.u32At(ev, 20);
    if (prop == 0) {
        if (sel == x.atom("XdndSelection")) return finishIn(x, false);
        if (app.paste_for == .files) app.say("There are no files to paste", .{});
        app.paste_for = .none;
        return;
    }
    const p = try x.getProp(x.win, prop, true) orelse return;
    defer gpa.free(p.data);
    if (p.type == x.atom("INCR")) {
        // Large lists arrive in pieces; see propertyNew.
        incr = .empty;
        incr_type = target;
        return;
    }
    received(x, sel, target, p.data);
}
fn propertyNew(x: *X, ev: *const X.Raw) !void {
    if (incr == null or ev[16] != 0 or X.u32At(ev, 8) != x.atom("PENTHOUSE_SEL")) return;
    const p = try x.getProp(x.win, x.atom("PENTHOUSE_SEL"), true) orelse return;
    defer gpa.free(p.data);
    if (p.data.len > 0 and incr.?.items.len < 64 << 20) return incr.?.appendSlice(gpa, p.data);
    var l = incr.?;
    incr = null;
    defer l.deinit(gpa);
    received(x, x.atom("CLIPBOARD"), incr_type, l.items);
}
fn received(x: *X, sel: u32, target: u32, data: []const u8) void {
    app.dirty = true;
    const a = app.frame.allocator();
    if (sel == x.atom("XdndSelection")) {
        const l = fsx.parseUris(a, data);
        finishIn(x, l.len > 0);
        return dropped(l, in_drop, in_state);
    }
    if (target == x.atom("TARGETS")) {
        const gnome = x.atom("x-special/gnome-copied-files");
        const uri = x.atom("text/uri-list");
        var best: u32 = 0;
        var i: usize = 0;
        while (i + 4 <= data.len) : (i += 4) {
            const t = X.u32At(data, i);
            if (t == gnome or (t == uri and best == 0)) best = t;
        }
        if (best == 0) {
            app.paste_for = .none;
            return app.say("There are no files to paste", .{});
        }
        return x.convert(sel, best, x.atom("PENTHOUSE_SEL"), 0);
    }
    const f = app.paste_for;
    app.paste_for = .none;
    if (f == .text) return pasteText(data);
    if (f == .files) app.pasteFiles(fsx.parseUris(a, data), std.mem.startsWith(u8, data, "cut"));
}

/// Another program wants what we copied or are dragging.
fn sendSelection(x: *X, ev: *const X.Raw) void {
    const time = X.u32At(ev, 4);
    const who = X.u32At(ev, 12);
    const sel = X.u32At(ev, 16);
    const target = X.u32At(ev, 20);
    var prop = X.u32At(ev, 24);
    if (prop == 0) prop = target;
    const a = app.frame.allocator();
    const dnd = sel == x.atom("XdndSelection");
    const files: []const []const u8 = if (dnd) dragging else app.clip.items;
    const uri = x.atom("text/uri-list");
    const gnome = x.atom("x-special/gnome-copied-files");
    const kde = x.atom("application/x-kde-cutselection");
    const utf = x.atom("UTF8_STRING");
    const plain = x.atom("text/plain;charset=utf-8");
    var out: std.ArrayList(u8) = .empty;
    if (target == x.atom("TARGETS")) {
        const l: []const u32 = if (files.len > 0) &.{ target, uri, gnome, kde, utf, plain } else &.{ target, utf, plain };
        x.setProp(who, prop, 4, 32, std.mem.sliceAsBytes(l));
    } else if (files.len > 0 and (target == uri or target == gnome)) {
        const nl = if (target == uri) "\r\n" else "\n";
        if (target == gnome) out.appendSlice(a, if (app.clip_cut and !dnd) "cut\n" else "copy\n") catch return;
        for (files, 0..) |p, i| {
            if (i > 0) out.appendSlice(a, nl) catch return;
            out.appendSlice(a, "file://") catch return;
            fsx.uriEncode(a, &out, p);
        }
        if (target == uri) out.appendSlice(a, nl) catch return;
        x.setProp(who, prop, target, 8, out.items);
    } else if (target == kde and files.len > 0) {
        x.setProp(who, prop, target, 8, if (app.clip_cut) "1" else "0");
    } else if ((target == utf or target == plain) and !dnd) {
        x.setProp(who, prop, target, 8, app.clip_text);
    } else prop = 0;
    x.selNotify(who, sel, target, prop, time);
}
