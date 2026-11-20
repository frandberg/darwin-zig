//! Hand-written corrections for things the SDK headers don't say reliably.
//! There is one ZON file per framework in `overrides/` (`overrides/Metal.zon`);
//! the generator uses an entry instead of its own guess wherever one applies.
//!
//! Each file has the shape of `File`. To support a new kind of correction, add
//! a field to `File` (with a default, so existing files stay valid) and look
//! it up from the generator.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Overrides = @This();

/// A small enum packed into a range of bits of an `NS_OPTIONS` type, e.g. the
/// storage mode in bits 4-7 of `MTLResourceOptions`. The generator emits it
/// as a typed enum field instead of one `bool` per bit.
pub const OptionField = struct {
    /// The C name of the option type: "MTLResourceOptions".
    type: []const u8,
    /// The Zig field name: "storage_mode".
    name: []const u8,
    /// Constants whose C name starts with `prefix` and ends with `suffix` are
    /// the field's values; the part in between is the Zig tag:
    /// "MTLResourceStorageMode" (`MTLResourceStorageModePrivate` -> `.private`).
    prefix: []const u8,
    suffix: []const u8 = "",
    /// If not empty, only these constants (full C names) are values.
    only: []const []const u8 = &.{},
    /// First bit of the field.
    shift: u6,
    /// Width of the field in bits.
    bits: u7,
    /// Constants with `prefix` that aren't values of the field, like
    /// `NSLayoutFormatDirectionMask`. They stay plain constants.
    skip: []const []const u8 = &.{},
    /// Take the values from the constants of this other C enum instead of
    /// the option type's own, e.g. "CGImageAlphaInfo" for the alpha field of
    /// `CGBitmapInfo`. `prefix`/`suffix`/`only`/`skip` apply to its constants.
    values_from: []const u8 = "",
};

pub const File = struct {
    /// Headers to import for this framework instead of `<Name/Name.h>`, for
    /// frameworks without an umbrella header: `.{"IOKit/IOKitLib.h"}`.
    headers: []const []const u8 = &.{},
    option_fields: []const OptionField = &.{},
    /// Types declared with `NS_OPTIONS`/`CF_OPTIONS` that are really plain
    /// enums (one value, not a set of flags), e.g. "SecPadding".
    plain_enums: []const []const u8 = &.{},
};

option_fields: std.ArrayList(OptionField) = .empty,
plain_enums: std.ArrayList([]const u8) = .empty,
/// Framework name (the file name without `.zon`) -> `File.headers`.
headers: std.StringHashMapUnmanaged([]const []const u8) = .empty,

/// Loads every `*.zon` file in `path`.
pub fn load(gpa: Allocator, io: std.Io, path: []const u8) !Overrides {
    var o: Overrides = .{};
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zon")) continue;
        const bytes = try dir.readFileAlloc(io, entry.name, gpa, .limited(1 << 20));
        const source = try gpa.dupeSentinel(u8, bytes, 0);
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        const file = std.zon.parse.fromSlice(File, .{
            .gpa = gpa,
            .arena = gpa,
            .source = source,
            .diagnostics = &diagnostics,
        }) catch |err| switch (err) {
            error.ParseZon => {
                std.debug.print("{f}", .{diagnostics.fmt(try std.fs.path.join(gpa, &.{ path, entry.name }))});
                return err;
            },
            else => return err,
        };
        if (file.headers.len > 0) try o.headers.put(gpa, entry.name[0 .. entry.name.len - ".zon".len], file.headers);
        try o.option_fields.appendSlice(gpa, file.option_fields);
        try o.plain_enums.appendSlice(gpa, file.plain_enums);
    }
    return o;
}

pub fn isPlainEnum(o: *const Overrides, c_name: []const u8) bool {
    for (o.plain_enums.items) |n| {
        if (std.mem.eql(u8, n, c_name)) return true;
    }
    return false;
}

/// The bit fields declared for option type `c_name`.
pub fn optionFields(o: *const Overrides, gpa: Allocator, c_name: []const u8) []const OptionField {
    var list: std.ArrayList(OptionField) = .empty;
    for (o.option_fields.items) |f| {
        if (std.mem.eql(u8, f.type, c_name)) list.append(gpa, f) catch @panic("out of memory");
    }
    return list.items;
}
