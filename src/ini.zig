//! Reads and changes single lines of desktop style settings files.
const std = @import("std");
const List = std.ArrayList;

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
