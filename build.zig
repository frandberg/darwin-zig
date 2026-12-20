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
/// machine (found with `xcrun`), so nothing from the SDK is redistributed:
/// apple-api-registry's extractor writes the facts about the frameworks'
/// API, and the generator turns them into Zig.
///
/// A consumer that carries the two tools prebuilt — built with `-Dtool-target` for
/// where they will run — passes them as `.extractor` and `.generator`, and nothing
/// is compiled for the bindings. The SDK's settings are inputs of both configuring
/// and extracting, so an SDK updated in place generates again.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const frameworks = b.option([]const []const u8, "frameworks", "Frameworks to generate bindings for (default: Foundation, AppKit)") orelse
        &[_][]const u8{ "Foundation", "AppKit" };
    const sdk = b.option([]const u8, "sdk", "Path to the Apple SDK (default: xcrun --show-sdk-path)");
    const libclang = b.option([]const u8, "libclang", "Path to libclang.dylib (default: from the Xcode toolchain)");
    const clang_target = b.option([]const u8, "clang-target", "Target triple used to parse the headers (default: arm64-apple-macos14.0)");
    const given_extractor = b.option(std.Build.LazyPath, "extractor", "A prebuilt apple-api to run, rather than building one");
    const given_generator = b.option(std.Build.LazyPath, "generator", "A prebuilt darwin-zig-generator to run, rather than building one");
    const tool_target_query = b.option([]const u8, "tool-target", "Target the two tools are built for (default: the build machine)");

    // Both tools run on the build machine, unless they are built to be carried elsewhere.
    const tool_target = if (tool_target_query) |query| b.resolveTargetQuery(std.Target.Query.parse(.{ .arch_os_abi = query }) catch |err|
        std.debug.panic("tool-target '{s}' is no target: {t}", .{ query, err })) else b.graph.host;
    const registry = b.dependency("apple_api_registry", .{ .target = tool_target, .optimize = .ReleaseSafe });
    const extractor = registry.artifact("apple-api");
    b.installArtifact(extractor);
    b.installDirectory(.{ .source_dir = registry.path("semantics"), .install_dir = .prefix, .install_subdir = "share/apple-api/semantics" });
    const generator = b.addExecutable(.{
        .name = "darwin-zig-generator",
        .root_module = b.createModule(.{
            .root_source_file = b.path("generator/main.zig"),
            .target = tool_target,
            .optimize = .ReleaseSafe,
            .imports = &.{
                .{ .name = "facts", .module = registry.module("facts") },
                .{ .name = "semantics", .module = registry.module("semantics") },
            },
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

    const sdk_root = findSdk(b, sdk);
    const opts: GenOptions = .{
        .extractor = given_extractor orelse extractor.getEmittedBin(),
        .generator = given_generator orelse generator.getEmittedBin(),
        .semantics = registry.path("semantics"),
        .registry = registry.builder,
        .sdk = sdk,
        .sdk_root = sdk_root,
        .libclang = libclang,
        .clang_target = clang_target,
    };

    // The generated bindings.
    const bindings = addBindings(b, opts, frameworks);
    const darwin = b.addModule("darwin", .{
        .root_source_file = bindings.path(b, "darwin.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "objc", .module = objc }},
    });
    linkFrameworks(b, darwin, frameworks, sdk_root);

    // `zig build gen` just writes the bindings into zig-out/darwin for reading.
    const install_gen = b.addInstallDirectory(.{
        .source_dir = bindings,
        .install_dir = .prefix,
        .install_subdir = "darwin",
    });
    b.step("gen", "Generate the bindings into zig-out/darwin").dependOn(&install_gen.step);

    // The examples use their own bindings so they don't depend on `-Dframeworks`.
    // They are only generated when an example step runs.
    // CoreAudioTypes is headers alone: the runtime test links the others beside it.
    const example_frameworks: []const []const u8 = &.{ "Foundation", "AppKit", "Metal", "CoreAudioTypes" };
    const example_darwin = b.createModule(.{
        .root_source_file = addBindings(b, opts, example_frameworks).path(b, "darwin.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "objc", .module = objc }},
    });
    linkFrameworks(b, example_darwin, example_frameworks, sdk_root);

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

    // Calls real APIs through slice parameters (needs the SDK and, for one
    // test, a Metal device).
    const runtime_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/runtime_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "darwin", .module = example_darwin }},
        }),
    });
    b.step("test-runtime", "Call Foundation and Metal through the generated bindings").dependOn(&b.addRunArtifact(runtime_tests).step);

    // Unit tests for the generator's naming rules.
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("generator/naming.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "facts", .module = registry.module("facts") }},
        }),
    });
    const test_step = b.step("test", "Run the generator tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // Generator tests that need no SDK: the registry's fixture facts and
    // semantics must give the committed bindings in test/expected/fixture,
    // and those must compile.
    const fixture_gen = b.addRunArtifact(generator);
    fixture_gen.addArg("--facts");
    fixture_gen.addFileArg(registry.path("test/expected/Fixture.facts.json"));
    fixture_gen.addArg("--semantics");
    fixture_gen.addDirectoryArg(registry.path("test/semantics/good"));
    addJsonInputs(registry.builder, fixture_gen, "test/semantics/good");
    fixture_gen.addArg("--output");
    const fixture_out = fixture_gen.addOutputDirectoryArg("darwin");
    const update = b.addUpdateSourceFiles();
    for ([_][]const u8{ "darwin.zig", "fixture.zig" }) |f| {
        const expected = b.fmt("test/expected/fixture/{s}", .{f});
        const diff = b.addSystemCommand(&.{ "diff", "-u" });
        diff.addFileArg(b.path(expected));
        diff.addFileArg(fixture_out.path(b, f));
        test_step.dependOn(&diff.step);
        update.addCopyFileToSource(fixture_out.path(b, f), expected);
    }
    b.step("update-fixtures", "Regenerate test/expected from the registry's fixture facts").dependOn(&update.step);
    const typecheck = b.addSystemCommand(&.{ b.graph.zig_exe, "test", "-fno-emit-bin", "--dep", "darwin" });
    typecheck.addPrefixedFileArg("-Mroot=", b.path("tools/check_all.zig"));
    typecheck.addArgs(&.{ "--dep", "objc" });
    typecheck.addPrefixedFileArg("-Mdarwin=", fixture_out.path(b, "darwin.zig"));
    typecheck.addPrefixedFileArg("-Mobjc=", b.path("src/objc.zig"));
    typecheck.addArg("-lc");
    test_step.dependOn(&typecheck.step);
}

