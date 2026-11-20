//! The facts as JSON, for other tools and for reviewing what the SDK says.
//!
//! The layout is one element per line (declarations, types, files), with a
//! declaration's methods, fields and enum constants on their own indented
//! lines, so diffs between two runs or two SDKs stay readable. Types get
//! content-hash IDs (`t` + 16 hex digits), so the same type has the same ID
//! in every run; they're written sorted by ID. Nothing machine-specific is
//! written: no timestamps, and SDK paths only relative to the SDK.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Facts = @import("Facts.zig");
const clang = @import("../clang.zig");

pub const format_version: u32 = 1;

// ---------------------------------------------------------------------------
// JSON shapes. Optional fields are left out when null.

const JType = struct {
    id: []const u8 = "",
    kind: []const u8,
    spelling: []const u8 = "",
    /// Absent: the type is canonical.
    canonical: ?[]const u8 = null,
    @"const": ?bool = null,
    @"volatile": ?bool = null,
    restrict: ?bool = null,
    size: ?i64 = null,
    @"align": ?i64 = null,
    nullability: ?[]const u8 = null,
    modified: ?[]const u8 = null,
    named: ?[]const u8 = null,
    pointee: ?[]const u8 = null,
    typedef_name: ?[]const u8 = null,
    underlying: ?[]const u8 = null,
    decl: ?[]const u8 = null,
    base: ?[]const u8 = null,
    protocols: ?[]const []const u8 = null,
    type_args: ?[]const []const u8 = null,
    element: ?[]const u8 = null,
    count: ?i64 = null,
    result: ?[]const u8 = null,
    params: ?[]const []const u8 = null,
    variadic: ?bool = null,
    value: ?[]const u8 = null,
};

const JPlatform = struct {
    name: []const u8,
    introduced: ?[]const u8 = null,
    deprecated: ?[]const u8 = null,
    obsoleted: ?[]const u8 = null,
    unavailable: ?bool = null,
};

const JAvail = struct {
    state: ?[]const u8 = null,
    platforms: ?[]const JPlatform = null,
    always_deprecated: ?bool = null,
    always_unavailable: ?bool = null,
};

const JParam = struct {
    name: []const u8,
    type: ?[]const u8 = null,
};

const JMethod = struct {
    selector: []const u8,
    class_method: ?bool = null,
    optional: ?bool = null,
    line: u32 = 0,
    result: ?[]const u8 = null,
    params: ?[]const JParam = null,
    variadic: ?bool = null,
    attrs: ?[]const []const u8 = null,
    swift_error: ?[]const u8 = null,
    avail: ?JAvail = null,
};

const JField = struct {
    name: []const u8,
    type: ?[]const u8 = null,
    bitfield: ?bool = null,
};

const JConstant = struct {
    name: []const u8,
    value: i128,
    line: u32 = 0,
    avail: ?JAvail = null,
};

const JDecl = struct {
    kind: []const u8,
    usr: []const u8,
    name: ?[]const u8 = null,
    anonymous: ?bool = null,
    /// `file:line:column`; empty if unknown.
    loc: []const u8,
    def_loc: ?[]const u8 = null,
    defined: ?bool = null,
    avail: ?JAvail = null,
    super: ?[]const u8 = null,
    protocols: ?[]const []const u8 = null,
    @"union": ?bool = null,
    type: ?[]const u8 = null,
    int_type: ?[]const u8 = null,
    flag_enum: ?bool = null,
    underlying: ?[]const u8 = null,
    result: ?[]const u8 = null,
    params: ?[]const JParam = null,
    variadic: ?bool = null,
    @"inline": ?bool = null,
    mangled: ?[]const u8 = null,
    storage: ?[]const u8 = null,
    value: ?i128 = null,
    // Written on their own lines, after the rest.
    methods: ?[]const JMethod = null,
    fields: ?[]const JField = null,
    constants: ?[]const JConstant = null,
};

const JFile = struct {
    name: []const u8,
    framework: ?[]const u8 = null,
};

const JFacts = struct {
    format: u32,
    tool: []const u8 = "",
    clang: []const u8 = "",
    sdk: []const u8 = "",
    target: []const u8 = "",
    api_notes: bool = true,
    requested: []const []const u8 = &.{},
    imports: []const []const u8 = &.{},
    files: []const JFile = &.{},
    decls: []const JDecl = &.{},
    nested: []const JDecl = &.{},
    types: []const JType = &.{},
};

