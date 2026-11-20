//! darwin-zig generator: parses Apple SDK headers with libclang and writes
//! idiomatic Zig bindings.
//!
//!   darwin-zig-generator [options] --output DIR Framework...
//!
//! Options:
//!   --sdk PATH                SDK root (default: `xcrun --sdk macosx --show-sdk-path`)
//!   --libclang PATH           libclang.dylib (default: next to `xcrun --find clang`)
//!   --target TRIPLE           clang target (default: arm64-apple-macos14.0)
//!   --platform NAME           availability platform for docs (default: macos)
//!   --clang-arg ARG           extra argument for clang (repeatable)
//!   --overrides DIR           hand-written corrections, one ZON file per framework
//!   --module-cache DIR        clang module cache (default: clang's own)
//!   --no-api-notes            don't apply the SDK's API notes
//!   --output DIR              where to write the .zig files (required)

const std = @import("std");
const clang = @import("clang.zig");
const Generator = @import("Generator.zig");
const Overrides = @import("Overrides.zig");
const Collector = @import("Collector.zig");

fn usage() noreturn {
    std.debug.print(
        \\usage: darwin-zig-generator [--sdk PATH] [--libclang PATH] [--target TRIPLE]
        \\                            [--platform NAME] [--clang-arg ARG]... [--overrides DIR]
        \\                            [--module-cache DIR] [--no-api-notes] --output DIR Framework...
        \\
    , .{});
    std.process.exit(2);
}

fn run(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(gpa, io, .{ .argv = argv });
    switch (result.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("{s} failed: {s}\n", .{ argv[0], result.stderr });
            return error.CommandFailed;
        },
        else => return error.CommandFailed,
    }
    return std.mem.trim(u8, result.stdout, " \t\r\n");
}