const GenOptions = struct {
    extractor: std.Build.LazyPath,
    generator: std.Build.LazyPath,
    /// apple-api-registry's semantics.
    semantics: std.Build.LazyPath,
    registry: *std.Build,
    sdk: ?[]const u8,
    /// The SDK the extractor reads, as `findSdk` found it.
    sdk_root: ?[]const u8,
    libclang: ?[]const u8,
    clang_target: ?[]const u8,
};

/// The SDK at `sdk`, or `xcrun --show-sdk-path`'s, `null` without one. Its `SDKSettings.json` — which
/// names its version — is an input of configuring, so an SDK updated in place configures again.
fn findSdk(b: *std.Build, sdk: ?[]const u8) ?[]const u8 {
    const root = sdk orelse switch (b.runFallible(&.{ "xcrun", "--show-sdk-path" }, .{ .stderr_behavior = .ignore })) {
        .success => |stdout| std.mem.trim(u8, stdout, " \t\r\n"),
        else => return null,
    };
    b.dependOnFileContents(.{ .cwd_relative = b.pathJoin(&.{ root, "SDKSettings.json" }) });
    return root;
}

/// Links `module` with each of `frameworks` but those of headers alone, found in the SDK at `sdk`
/// (or `xcrun --show-sdk-path`'s): a framework whose directory holds no binary — CoreAudioTypes,
/// whose types and constants other frameworks' APIs are written in — has bindings and nothing to
/// link, and the linker refuses a framework it cannot find. A framework the SDK does not hold at
/// all is linked, so the linker names it; without an SDK to look in, every framework is.
fn linkFrameworks(b: *std.Build, module: *std.Build.Module, frameworks: []const []const u8, root: ?[]const u8) void {
    const io = b.graph.io;
    for (frameworks) |f| {
        if (root) |path| {
            const directory = b.fmt("{s}/System/Library/Frameworks/{s}.framework", .{ path, f });
            const binary = b.fmt("{s}/{s}.tbd", .{ directory, f });
            const held = if (std.Io.Dir.accessAbsolute(io, directory, .{})) |_| true else |_| false;
            const has_binary = if (std.Io.Dir.accessAbsolute(io, binary, .{})) |_| true else |_| false;
            if (held and !has_binary) continue;
        }
        module.linkFramework(f, .{});
    }
}

/// Extracts the facts for `frameworks`, generates their bindings and returns
/// the output directory.
fn addBindings(b: *std.Build, opts: GenOptions, frameworks: []const []const u8) std.Build.LazyPath {
    const extract = std.Build.Step.Run.create(b, "run apple-api (facts.json)");
    extract.addFileArg(opts.extractor);
    extract.addArg("extract");
    // The SDK the headers come from, by its settings, which name its version: an updated SDK
    // extracts again.
    if (opts.sdk_root) |root| extract.addFileInput(.{ .cwd_relative = b.pathJoin(&.{ root, "SDKSettings.json" }) });
    if (opts.sdk) |s| extract.addArgs(&.{ "--sdk", s });
    if (opts.libclang) |l| extract.addArgs(&.{ "--libclang", l });
    if (opts.clang_target) |t| extract.addArgs(&.{ "--target", t });
    extract.addArg("--semantics");
    extract.addDirectoryArg(opts.semantics);
    addJsonInputs(opts.registry, extract, "semantics");
    extract.addArg("--output");
    const facts = extract.addOutputFileArg("facts.json");
    extract.addArgs(frameworks);

    const gen = std.Build.Step.Run.create(b, "run darwin-zig-generator");
    gen.addFileArg(opts.generator);
    gen.addArg("--facts");
    gen.addFileArg(facts);
    gen.addArg("--semantics");
    gen.addDirectoryArg(opts.semantics);
    addJsonInputs(opts.registry, gen, "semantics");
    gen.addArg("--output");
    return gen.addOutputDirectoryArg("darwin");
}

/// A directory argument doesn't make a step depend on the files in it, so
/// a changed semantics file wouldn't regenerate the bindings: add every
/// `*.json` in `dir` (of package `pkg`) as an input.
fn addJsonInputs(pkg: *std.Build, run: *std.Build.Step.Run, dir: []const u8) void {
    const io = pkg.graph.io;
    var d = pkg.root.openDir(io, dir, .{ .iterate = true }) catch |err|
        std.debug.panic("unable to open {s}: {t}", .{ dir, err });
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch |err| std.debug.panic("unable to read {s}: {t}", .{ dir, err })) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        run.addFileInput(pkg.path(pkg.fmt("{s}/{s}", .{ dir, entry.name })));
    }
}