const stringify_options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };

// ---------------------------------------------------------------------------
// Names for libclang's numeric kinds

fn KindNames(comptime S: type) type {
    return struct {
        fn name(gpa: Allocator, kind: c_int, comptime fallback: []const u8) []const u8 {
            const info = @typeInfo(S).@"struct";
            inline for (info.decl_names) |n| {
                if (@TypeOf(@field(S, n)) == comptime_int and @field(S, n) == kind) return n;
            }
            return std.fmt.allocPrint(gpa, fallback ++ "_{d}", .{kind}) catch oom();
        }
        fn value(s: []const u8, comptime fallback: []const u8) !c_int {
            const info = @typeInfo(S).@"struct";
            inline for (info.decl_names) |n| {
                if (@TypeOf(@field(S, n)) == comptime_int and std.mem.eql(u8, n, s)) return @field(S, n);
            }
            if (std.mem.startsWith(u8, s, fallback ++ "_")) return std.fmt.parseInt(c_int, s[fallback.len + 1 ..], 10);
            return error.UnknownKind;
        }
    };
}
const TypeKinds = KindNames(clang.TypeKind);
const AttrKinds = KindNames(clang.CursorKind);

fn oom() noreturn {
    @panic("out of memory");
}

// ---------------------------------------------------------------------------
// Writing

