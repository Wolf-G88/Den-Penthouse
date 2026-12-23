//! Settings: one plain text file. A den-text-editor.conf next to the program
//! wins, so a copy on a USB stick keeps its own. Until there is one, colours
//! and size follow Den Penthouse.
const std = @import("std");
const posix = std.posix;
const fsx = @import("../fsx.zig");
const gpa = std.heap.smp_allocator;

pub const Settings = struct {
    dark: bool = true,
    accent: u32 = 0x2f95ff,
    scale: f32 = 0, // 0 follows the desktop
    text_size: i32 = 15,
    wrap: bool = true,
    numbers: bool = true,
    read_first: bool = true,
    width: i32 = 980,
    height: i32 = 720,
    font: []const u8 = "",
    text_font: []const u8 = "",
};
pub var s: Settings = .{};
var dir: []const u8 = "";
const name = "den-text-editor.conf";

const head =
    \\# Den Text Editor settings. Edit freely while the program is closed.
    \\# scale 0 follows the desktop. read_first shows Markdown files formatted
    \\# when they open. font and text_font can name a font file; empty picks one.
    \\
;

fn home(env: []const u8, rest: []const u8) []const u8 {
    const v = posix.getenv(env) orelse "";
    return if (v.len > 0 and v[0] == '/') v else fsx.join(gpa, posix.getenv("HOME") orelse "/tmp", rest);
}
pub fn configHome() []const u8 {
    return home("XDG_CONFIG_HOME", ".config");
}
pub fn dataHome() []const u8 {
    return home("XDG_DATA_HOME", ".local/share");
}
pub fn file(n: []const u8) []const u8 {
    return fsx.join(gpa, dir, n);
}
/// Where unsaved text is kept safe while it is being written.
pub fn stateDir() []const u8 {
    return fsx.join(gpa, home("XDG_STATE_HOME", ".local/state"), "den-text-editor");
}

pub fn load() void {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const exe = std.fs.selfExeDirPath(&b) catch "/";
    dir = if (fsx.lstat(fsx.join(gpa, exe, name)) != null) fsx.dupe(exe) else fsx.join(gpa, configHome(), "den-text-editor");
    if (std.fs.cwd().readFileAlloc(gpa, file(name), 1 << 20)) |d| parse(d, false) else |_| {
        if (std.fs.cwd().readFileAlloc(gpa, fsx.join(gpa, configHome(), "penthouse/penthouse.conf"), 1 << 20)) |d| parse(d, true) else |_| {}
    }
}
fn parse(data: []const u8, theirs: bool) void {
    var it = std.mem.tokenizeScalar(u8, data, '\n');
    while (it.next()) |l| {
        if (l[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, l, '=') orelse continue;
        const k = std.mem.trim(u8, l[0..eq], " \t");
        const v = std.mem.trim(u8, l[eq + 1 ..], " \t\r");
        const looks = [_][]const u8{ "dark", "accent", "scale", "font" };
        if (theirs) for (looks) |n| {
            if (std.mem.eql(u8, n, k)) break;
        } else continue;
        inline for (std.meta.fields(Settings)) |f| if (std.mem.eql(u8, k, f.name)) {
            const p = &@field(s, f.name);
            switch (@typeInfo(f.type)) {
                .bool => p.* = std.mem.eql(u8, v, "yes"),
                .float => p.* = std.fmt.parseFloat(f.type, v) catch p.*,
                .int => p.* = (if (comptime std.mem.eql(u8, f.name, "accent")) std.fmt.parseInt(f.type, std.mem.trimLeft(u8, v, "#"), 16) else std.fmt.parseInt(f.type, v, 10)) catch p.*,
                else => p.* = fsx.dupe(v),
            }
        };
    }
    s.accent &= 0xffffff;
    s.text_size = std.math.clamp(s.text_size, 8, 48);
    s.width = std.math.clamp(s.width, 480, 16000);
    s.height = std.math.clamp(s.height, 320, 16000);
    if (!(s.scale >= 0.5 and s.scale <= 4)) s.scale = 0;
}
pub fn save() void {
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(gpa);
    o.appendSlice(gpa, head) catch return;
    inline for (std.meta.fields(Settings)) |f| {
        const v = @field(s, f.name);
        (switch (@typeInfo(f.type)) {
            .bool => o.print(gpa, "{s} = {s}\n", .{ f.name, if (v) "yes" else "no" }),
            .float => o.print(gpa, "{s} = {d}\n", .{ f.name, v }),
            .int => if (comptime std.mem.eql(u8, f.name, "accent")) o.print(gpa, "{s} = #{x:0>6}\n", .{ f.name, v }) else o.print(gpa, "{s} = {d}\n", .{ f.name, v }),
            else => o.print(gpa, "{s} = {s}\n", .{ f.name, v }),
        }) catch return;
    }
    put(file(name), o.items) catch {};
}
/// Writes beside and renames, following a link so dotfile setups keep theirs.
pub fn put(to: []const u8, data: []const u8) !void {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const p = std.fs.cwd().realpath(to, &b) catch to;
    try std.fs.cwd().makePath(fsx.parent(p));
    const t = try std.mem.concat(gpa, u8, &.{ p, ".den-new" });
    defer gpa.free(t);
    errdefer std.fs.cwd().deleteFile(t) catch {};
    try std.fs.cwd().writeFile(.{ .sub_path = t, .data = data });
    try std.fs.cwd().rename(t, p);
}
