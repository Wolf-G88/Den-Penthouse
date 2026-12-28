test {
    _ = @import("fsx.zig");
    _ = @import("ops.zig");
    _ = @import("scan.zig");
    _ = @import("thumbs.zig");
    _ = @import("config.zig");
    _ = @import("dbus.zig");
    _ = @import("chooser.zig");
    _ = @import("setup.zig");
    _ = @import("assoc.zig");
}

test "drive errors read plainly" {
    const eq = @import("std").testing.expectEqualStrings;
    const f = @import("app.zig").plainError;
    try eq("the password wasn't entered, so nothing changed", f("Error mounting /dev/sda1: GDBus.Error:org.freedesktop.UDisks2.Error.NotAuthorizedDismissed: The authentication dialog was dismissed"));
    try eq("a program is still using this drive", f("Error unmounting /dev/sda1: GDBus.Error:org.freedesktop.UDisks2.Error.DeviceBusy: Error unmounting /dev/sda1: target is busy"));
    try eq("wrong fs type", f("Error mounting /dev/sda1: GDBus.Error:org.freedesktop.UDisks2.Error.Failed: wrong fs type"));
    try eq("a program is still using this drive", f("zmount: busy: a file on the drive is still open"));
    try eq("can't open sdb1 (ntfs3): IO", f("zmount: can't open sdb1 (ntfs3): IO"));
    try eq("no answer in time", f("no answer in time"));
}

test "where a drive was mounted" {
    const t = @import("std").testing;
    const mountedAt = @import("app.zig").mountedAt;
    try t.expectEqualStrings("/media/Look at me", mountedAt("zmount", "/media/Look at me\n").?);
    try t.expectEqualStrings("/run/media/w/X", mountedAt("udisksctl", "Mounted /dev/sdb1 at /run/media/w/X\n").?);
    try t.expect(mountedAt("zmount", "") == null);
}