const Writer = struct {
    gpa: Allocator,
    f: *const Facts,
    ids: []?[]const u8,
    in_progress: []bool,
    /// ID -> the content it was computed from. Types libclang keeps apart but
    /// that are identical in every recorded field share an ID.
    id_content: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn ref(w: *Writer, r: Facts.TypeRef) ?[]const u8 {
        if (r == Facts.invalid_type) return null;
        return w.id(r);
    }

    fn refs(w: *Writer, rs: []const Facts.TypeRef) ?[]const []const u8 {
        if (rs.len == 0) return null;
        const out = w.gpa.alloc([]const u8, rs.len) catch oom();
        for (out, rs) |*o, r| o.* = w.ref(r) orelse "";
        return out;
    }

    /// The content hash of type `r`, computed from its fields and its
    /// children's IDs.
    fn id(w: *Writer, r: Facts.TypeRef) []const u8 {
        if (w.ids[r]) |s| return s;
        if (w.in_progress[r]) std.debug.panic("facts: cycle in the type graph at {s}", .{w.f.types[r].spelling});
        w.in_progress[r] = true;
        const j = w.jtype(r);
        const text = std.json.Stringify.valueAlloc(w.gpa, j, stringify_options) catch oom();
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(text, &hash, .{});
        const s = std.fmt.allocPrint(w.gpa, "t{x}", .{hash[0..8]}) catch oom();
        const gop = w.id_content.getOrPut(w.gpa, s) catch oom();
        if (gop.found_existing and !std.mem.eql(u8, gop.value_ptr.*, text)) std.debug.panic("facts: type ID collision for {s}", .{s});
        gop.value_ptr.* = text;
        w.ids[r] = s;
        w.in_progress[r] = false;
        return s;
    }

    fn jtype(w: *Writer, r: Facts.TypeRef) JType {
        const t = w.f.types[r];
        return .{
            .kind = TypeKinds.name(w.gpa, t.kind, "kind"),
            .spelling = t.spelling,
            .canonical = if (t.canonical == r) null else w.ref(t.canonical),
            .@"const" = if (t.is_const) true else null,
            .@"volatile" = if (t.is_volatile) true else null,
            .restrict = if (t.is_restrict) true else null,
            .size = if (t.size == -1) null else t.size,
            .@"align" = if (t.alignment == -1) null else t.alignment,
            .nullability = if (t.nullability == .invalid) null else @tagName(t.nullability),
            .modified = w.ref(t.modified),
            .named = w.ref(t.named),
            .pointee = w.ref(t.pointee),
            .typedef_name = if (t.typedef_name.len == 0) null else t.typedef_name,
            .underlying = w.ref(t.underlying),
            .decl = if (t.decl.len == 0) null else t.decl,
            .base = w.ref(t.base),
            .protocols = if (t.protocols.len == 0) null else t.protocols,
            .type_args = w.refs(t.type_args),
            .element = w.ref(t.element),
            .count = if (t.count == -1) null else t.count,
            .result = w.ref(t.result),
            .params = w.refs(t.params),
            .variadic = if (t.variadic) true else null,
            .value = w.ref(t.value),
        };
    }

    fn loc(w: *Writer, l: Facts.Loc) []const u8 {
        if (l.file >= w.f.files.len) return "";
        return std.fmt.allocPrint(w.gpa, "{s}:{d}:{d}", .{ w.f.files[l.file].name, l.line, l.column }) catch oom();
    }

    fn avail(w: *Writer, a: Facts.Availability) ?JAvail {
        if (a.state == .available and a.platforms.len == 0 and !a.always_deprecated and !a.always_unavailable) return null;
        var platforms: ?[]JPlatform = null;
        if (a.platforms.len > 0) {
            const ps = w.gpa.alloc(JPlatform, a.platforms.len) catch oom();
            for (ps, a.platforms) |*p, src| p.* = .{
                .name = src.name,
                .introduced = w.version(src.introduced),
                .deprecated = w.version(src.deprecated),
                .obsoleted = w.version(src.obsoleted),
                .unavailable = if (src.unavailable) true else null,
            };
            platforms = ps;
        }
        return .{
            .state = if (a.state == .available) null else @tagName(a.state),
            .platforms = platforms,
            .always_deprecated = if (a.always_deprecated) true else null,
            .always_unavailable = if (a.always_unavailable) true else null,
        };
    }

    fn version(w: *Writer, v: Facts.Version) ?[]const u8 {
        if (v.major < 0) return null;
        if (v.minor < 0) return std.fmt.allocPrint(w.gpa, "{d}", .{v.major}) catch oom();
        if (v.subminor < 0) return std.fmt.allocPrint(w.gpa, "{d}.{d}", .{ v.major, v.minor }) catch oom();
        return std.fmt.allocPrint(w.gpa, "{d}.{d}.{d}", .{ v.major, v.minor, v.subminor }) catch oom();
    }

    fn params(w: *Writer, ps: []const Facts.Param) ?[]const JParam {
        if (ps.len == 0) return null;
        const out = w.gpa.alloc(JParam, ps.len) catch oom();
        for (out, ps) |*o, p| o.* = .{ .name = p.name, .type = w.ref(p.type) };
        return out;
    }

    fn decl(w: *Writer, d: Facts.Decl) JDecl {
        return .{
            .kind = @tagName(d.kind),
            .usr = d.usr,
            .name = if (d.name.len == 0) null else d.name,
            .anonymous = if (d.anonymous) true else null,
            .loc = w.loc(d.loc),
            .def_loc = if (d.def_loc) |l| w.loc(l) else null,
            .defined = if (d.defined) null else false,
            .avail = w.avail(d.avail),
            .super = if (d.super.len == 0) null else d.super,
            .protocols = if (d.protocols.len == 0) null else d.protocols,
            .@"union" = if (d.is_union) true else null,
            .type = w.ref(d.type),
            .int_type = w.ref(d.int_type),
            .flag_enum = if (d.flag_enum) true else null,
            .underlying = w.ref(d.underlying),
            .result = w.ref(d.result),
            .params = w.params(d.params),
            .variadic = if (d.variadic) true else null,
            .@"inline" = if (d.is_inline) true else null,
            .mangled = if (d.mangled.len == 0) null else d.mangled,
            .storage = if (d.storage == .none) null else @tagName(d.storage),
            .value = d.value,
        };
    }

    fn method(w: *Writer, m: Facts.Method) JMethod {
        var attrs: ?[]const []const u8 = null;
        if (m.attrs.len > 0) {
            const a = w.gpa.alloc([]const u8, m.attrs.len) catch oom();
            for (a, m.attrs) |*o, k| o.* = AttrKinds.name(w.gpa, k, "attr");
            attrs = a;
        }
        return .{
            .selector = m.selector,
            .class_method = if (m.class_method) true else null,
            .optional = if (m.optional) true else null,
            .line = m.line,
            .result = w.ref(m.result),
            .params = w.params(m.params),
            .variadic = if (m.variadic) true else null,
            .attrs = attrs,
            .swift_error = if (m.swift_error.len == 0) null else m.swift_error,
            .avail = w.avail(m.avail),
        };
    }
};

