//! Steps: `zig build` (library checks and the example), `run`, `test`, `test-leaks`, `docs`, `lint`.
//! Modules for others: `zound`, and `zound_sdl3` with `-Ddevice=sdl3`.

const std = @import("std");

/// Where sound goes besides `Null`. `sdl3` links the SDL3 installed on this machine (pkg-config `sdl3`).
pub const Device = enum { none, sdl3 };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const device = b.option(
        Device,
        "device",
        "Build the device module (default: sdl3 for this machine, none when cross-compiling)",
    ) orelse if (target.query.isNative()) Device.sdl3 else .none;

    const zound = b.addModule("zound", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        // stb_vorbis allocates with malloc.
        .link_libc = true,
    });
    const options = b.addOptions();
    // Named after the package: Zig refuses two packages whose options are the same file.
    options.addOption([]const u8, "zound_version", @import("build.zig.zon").version);
    zound.addOptions("build_options", options);
    zound.addIncludePath(b.dependency("stb", .{}).path(""));
    // It shifts bits out on purpose, which Zig's checks for C would stop.
    zound.addCSourceFile(.{ .file = b.path("src/c/vorbis.c"), .flags = &.{"-fno-sanitize=undefined"} });

    const library = b.addLibrary(.{ .name = "zound", .root_module = zound });
    const tests = b.addTest(.{ .root_module = zound });
    // Zig has no libc for Android: `--libc` names the one of its NDK, and that links only dynamically.
    if (target.result.abi.isAndroid()) tests.linkage = .dynamic;
    // So that cross-compiling checks all the code, also without a device.
    b.getInstallStep().dependOn(&tests.step);
    b.step("test", "Run the unit tests").dependOn(&b.addRunArtifact(tests).step);
    const docs = b.addInstallDirectory(.{ .source_dir = library.getEmittedDocs(), .install_dir = .prefix, .install_subdir = "docs" });
    b.step("docs", "Write the API documentation to zig-out/docs").dependOn(&docs.step);

    if (device == .sdl3) addSdl3(b, zound);
    // For developers of this package. Its users do not need zlinter.
    if (b.isRoot()) if (b.lazyDependency("zlinter", .{ .optimize = .ReleaseSafe })) |zlinter| {
        const lint = b.addRunArtifact(zlinter.artifact("zlinter"));
        lint.addPassthruArgs();
        b.step("lint", "Check the code against PROJECT_STANDARDS.md (-- --fix formats it)").dependOn(&lint.step);

        const leaks = b.addTest(.{ .root_module = zound, .test_runner = .{ .path = zlinter.namedLazyPath("leak_runner"), .mode = .simple } });
        b.step("test-leaks", "Run the tests with each allocation failing in turn").dependOn(&b.addRunArtifact(leaks).step);
    };
}

/// Sound through SDL3, for apps that link it already, and the example that plays with it.
fn addSdl3(b: *std.Build, zound: *std.Build.Module) void {
    const target = zound.resolved_target.?;
    const optimize = zound.optimize.?;
    const sdl = b.addTranslateC(.{ .root_source_file = b.path("src/device/sdl.h"), .target = target, .optimize = optimize });
    // For the web, Emscripten brings SDL3 when it links the page, and who does that replaces the import `sdl`.
    const is_web = target.result.os.tag == .emscripten;
    if (!is_web) sdl.linkSystemLibrary("sdl3", .{});
    const zound_sdl3 = b.addModule("zound_sdl3", .{
        .root_source_file = b.path("src/device/Sdl3.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "zound", .module = zound }, .{ .name = "sdl", .module = sdl.createModule() } },
    });
    if (is_web) return;
    zound_sdl3.linkSystemLibrary("sdl3", .{});

    const example = b.addExecutable(.{ .name = "spatial", .root_module = b.createModule(.{
        .root_source_file = b.path("examples/spatial.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "zound", .module = zound }, .{ .name = "zound_sdl3", .module = zound_sdl3 } },
    }) });
    b.installArtifact(example);
    b.step("run", "Play examples/spatial.zig").dependOn(&b.addRunArtifact(example).step);
}
