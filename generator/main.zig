//! darwin-zig generator: turns the facts about Apple frameworks' APIs (from
//! apple-api-registry's `apple-api extract`) into idiomatic Zig bindings.
//!
//!   darwin-zig-generator --facts FILE [--overrides DIR] [--platform NAME] --output DIR
//!
//! Options:
//!   --facts FILE              facts JSON written by `apple-api extract` (required)
//!   --overrides DIR           hand-written corrections, one ZON file per framework
//!   --platform NAME           availability platform for docs (default: macos)
//!   --output DIR              where to write the .zig files (required)
//!
//! Bindings are generated in full for the frameworks the facts were extracted
//! for; declarations they use from other frameworks are pulled in as needed.

const std = @import("std");
const Facts = @import("facts").Facts;
const facts_json = @import("facts").json;
const Generator = @import("Generator.zig");
const Overrides = @import("Overrides.zig");

fn usage() noreturn {
    std.debug.print(
        \\usage: darwin-zig-generator --facts FILE [--overrides DIR] [--platform NAME] --output DIR
        \\
    , .{});
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;

    const args = try init.minimal.args.toSlice(gpa);
    var facts_path: ?[]const u8 = null;
    var overrides_dir: ?[]const u8 = null;
    var platform: []const u8 = "macos";
    var output: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const takes_value = for ([_][]const u8{ "--facts", "--overrides", "--platform", "--output" }) |o| {
            if (std.mem.eql(u8, a, o)) break true;
        } else false;
        if (!takes_value) usage();
        i += 1;
        if (i >= args.len) usage();
        const v = args[i];
        if (std.mem.eql(u8, a, "--facts")) facts_path = v;
        if (std.mem.eql(u8, a, "--overrides")) overrides_dir = v;
        if (std.mem.eql(u8, a, "--platform")) platform = v;
        if (std.mem.eql(u8, a, "--output")) output = v;
    }
    const out_dir = output orelse usage();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, facts_path orelse usage(), gpa, .unlimited);
    var facts: Facts = try facts_json.read(gpa, bytes);
    const overrides: Overrides = if (overrides_dir) |dir| try Overrides.load(gpa, io, dir) else .{};

    var gen = Generator.init(gpa, &facts, &overrides, facts.header.requested, platform);
    gen.collect();
    gen.run();
    try gen.writeOutput(io, out_dir);
}

test {
    _ = @import("naming.zig");
}