/// Writes `f` as JSON.
pub fn write(gpa: Allocator, f: *const Facts, out: *std.Io.Writer) !void {
    var w: Writer = .{
        .gpa = gpa,
        .f = f,
        .ids = try gpa.alloc(?[]const u8, f.types.len),
        .in_progress = try gpa.alloc(bool, f.types.len),
    };
    @memset(w.ids, null);
    @memset(w.in_progress, false);

    const h = f.header;
    try out.print("{{\"format\":{d},\"tool\":\"darwin-zig\",\"clang\":", .{format_version});
    try std.json.Stringify.encodeJsonString(h.clang, .{}, out);
    try out.writeAll(",\"sdk\":");
    try std.json.Stringify.encodeJsonString(h.sdk, .{}, out);
    try out.writeAll(",\"target\":");
    try std.json.Stringify.encodeJsonString(h.target, .{}, out);
    try out.print(",\"api_notes\":{},\"requested\":", .{h.api_notes});
    try std.json.Stringify.value(h.requested, .{}, out);
    try out.writeAll(",\"imports\":");
    try std.json.Stringify.value(h.imports, .{}, out);

    try out.writeAll(",\n\"files\":[");
    for (f.files, 0..) |file, i| {
        try out.writeAll(if (i == 0) "\n" else ",\n");
        try std.json.Stringify.value(JFile{ .name = file.name, .framework = if (file.framework.len == 0) null else file.framework }, stringify_options, out);
    }
    try out.writeAll("\n],\n\"decls\":[");
    try writeDecls(&w, f.decls, out);
    try out.writeAll("\n],\n\"nested\":[");
    try writeDecls(&w, f.nested, out);

    // Types, sorted by ID.
    const order = try gpa.alloc(Facts.TypeRef, f.types.len - 1);
    for (order, 1..) |*o, r| {
        o.* = @intCast(r);
        _ = w.id(@intCast(r));
    }
    std.mem.sort(Facts.TypeRef, order, &w, struct {
        fn lessThan(ctx: *Writer, a: Facts.TypeRef, b: Facts.TypeRef) bool {
            return std.mem.lessThan(u8, ctx.ids[a].?, ctx.ids[b].?);
        }
    }.lessThan);
    try out.writeAll("\n],\n\"types\":[");
    var prev: []const u8 = "";
    for (order, 0..) |r, i| {
        if (std.mem.eql(u8, w.ids[r].?, prev)) continue; // same content as the previous one
        prev = w.ids[r].?;
        try out.writeAll(if (i == 0) "\n" else ",\n");
        var j = w.jtype(r);
        j.id = w.ids[r].?;
        try std.json.Stringify.value(j, stringify_options, out);
    }
    try out.writeAll("\n]}\n");
}

fn writeDecls(w: *Writer, decls: []const Facts.Decl, out: *std.Io.Writer) !void {
    for (decls, 0..) |d, i| {
        try out.writeAll(if (i == 0) "\n" else ",\n");
        const text = try std.json.Stringify.valueAlloc(w.gpa, w.decl(d), stringify_options);
        try out.writeAll(text[0 .. text.len - 1]); // without the closing brace
        if (d.methods.len > 0) {
            try out.writeAll(",\"methods\":[");
            for (d.methods, 0..) |m, k| {
                try out.writeAll(if (k == 0) "\n  " else ",\n  ");
                try std.json.Stringify.value(w.method(m), stringify_options, out);
            }
            try out.writeAll("]");
        }
        if (d.fields.len > 0) {
            try out.writeAll(",\"fields\":[");
            for (d.fields, 0..) |fl, k| {
                try out.writeAll(if (k == 0) "\n  " else ",\n  ");
                try std.json.Stringify.value(JField{ .name = fl.name, .type = w.ref(fl.type), .bitfield = if (fl.bitfield) true else null }, stringify_options, out);
            }
            try out.writeAll("]");
        }
        if (d.constants.len > 0) {
            try out.writeAll(",\"constants\":[");
            for (d.constants, 0..) |c, k| {
                try out.writeAll(if (k == 0) "\n  " else ",\n  ");
                try std.json.Stringify.value(JConstant{ .name = c.name, .value = c.value, .line = c.line, .avail = w.avail(c.avail) }, stringify_options, out);
            }
            try out.writeAll("]");
        }
        try out.writeAll("}");
    }
}

// ---------------------------------------------------------------------------
// Reading

