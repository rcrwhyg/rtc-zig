const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const is_mobile = target.result.abi.isAndroid() or switch (target.result.os.tag) {
        .ios, .tvos, .watchos, .visionos, .maccatalyst => true,
        else => false,
    };
    const link_system_c = !is_mobile;

    // Media Foundation bindings. Zig 0.17 removed `@cImport`, so the header is
    // translated into a module instead. Only the Windows target can translate
    // windows.h.
    const mf_c: ?*std.Build.Module = if (target.result.os.tag == .windows) blk: {
        const translate = b.addTranslateC(.{
            .root_source_file = b.path("src/video/platform/mf_c.h"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        break :blk translate.createModule();
    } else null;

    const lib_imports: []const std.Build.Module.Import = if (mf_c) |module|
        &.{.{ .name = "mf_c", .module = module }}
    else
        &.{};

    // Library module: everything under src/ except the CLI.
    const lib = b.addModule("rtc_zig", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .imports = lib_imports,
        // Desktop/server targets have historically linked the system C/C++
        // runtime. Mobile compile checks stay pure Zig because no SDK/libc is
        // provisioned in local or GitHub-hosted Linux runners.
        .link_libc = link_system_c,
        .link_libcpp = link_system_c,
    });
    if (target.result.os.tag == .windows) {
        lib.linkSystemLibrary("mfplat", .{});
        lib.linkSystemLibrary("mf", .{});
        lib.linkSystemLibrary("mfreadwrite", .{});
        lib.linkSystemLibrary("ole32", .{});

        // OpenH264 is loaded at run time, so this only compiles the C bridge.
        lib.addIncludePath(b.path("third_party/openh264/include"));
        lib.addCSourceFile(.{
            .file = b.path("src/codec/openh264_shim.c"),
            .flags = &.{"-std=c11"},
        });
        lib.addCSourceFile(.{
            .file = b.path("src/audio/platform/wasapi_shim.cpp"),
            .flags = &.{"-std=c++17"},
        });

        // Install the pinned x64 runtime next to the executable. The loader
        // still requires an explicit path and verifies its SHA-256 first.
        b.installFile("third_party/openh264/win64/openh264-4.dll", "bin/openh264-4.dll");
    }

    // Single CLI that dispatches to chapter lessons.
    const exe = b.addExecutable(.{
        .name = "rtc-zig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "rtc_zig", .module = lib },
            },
        }),
    });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run the rtc-zig CLI");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    // Unit tests: one binary for the library, one for the CLI's test blocks.
    const lib_tests = b.addTest(.{ .root_module = lib });
    const run_lib_tests = b.addRunArtifact(lib_tests);

    const exe_tests = b.addTest(.{ .root_module = exe.root_module });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_lib_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    // Cross-target compile gate. Emitting a test object analyzes the library
    // and its tests without requiring a target SDK or resolving platform libc
    // symbols. This is used for iOS/Android checks in CI.
    const compile_check_step = b.step("compile-check", "Compile library tests without linking");
    const compile_check_obj = b.addTest(.{
        .name = "rtc-zig-compile-check",
        .root_module = lib,
        .emit_object = true,
    });
    compile_check_step.dependOn(&compile_check_obj.step);

    // `zig build fmt` rewrites files; `zig build fmt-check` is CI-friendly.
    const fmt_step = b.step("fmt", "Format Zig sources");
    fmt_step.dependOn(&b.addFmt(.{
        .paths = &.{ b.path("src"), b.path("build.zig") },
    }).step);

    const fmt_check_step = b.step("fmt-check", "Check Zig formatting");
    fmt_check_step.dependOn(&b.addFmt(.{
        .paths = &.{ b.path("src"), b.path("build.zig") },
        .check = true,
    }).step);

    // Host verification: deterministic unit tests, formatting, and
    // platform-neutral CLI smoke checks. Cross-target builds are documented
    // separately because Zig cannot run foreign test binaries.
    const verify_step = b.step("verify", "Run tests, fmt-check, and CLI smoke checks");
    verify_step.dependOn(test_step);
    verify_step.dependOn(fmt_check_step);

    const list_cmd = b.addRunArtifact(exe);
    list_cmd.addArg("list");
    verify_step.dependOn(&list_cmd.step);

    const smoke_cmd = b.addRunArtifact(exe);
    smoke_cmd.addArgs(&.{ "run", "ch01/00_hello_world" });
    verify_step.dependOn(&smoke_cmd.step);

    const protocol_smoke_cmd = b.addRunArtifact(exe);
    protocol_smoke_cmd.addArgs(&.{ "run", "ch07/30_sctp_reconfig" });
    verify_step.dependOn(&protocol_smoke_cmd.step);

    const bitmap_smoke_cmd = b.addRunArtifact(exe);
    bitmap_smoke_cmd.addArgs(&.{ "run", "ch02/01_bitmap_viewer", "--no-preview" });
    verify_step.dependOn(&bitmap_smoke_cmd.step);

    const avi_smoke_cmd = b.addRunArtifact(exe);
    avi_smoke_cmd.addArgs(&.{ "run", "ch03/04_avi_player", "--keyframes" });
    verify_step.dependOn(&avi_smoke_cmd.step);

    if (target.result.os.tag == .windows) {
        const h264_smoke_cmd = b.addRunArtifact(exe);
        h264_smoke_cmd.addArgs(&.{ "run", "ch03/05_avi_decode", "--count", "1" });
        verify_step.dependOn(&h264_smoke_cmd.step);
    }
}
