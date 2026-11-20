//! Builds `Facts` from a libclang translation unit. This is the only code that
//! talks to libclang; it records the results of every query the generator
//! needs and makes no decisions about the Zig output.

const std = @import("std");
const Allocator = std.mem.Allocator;
const clang = @import("clang.zig");
const Facts = @import("facts/Facts.zig");
const CK = clang.CursorKind;
const TK = clang.TypeKind;

const Collector = @This();

gpa: Allocator,
lib: *const clang.Lib,
/// Name of the synthetic file holding the `#import`s; nothing in it is recorded.
umbrella_name: []const u8,

files: std.ArrayList(Facts.File) = .empty,
/// CXFile -> index into `files`, or null for the umbrella file.
file_index: std.AutoHashMapUnmanaged(usize, ?u32) = .empty,

types: std.ArrayList(Facts.Type) = .empty,
type_index: std.AutoHashMapUnmanaged(TypeKey, Facts.TypeRef) = .empty,

decls: std.ArrayList(Facts.Decl) = .empty,
/// The cursor each top-level declaration's data comes from.
cursors: std.ArrayList(clang.Cursor) = .empty,
by_usr: std.StringHashMapUnmanaged(u32) = .empty,

/// Records and enums referenced from types, by key.
referenced: std.StringArrayHashMapUnmanaged(clang.Cursor) = .empty,

const TypeKey = struct { kind: c_int, ptr: usize };

fn oom() noreturn {
    @panic("out of memory");
}

pub fn init(gpa: Allocator, lib: *const clang.Lib, umbrella_name: []const u8) Collector {
    var c: Collector = .{ .gpa = gpa, .lib = lib, .umbrella_name = umbrella_name };
    c.types.append(gpa, .{ .kind = TK.invalid }) catch oom();
    return c;
}

/// Collects every top-level declaration of the translation unit.
pub fn collect(c: *Collector, tu: clang.Cursor, header: Facts.Header) Facts {
    const lib = c.lib;
    for (lib.children(c.gpa, tu)) |cur| {
        const kind: Facts.Kind = switch (cur.kind) {
            CK.objc_interface_decl => .class,
            CK.objc_category_decl => .category,
            CK.objc_protocol_decl => .protocol,
            CK.struct_decl, CK.union_decl => .record,
            CK.enum_decl => .@"enum",
            CK.typedef_decl => .typedef,
            CK.function_decl => .function,
            CK.var_decl => .variable,
            else => continue,
        };
        const loc = c.location(cur) orelse continue;
        if (kind == .category) {
            // Categories are kept individually; they extend a class.
            c.decls.append(c.gpa, .{ .kind = .category, .usr = c.keyOf(cur), .name = lib.spelling(c.gpa, cur), .loc = loc }) catch oom();
            c.cursors.append(c.gpa, cur) catch oom();
            continue;
        }
        const usr = lib.usr(c.gpa, cur);
        if (usr.len == 0) continue;
        const is_def = lib.isCursorDefinition(cur) != 0;
        if (c.by_usr.get(usr)) |idx| {
            // Prefer the definition over forward declarations.
            if (is_def and lib.isCursorDefinition(c.cursors.items[idx]) == 0) c.cursors.items[idx] = cur;
            continue;
        }
        if (kind == .protocol and !is_def) continue;
        const anonymous = (kind == .record or kind == .@"enum") and lib.Cursor_isAnonymous(cur) != 0;
        c.by_usr.put(c.gpa, usr, @intCast(c.decls.items.len)) catch oom();
        c.decls.append(c.gpa, .{
            .kind = kind,
            .usr = usr,
            .name = if (anonymous) "" else lib.spelling(c.gpa, cur),
            .anonymous = anonymous,
            .loc = loc,
        }) catch oom();
        c.cursors.append(c.gpa, cur) catch oom();
    }

    for (c.decls.items, c.cursors.items) |*d, cur| {
        if (c.location(cur)) |l| {
            if (l.file != d.loc.file or l.line != d.loc.line or l.column != d.loc.column) d.def_loc = l;
        }
        c.fill(d, cur);
    }

    // Records and enums only reachable through types (nested, anonymous).
    var nested: std.ArrayList(Facts.Decl) = .empty;
    var done: std.StringHashMapUnmanaged(void) = .empty;
    var i: usize = 0;
    while (i < c.referenced.count()) : (i += 1) {
        const key = c.referenced.keys()[i];
        if (c.by_usr.contains(key) or done.contains(key)) continue;
        done.put(c.gpa, key, {}) catch oom();
        const cur = c.referenced.values()[i];
        const kind: Facts.Kind = if (cur.kind == CK.enum_decl) .@"enum" else .record;
        var d: Facts.Decl = .{
            .kind = kind,
            .usr = key,
            .anonymous = lib.Cursor_isAnonymous(cur) != 0,
            .loc = c.location(cur) orelse .{ .file = no_file, .line = 0, .column = 0 },
        };
        if (!d.anonymous) d.name = lib.spelling(c.gpa, cur);
        c.fill(&d, cur);
        nested.append(c.gpa, d) catch oom();
    }
    std.mem.sort(Facts.Decl, nested.items, {}, struct {
        fn lessThan(_: void, a: Facts.Decl, b: Facts.Decl) bool {
            return std.mem.lessThan(u8, a.usr, b.usr);
        }
    }.lessThan);

    return .{
        .header = header,
        .files = c.files.items,
        .decls = c.decls.items,
        .nested = nested.items,
        .types = c.types.items,
    };
}