const Reader = struct {
    gpa: Allocator,
    type_by_id: std.StringHashMapUnmanaged(Facts.TypeRef) = .empty,
    file_by_name: std.StringHashMapUnmanaged(u32) = .empty,

    fn ref(r: *Reader, id: ?[]const u8) !Facts.TypeRef {
        const s = id orelse return Facts.invalid_type;
        return r.type_by_id.get(s) orelse error.UnknownTypeId;
    }

    fn refs(r: *Reader, ids: ?[]const []const u8) ![]const Facts.TypeRef {
        const list = ids orelse return &.{};
        const out = try r.gpa.alloc(Facts.TypeRef, list.len);
        for (out, list) |*o, s| o.* = try r.ref(s);
        return out;
    }

    fn loc(r: *Reader, s: []const u8) !Facts.Loc {
        if (s.len == 0) return .{ .file = std.math.maxInt(u32), .line = 0, .column = 0 };
        const c2 = std.mem.lastIndexOfScalar(u8, s, ':') orelse return error.BadLocation;
        const c1 = std.mem.lastIndexOfScalar(u8, s[0..c2], ':') orelse return error.BadLocation;
        return .{
            .file = r.file_by_name.get(s[0..c1]) orelse return error.UnknownFile,
            .line = try std.fmt.parseInt(u32, s[c1 + 1 .. c2], 10),
            .column = try std.fmt.parseInt(u32, s[c2 + 1 ..], 10),
        };
    }

    fn version(s: ?[]const u8) !Facts.Version {
        const text = s orelse return .{};
        var v: Facts.Version = .{};
        var it = std.mem.splitScalar(u8, text, '.');
        if (it.next()) |p| v.major = try std.fmt.parseInt(i32, p, 10);
        if (it.next()) |p| v.minor = try std.fmt.parseInt(i32, p, 10);
        if (it.next()) |p| v.subminor = try std.fmt.parseInt(i32, p, 10);
        return v;
    }

    fn avail(r: *Reader, j: ?JAvail) !Facts.Availability {
        const a = j orelse return .{};
        var platforms: []Facts.Platform = &.{};
        if (a.platforms) |ps| {
            platforms = try r.gpa.alloc(Facts.Platform, ps.len);
            for (platforms, ps) |*p, src| p.* = .{
                .name = src.name,
                .introduced = try version(src.introduced),
                .deprecated = try version(src.deprecated),
                .obsoleted = try version(src.obsoleted),
                .unavailable = src.unavailable orelse false,
            };
        }
        return .{
            .state = if (a.state) |s| std.meta.stringToEnum(Facts.Availability.State, s) orelse return error.BadAvailability else .available,
            .platforms = platforms,
            .always_deprecated = a.always_deprecated orelse false,
            .always_unavailable = a.always_unavailable orelse false,
        };
    }

    fn params(r: *Reader, ps: ?[]const JParam) ![]const Facts.Param {
        const list = ps orelse return &.{};
        const out = try r.gpa.alloc(Facts.Param, list.len);
        for (out, list) |*o, p| o.* = .{ .name = p.name, .type = try r.ref(p.type) };
        return out;
    }

    fn decl(r: *Reader, j: JDecl) !Facts.Decl {
        var d: Facts.Decl = .{
            .kind = std.meta.stringToEnum(Facts.Kind, j.kind) orelse return error.BadDeclKind,
            .usr = j.usr,
            .name = j.name orelse "",
            .anonymous = j.anonymous orelse false,
            .loc = try r.loc(j.loc),
            .def_loc = if (j.def_loc) |l| try r.loc(l) else null,
            .defined = j.defined orelse true,
            .avail = try r.avail(j.avail),
            .super = j.super orelse "",
            .protocols = j.protocols orelse &.{},
            .is_union = j.@"union" orelse false,
            .type = try r.ref(j.type),
            .int_type = try r.ref(j.int_type),
            .flag_enum = j.flag_enum orelse false,
            .underlying = try r.ref(j.underlying),
            .result = try r.ref(j.result),
            .params = try r.params(j.params),
            .variadic = j.variadic orelse false,
            .is_inline = j.@"inline" orelse false,
            .mangled = j.mangled orelse "",
            .storage = if (j.storage) |s| std.meta.stringToEnum(Facts.Storage, s) orelse return error.BadStorage else .none,
            .value = j.value,
        };
        if (j.methods) |ms| {
            const out = try r.gpa.alloc(Facts.Method, ms.len);
            for (out, ms) |*o, m| {
                var attrs: []Facts.Attr = &.{};
                if (m.attrs) |as| {
                    attrs = try r.gpa.alloc(Facts.Attr, as.len);
                    for (attrs, as) |*a, s| a.* = try AttrKinds.value(s, "attr");
                }
                o.* = .{
                    .selector = m.selector,
                    .class_method = m.class_method orelse false,
                    .optional = m.optional orelse false,
                    .line = m.line,
                    .result = try r.ref(m.result),
                    .params = try r.params(m.params),
                    .variadic = m.variadic orelse false,
                    .attrs = attrs,
                    .swift_error = m.swift_error orelse "",
                    .avail = try r.avail(m.avail),
                };
            }
            d.methods = out;
        }
        if (j.fields) |fs| {
            const out = try r.gpa.alloc(Facts.Field, fs.len);
            for (out, fs) |*o, fl| o.* = .{ .name = fl.name, .type = try r.ref(fl.type), .bitfield = fl.bitfield orelse false };
            d.fields = out;
        }
        if (j.constants) |cs| {
            const out = try r.gpa.alloc(Facts.EnumConstant, cs.len);
            for (out, cs) |*o, c| o.* = .{ .name = c.name, .value = c.value, .line = c.line, .avail = try r.avail(c.avail) };
            d.constants = out;
        }
        return d;
    }
};

