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
//!   --dump-facts FILE         also write the extracted facts as JSON
//!   --from-facts FILE         generate from facts JSON instead of parsing headers
//!   --output DIR              where to write the .zig files (required)

const std = @import("std");
const clang = @import("clang.zig");
const Generator = @import("Generator.zig");
const Overrides = @import("Overrides.zig");
const Collector = @import("Collector.zig");
const Facts = @import("facts/Facts.zig");
const facts_json = @import("facts/json.zig");

fn usage() noreturn {
    std.debug.print(
        \\usage: darwin-zig-generator [--sdk PATH] [--libclang PATH] [--target TRIPLE]
        \\                            [--platform NAME] [--clang-arg ARG]... [--overrides DIR]
        \\                            [--module-cache DIR] [--no-api-notes] [--dump-facts FILE]
        \\                            --output DIR Framework...
        \\       darwin-zig-generator --from-facts FILE [--overrides DIR] [--platform NAME] --output DIR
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
    var dump_facts: ?[]const u8 = null;
    var from_facts: ?[]const u8 = null;
    var api_notes = true;
    var extra: std.ArrayList([]const u8) = .empty;
    var frameworks: std.ArrayList([]const u8) = .empty;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const needs_value = std.mem.eql(u8, a, "--sdk") or std.mem.eql(u8, a, "--libclang") or
            std.mem.eql(u8, a, "--target") or std.mem.eql(u8, a, "--platform") or
            std.mem.eql(u8, a, "--clang-arg") or std.mem.eql(u8, a, "--output") or
            std.mem.eql(u8, a, "--overrides") or std.mem.eql(u8, a, "--module-cache") or
            std.mem.eql(u8, a, "--dump-facts") or std.mem.eql(u8, a, "--from-facts");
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
            if (std.mem.eql(u8, a, "--dump-facts")) dump_facts = v;
            if (std.mem.eql(u8, a, "--from-facts")) from_facts = v;
        } else if (std.mem.eql(u8, a, "--no-api-notes")) {
            api_notes = false;
        } else if (std.mem.startsWith(u8, a, "-")) {
            usage();
        } else {
            try frameworks.append(gpa, a);
        }
    }
    const out_dir = output orelse usage();
    if (frameworks.items.len == 0 and from_facts == null) usage();
    const overrides: Overrides = if (overrides_dir) |dir| try Overrides.load(gpa, io, dir) else .{};

    var facts: Facts = if (from_facts) |path| blk: {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
        break :blk try facts_json.read(gpa, bytes);
    } else try extract(gpa, io, .{
        .frameworks = frameworks.items,
        .overrides = &overrides,
        .sdk = sdk,
        .libclang = libclang_path,
        .target = target,
        .api_notes = api_notes,
        .module_cache = module_cache,
        .extra = extra.items,
    });
    if (dump_facts) |path| {
        var file = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        var buf: [64 * 1024]u8 = undefined;
        var w = file.writer(io, &buf);
        try facts_json.write(gpa, &facts, &w.interface);
        try w.interface.flush();
    }
    const requested = if (frameworks.items.len > 0) frameworks.items else facts.header.requested;

    var gen = Generator.init(gpa, &facts, &overrides, requested, platform);
    gen.collect();
    gen.run();
    try gen.writeOutput(io, out_dir);
}

const ExtractOptions = struct {
    frameworks: []const []const u8,
    overrides: *const Overrides,
    sdk: ?[]const u8,
    libclang: ?[]const u8,
    target: []const u8,
    api_notes: bool,
    module_cache: ?[]const u8,
    extra: []const []const u8,
};

/// Parses the requested frameworks' headers with libclang and collects the facts.
fn extract(gpa: std.mem.Allocator, io: std.Io, opts: ExtractOptions) !Facts {

    const sdk_path = opts.sdk orelse try run(gpa, io, &.{ "xcrun", "--sdk", "macosx", "--show-sdk-path" });
    const lib_path = opts.libclang orelse defaultLibclang(gpa, io);

    const lib = clang.Lib.load(lib_path) catch |err| {
        std.debug.print("could not load libclang from {s}: {s}\nPass --libclang /path/to/libclang.dylib\n", .{ lib_path, @errorName(err) });
        return err;
    };


    // One translation unit that imports every requested framework.
    var imports: std.ArrayList([]const u8) = .empty;
    for (opts.frameworks) |f| {
        if (opts.overrides.headers.get(f)) |headers| {
            for (headers) |h| try imports.append(gpa, h);
        } else {
            try imports.append(gpa, try std.fmt.allocPrint(gpa, "{s}/{s}.h", .{ f, f }));
        }
    }

    var umbrella: std.ArrayList(u8) = .empty;
    for (imports.items) |h| try umbrella.appendSlice(gpa, try std.fmt.allocPrint(gpa, "#import <{s}>\n", .{h}));

    var clang_args: std.ArrayList([*:0]const u8) = .empty;
    const base_args = [_][]const u8{ "-x", "objective-c", "-target", opts.target, "-fobjc-arc", "-Wno-everything" };
    for (base_args) |a| try clang_args.append(gpa, (try gpa.dupeSentinel(u8, a, 0)).ptr);
    if (opts.api_notes) {
        // API notes are Apple's YAML corrections next to the headers (nullability,
        // error domains, ...). Clang only applies them when importing modules.
        try clang_args.appendSlice(gpa, &.{ "-fmodules", "-fapinotes-modules" });
        if (opts.module_cache) |dir| try clang_args.append(gpa, (try std.fmt.allocPrintSentinel(gpa, "-fmodules-cache-path={s}", .{dir}, 0)).ptr);
    }
    if (sdk_path.len > 0) {
        try clang_args.append(gpa, "-isysroot");
        try clang_args.append(gpa, (try gpa.dupeSentinel(u8, sdk_path, 0)).ptr);
    }
    for (opts.extra) |a| try clang_args.append(gpa, (try gpa.dupeSentinel(u8, a, 0)).ptr);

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
        .sdk = sdkVersion(gpa, io, sdk_path),
        .target = opts.target,
        .api_notes = opts.api_notes,
        .requested = opts.frameworks,
        .imports = imports.items,
    });
    try facts.index(gpa);
    return facts;

}

/// "macosx 26.5 (25F70)" from the SDK's SDKSettings.json, or "" if unreadable.
fn sdkVersion(gpa: std.mem.Allocator, io: std.Io, sdk_path: []const u8) []const u8 {
    const path = std.fs.path.join(gpa, &.{ sdk_path, "SDKSettings.json" }) catch return "";
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch return "";
    const Settings = struct { CanonicalName: []const u8 = "", Version: []const u8 = "" };
    const settings = std.json.parseFromSliceLeaky(Settings, gpa, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return "";
    return std.fmt.allocPrint(gpa, "{s} {s}", .{ settings.CanonicalName, settings.Version }) catch "";
}

test {
    _ = @import("naming.zig");
}