pub const no_file = std.math.maxInt(u32);

// ---------------------------------------------------------------------------
// Locations and files

fn location(c: *Collector, cur: clang.Cursor) ?Facts.Loc {
    var file: clang.File = null;
    var line: c_uint = 0;
    var column: c_uint = 0;
    c.lib.getFileLocation(c.lib.getCursorLocation(cur), &file, &line, &column, null);
    const f = file orelse return null;
    const gop = c.file_index.getOrPut(c.gpa, @intFromPtr(f)) catch oom();
    if (!gop.found_existing) {
        const path = c.lib.str(c.gpa, c.lib.getFileName(f));
        if (std.mem.endsWith(u8, path, c.umbrella_name)) {
            gop.value_ptr.* = null;
        } else {
            gop.value_ptr.* = @intCast(c.files.items.len);
            c.files.append(c.gpa, fileInfo(c.gpa, path)) catch oom();
        }
    }
    const idx = gop.value_ptr.* orelse return null;
    return .{ .file = idx, .line = line, .column = column };
}

/// `.../AppKit.framework/Versions/C/Headers/NSWindow.h` -> `AppKit/NSWindow.h`,
/// `.../MacOSX.sdk/usr/include/objc/NSObject.h` -> `objc/NSObject.h`.
fn fileInfo(gpa: Allocator, path: []const u8) Facts.File {
    var framework: []const u8 = "";
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.endsWith(u8, part, ".framework")) framework = part[0 .. part.len - ".framework".len];
    }
    if (framework.len > 0) {
        const marker = std.mem.lastIndexOf(u8, path, ".framework/").?;
        var rest = path[marker + ".framework/".len ..];
        if (std.mem.startsWith(u8, rest, "Versions/")) {
            if (std.mem.indexOfScalar(u8, rest["Versions/".len..], '/')) |slash| rest = rest["Versions/".len + slash + 1 ..];
        }
        for ([_][]const u8{ "Headers/", "PrivateHeaders/" }) |dir| {
            if (std.mem.startsWith(u8, rest, dir)) {
                return .{ .name = std.fmt.allocPrint(gpa, "{s}/{s}", .{ framework, rest[dir.len..] }) catch oom(), .framework = framework };
            }
        }
        return .{ .name = path, .framework = framework };
    }
    if (std.mem.lastIndexOf(u8, path, ".sdk/usr/include/")) |i| return .{ .name = path[i + ".sdk/usr/include/".len ..] };
    return .{ .name = path };
}

/// A declaration's key: its USR, or a location-based key if it has none.
fn keyOf(c: *Collector, cur: clang.Cursor) []const u8 {
    if (c.lib.isNull(cur)) return "";
    const usr = c.lib.usr(c.gpa, cur);
    if (usr.len > 0) return usr;
    const l = c.location(cur) orelse return "";
    return std.fmt.allocPrint(c.gpa, "anon:{s}:{d}:{d}", .{ c.files.items[l.file].name, l.line, l.column }) catch oom();
}

// ---------------------------------------------------------------------------
// Declarations

