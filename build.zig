const std = @import("std");

/// Use from another project:
///
///     const darwin = b.dependency("darwin_zig", .{
///         .target = target,
///         .optimize = optimize,
///         .frameworks = @as([]const []const u8, &.{ "Foundation", "AppKit" }),
///     });
///     exe.root_module.addImport("darwin", darwin.module("darwin"));
///
/// The bindings are generated at build time from the SDK installed on the
/// machine (found with `xcrun`), so nothing from the SDK is redistributed.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const frameworks = b.option([]const []const u8, "frameworks", "Frameworks to generate bindings for (default: Foundation, AppKit)") orelse
        &[_][]const u8{ "Foundation", "AppKit" };
    const sdk = b.option([]const u8, "sdk", "Path to the Apple SDK (default: xcrun --show-sdk-path)");
    const libclang = b.option([]const u8, "libclang", "Path to libclang.dylib (default: from the Xcode toolchain)");
    const clang_target = b.option([]const u8, "clang-target", "Target triple used to parse the headers (default: arm64-apple-macos14.0)");

    // The generator runs on the build machine.
    const generator = b.addExecutable(.{
        .name = "darwin-zig-generator",
        .root_module = b.createModule(.{
            .root_source_file = b.path("generator/main.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .link_libc = true,
        }),
    });
    b.installArtifact(generator);

    // Runtime support module used by the generated code.
    const objc = b.addModule("objc", .{
        .root_source_file = b.path("src/objc.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const opts: GenOptions = .{ .sdk = sdk, .libclang = libclang, .clang_target = clang_target };

    // The generated bindings.
    const bindings = addBindings(b, generator, opts, frameworks);
    const darwin = b.addModule("darwin", .{
        .root_source_file = bindings.path(b, "darwin.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "objc", .module = objc }},
    });
    for (frameworks) |f| darwin.linkFramework(f, .{});

    // `zig build gen` just writes the bindings into zig-out/darwin for reading.
    const install_gen = b.addInstallDirectory(.{
        .source_dir = bindings,
        .install_dir = .prefix,
        .install_subdir = "darwin",
    });
    b.step("gen", "Generate the bindings into zig-out/darwin").dependOn(&install_gen.step);

    // The examples use their own bindings so they don't depend on `-Dframeworks`.
    // They are only generated when an example step runs.
    const example_frameworks: []const []const u8 = &.{ "Foundation", "AppKit", "Metal" };
    const example_darwin = b.createModule(.{
        .root_source_file = addBindings(b, generator, opts, example_frameworks).path(b, "darwin.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "objc", .module = objc }},
    });
    for (example_frameworks) |f| example_darwin.linkFramework(f, .{});

    const examples = [_]struct { name: []const u8, step: []const u8, desc: []const u8 }{
        .{ .name = "window", .step = "run-window", .desc = "Run the AppKit window example" },
        .{ .name = "metal_compute", .step = "run-metal", .desc = "Run the Metal compute example" },
    };
    for (examples) |e| {
        const exe = b.addExecutable(.{
            .name = e.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("examples/{s}.zig", .{e.name})),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "darwin", .module = example_darwin }},
            }),
        });
        b.step(e.step, e.desc).dependOn(&b.addRunArtifact(exe).step);
    }

    // Unit tests for the generator's naming rules.
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("generator/naming.zig"),
            .target = b.graph.host,
        }),
    });
    b.step("test", "Run generator unit tests").dependOn(&b.addRunArtifact(tests).step);
}

const GenOptions = struct {
    sdk: ?[]const u8,
    libclang: ?[]const u8,
    clang_target: ?[]const u8,
};

/// Runs the generator for `frameworks` and returns the output directory.
fn addBindings(b: *std.Build, generator: *std.Build.Step.Compile, opts: GenOptions, frameworks: []const []const u8) std.Build.LazyPath {
    const gen = b.addRunArtifact(generator);
    if (opts.sdk) |s| gen.addArgs(&.{ "--sdk", s });
    if (opts.libclang) |l| gen.addArgs(&.{ "--libclang", l });
    if (opts.clang_target) |t| gen.addArgs(&.{ "--target", t });
    gen.addArg("--overrides");
    gen.addDirectoryArg(b.path("overrides"));
    gen.addArg("--output");
    const out_dir = gen.addOutputDirectoryArg("darwin");
    gen.addArgs(frameworks);
    return out_dir;
}
