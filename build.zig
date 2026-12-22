const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = if (builtin.os.tag == .windows) .{ .abi = .gnu } else .{},
    });
    const optimize = b.standardOptimizeOption(.{});
    // For a macOS target with a version (the releases: `aarch64-macos.13.0`) Zig does not look for
    // the SDK by itself. Pass `-Dmacos-sdk="$(xcrun --show-sdk-path)"`.
    const macos_sdk = b.option([]const u8, "macos-sdk", "Path of the macOS SDK, for a target with a macOS version");
    const attach_console = b.option(bool, "console", "Keep console window attached on Windows (for debug logging)") orelse (optimize == .debug);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // 1. Ghostty VT engine (libghostty-vt 1.0.2)
    if (b.lazyDependency("ghostty", .{
        .target = target,
        .optimize = optimize,
    })) |ghostty_dep| {
        exe_mod.addImport("ghostty-vt", ghostty_dep.module("ghostty-vt"));
    }

    // 2. SDL3 (Metal on macOS M2, Direct3D12/11/Vulkan on Windows)
    const sdl_package = if (macos_sdk) |sdk| sdl: {
        const include: std.Build.LazyPath = .{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/include" }) };
        const frameworks: std.Build.LazyPath = .{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) };
        const libs: std.Build.LazyPath = .{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) };
        exe_mod.addSystemIncludePath(include);
        exe_mod.addSystemFrameworkPath(frameworks);
        exe_mod.addLibraryPath(libs);
        break :sdl b.lazyDependency("sdl", .{
            .target = target,
            .optimize = optimize,
            .system_include_path = include,
            .system_framework_path = frameworks,
            .library_path = libs,
        });
    } else b.lazyDependency("sdl", .{
        .target = target,
        .optimize = optimize,
    });
    if (sdl_package) |sdl_dep| {
        const sdl_lib = sdl_dep.artifact("SDL3");
        exe_mod.linkLibrary(sdl_lib);

        const sdl_tc = b.addTranslateC(.{
            .root_source_file = b.path("src/c_sdl.h"),
            .target = target,
            .optimize = optimize,
        });
        sdl_tc.addIncludePath(sdl_lib.getEmittedIncludeTree());
        exe_mod.addImport("sdl", sdl_tc.createModule());
    }

    // 3. FreeType (sharp cross-platform glyph rasterization)
    if (b.lazyDependency("freetype", .{
        .target = target,
        .optimize = optimize,
    })) |ft_dep| {
        const ft_lib = ft_dep.artifact("freetype");
        exe_mod.linkLibrary(ft_lib);

        const ft_tc = b.addTranslateC(.{
            .root_source_file = b.path("src/c_ft.h"),
            .target = target,
            .optimize = optimize,
        });
        ft_tc.addIncludePath(ft_lib.getEmittedIncludeTree());
        exe_mod.addImport("freetype", ft_tc.createModule());
    }

    // 4. Embedded JetBrains Mono + Nerd Fonts Symbols
    if (b.lazyDependency("jetbrains_mono", .{})) |jb_dep| {
        exe_mod.addAnonymousImport("font_mono_regular", .{
            .root_source_file = jb_dep.path("fonts/ttf/JetBrainsMono-Regular.ttf"),
        });
        exe_mod.addAnonymousImport("font_mono_bold", .{
            .root_source_file = jb_dep.path("fonts/ttf/JetBrainsMono-Bold.ttf"),
        });
    }
    if (b.lazyDependency("nerd_symbols", .{})) |ns_dep| {
        exe_mod.addAnonymousImport("font_nerd_symbols", .{
            .root_source_file = ns_dep.path("SymbolsNerdFontMono-Regular.ttf"),
        });
    }

    // The version this binary reports and compares with the latest release. The release
    // workflow passes the tag; a local build is "dev" and never looks for updates.
    const version = b.option([]const u8, "version", "Version of this build, e.g. 0.4.9") orelse "dev";
    const build_info = b.addOptions();
    build_info.addOption([]const u8, "version", version);
    exe_mod.addOptions("zarp_build", build_info);

    // 5. Embedded shell integration scripts & flat minimalist app icon
    exe_mod.addAnonymousImport("zarp_ps1", .{
        .root_source_file = b.path("shell-integration/zarp.ps1"),
    });
    exe_mod.addAnonymousImport("zarp_zsh", .{
        .root_source_file = b.path("shell-integration/zarp.zsh"),
    });
    exe_mod.addAnonymousImport("app_icon_png", .{
        .root_source_file = b.path("assets/zarp.png"),
    });
    exe_mod.addAnonymousImport("claude_icon_png", .{
        .root_source_file = b.path("assets/claude.png"),
    });

    if (target.result.os.tag == .windows) {
        exe_mod.linkSystemLibrary("kernel32", .{});
        exe_mod.linkSystemLibrary("user32", .{});
        exe_mod.linkSystemLibrary("shell32", .{});
        exe_mod.addWin32ResourceFile(.{ .file = b.path("assets/zarp.rc") });
    } else if (target.result.os.tag == .linux) {
        exe_mod.linkSystemLibrary("util", .{});
    } else if (target.result.os.tag == .macos) {
        // Color emoji (src/color_emoji.zig)
        exe_mod.linkFramework("CoreText", .{});
        exe_mod.linkFramework("CoreGraphics", .{});
        exe_mod.linkFramework("CoreFoundation", .{});
    }

    const exe = b.addExecutable(.{
        .name = "zarp",
        .root_module = exe_mod,
    });

    if (target.result.os.tag == .windows and !attach_console) {
        exe.subsystem = .windows;
    }

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Build and launch Zarp terminal");
    run_step.dependOn(&run_cmd.step);

    // Unit tests for non-GUI modules (git_info, config, VT selection, OSC 52, etc.)
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    if (b.lazyDependency("ghostty", .{
        .target = target,
        .optimize = optimize,
    })) |ghostty_dep| {
        test_mod.addImport("ghostty-vt", ghostty_dep.module("ghostty-vt"));
    }
    const unit_tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