fn fill(c: *Collector, d: *Facts.Decl, cur: clang.Cursor) void {
    const lib = c.lib;
    d.avail = c.availability(cur);
    switch (d.kind) {
        .class, .category, .protocol => {
            var protocols: std.ArrayList([]const u8) = .empty;
            for (lib.children(c.gpa, cur)) |ch| {
                switch (ch.kind) {
                    CK.objc_super_class_ref => if (d.super.len == 0) {
                        d.super = c.keyOf(lib.getCursorReferenced(ch));
                    },
                    CK.objc_class_ref => if (d.kind == .category and d.super.len == 0) {
                        d.super = c.keyOf(lib.getCursorReferenced(ch));
                    },
                    CK.objc_protocol_ref => protocols.append(c.gpa, c.keyOf(lib.getCursorReferenced(ch))) catch oom(),
                    else => {},
                }
            }
            d.protocols = protocols.items;
            d.methods = c.methods(cur);
        },
        .record => {
            const def = lib.getCursorDefinition(cur);
            d.defined = !lib.isNull(def);
            const dc = if (d.defined) def else cur;
            d.is_union = dc.kind == CK.union_decl;
            d.type = c.intern(lib.getCursorType(dc));
            var fields: std.ArrayList(Facts.Field) = .empty;
            if (d.defined) for (lib.children(c.gpa, dc)) |ch| {
                if (ch.kind != CK.field_decl) continue;
                fields.append(c.gpa, .{
                    .name = lib.spelling(c.gpa, ch),
                    .type = c.intern(lib.getCursorType(ch)),
                    .bitfield = lib.Cursor_isBitField(ch) != 0,
                }) catch oom();
            };
            d.fields = fields.items;
        },
        .@"enum" => {
            const def = lib.getCursorDefinition(cur);
            d.defined = !lib.isNull(def);
            const dc = if (d.defined) def else cur;
            const int_t = lib.getEnumDeclIntegerType(dc);
            d.int_type = c.intern(int_t);
            const signed = isSignedKind(lib.getCanonicalType(int_t).kind);
            var constants: std.ArrayList(Facts.EnumConstant) = .empty;
            for (lib.children(c.gpa, dc)) |ch| {
                if (ch.kind == CK.flag_enum) d.flag_enum = true;
                if (ch.kind != CK.enum_constant_decl) continue;
                const value: i128 = if (signed) lib.getEnumConstantDeclValue(ch) else lib.getEnumConstantDeclUnsignedValue(ch);
                constants.append(c.gpa, .{
                    .name = lib.spelling(c.gpa, ch),
                    .value = value,
                    .line = c.lineOf(ch),
                    .avail = c.availability(ch),
                }) catch oom();
            }
            d.constants = constants.items;
        },
        .typedef => {
            d.type = c.intern(lib.getCursorType(cur));
            d.underlying = c.intern(lib.getTypedefDeclUnderlyingType(cur));
        },
        .function => {
            d.result = c.intern(lib.getCursorResultType(cur));
            d.params = c.params(cur);
            d.variadic = lib.Cursor_isVariadic(cur) != 0;
            d.is_inline = lib.Cursor_isFunctionInlined(cur) != 0;
            const mangled = lib.str(c.gpa, lib.Cursor_getMangling(cur));
            if (!(mangled.len == d.name.len + 1 and mangled[0] == '_' and std.mem.eql(u8, mangled[1..], d.name))) d.mangled = mangled;
        },
        .variable => {
            d.type = c.intern(lib.getCursorType(cur));
            d.storage = switch (lib.Cursor_getStorageClass(cur)) {
                1 => .none,
                2 => .@"extern",
                clang.storage_class_static => .static,
                else => .other,
            };
            if (d.storage == .static) {
                const ev = lib.Cursor_Evaluate(cur);
                if (ev != null) {
                    defer lib.EvalResult_dispose(ev);
                    if (lib.EvalResult_getKind(ev) == clang.eval_int) {
                        d.value = if (lib.EvalResult_isUnsignedInt(ev) != 0) lib.EvalResult_getAsUnsigned(ev) else lib.EvalResult_getAsLongLong(ev);
                    }
                }
            }
        },
    }
}

fn lineOf(c: *Collector, cur: clang.Cursor) u32 {
    return if (c.location(cur)) |l| l.line else 0;
}

