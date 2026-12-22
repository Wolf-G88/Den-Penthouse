//! Settings: one plain text file. A penthouse.conf next to the program wins,
//! which makes a copy on a USB stick fully portable.
const std = @import("std");
const fsx = @import("fsx.zig");
const gpa = std.heap.smp_allocator;

pub const View = enum { details, list, icons };

pub const Settings = struct {
    dark: bool = true,
    accent: u32 = 0x2f95ff,
    scale: f32 = 0, // 0 follows the desktop
    icon_size: i32 = 96,
    view: View = .details,
    sort: fsx.Sort = .name,
    descending: bool = false,
    group: fsx.Group = .none,
    hidden: bool = false,
    extensions: bool = true,
    preview: bool = false,
    dual: bool = false,
    sidebar: bool = true,
    sidebar_width: i32 = 210,
    preview_width: i32 = 300,
    thumbnails: bool = true,
    recent: bool = false,
    restore_tabs: bool = false,
    confirm_trash: bool = false,
    width: i32 = 1180,
    height: i32 = 740,
    font: []const u8 = "",
    terminal: []const u8 = "",
};

pub var s: Settings = .{};
/// The picker window reads settings but never changes them.
pub var frozen = false;
pub var pins: std.ArrayList([]const u8) = .empty;
var dir: []const u8 = "";

const head =
    \\# Den Penthouse settings. Edit freely while the program is closed.
    \\# scale 0 follows the desktop. terminal empty picks one that is installed.
    \\# Each "pin" line is a favorite in the sidebar.
    \\
;

fn exists(p: []const u8) bool {
    return fsx.lstat(p) != null;
}
pub fn file(name: []const u8) []const u8 {
    return fsx.join(gpa, dir, name);
}

pub fn load() void {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const exe = std.fs.selfExeDirPath(&b) catch "/";
    const x = std.posix.getenv("XDG_CONFIG_HOME") orelse "";
    if (exists(fsx.join(gpa, exe, "penthouse.conf"))) {
        dir = fsx.dupe(exe);
    } else {
        dir = fsx.join(gpa, if (x.len > 0) x else fsx.join(gpa, std.posix.getenv("HOME") orelse "/tmp", ".config"), "penthouse");
    }
    const data = std.fs.cwd().readFileAlloc(gpa, file("penthouse.conf"), 1 << 20) catch return;
    parse(data);
}

fn parse(data: []const u8) void {
    var it = std.mem.tokenizeScalar(u8, data, '\n');
    while (it.next()) |l| {
        if (l[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, l, '=') orelse continue;
        const k = std.mem.trim(u8, l[0..eq], " \t");
        const v = std.mem.trim(u8, l[eq + 1 ..], " \t\r");
        if (std.mem.eql(u8, k, "pin")) {
            pins.append(gpa, fsx.dupe(v)) catch {};
            continue;
        }
        inline for (std.meta.fields(Settings)) |f| {
            if (std.mem.eql(u8, k, f.name)) {
                const p = &@field(s, f.name);
                switch (@typeInfo(f.type)) {
                    .bool => p.* = std.mem.eql(u8, v, "yes"),
                    .@"enum" => p.* = std.meta.stringToEnum(f.type, v) orelse p.*,
                    .float => p.* = std.fmt.parseFloat(f.type, v) catch p.*,
                    .int => p.* = (if (comptime std.mem.eql(u8, f.name, "accent"))
                        std.fmt.parseInt(f.type, std.mem.trimLeft(u8, v, "#"), 16)
                    else
                        std.fmt.parseInt(f.type, v, 10)) catch p.*,
                    else => p.* = fsx.dupe(v),
                }
            }
        }
    }
    s.accent &= 0xffffff;
    s.icon_size = std.math.clamp(s.icon_size, 32, 256);
    s.width = std.math.clamp(s.width, 480, 16000);
    s.height = std.math.clamp(s.height, 320, 16000);
    s.sidebar_width = std.math.clamp(s.sidebar_width, 120, 600);
    s.preview_width = std.math.clamp(s.preview_width, 160, 1200);
    if (!(s.scale >= 0.5 and s.scale <= 4)) s.scale = 0;
}

fn render(a: std.mem.Allocator) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, head);
    inline for (std.meta.fields(Settings)) |f| {
        const v = @field(s, f.name);
        switch (@typeInfo(f.type)) {
            .bool => try o.print(a, "{s} = {s}\n", .{ f.name, if (v) "yes" else "no" }),
            .@"enum" => try o.print(a, "{s} = {s}\n", .{ f.name, @tagName(v) }),
            .float => try o.print(a, "{s} = {d}\n", .{ f.name, v }),
            .int => if (comptime std.mem.eql(u8, f.name, "accent"))
                try o.print(a, "{s} = #{x:0>6}\n", .{ f.name, v })
            else
                try o.print(a, "{s} = {d}\n", .{ f.name, v }),
            else => try o.print(a, "{s} = {s}\n", .{ f.name, v }),
        }
    }
    for (pins.items) |p| if (std.mem.indexOfScalar(u8, p, '\n') == null) try o.print(a, "pin = {s}\n", .{p});
    return o.items;
}

pub fn write(name: []const u8, data: []const u8) void {
    std.fs.cwd().makePath(dir) catch return;
    // Written beside and renamed, so a crash never leaves half a file.
    const p = file(name);
    const t = std.mem.concat(gpa, u8, &.{ p, ".new" }) catch return;
    defer gpa.free(t);
    defer gpa.free(p);
    std.fs.cwd().writeFile(.{ .sub_path = t, .data = data }) catch return;
    std.fs.cwd().rename(t, p) catch {};
}
pub fn save() void {
    if (frozen) return;
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    write("penthouse.conf", render(ar.allocator()) catch return);
}

test "settings survive a round trip" {
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    s = .{ .dark = false, .accent = 0x12ab00, .scale = 1.5, .view = .icons, .group = .date, .terminal = "foot" };
    pins.append(gpa, "/a = b") catch unreachable;
    const text = try render(ar.allocator());
    s = .{};
    pins = .empty;
    parse(text);
    try std.testing.expect(!s.dark and s.accent == 0x12ab00 and s.scale == 1.5 and s.view == .icons and s.group == .date);
    try std.testing.expectEqualStrings("foot", s.terminal);
    try std.testing.expectEqualStrings("/a = b", pins.items[0]);
    s = .{};
}
