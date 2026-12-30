const std = @import("std");

pub fn build(b: *std.Build) void {
    // Appliance binaries must run on any x86_64 CPU (a build host may have
    // AVX-512 while the real target does not -> SIGILL).
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_model = .baseline },
    });
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });

    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/cimport.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    tc.addIncludePath(b.path("src"));
    tc.addSystemIncludePath(.{ .cwd_relative = "/usr/include/glib-2.0" });
    tc.addSystemIncludePath(.{ .cwd_relative = "/usr/include/gio-unix-2.0" });
    tc.addSystemIncludePath(.{ .cwd_relative = "/usr/lib/x86_64-linux-gnu/glib-2.0/include" });
    tc.addSystemIncludePath(.{ .cwd_relative = "/usr/include/libdrm" });
    const c_mod = tc.createModule();
    c_mod.addIncludePath(b.path("src"));
    c_mod.addSystemIncludePath(.{ .cwd_relative = "/usr/include/libdrm" });

    const targets = [_]struct { name: []const u8, root: []const u8 }{
        .{ .name = "zvmm", .root = "src/main.zig" },
        .{ .name = "zvmm-vmm", .root = "src/vmm.zig" },
    };

    for (targets) |t| {
        const mod = b.createModule(.{
            .root_source_file = b.path(t.root),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        mod.addImport("c", c_mod);
        mod.addIncludePath(b.path("src"));
        mod.addIncludePath(.{ .cwd_relative = "/usr/include/libdrm" });
        mod.addSystemIncludePath(.{ .cwd_relative = "/usr/include/freetype2" });
        mod.addCSourceFile(.{
            .file = b.path("src/dbus_shim.c"),
            .flags = &.{ "-std=gnu11", "-O2", "-Wall", "-Wextra", "-Wno-unused-parameter" },
        });
        mod.addCSourceFile(.{
            .file = b.path("src/gpu_shim.c"),
            .flags = &.{ "-std=gnu11", "-O2", "-Wall", "-Wextra", "-Wno-unused-parameter" },
        });
        mod.linkSystemLibrary("gio-2.0", .{});
        mod.linkSystemLibrary("glib-2.0", .{});
        mod.linkSystemLibrary("drm", .{});
        mod.linkSystemLibrary("EGL", .{});
        mod.linkSystemLibrary("GLESv2", .{});
        mod.linkSystemLibrary("gbm", .{});
        mod.linkSystemLibrary("freetype", .{});
        mod.linkSystemLibrary("pthread", .{});
        const exe = b.addExecutable(.{ .name = t.name, .root_module = mod });
        b.installArtifact(exe);
    }

    // Guest tool: self-contained static musl binary usable both in the Alpine
    // admin VM (--port /dev/virtio-ports/zvmmctl) and on the host (--run-dir).
    const ctl_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
        .abi = .musl,
    });
    const ctl_mod = b.createModule(.{
        .root_source_file = b.path("src/ctl.zig"),
        .target = ctl_target,
        .optimize = optimize,
        .link_libc = true,
    });
    const ctl_exe = b.addExecutable(.{
        .name = "zvmmctl",
        .root_module = ctl_mod,
        .linkage = .static,
    });
    b.installArtifact(ctl_exe);

    const dbg_mod = b.createModule(.{
        .root_source_file = b.path("src/debugd.zig"),
        .target = ctl_target,
        .optimize = optimize,
        .link_libc = true,
    });
    const dbg_exe = b.addExecutable(.{
        .name = "zvmm-debugd",
        .root_module = dbg_mod,
        .linkage = .static,
    });
    b.installArtifact(dbg_exe);

    const plg_mod = b.createModule(.{
        .root_source_file = b.path("src/plugind.zig"),
        .target = ctl_target,
        .optimize = optimize,
        .link_libc = true,
    });
    const plg_exe = b.addExecutable(.{
        .name = "zvmm-plugind",
        .root_module = plg_mod,
        .linkage = .static,
    });
    b.installArtifact(plg_exe);

    const boot_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .uefi,
    });
    const boot_mod = b.createModule(.{
        .root_source_file = b.path("src/bootmgr.zig"),
        .target = boot_target,
        .optimize = .ReleaseSmall,
    });
    const boot_exe = b.addExecutable(.{
        .name = "zvmm-bootmgr",
        .root_module = boot_mod,
    });
    b.installArtifact(boot_exe);
}
