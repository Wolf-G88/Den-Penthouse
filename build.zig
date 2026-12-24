const std = @import("std");

pub const version = "0.2.7";
pub const editor_version = "0.1.2";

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

    // The text editor shares the window, drawing and font code.
    const eopts = b.addOptions();
    eopts.addOption([]const u8, "version", editor_version);
    const emod = b.createModule(.{
        .root_source_file = b.path("src/editor.zig"),
        .target = target,
        .optimize = optimize,
        .strip = mod.strip,
        .link_libc = true,
    });
    emod.addOptions("options", eopts);
    emod.addCSourceFile(.{ .file = b.path("vendor/stb.c"), .flags = &.{ "-O2", "-fno-sanitize=undefined" } });
    const editor = b.addExecutable(.{ .name = "den-text-editor", .root_module = emod });
    b.installArtifact(editor);
    const run_editor = b.addRunArtifact(editor);
    if (b.args) |a| run_editor.addArgs(a);
    b.step("run-editor", "Run Den Text Editor").dependOn(&run_editor.step);

    const tmod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    tmod.addCSourceFile(.{ .file = b.path("vendor/stb.c"), .flags = &.{ "-O2", "-fno-sanitize=undefined" } });
    tmod.addAnonymousImport("portal", .{ .root_source_file = b.path("pkg/den-penthouse.portal") });
    const tests = b.addTest(.{ .root_module = tmod });
    const test_step = b.step("test", "Run the tests of both programs");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    const etmod = b.createModule(.{
        .root_source_file = b.path("src/editor_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    etmod.addCSourceFile(.{ .file = b.path("vendor/stb.c"), .flags = &.{ "-O2", "-fno-sanitize=undefined" } });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = etmod })).step);
}
