const std = @import("std");

pub const version = "0.2.1";

pub fn build(b: *std.Build) void {
    // Fully static (musl) and baseline x86-64, so one file runs on any distro.
    const target = b.standardTargetOptions(.{ .default_target = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl } });
    const optimize = b.standardOptimizeOption(.{});
    const opts = b.addOptions();
    opts.addOption([]const u8, "version", version);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = b.option(bool, "strip", "Leave out debug symbols") orelse (optimize != .Debug),
        .link_libc = true,
    });
    mod.addOptions("options", opts);
    mod.addAnonymousImport("portal", .{ .root_source_file = b.path("pkg/den-penthouse.portal") });
    mod.addCSourceFile(.{ .file = b.path("vendor/stb.c"), .flags = &.{ "-O2", "-fno-sanitize=undefined" } });
    const exe = b.addExecutable(.{ .name = "penthouse", .root_module = mod });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (b.args) |a| run.addArgs(a);
    b.step("run", "Run Den Penthouse").dependOn(&run.step);

    const tmod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    tmod.addCSourceFile(.{ .file = b.path("vendor/stb.c"), .flags = &.{ "-O2", "-fno-sanitize=undefined" } });
    tmod.addAnonymousImport("portal", .{ .root_source_file = b.path("pkg/den-penthouse.portal") });
    const tests = b.addTest(.{ .root_module = tmod });
    b.step("test", "Run the file operation tests").dependOn(&b.addRunArtifact(tests).step);
}