fn params(c: *Collector, cur: clang.Cursor) []const Facts.Param {
    const lib = c.lib;
    const n: usize = @intCast(@max(0, lib.Cursor_getNumArguments(cur)));
    const list = c.gpa.alloc(Facts.Param, n) catch oom();
    for (list, 0..) |*p, i| {
        const a = lib.Cursor_getArgument(cur, @intCast(i));
        p.* = .{ .name = lib.spelling(c.gpa, a), .type = c.intern(lib.getCursorType(a)) };
    }
    return list;
}

fn methods(c: *Collector, container: clang.Cursor) []const Facts.Method {
    const lib = c.lib;
    var list: std.ArrayList(Facts.Method) = .empty;
    for (lib.children(c.gpa, container)) |ch| {
        if (ch.kind != CK.objc_instance_method_decl and ch.kind != CK.objc_class_method_decl) continue;
        var attrs: std.ArrayList(Facts.Attr) = .empty;
        for (lib.children(c.gpa, ch)) |a| {
            if (a.kind >= 400 and a.kind < 500) attrs.append(c.gpa, a.kind) catch oom();
        }
        const ps = c.params(ch);
        list.append(c.gpa, .{
            .selector = lib.spelling(c.gpa, ch),
            .class_method = ch.kind == CK.objc_class_method_decl,
            .optional = lib.Cursor_isObjCOptional(ch) != 0,
            .line = c.lineOf(ch),
            .result = c.intern(lib.getCursorResultType(ch)),
            .params = ps,
            .variadic = lib.Cursor_isVariadic(ch) != 0,
            .attrs = attrs.items,
            .swift_error = if (ps.len > 0 and c.isErrorOutParam(ps[ps.len - 1].type)) c.swiftError(ch) else "",
            .avail = c.availability(ch),
        }) catch oom();
    }
    return list.items;
}

/// Is `t` (canonically) a pointer to an object pointer, like `NSError **`?
fn isErrorOutParam(c: *Collector, t: Facts.TypeRef) bool {
    const canon = c.types.items[c.types.items[t].canonical];
    if (canon.kind != TK.pointer) return false;
    const pointee = c.types.items[canon.pointee];
    return c.types.items[pointee.canonical].kind == TK.objc_object_pointer;
}

/// `NS_SWIFT_NOTHROW` -> "none"; `__attribute__((swift_error(x)))` -> "x".
fn swiftError(c: *Collector, cur: clang.Cursor) []const u8 {
    const tokens = c.lib.tokenSpellings(c.gpa, cur);
    for (tokens, 0..) |t, i| {
        if (std.mem.eql(u8, t, "NS_SWIFT_NOTHROW")) return "none";
        if (std.mem.eql(u8, t, "swift_error")) {
            if (i + 2 < tokens.len and std.mem.eql(u8, tokens[i + 1], "(")) return tokens[i + 2];
            return "unknown";
        }
    }
    return "";
}

fn availability(c: *Collector, cur: clang.Cursor) Facts.Availability {
    const lib = c.lib;
    var a: Facts.Availability = .{ .state = @enumFromInt(@intFromEnum(lib.getCursorAvailability(cur))) };
    var always_deprecated: c_int = 0;
    var always_unavailable: c_int = 0;
    var buf: [32]clang.PlatformAvailability = undefined;
    const n = lib.getCursorPlatformAvailability(cur, &always_deprecated, null, &always_unavailable, null, &buf, buf.len);
    const count: usize = @intCast(@min(@max(n, 0), buf.len));
    if (n > buf.len) @panic("more than 32 platform availabilities");
    defer for (buf[0..count]) |*p| lib.disposeCXPlatformAvailability(p);
    a.always_deprecated = always_deprecated != 0;
    a.always_unavailable = always_unavailable != 0;
    if (count > 0) {
        const platforms = c.gpa.alloc(Facts.Platform, count) catch oom();
        for (platforms, buf[0..count]) |*p, raw| {
            p.* = .{
                .name = if (lib.getCString(raw.platform)) |s| c.gpa.dupe(u8, std.mem.span(s)) catch oom() else "",
                .introduced = version(raw.introduced),
                .deprecated = version(raw.deprecated),
                .obsoleted = version(raw.obsoleted),
                .unavailable = raw.unavailable != 0,
            };
        }
        a.platforms = platforms;
    }
    return a;
}

fn version(v: clang.Version) Facts.Version {
    return .{ .major = v.major, .minor = v.minor, .subminor = v.subminor };
}

