//! Forces analysis of every declaration in every generated file. Used by tools/sweep.sh.
const std = @import("std");
const darwin = @import("darwin");

fn refDecls(comptime T: type, comptime depth: usize) void {
    @setEvalBranchQuota(100_000_000);
    inline for (comptime std.meta.declarations(T)) |name| {
        if (comptime std.mem.eql(u8, name, "Self") or std.mem.eql(u8, name, "Super") or std.mem.eql(u8, name, "objc")) continue;
        const D = @TypeOf(@field(T, name));
        if (D != type) {
            _ = &@field(T, name);
        } else if (depth > 0) {
            const V = @field(T, name);
            switch (@typeInfo(V)) {
                .@"struct", .@"opaque", .@"union", .@"enum" => refDecls(V, depth - 1),
                else => {},
            }
        }
    }
}

test {
    // Files -> their types -> nested types (`Methods`, option field enums).
    refDecls(darwin, 3);
}
