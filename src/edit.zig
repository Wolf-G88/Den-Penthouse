//! A one-line text field and the keys it understands.
const std = @import("std");
const gpa = std.heap.smp_allocator;
const List = std.ArrayList;

pub const Edit = struct {
    buf: List(u8) = .empty,
    cur: usize = 0,
    sel: usize = 0, // other end of the selection

    pub fn text(e: *const Edit) []const u8 {
        return e.buf.items;
    }
    pub fn set(e: *Edit, t: []const u8) void {
        e.buf.clearRetainingCapacity();
        e.buf.appendSlice(gpa, t) catch {};
        e.cur = t.len;
        e.sel = t.len;
    }
    pub fn all(e: *Edit) void {
        e.sel = 0;
        e.cur = e.buf.items.len;
    }
    pub fn range(e: *const Edit) [2]usize {
        return .{ @min(e.cur, e.sel), @max(e.cur, e.sel) };
    }
    pub fn insert(e: *Edit, t: []const u8) void {
        const r = e.range();
        e.buf.replaceRange(gpa, r[0], r[1] - r[0], t) catch return;
        e.cur = r[0] + t.len;
        e.sel = e.cur;
    }
    fn step(e: *const Edit, from: usize, right: bool, word: bool) usize {
        var i = from;
        const b = e.buf.items;
        while (true) {
            if (right) {
                if (i >= b.len) return b.len;
                i += 1;
                while (i < b.len and b[i] & 0xc0 == 0x80) i += 1;
                if (!word or i >= b.len or (!std.ascii.isAlphanumeric(b[i]) and std.ascii.isAlphanumeric(b[i - 1]))) return i;
            } else {
                if (i == 0) return 0;
                i -= 1;
                while (i > 0 and b[i] & 0xc0 == 0x80) i -= 1;
                if (!word or i == 0 or (std.ascii.isAlphanumeric(b[i]) and !std.ascii.isAlphanumeric(b[i - 1]))) return i;
            }
        }
    }
    /// Returns true when the key was used.
    pub fn key(e: *Edit, k: u32, shift: bool, ctrl: bool) bool {
        const r = e.range();
        switch (k) {
            K.left, K.right => {
                const right = k == K.right;
                e.cur = if (!shift and r[0] != r[1] and !ctrl) r[@intFromBool(right)] else e.step(e.cur, right, ctrl);
            },
            K.home => e.cur = 0,
            K.end => e.cur = e.buf.items.len,
            K.backspace, K.delete => {
                if (r[0] == r[1]) e.sel = e.step(e.cur, k == K.delete, ctrl);
                e.insert("");
                return true;
            },
            'a' => if (ctrl) {
                e.all();
                return true;
            } else return false,
            else => return false,
        }
        if (!shift) e.sel = e.cur;
        return true;
    }
};

pub const K = struct {
    pub const backspace = 0xff08;
    pub const tab = 0xff09;
    pub const back_tab = 0xfe20;
    pub const enter = 0xff0d;
    pub const kp_enter = 0xff8d;
    pub const esc = 0xff1b;
    pub const home = 0xff50;
    pub const left = 0xff51;
    pub const up = 0xff52;
    pub const right = 0xff53;
    pub const down = 0xff54;
    pub const page_up = 0xff55;
    pub const page_down = 0xff56;
    pub const end = 0xff57;
    pub const menu = 0xff67;
    pub const f1 = 0xffbe;
    pub const delete = 0xffff;
};
