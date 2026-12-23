//! Den Text Editor: a small, fast editor for text, code and Markdown.
//! This file turns window events into actions; see editor/ed.zig for those.
const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const X = @import("x11.zig");
const gfx = @import("gfx.zig");
const text = @import("text.zig");
const fsx = @import("fsx.zig");
const edit = @import("edit.zig");
const conf = @import("editor/conf.zig");
const setup = @import("editor/setup.zig");
const ed = @import("editor/ed.zig");
const ui = @import("editor/ui.zig");
const K = edit.K;
const gpa = ed.gpa;

const help =
    \\Den Text Editor, for text, code and Markdown
    \\
    \\  den-text-editor [FILE]...      open files, in the window that is already there
    \\  den-text-editor +12 FILE       open a file at line 12
    \\  den-text-editor --new-window   open a window of its own
    \\  den-text-editor --setup        make this the program that opens text files
    \\  den-text-editor --unsetup      put back what was there before
    \\  den-text-editor --version
    \\
;
fn print(comptime f: []const u8, args: anytype) void {
    var b: [4096]u8 = undefined;
    _ = posix.write(1, std.fmt.bufPrint(&b, f, args) catch return) catch {};
}

pub fn main() u8 {
    realMain() catch |e| {
        std.debug.print("den-text-editor: {s}\n", .{switch (e) {
            error.NoDisplay, error.CannotConnect => "no display found. On Wayland, XWayland must be available",
            error.Refused => "the display refused the connection",
            error.NoFont => "no usable font found. Install fonts-dejavu-core or fonts-noto-core",
            error.Disconnected, error.BrokenPipe, error.ConnectionResetByPeer => "the desktop went away. Unsaved text is kept and comes back next time",
            else => @errorName(e),
        }});
        return 1;
    };
    return 0;
}

/// What to open: files, each with an optional line in front as "+12".
fn wanted(args: []const [:0]u8, out: *std.ArrayList(u8), own: *bool) !void {
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const cwd = std.process.getCwdAlloc(a) catch "/";
    var plain = false;
    for (args) |arg| {
        var p: []const u8 = arg;
        if (!plain and std.mem.eql(u8, p, "--")) {
            plain = true;
            continue;
        }
        if (!plain and std.mem.eql(u8, p, "--new-window")) own.* = true;
        if (p.len == 0 or (!plain and p[0] == '-')) continue;
        if (!plain and p[0] == '+' and p.len > 1 and std.mem.indexOfNone(u8, p[1..], "0123456789") == null) {
            try out.print(gpa, "{s}\x00", .{p});
            continue;
        }
        if (std.mem.startsWith(u8, p, "file://")) {
            const l = fsx.parseUris(a, p);
            if (l.len == 0) continue;
            p = l[0];
        }
        try out.print(gpa, "{s}\x00", .{try std.fs.path.resolvePosix(a, &.{ cwd, p })});
    }
}
fn openAll(list: []const u8) void {
    var it = std.mem.tokenizeScalar(u8, list, 0);
    var line: usize = 0;
    while (it.next()) |p| {
        if (p[0] == '+') {
            line = std.fmt.parseInt(usize, p[1..], 10) catch 0;
            continue;
        }
        if (ed.open(p) and line > 0) {
            const d = ed.cur();
            d.reading = false;
            ed.moveTo(d.lines.items[@min(line - 1, d.lines.items.len - 1)], false);
        }
        line = 0;
    }
}