fn defaultLibclang(gpa: std.mem.Allocator, io: std.Io) []const u8 {
    const fallback = "/Library/Developer/CommandLineTools/usr/lib/libclang.dylib";
    const clang_path = run(gpa, io, &.{ "xcrun", "--find", "clang" }) catch return fallback;
    // .../usr/bin/clang -> .../usr/lib/libclang.dylib
    const bin = std.fs.path.dirname(clang_path) orelse return fallback;
    const usr = std.fs.path.dirname(bin) orelse return fallback;
    return std.fs.path.join(gpa, &.{ usr, "lib", "libclang.dylib" }) catch fallback;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;

    const args = try init.minimal.args.toSlice(gpa);
    var sdk: ?[]const u8 = null;
    var libclang_path: ?[]const u8 = null;
    var target: []const u8 = "arm64-apple-macos14.0";
    var platform: []const u8 = "macos";
    var output: ?[]const u8 = null;
    var overrides_dir: ?[]const u8 = null;
    var module_cache: ?[]const u8 = null;
    var api_notes = true;
    var extra: std.ArrayList([]const u8) = .empty;
    var frameworks: std.ArrayList([]const u8) = .empty;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const needs_value = std.mem.eql(u8, a, "--sdk") or std.mem.eql(u8, a, "--libclang") or
            std.mem.eql(u8, a, "--target") or std.mem.eql(u8, a, "--platform") or
            std.mem.eql(u8, a, "--clang-arg") or std.mem.eql(u8, a, "--output") or
            std.mem.eql(u8, a, "--overrides") or std.mem.eql(u8, a, "--module-cache");
        if (needs_value) {
            i += 1;
            if (i >= args.len) usage();
            const v = args[i];
            if (std.mem.eql(u8, a, "--sdk")) sdk = v;
            if (std.mem.eql(u8, a, "--libclang")) libclang_path = v;
            if (std.mem.eql(u8, a, "--target")) target = v;
            if (std.mem.eql(u8, a, "--platform")) platform = v;
            if (std.mem.eql(u8, a, "--clang-arg")) try extra.append(gpa, v);
            if (std.mem.eql(u8, a, "--output")) output = v;
            if (std.mem.eql(u8, a, "--overrides")) overrides_dir = v;
            if (std.mem.eql(u8, a, "--module-cache")) module_cache = v;
        } else if (std.mem.eql(u8, a, "--no-api-notes")) {
            api_notes = false;
        } else if (std.mem.startsWith(u8, a, "-")) {
            usage();
        } else {
            try frameworks.append(gpa, a);
        }
    }
    const out_dir = output orelse usage();
    if (frameworks.items.len == 0) usage();

    const sdk_path = sdk orelse try run(gpa, io, &.{ "xcrun", "--sdk", "macosx", "--show-sdk-path" });
    const lib_path = libclang_path orelse defaultLibclang(gpa, io);

    const lib = clang.Lib.load(lib_path) catch |err| {
        std.debug.print("could not load libclang from {s}: {s}\nPass --libclang /path/to/libclang.dylib\n", .{ lib_path, @errorName(err) });
        return err;
    };

    const overrides: Overrides = if (overrides_dir) |dir| try Overrides.load(gpa, io, dir) else .{};

    // One translation unit that imports every requested framework.
    var umbrella: std.ArrayList(u8) = .empty;
    for (frameworks.items) |f| {
        if (overrides.headers.get(f)) |headers| {
            for (headers) |h| try umbrella.appendSlice(gpa, try std.fmt.allocPrint(gpa, "#import <{s}>\n", .{h}));
        } else {
            try umbrella.appendSlice(gpa, try std.fmt.allocPrint(gpa, "#import <{s}/{s}.h>\n", .{ f, f }));
        }
    }

    var clang_args: std.ArrayList([*:0]const u8) = .empty;
    const base_args = [_][]const u8{ "-x", "objective-c", "-target", target, "-fobjc-arc", "-Wno-everything" };
    for (base_args) |a| try clang_args.append(gpa, (try gpa.dupeSentinel(u8, a, 0)).ptr);
    if (api_notes) {
        // API notes are Apple's YAML corrections next to the headers (nullability,
        // error domains, ...). Clang only applies them when importing modules.
        try clang_args.appendSlice(gpa, &.{ "-fmodules", "-fapinotes-modules" });
        if (module_cache) |dir| try clang_args.append(gpa, (try std.fmt.allocPrintSentinel(gpa, "-fmodules-cache-path={s}", .{dir}, 0)).ptr);
    }
    if (sdk_path.len > 0) {
        try clang_args.append(gpa, "-isysroot");
        try clang_args.append(gpa, (try gpa.dupeSentinel(u8, sdk_path, 0)).ptr);
    }
    for (extra.items) |a| try clang_args.append(gpa, (try gpa.dupeSentinel(u8, a, 0)).ptr);

    var unsaved = [_]clang.UnsavedFile{.{
        .filename = Generator.umbrella_file_name,
        .contents = umbrella.items.ptr,
        .length = umbrella.items.len,
    }};

    const index = lib.createIndex(0, 0);
    var tu: clang.TranslationUnit = null;
    const options = clang.parse_skip_function_bodies | clang.parse_include_attributed_types | clang.parse_visit_implicit_attributes;
    const rc = lib.parseTranslationUnit2(
        index,
        Generator.umbrella_file_name,
        clang_args.items.ptr,
        @intCast(clang_args.items.len),
        &unsaved,
        unsaved.len,
        options,
        &tu,
    );
    if (rc != 0 or tu == null) {
        std.debug.print("libclang failed to parse the headers (error {d})\n", .{rc});
        return error.ParseFailed;
    }

    var errors: usize = 0;
    const ndiag = lib.getNumDiagnostics(tu);
    for (0..ndiag) |d| {
        const diag = lib.getDiagnostic(tu, @intCast(d));
        defer lib.disposeDiagnostic(diag);
        if (lib.getDiagnosticSeverity(diag) < 3) continue; // errors and fatals only
        errors += 1;
        if (errors <= 20) std.debug.print("clang: {s}\n", .{lib.str(gpa, lib.formatDiagnostic(diag, 0))});
    }
    if (errors > 0) std.debug.print("warning: {d} clang errors; output may be incomplete\n", .{errors});

    var collector = Collector.init(gpa, &lib, Generator.umbrella_file_name);
    var facts = collector.collect(lib.getTranslationUnitCursor(tu), .{
        .clang = lib.str(gpa, lib.getClangVersion()),
        .target = target,
        .api_notes = api_notes,
        .requested = frameworks.items,
    });
    try facts.index(gpa);

    var gen = Generator.init(gpa, &facts, &overrides, frameworks.items, platform);
    gen.collect();
    gen.run();
    try gen.writeOutput(io, out_dir);
}

test {
    _ = @import("naming.zig");
}