/// Reads facts written by `write`. Everything is allocated in `gpa`, which
/// is expected to be an arena.
pub fn read(gpa: Allocator, bytes: []const u8) !Facts {
    const j = try std.json.parseFromSliceLeaky(JFacts, gpa, bytes, .{ .allocate = .alloc_always });
    if (j.format != format_version) return error.UnsupportedFactsFormat;
    var r: Reader = .{ .gpa = gpa };

    const files = try gpa.alloc(Facts.File, j.files.len);
    for (files, j.files, 0..) |*o, f, i| {
        o.* = .{ .name = f.name, .framework = f.framework orelse "" };
        try r.file_by_name.put(gpa, f.name, @intCast(i));
    }

    // Types: assign references first, then fill in the fields.
    const types = try gpa.alloc(Facts.Type, j.types.len + 1);
    types[0] = .{ .kind = clang.TypeKind.invalid };
    for (j.types, 1..) |t, i| try r.type_by_id.put(gpa, t.id, @intCast(i));
    for (j.types, 1..) |t, i| {
        types[i] = .{
            .kind = try TypeKinds.value(t.kind, "kind"),
            .spelling = t.spelling,
            .canonical = if (t.canonical) |c| try r.ref(c) else @intCast(i),
            .is_const = t.@"const" orelse false,
            .is_volatile = t.@"volatile" orelse false,
            .is_restrict = t.restrict orelse false,
            .size = t.size orelse -1,
            .alignment = t.@"align" orelse -1,
            .nullability = if (t.nullability) |n| std.meta.stringToEnum(Facts.Nullability, n) orelse return error.BadNullability else .invalid,
            .modified = try r.ref(t.modified),
            .named = try r.ref(t.named),
            .pointee = try r.ref(t.pointee),
            .typedef_name = t.typedef_name orelse "",
            .underlying = try r.ref(t.underlying),
            .decl = t.decl orelse "",
            .base = try r.ref(t.base),
            .protocols = t.protocols orelse &.{},
            .type_args = try r.refs(t.type_args),
            .element = try r.ref(t.element),
            .count = t.count orelse -1,
            .result = try r.ref(t.result),
            .params = try r.refs(t.params),
            .variadic = t.variadic orelse false,
            .value = try r.ref(t.value),
        };
    }

    const decls = try gpa.alloc(Facts.Decl, j.decls.len);
    for (decls, j.decls) |*o, d| o.* = try r.decl(d);
    const nested = try gpa.alloc(Facts.Decl, j.nested.len);
    for (nested, j.nested) |*o, d| o.* = try r.decl(d);

    var f: Facts = .{
        .header = .{
            .format = j.format,
            .clang = j.clang,
            .sdk = j.sdk,
            .target = j.target,
            .api_notes = j.api_notes,
            .requested = j.requested,
            .imports = j.imports,
        },
        .files = files,
        .decls = decls,
        .nested = nested,
        .types = types,
    };
    try f.index(gpa);
    return f;
}