fn realMain() !void {
    const t0 = std.time.microTimestamp();
    const args = try std.process.argsAlloc(gpa);
    conf.load();
    if (args.len > 1) {
        const auto = args.len > 2 and std.mem.eql(u8, args[2], "--auto");
        if (std.mem.eql(u8, args[1], "--version")) return print("Den Text Editor {s}\n", .{@import("options").version});
        if (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h")) return print("{s}", .{help});
        if (std.mem.eql(u8, args[1], "--setup")) return setup.apply(auto);
        if (std.mem.eql(u8, args[1], "--unsetup")) return setup.undo(auto);
    }
    var list: std.ArrayList(u8) = .empty;
    var own = false;
    try wanted(args[1..], &list, &own);
    // One window holds everything, like the tabs of a browser.
    if (!own and handOver(list.items)) return;

    // Endings we can answer: whatever isn't saved is written down first.
    var set = posix.sigemptyset();
    for ([_]u8{ posix.SIG.TERM, posix.SIG.HUP, posix.SIG.INT }) |s| posix.sigaddset(&set, s);
    posix.sigprocmask(posix.SIG.BLOCK, &set, null);
    const sig = posix.signalfd(-1, &set, linux.SFD.CLOEXEC | linux.SFD.NONBLOCK) catch -1;
    posix.sigaction(posix.SIG.PIPE, &.{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 }, null);

    ed.now = std.time.milliTimestamp();
    X.class = "den-text-editor\x00Den-text-editor\x00";
    ed.x = try X.connect();
    const x = &ed.x;
    text.all_faces = true;
    text.custom_mono = conf.s.text_font;
    try text.init(conf.s.font);
    ui.scale = if (conf.s.scale > 0) conf.s.scale else autoScale(x);
    const w = @min(conf.s.width, x.screen_w);
    const h = @min(conf.s.height, x.screen_h);
    try x.createWindow(w, h, "Den Text Editor");
    windowIcon(x);
    const uri5: u32 = 5;
    x.setProp(x.win, x.atom("XdndAware"), 4, 32, std.mem.asBytes(&uri5));
    ed.blank();
    if (!own) ed.recover();
    openAll(list.items);
    try x.resize(w, h);
    x.map();
    render(x);
    try x.flush();
    if (posix.getenv("DEN_TRACE") != null) {
        x.req(43, 0, &.{}, "");
        (try x.wait(x.seq)).deinit();
        std.debug.print("ready in {d:.1} ms\n", .{@as(f64, @floatFromInt(std.time.microTimestamp() - t0)) / 1000});
    }
    const door = if (own) -1 else listen();
    loop(x, sig, door) catch |e| {
        _ = ed.backups(true);
        return e;
    };
    if (door >= 0) if (doorPath()) |p| posix.unlink(p) catch {};
    conf.save();
}

fn autoScale(x: *X) f32 {
    const p = (x.getProp(x.root, 23, false) catch null) orelse return 1; // RESOURCE_MANAGER
    defer gpa.free(p.data);
    const i = std.mem.indexOf(u8, p.data, "Xft.dpi:") orelse return 1;
    const r = p.data[i + 8 ..];
    const v = std.mem.trim(u8, r[0 .. std.mem.indexOfScalar(u8, r, '\n') orelse r.len], " \t");
    return std.math.clamp((std.fmt.parseFloat(f32, v) catch 96) / 96, 1, 4);
}
extern fn ph_image(d: [*]const u8, n: c_int, w: *c_int, h: *c_int) ?[*]u8;
extern fn ph_free(p: ?*anyopaque) void;
fn windowIcon(x: *X) void {
    const data = @embedFile("editor/window.png");
    var w: c_int = 0;
    var h: c_int = 0;
    const p = ph_image(data.ptr, data.len, &w, &h) orelse return;
    defer ph_free(p);
    const n: usize = @intCast(w * h);
    const out = gpa.alloc(u32, n + 2) catch return;
    defer gpa.free(out);
    out[0] = @intCast(w);
    out[1] = @intCast(h);
    for (out[2..], 0..) |*o, i| o.* = @as(u32, p[i * 4 + 3]) << 24 | @as(u32, p[i * 4]) << 16 | @as(u32, p[i * 4 + 1]) << 8 | p[i * 4 + 2];
    x.setProp(x.win, x.atom("_NET_WM_ICON"), 6, 32, std.mem.sliceAsBytes(out));
    const pid: u32 = @intCast(linux.getpid());
    x.setProp(x.win, x.atom("_NET_WM_PID"), 6, 32, std.mem.asBytes(&pid));
}

// ---------------------------------------------------------------- one window for all files

/// A socket only this user can reach, one for each display.
fn doorPath() ?[]const u8 {
    const S = struct {
        var b: [100]u8 = undefined;
    };
    const run = posix.getenv("XDG_RUNTIME_DIR") orelse return null;
    const disp = posix.getenv("DISPLAY") orelse return null;
    const p = std.fmt.bufPrint(&S.b, "{s}/den-text-editor-{s}", .{ run, disp }) catch return null;
    std.mem.replaceScalar(u8, p[run.len + 1 ..], '/', '_');
    return p;
}
fn address(p: []const u8) posix.sockaddr.un {
    var sa: posix.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(sa.path[0..p.len], p);
    return sa;
}
fn patience(fd: i32) void {
    const t: posix.timeval = .{ .sec = 1, .usec = 0 };
    posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&t)) catch {};
    posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.SNDTIMEO, std.mem.asBytes(&t)) catch {};
}
/// Gives the files to a window that is open already. False when there is none.
fn handOver(list: []const u8) bool {
    const sa = address(doorPath() orelse return false);
    const s = posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0) catch return false;
    defer posix.close(s);
    patience(s);
    posix.connect(s, @ptrCast(&sa), @sizeOf(posix.sockaddr.un)) catch return false;
    var o: usize = 0;
    while (o < list.len) o += posix.write(s, list[o..]) catch return false;
    posix.shutdown(s, .send) catch return false;
    var b: [2]u8 = undefined;
    return (posix.read(s, &b) catch 0) == 2; // it said ok
}
fn listen() i32 {
    const p = doorPath() orelse return -1;
    posix.unlink(p) catch {};
    const sa = address(p);
    const s = posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK, 0) catch return -1;
    posix.bind(s, @ptrCast(&sa), @sizeOf(posix.sockaddr.un)) catch {
        posix.close(s);
        return -1;
    };
    posix.listen(s, 8) catch {};
    return s;
}
fn visitor(x: *X, door: i32) void {
    const s = posix.accept(door, null, null, posix.SOCK.CLOEXEC) catch return;
    defer posix.close(s);
    patience(s);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    var b: [4096]u8 = undefined;
    while (got.items.len < 1 << 20) {
        const n = posix.read(s, &b) catch return;
        if (n == 0) break;
        got.appendSlice(gpa, b[0..n]) catch return;
    }
    _ = posix.write(s, "ok") catch {};
    if (ed.overlay == .menu) ed.overlay = .none;
    if (ed.overlay != .none) ed.say("Answer this first, then open the file again", .{}) else if (got.items.len == 0) ed.blank() else openAll(got.items);
    // Come to the front, as the user just asked for this.
    x.req(8, 0, &.{x.win}, "");
    x.req(25, 0, &.{ x.root, 0x180000, 33 | (32 << 8), x.win, x.atom("_NET_ACTIVE_WINDOW"), 2, 0, 0, 0, 0 }, "");
}