fn isSignedKind(kind: c_int) bool {
    return switch (kind) {
        TK.char_s, TK.schar, TK.wchar, TK.short, TK.int, TK.long, TK.longlong, TK.int128 => true,
        else => false,
    };
}

// ---------------------------------------------------------------------------
// Types

/// Interns `t` and everything reachable from it.
pub fn intern(c: *Collector, t: clang.Type) Facts.TypeRef {
    if (t.kind == TK.invalid) return Facts.invalid_type;
    const k: TypeKey = .{ .kind = t.kind, .ptr = @intFromPtr(t.data[0]) };
    if (c.type_index.get(k)) |r| return r;
    const r: Facts.TypeRef = @intCast(c.types.items.len);
    c.type_index.put(c.gpa, k, r) catch oom();
    c.types.append(c.gpa, .{ .kind = t.kind }) catch oom();

    const lib = c.lib;
    var n: Facts.Type = .{
        .kind = t.kind,
        .spelling = lib.typeSpelling(c.gpa, t),
        .is_const = lib.isConstQualifiedType(t) != 0,
        .is_volatile = lib.isVolatileQualifiedType(t) != 0,
        .is_restrict = lib.isRestrictQualifiedType(t) != 0,
        .size = lib.Type_getSizeOf(t),
        .alignment = lib.Type_getAlignOf(t),
    };
    n.canonical = c.intern(lib.getCanonicalType(t));
    n.pointee = c.intern(lib.getPointeeType(t));
    // libclang answers function queries through sugar too (a typedef of a
    // function type has a result type), so record them wherever they apply.
    n.result = c.intern(lib.getResultType(t));
    if (n.result != Facts.invalid_type) {
        const na: usize = @intCast(@max(0, lib.getNumArgTypes(t)));
        const ps = c.gpa.alloc(Facts.TypeRef, na) catch oom();
        for (ps, 0..) |*p, i| p.* = c.intern(lib.getArgType(t, @intCast(i)));
        n.params = ps;
        n.variadic = lib.isFunctionTypeVariadic(t) != 0;
    }
    switch (t.kind) {
        TK.attributed, TK.unexposed => {
            n.nullability = @enumFromInt(@intFromEnum(lib.Type_getNullability(t)));
            n.modified = c.intern(lib.Type_getModifiedType(t));
        },
        TK.elaborated => n.named = c.intern(lib.Type_getNamedType(t)),
        TK.typedef => {
            n.typedef_name = lib.str(c.gpa, lib.getTypedefName(t));
            const d = lib.getTypeDeclaration(t);
            n.decl = c.keyOf(d);
            if (!lib.isNull(d)) n.underlying = c.intern(lib.getTypedefDeclUnderlyingType(d));
        },
        TK.record, TK.@"enum" => {
            const d = lib.getTypeDeclaration(t);
            n.decl = c.keyOf(d);
            if (n.decl.len > 0) {
                const def = lib.getCursorDefinition(d);
                c.referenced.put(c.gpa, n.decl, if (lib.isNull(def)) d else def) catch oom();
            }
        },
        TK.objc_interface, TK.objc_type_param => n.decl = c.keyOf(lib.getTypeDeclaration(t)),
        TK.objc_object => {
            n.base = c.intern(lib.Type_getObjCObjectBaseType(t));
            const np = lib.Type_getNumObjCProtocolRefs(t);
            const protocols = c.gpa.alloc([]const u8, np) catch oom();
            for (protocols, 0..) |*p, i| p.* = c.keyOf(lib.Type_getObjCProtocolDecl(t, @intCast(i)));
            n.protocols = protocols;
            const na = lib.Type_getNumObjCTypeArgs(t);
            const args = c.gpa.alloc(Facts.TypeRef, na) catch oom();
            for (args, 0..) |*a, i| a.* = c.intern(lib.Type_getObjCTypeArg(t, @intCast(i)));
            n.type_args = args;
        },
        TK.constant_array, TK.incomplete_array, TK.variable_array, TK.dependent_sized_array => {
            n.element = c.intern(lib.getArrayElementType(t));
            n.count = lib.getArraySize(t);
        },
        TK.vector, TK.ext_vector, TK.complex => {
            n.element = c.intern(lib.getElementType(t));
            n.count = lib.getNumElements(t);
        },
        TK.atomic => n.value = c.intern(lib.Type_getValueType(t)),
        else => {},
    }
    c.types.items[r] = n;
    return r;
}
