//! Makes this the program that opens text files, for one user, and puts back
//! what was there. It edits mimeapps.list in the home folder and notes the
//! earlier lines in the file "integration" beside the settings.
const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const fsx = @import("../fsx.zig");
const conf = @import("conf.zig");
const ini = @import("../ini.zig");
const gpa = std.heap.smp_allocator;
const desktop_id = "den-text-editor.desktop";
const section = "Default Applications";

/// Taken over even when another program was chosen before: these are what
/// the editor is for.
const always = [_][]const u8{ "text/plain", "text/markdown", "text/x-markdown" };
/// Taken only when the user hasn't picked a program for them. Desktops that
/// ask `file` for the type use the x-script and x-empty names.
const others = [_][]const u8{
    "inode/x-empty",            "application/x-empty",     "application/x-zerosize",    "text/x-log",              "text/x-readme",          "text/x-ini",
    "application/json",         "text/x-json",             "application/x-ndjson",      "application/yaml",        "application/x-yaml",     "text/yaml",
    "text/x-yaml",              "application/toml",        "application/xml",           "text/xml",                "text/css",               "text/x-diff",
    "text/x-patch",             "application/x-shellscript", "text/x-shellscript",      "text/x-sh",               "text/x-python",          "text/x-python3",
    "text/x-script.python",     "application/javascript",  "text/javascript",           "application/x-javascript", "text/x-csrc",           "text/x-chdr",
    "text/x-c",                 "text/x-c++",              "text/x-c++src",             "text/x-c++hdr",           "text/x-csharp",          "text/x-java",
    "text/x-java-source",       "text/rust",               "text/x-rust",               "text/x-go",               "text/x-zig",             "text/x-lua",
    "text/x-ruby",              "text/x-perl",             "application/x-perl",        "application/x-ruby",      "text/x-php",             "application/x-php",
    "application/sql",          "text/x-sql",              "text/x-makefile",           "text/x-cmake",            "text/x-tex",             "text/x-nfo",
    "text/x-systemd-unit",
};

fn slurp(p: []const u8) []const u8 {
    return std.fs.cwd().readFileAlloc(gpa, p, 4 << 20) catch "";
}
pub fn active() bool {
    return std.mem.startsWith(u8, ini.get(slurp(fsx.join(gpa, conf.configHome(), "mimeapps.list")), section, "text/plain") orelse "", desktop_id);
}

/// The user's lists, the desktop's own first: it wins where it has a say.
fn lists(a: std.mem.Allocator) ![][]const u8 {
    var l: std.ArrayList([]const u8) = .empty;
    var d = std.fs.cwd().openDir(conf.configHome(), .{ .iterate = true }) catch null;
    if (d) |*o| {
        defer o.close();
        var it = o.iterate();
        while (it.next() catch null) |e| if (std.mem.endsWith(u8, e.name, "-mimeapps.list")) try l.append(a, fsx.join(a, conf.configHome(), e.name));
    }
    try l.append(a, fsx.join(a, conf.configHome(), "mimeapps.list"));
    return l.items;
}

/// `auto` is the package installer: it respects a user who switched this off.
pub fn apply(auto: bool) !void {
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const note = conf.file("integration");
    const before = slurp(note);
    const state = ini.get(before, "Integration", "state") orelse "";
    if (auto and std.mem.eql(u8, state, "off")) return;
    // Asking twice must not record our own lines as the earlier ones.
    var old = if (std.mem.eql(u8, state, "on")) before else "";
    old = ini.set(a, old, "Integration", "state", "on");
    const ls = try lists(a);
    for (ls, 0..) |p, i| {
        const main = i + 1 == ls.len;
        var d = slurp(p);
        for (always ++ others, 0..) |t, k| {
            const was = ini.get(d, section, t) orelse "";
            if (std.mem.startsWith(u8, was, desktop_id)) continue;
            // A desktop's own list only matters for what it names.
            if (was.len == 0 and !main) continue;
            if (was.len > 0 and k >= always.len) continue;
            old = ini.set(a, old, p, t, was);
            d = ini.set(a, d, section, t, desktop_id);
        }
        try conf.put(p, d);
    }
    try conf.put(note, old);
    refresh();
}
pub fn undo(auto: bool) !void {
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const note = conf.file("integration");
    const old = slurp(note);
    if (std.mem.eql(u8, ini.get(old, "Integration", "state") orelse "", "on")) {
        for (try lists(a)) |p| {
            var d = slurp(p);
            for (always ++ others) |t| {
                // Leave it alone if the user has picked something else since.
                if (!std.mem.startsWith(u8, ini.get(d, section, t) orelse "", desktop_id)) continue;
                const v = ini.get(old, p, t) orelse "";
                d = ini.set(a, d, section, t, if (v.len > 0) v else null);
            }
            if (d.len > 0) try conf.put(p, d);
        }
    }
    if (auto) std.fs.cwd().deleteFile(note) catch {} else try conf.put(note, "[Integration]\nstate=off\n");
    refresh();
}
fn refresh() void {
    for ([_][]const u8{ "kbuildsycoca6", "kbuildsycoca5" }) |k| if (fsx.have(k)) {
        _ = fsx.launch(&.{k}, null);
        break;
    };
}