// ---------------------------------------------------------------- loop

fn render(x: *X) void {
    ed.dirty = false;
    ui.blink = !blinks() or @mod(@divTrunc(ed.now - ed.typed_at, 530), 2) == 0;
    ui.draw(x.buf, x.bw, x.bh);
    x.present();
    _ = ed.frame.reset(.{ .retain_with_limit = 256 << 10 });
}
var in_front = true;
/// The cursor rests after a while, so an open window costs nothing.
fn blinks() bool {
    return in_front and ed.now - ed.typed_at < 10_000 and !(ed.focus == .text and ed.cur().reading);
}

fn loop(x: *X, sig: i32, door: i32) !void {
    var saved = conf.s;
    var save_at: i64 = 0;
    var tip_was: ?u64 = null;
    var tip_due = false;
    var want_w = x.bw;
    var want_h = x.bh;
    while (!ed.quitting) {
        ed.now = std.time.milliTimestamp();
        while (try x.next()) |ev| {
            if (ev[0] & 0x7f == 22) { // ConfigureNotify
                want_w = X.u16At(&ev, 20);
                want_h = X.u16At(&ev, 22);
            } else try event(x, &ev);
            if (ed.quitting) return;
        }
        if ((want_w != x.bw or want_h != x.bh) and !x.busy and want_w > 0 and want_h > 0) {
            try x.resize(want_w, want_h);
            conf.s.width = want_w;
            conf.s.height = want_h;
            ed.dirty = true;
        }
        var next: i64 = ed.backups(false);
        if (ui.tip != tip_was) {
            tip_was = ui.tip;
            tip_due = ui.tip != null;
        }
        if (tip_due) {
            const at = ui.tip_since + ui.tip_delay;
            if (ed.now >= at) {
                tip_due = false;
                ed.dirty = true;
            } else next = @min(next, at);
        }
        if (ed.toast.len > 0) {
            if (ed.toast_until > ed.now) next = @min(next, ed.toast_until + 1) else {
                gpa.free(ed.toast);
                ed.toast = "";
                ed.dirty = true;
            }
        }
        const on = !blinks() or @mod(@divTrunc(ed.now - ed.typed_at, 530), 2) == 0;
        if (on != ui.blink) ed.dirty = true;
        if (blinks()) next = @min(next, ed.now + 530 - @mod(ed.now - ed.typed_at, 530));
        if (!std.meta.eql(saved, conf.s) and gesture == .none) {
            if (save_at == 0) save_at = ed.now + 1000;
            if (ed.now >= save_at) {
                conf.save();
                saved = conf.s;
                save_at = 0;
            } else next = @min(next, save_at);
        }
        if (gesture == .select and dragScroll()) next = @min(next, ed.now + 40);
        if (ed.dirty and !x.busy) render(x);
        try x.flush();
        if (ui.tip != tip_was or x.ev_head < x.events.items.len) continue;

        const wait: i32 = if (next == std.math.maxInt(i64)) -1 else @intCast(std.math.clamp(next - std.time.milliTimestamp(), 0, 60_000));
        var p = [_]posix.pollfd{
            .{ .fd = x.fd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = sig, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = door, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = ed.picking.fd, .events = posix.POLL.IN, .revents = 0 },
        };
        _ = try posix.poll(&p, wait);
        ed.now = std.time.milliTimestamp();
        if (p[1].revents != 0) {
            _ = ed.backups(true);
            return;
        }
        if (p[2].revents != 0) {
            visitor(x, door);
            ed.dirty = true;
        }
        if (p[3].revents != 0) {
            ed.pickerNews();
            ed.dirty = true;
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
        2 => key(x, ev[1], X.u16At(ev, 28)),
        4 => press(x, ev),
        5 => release(x, ev),
        6 => {
            while (peekMotion(x)) |newer| return event(x, &newer);
            motion(x, X.i16At(ev, 24), X.i16At(ev, 26));
        },
        8 => if (gesture == .none) {
            ui.mx = -1;
            ui.my = -1;
            ed.dirty = true;
        },
        9 => { // the window is in use again
            in_front = true;
            ed.typed_at = ed.now;
            ed.dirty = true;
            ed.checkDisk();
        },
        10 => {
            in_front = false;
            ed.dirty = true;
        },
        12 => ed.dirty = true,
        17 => ed.quitting = true,
        28 => try propertyNew(x, ev),
        29 => {
            if (X.u32At(ev, 12) == x.atom("CLIPBOARD")) ed.owns_clip = false;
            if (X.u32At(ev, 12) == primary) owns_primary = false;
        },
        30 => sendSelection(x, ev),
        31 => try gotSelection(x, ev),
        33 => try clientMessage(x, ev),
        34 => if (ev[4] != 2) try x.reloadKeymap(),
        else => {},
    }
}
fn peekMotion(x: *X) ?X.Raw {
    if (x.ev_head >= x.events.items.len) return null;
    const n = x.events.items[x.ev_head];
    if (n[0] & 0x7f != 6) return null;
    x.ev_head += 1;
    return n;
}

const Bind = struct { k: u32, m: u8 = 0, c: ed.Cmd };
const C = 4;
const SH = 1;
const AL = 8;
const f3 = K.f1 + 2;
const binds = [_]Bind{
    .{ .k = 'n', .m = C, .c = .new },              .{ .k = 't', .m = C, .c = .new },            .{ .k = 'o', .m = C, .c = .open },
    .{ .k = 's', .m = C, .c = .save },             .{ .k = 's', .m = C | SH, .c = .save_as },   .{ .k = 'w', .m = C, .c = .close },
    .{ .k = 't', .m = C | SH, .c = .reopen },      .{ .k = 'q', .m = C, .c = .quit },           .{ .k = 'z', .m = C, .c = .undo },
    .{ .k = 'z', .m = C | SH, .c = .redo },        .{ .k = 'y', .m = C, .c = .redo },           .{ .k = 'x', .m = C, .c = .cut },
    .{ .k = 'c', .m = C, .c = .copy },             .{ .k = 'v', .m = C, .c = .paste },          .{ .k = 'a', .m = C, .c = .select_all },
    .{ .k = K.delete, .m = SH, .c = .cut },        .{ .k = 0xff63, .m = C, .c = .copy },        .{ .k = 0xff63, .m = SH, .c = .paste },
    .{ .k = 'f', .m = C, .c = .find },             .{ .k = 'h', .m = C, .c = .replace },        .{ .k = 'r', .m = C, .c = .replace },
    .{ .k = f3, .c = .find_next },                 .{ .k = f3, .m = SH, .c = .find_prev },      .{ .k = 'g', .m = C, .c = .goto },
    .{ .k = 'd', .m = C, .c = .duplicate },        .{ .k = K.up, .m = AL, .c = .line_up },      .{ .k = K.down, .m = AL, .c = .line_down },
    .{ .k = '/', .m = C, .c = .comment },          .{ .k = 'e', .m = C, .c = .read },           .{ .k = 'z', .m = AL, .c = .wrap },
    .{ .k = '+', .m = C, .c = .bigger },           .{ .k = '=', .m = C, .c = .bigger },         .{ .k = '-', .m = C, .c = .smaller },
    .{ .k = '0', .m = C, .c = .normal_size },      .{ .k = K.tab, .m = C, .c = .next_tab },     .{ .k = K.back_tab, .m = C | SH, .c = .prev_tab },
    .{ .k = K.tab, .m = C | SH, .c = .prev_tab },  .{ .k = K.page_down, .m = C, .c = .next_tab }, .{ .k = K.page_up, .m = C, .c = .prev_tab },
    .{ .k = K.f1, .c = .menu },
};

fn key(x: *X, code: u8, state: u16) void {
    ed.dirty = true;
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
    if (k >= 0xffaa and k <= 0xffb9 and ctrl) k -= 0xff80;
    if (k >= 0xffe1 and k <= 0xffee) return; // modifiers alone
    const low: u32 = blk: {
        // Shortcuts work by position on non-Latin layouts too.
        if (ctrl or alt) {
            const v = if (X.unicodeOf(k) >= 0x100) x.keysym(code, state & 0x1fff) else k;
            break :blk if (v < 128) std.ascii.toLower(@intCast(v)) else v;
        }
        break :blk k;
    };
    const altgr = state & 0x80 != 0;
    const u = X.unicodeOf(k);
    const types = u >= 32 and u != 127 and (!ctrl or altgr) and !alt;

    if (ed.overlay == .menu) return switch (k) {
        K.esc, K.f1 => ed.overlay = .none,
        K.down => ui.menuStep(true),
        K.up => ui.menuStep(false),
        K.enter => if (ui.menu_row) |r| ui.menuPick(r),
        else => {},
    };
    if (ed.overlay == .ask) {
        var n: usize = 0;
        while (n < 3 and ed.ask.buttons[n].len > 0) n += 1;
        return switch (k) {
            K.esc => ed.answer(n - 1),
            K.enter, ' ' => ed.answer(ed.ask.sel),
            K.right, K.tab => ed.ask.sel = (ed.ask.sel + 1) % n,
            K.left, K.back_tab => ed.ask.sel = (ed.ask.sel + n - 1) % n,
            else => {},
        };
    }
    if (ed.field()) |e| {
        switch (k) {
            K.esc => return if (ed.overlay == .prompt) ed.cancelPrompt() else ed.closeFind(),
            K.enter => return switch (ed.focus) {
                .prompt => ed.submitPrompt(),
                .replace => if (ctrl) ed.replaceAll() else ed.replaceOne(),
                else => ed.findNext(shift),
            },
            K.tab, K.back_tab => if (!ctrl) {
                if (ed.overlay == .prompt) return;
                if (ed.repl_open and !ed.cur().reading) {
                    ed.focus = if (ed.focus == .find) .replace else .find;
                    ed.field().?.all();
                } else ed.focus = .text;
                return;
            },
            else => {},
        }
        if (ctrl and !altgr and (low == 'c' or low == 'x')) {
            const r = e.range();
            if (r[0] == r[1]) return;
            ed.setClip(e.text()[r[0]..r[1]]);
            if (low == 'x') {
                e.insert("");
                ed.fieldChanged();
            }
            return;
        }
        if (ctrl and !altgr and low == 'v') return if (ed.owns_clip) ed.paste(ed.clip) else x.convert(x.atom("CLIPBOARD"), x.atom("UTF8_STRING"), x.atom("PENTHOUSE_SEL"), 0);
        const before = e.text().len;
        if (e.key(if (ctrl) low else k, shift, ctrl)) {
            if (e.text().len != before) ed.fieldChanged() else ed.typed_at = ed.now;
            return;
        }
        if (types) {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(@intCast(u), &b) catch return;
            e.insert(b[0..n]);
            return ed.fieldChanged();
        }
        if (ed.overlay == .prompt) return;
    }
    const m: u8 = @as(u8, if (shift) SH else 0) | @as(u8, if (ctrl) C else 0) | @as(u8, if (alt) AL else 0);
    if (!altgr) for (binds) |b| {
        const shifted = m == (C | SH) and b.m == C and (b.k == '+' or b.k == '/');
        if (b.k == low and (b.m == m or shifted)) return ed.run(b.c);
    };
    if (ed.focus != .text) return;
    const d = ed.cur();
    if (k == K.esc) {
        if (ed.find_open) return ed.closeFind();
        if (d.reading) ui.pageSelect(0, 0) else d.sel = d.cur;
        return;
    }
    if (k == K.menu) return ui.openMenu(if (d.reading) &ui.page_menu else &ui.text_menu, ui.area.x + ui.S(40), ui.area.y + ui.S(40));
    if (d.reading) return switch (k) {
        K.up => ui.scrollBy(-2),
        K.down => ui.scrollBy(2),
        K.page_up => d.read_y -= ui.area.h - ui.S(60),
        K.page_down, ' ' => d.read_y += if (shift) ui.S(60) - ui.area.h else ui.area.h - ui.S(60),
        K.home => d.read_y = 0,
        K.end => d.read_y = 1 << 30,
        else => if (types) {
            _ = ed.locked(d);
        },
    };
    switch (k) {
        K.left, K.right => {
            const right = k == K.right;
            const r = d.range();
            ed.moveTo(if (!shift and !ctrl and r[0] != r[1]) r[@intFromBool(right)] else d.step(d.cur, right, ctrl), shift);
            primaryNow(x);
        },
        K.up, K.down => {
            if (ctrl) return ui.scrollBy(if (k == K.up) -1 else 1);
            ui.vertical(if (k == K.up) -1 else 1, shift);
            primaryNow(x);
        },
        K.page_up, K.page_down => ui.vertical(if (k == K.page_up) -ui.pageRows() else ui.pageRows(), shift),
        K.home => if (ctrl) ed.moveTo(0, shift) else ui.sideways(false, shift),
        K.end => if (ctrl) ed.moveTo(d.buf.items.len, shift) else ui.sideways(true, shift),
        K.backspace => ed.erase(false, ctrl),
        K.delete => ed.erase(true, ctrl),
        K.enter => if (!alt) ed.enter(),
        K.tab => if (!ctrl and !alt) ed.tab(shift),
        K.back_tab => ed.tab(true),
        else => if (types) {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(@intCast(u), &b) catch return;
            ed.typeText(b[0..n], .type);
        },
    }
}

// ---------------------------------------------------------------- mouse

var gesture: enum { none, select, scroll, field } = .none;
var unit: enum { char, word, line } = .char;
var origin: [2]usize = .{ 0, 0 }; // what the drag began with
var grab: i32 = 0;
var clicks: struct { at: u32 = 0, x: i32 = 0, y: i32 = 0, n: u8 = 0 } = .{};
var pressed_link: usize = 0;

fn fieldClick(e: *edit.Edit, px: i32) void {
    e.cur = text.hit(e.text(), ui.edit_size, px - ui.edit_x);
}
fn press(x: *X, ev: *const X.Raw) void {
    ed.dirty = true;
    ui.tip_off = ui.tip;
    const b = ev[1];
    const px = X.i16At(ev, 24);
    const py = X.i16At(ev, 26);
    const state = X.u16At(ev, 28);
    const time = X.u32At(ev, 4);
    ui.mx = px;
    ui.my = py;
    const h = ui.hitAt(px, py) orelse return;
    if (b >= 4 and b <= 7) {
        if (ed.overlay != .none) return;
        const dir: i32 = if (b == 4 or b == 6) -1 else 1;
        if (state & C != 0) return ed.run(if (dir < 0) .bigger else .smaller);
        if (h.act == .tab or h.act == .tab_close) return ed.run(if (dir < 0) .prev_tab else .next_tab);
        const d = ed.cur();
        if (b >= 6 or state & SH != 0) {
            if (!conf.s.wrap) d.left = @max(0, d.left + dir * ui.S(60));
        } else ui.scrollBy(dir * 3);
        if (gesture == .select) extendTo(px, py);
        return;
    }
    if (b == 1) {
        const near = @abs(px - clicks.x) + @abs(py - clicks.y) < 6 and time -% clicks.at < 450;
        clicks = .{ .at = time, .x = px, .y = py, .n = if (near) clicks.n % 3 + 1 else 1 };
    }
    if (b == 3) return switch (h.act) {
        .text, .numbers => {
            const d = ed.cur();
            const o = ui.offsetAt(px, py);
            const r = d.range();
            if (o < r[0] or o > r[1] or r[0] == r[1]) ed.moveTo(o, false);
            ed.focus = .text;
            ui.openMenu(&ui.text_menu, px, py);
        },
        .page, .link => ui.openMenu(&ui.page_menu, px, py),
        .tab, .tab_close => {
            ed.show(h.i);
            if (ed.overlay == .none) ui.openMenu(&ui.tab_menu, px, py);
        },
        .dismiss => dismiss(),
        else => {},
    };
    if (b == 2) return switch (h.act) {
        .tab, .tab_close => ed.closeTab(h.i),
        .text => {
            if (ed.locked(ed.cur())) return;
            ed.focus = .text;
            const own = owns_primary;
            const s = if (own) fsx.dupe(ed.picked()) else "";
            defer if (own) gpa.free(s);
            ed.moveTo(ui.offsetAt(px, py), false);
            if (own) ed.paste(s) else x.convert(primary, x.atom("UTF8_STRING"), x.atom("PENTHOUSE_SEL"), time);
        },
        else => {},
    };
    if (b != 1) return;
    pressed_link = 0;
    switch (h.act) {
        .none => {},
        .cmd => ed.run(@enumFromInt(h.i)),
        .tab => {
            ed.show(h.i);
            // Twice on a tab changes nothing, as the first click already did.
        },
        .tab_close => ed.closeTab(h.i),
        .item => ui.menuPick(h.i),
        .ask => ed.answer(h.i),
        .prompt_ok => ed.submitPrompt(),
        .dismiss => dismiss(),
        .case => {
            ed.match_case = !ed.match_case;
            ed.fieldChanged();
        },
        .find_close => ed.closeFind(),
        .repl_one => ed.replaceOne(),
        .repl_all => ed.replaceAll(),
        .field => {
            const f: ed.Focus = @enumFromInt(h.i);
            const was = ed.focus == f;
            ed.focus = f;
            const e = ed.field().?;
            if (!was or clicks.n > 1) return e.all();
            fieldClick(e, px);
            e.sel = e.cur;
            gesture = .field;
        },
        .scroll => {
            gesture = .scroll;
            ui.dragging = true;
            grab = ui.grabBar(py);
            ui.dragBar(py, grab);
        },
        .numbers => {
            const d = ed.cur();
            const l = d.lineOf(ui.offsetAt(px, py));
            unit = .line;
            origin = .{ d.lines.items[l], lineAfter(l) };
            ed.focus = .text;
            gesture = .select;
            extendTo(px, py);
        },
        .text => {
            const d = ed.cur();
            ed.focus = .text;
            const o = ui.offsetAt(px, py);
            gesture = .select;
            unit = switch (clicks.n) {
                2 => .word,
                3 => .line,
                else => .char,
            };
            if (state & SH != 0 and unit == .char) {
                origin = .{ d.sel, d.sel };
                return extendTo(px, py);
            }
            origin = switch (unit) {
                .char => .{ o, o },
                .word => d.wordAt(o),
                .line => .{ d.lines.items[d.lineOf(o)], lineAfter(d.lineOf(o)) },
            };
            d.sel = origin[0];
            d.cur = origin[1];
            d.want_x = -1;
            d.joinable = false;
            ed.typed_at = ed.now;
        },
        .page, .link => {
            ed.focus = .text;
            gesture = .select;
            unit = if (clicks.n == 2) .word else .char;
            if (h.act == .link) pressed_link = h.i;
            const o = ui.pageAt(px, py);
            origin = if (unit == .word) wordIn(ui.pageText(), o) else .{ o, o };
            ui.pageSelect(origin[0], origin[1]);
        },
    }
}
fn dismiss() void {
    switch (ed.overlay) {
        .prompt => ed.cancelPrompt(),
        .menu => ed.overlay = .none,
        else => {},
    }
}
fn lineAfter(l: usize) usize {
    const d = ed.cur();
    return if (l + 1 < d.lines.items.len) d.lines.items[l + 1] else d.buf.items.len;
}
fn wordIn(s: []const u8, o: usize) [2]usize {
    const kind = @import("editor/doc.zig").Doc.kindOf;
    var a = o;
    var b = o;
    while (a > 0 and kind(s[a - 1]) == 1) a -= 1;
    while (b < s.len and kind(s[b]) == 1) b += 1;
    return .{ a, b };
}
fn extendTo(px: i32, py: i32) void {
    const d = ed.cur();
    ed.dirty = true;
    if (d.reading) {
        const o = ui.pageAt(px, py);
        const q = if (unit == .word) wordIn(ui.pageText(), o) else [2]usize{ o, o };
        if (o < origin[0]) {
            ui.pageSelect(origin[1], q[0]);
        } else ui.pageSelect(origin[0], @max(q[1], origin[1]));
        return;
    }
    const o = ui.offsetAt(px, py);
    const q: [2]usize = switch (unit) {
        .char => .{ o, o },
        .word => d.wordAt(o),
        .line => .{ d.lines.items[d.lineOf(o)], lineAfter(d.lineOf(o)) },
    };
    if (o < origin[0]) {
        d.sel = origin[1];
        d.cur = q[0];
    } else {
        d.sel = origin[0];
        d.cur = @max(q[1], origin[1]);
    }
    d.want_x = -1;
    d.joinable = false;
    ed.typed_at = ed.now;
}
/// Selecting past the edge scrolls.
fn dragScroll() bool {
    const r = ui.area;
    const over = if (ui.my < r.y) ui.my - r.y else if (ui.my > r.y + r.h) ui.my - r.y - r.h else return false;
    ui.scrollBy(std.math.clamp(@divTrunc(over, ui.S(16)), -8, 8) + @as(i32, if (over < 0) -1 else 1));
    extendTo(ui.mx, std.math.clamp(ui.my, r.y, r.y + r.h - 1));
    return true;
}
fn motion(x: *X, px: i32, py: i32) void {
    const before = if (ui.hitAt(ui.mx, ui.my)) |h| h.r else gfx.Rect{};
    ui.mx = px;
    ui.my = py;
    const hv = ui.hitAt(px, py);
    const after = if (hv) |h| h.r else gfx.Rect{};
    if (!std.meta.eql(before, after)) ed.dirty = true;
    switch (gesture) {
        .none => x.setCursor(if (hv) |h| switch (h.act) {
            .text, .page, .field => .text,
            .link => .hand,
            else => .arrow,
        } else .arrow),
        .select => {
            if (@abs(px - clicks.x) + @abs(py - clicks.y) > 4) pressed_link = 0;
            if (pressed_link == 0) extendTo(px, py);
        },
        .scroll => {
            ui.dragBar(py, grab);
            ed.dirty = true;
        },
        .field => if (ed.field()) |e| {
            fieldClick(e, px);
            ed.dirty = true;
        },
    }
}
fn release(x: *X, ev: *const X.Raw) void {
    if (ev[1] != 1) return;
    ed.dirty = true;
    const was = gesture;
    gesture = .none;
    ui.dragging = false;
    if (was != .select) return;
    if (pressed_link != 0 and ed.cur().reading) {
        const u = fsx.dupe(ui.linkUrl(pressed_link));
        defer gpa.free(u);
        pressed_link = 0;
        ui.pageSelect(0, 0);
        return ed.follow(u);
    }
    primaryNow(x);
}

// ---------------------------------------------------------------- clipboard, and files dropped here

const primary = 1; // the selection pasted with the middle button
var owns_primary = false;
fn primaryNow(x: *X) void {
    if (owns_primary or ed.picked().len == 0) return;
    owns_primary = true;
    x.own(primary, 0);
}

var in_src: u32 = 0;
var in_ok = false;
var incr: ?std.ArrayList(u8) = null;

fn clientMessage(x: *X, ev: *const X.Raw) !void {
    const ty = X.u32At(ev, 8);
    const d0 = X.u32At(ev, 12);
    if (ty == x.atom("WM_PROTOCOLS")) {
        if (d0 == x.atom("WM_DELETE_WINDOW") and ed.overlay != .ask) ed.quit();
    } else if (ty == x.atom("XdndEnter")) {
        in_src = d0;
        in_ok = false;
        const uri = x.atom("text/uri-list");
        if (X.u32At(ev, 16) & 1 != 0) {
            if (try x.getProp(d0, x.atom("XdndTypeList"), false)) |p| {
                defer gpa.free(p.data);
                var i: usize = 0;
                while (i + 4 <= p.data.len) : (i += 4) in_ok = in_ok or X.u32At(p.data, i) == uri;
            }
        } else for ([_]usize{ 20, 24, 28 }) |o| {
            in_ok = in_ok or X.u32At(ev, o) == uri;
        }
    } else if (ty == x.atom("XdndPosition")) {
        const ok = in_ok and ed.overlay == .none;
        if (ui.dropping != ok) ed.dirty = true;
        ui.dropping = ok;
        x.clientMsg(d0, d0, x.atom("XdndStatus"), .{ x.win, @as(u32, @intFromBool(ok)) | 2, 0, 0, if (ok) x.atom("XdndActionCopy") else 0 });
    } else if (ty == x.atom("XdndLeave")) {
        ui.dropping = false;
        ed.dirty = true;
    } else if (ty == x.atom("XdndDrop")) {
        ed.dirty = true;
        if (ui.dropping) x.convert(x.atom("XdndSelection"), x.atom("text/uri-list"), x.atom("PENTHOUSE_DND"), X.u32At(ev, 20)) else finishIn(x, false);
        ui.dropping = false;
    }
}
fn finishIn(x: *X, ok: bool) void {
    x.clientMsg(in_src, in_src, x.atom("XdndFinished"), .{ x.win, @intFromBool(ok), if (ok) x.atom("XdndActionCopy") else 0, 0, 0 });
}
fn gotSelection(x: *X, ev: *const X.Raw) !void {
    const sel = X.u32At(ev, 12);
    const prop = X.u32At(ev, 20);
    const drop = sel == x.atom("XdndSelection");
    if (prop == 0) {
        if (drop) finishIn(x, false) else if (sel != primary) ed.say("There is no text to paste", .{});
        return;
    }
    const p = try x.getProp(x.win, prop, true) orelse return;
    defer gpa.free(p.data);
    if (p.type == x.atom("INCR")) {
        // Long text arrives in pieces; see propertyNew.
        incr = .empty;
        return;
    }
    ed.dirty = true;
    if (!drop) return ed.paste(p.data);
    const l = fsx.parseUris(ed.frame.allocator(), p.data);
    finishIn(x, l.len > 0);
    for (l) |f| _ = ed.open(f);
}
fn propertyNew(x: *X, ev: *const X.Raw) !void {
    if (incr == null or ev[16] != 0 or X.u32At(ev, 8) != x.atom("PENTHOUSE_SEL")) return;
    const p = try x.getProp(x.win, x.atom("PENTHOUSE_SEL"), true) orelse return;
    defer gpa.free(p.data);
    if (p.data.len > 0) return incr.?.appendSlice(gpa, p.data);
    var l = incr.?;
    incr = null;
    defer l.deinit(gpa);
    ed.dirty = true;
    ed.paste(l.items);
}
/// Another program wants what we copied or selected.
fn sendSelection(x: *X, ev: *const X.Raw) void {
    const time = X.u32At(ev, 4);
    const who = X.u32At(ev, 12);
    const sel = X.u32At(ev, 16);
    const target = X.u32At(ev, 20);
    var prop = X.u32At(ev, 24);
    if (prop == 0) prop = target;
    const utf = x.atom("UTF8_STRING");
    const plain = x.atom("text/plain;charset=utf-8");
    const s = if (sel == primary) ed.picked() else ed.clip;
    if (target == x.atom("TARGETS")) {
        x.setProp(who, prop, 4, 32, std.mem.sliceAsBytes(&[_]u32{ target, utf, plain, x.atom("text/plain") }));
    } else if (target == utf or target == plain or target == x.atom("text/plain")) {
        x.setProp(who, prop, target, 8, s);
    } else prop = 0;
    x.selNotify(who, sel, target, prop, time);
}
