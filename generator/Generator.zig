//! Turns a parsed libclang translation unit into Zig source files, one per
//! framework, in the style of vulkan-zig: prefixes stripped, Zig naming,
//! enums as `enum`, NS_OPTIONS as packed structs, nullability as optionals,
//! `NSError **` as error unions, and object parameters that accept subclasses.

const std = @import("std");
const Allocator = std.mem.Allocator;
const clang = @import("clang.zig");
const naming = @import("naming.zig");
const Overrides = @import("Overrides.zig");
const CK = clang.CursorKind;
const TK = clang.TypeKind;

const Generator = @This();

fn oom() noreturn {
    @panic("out of memory");
}

pub const umbrella_file_name = "darwin_zig_umbrella.m";

// ---------------------------------------------------------------------------
// Output buffers

pub const Buf = struct {
    gpa: Allocator,
    list: std.ArrayList(u8) = .empty,

    pub fn write(b: *Buf, s: []const u8) void {
        b.list.appendSlice(b.gpa, s) catch oom();
    }

    pub fn print(b: *Buf, comptime format: []const u8, args: anytype) void {
        b.write(std.fmt.allocPrint(b.gpa, format, args) catch oom());
    }

    pub fn items(b: *const Buf) []const u8 {
        return b.list.items;
    }
};

const FileOut = struct {
    stem: []const u8,
    framework: []const u8,
    body: Buf,
    externs: Buf,
    /// Every file-level name that is (or may be) declared in this file.
    names: std.StringHashMapUnmanaged(void) = .empty,
    /// Other generated files referenced from this one.
    imports: std.StringArrayHashMapUnmanaged(void) = .empty,
};

// ---------------------------------------------------------------------------
// Collected declarations

const DeclKind = enum { class, protocol, record, @"enum", typedef, function, variable };

const Decl = struct {
    kind: DeclKind,
    cursor: clang.Cursor,
    c_name: []const u8,
    file: []const u8,
    framework: []const u8,
    /// Declared in a framework the user asked for (emitted in full).
    requested: bool,
    anonymous: bool = false,
    zig_name: []const u8 = "",
    queued: bool = false,
    /// For a typedef that just names a struct/enum: the tag decl it names.
    absorbed_by: ?u32 = null,
    /// For a struct/enum named through a typedef: the typedef's name.
    typedef_name: ?[]const u8 = null,
    /// For anonymous enums: names of the emitted constants.
    const_names: []const []const u8 = &.{},
};

const Loc = struct {
    framework: []const u8 = "",
    stem: []const u8 = "",
    skip: bool = true,
};

gpa: Allocator,
lib: *const clang.Lib,
overrides: *const Overrides,
requested: []const []const u8,
/// Availability platform name: "macos", "ios", ...
platform: []const u8,

decls: std.ArrayList(Decl) = .empty,
by_usr: std.StringHashMapUnmanaged(u32) = .empty,
/// Class USR -> categories (from requested frameworks) extending it.
categories: std.StringHashMapUnmanaged(std.ArrayList(clang.Cursor)) = .empty,
files: std.StringArrayHashMapUnmanaged(*FileOut) = .empty,
file_locs: std.AutoHashMapUnmanaged(usize, Loc) = .empty,
queue: std.ArrayList(u32) = .empty,
cur: *FileOut = undefined,

pub fn init(gpa: Allocator, lib: *const clang.Lib, overrides: *const Overrides, requested: []const []const u8, platform: []const u8) Generator {
    return .{ .gpa = gpa, .lib = lib, .overrides = overrides, .requested = requested, .platform = platform };
}

fn isRequested(g: *const Generator, framework: []const u8) bool {
    for (g.requested) |r| {
        if (std.ascii.eqlIgnoreCase(r, framework)) return true;
    }
    return false;
}

fn concat(g: *Generator, parts: []const []const u8) []const u8 {
    return std.mem.concat(g.gpa, u8, parts) catch oom();
}

fn fmt(g: *Generator, comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(g.gpa, f, args) catch oom();
}

fn boolStr(b: bool) []const u8 {
    return if (b) "true" else "false";
}

// ---------------------------------------------------------------------------
// Framework prefixes

const PrefixEntry = struct { framework: []const u8, prefixes: []const []const u8 };

const prefix_table = [_]PrefixEntry{
    .{ .framework = "Foundation", .prefixes = &.{"NS"} },
    .{ .framework = "AppKit", .prefixes = &.{"NS"} },
    .{ .framework = "UIKit", .prefixes = &.{ "UI", "NS" } },
    .{ .framework = "CoreData", .prefixes = &.{"NS"} },
    .{ .framework = "CoreGraphics", .prefixes = &.{"CG"} },
    .{ .framework = "CoreFoundation", .prefixes = &.{"CF"} },
    .{ .framework = "QuartzCore", .prefixes = &.{ "CA", "CV" } },
    .{ .framework = "CoreVideo", .prefixes = &.{"CV"} },
    .{ .framework = "CoreText", .prefixes = &.{"CT"} },
    .{ .framework = "CoreImage", .prefixes = &.{"CI"} },
    .{ .framework = "CoreMedia", .prefixes = &.{"CM"} },
    .{ .framework = "ImageIO", .prefixes = &.{"CG"} },
    .{ .framework = "Metal", .prefixes = &.{"MTL"} },
    .{ .framework = "MetalKit", .prefixes = &.{"MTK"} },
    .{ .framework = "MetalPerformanceShaders", .prefixes = &.{"MPS"} },
    .{ .framework = "AVFoundation", .prefixes = &.{"AV"} },
    .{ .framework = "WebKit", .prefixes = &.{"WK"} },
    .{ .framework = "GameController", .prefixes = &.{"GC"} },
    .{ .framework = "SpriteKit", .prefixes = &.{"SK"} },
    .{ .framework = "SceneKit", .prefixes = &.{"SCN"} },
    .{ .framework = "MapKit", .prefixes = &.{"MK"} },
    .{ .framework = "CoreLocation", .prefixes = &.{"CL"} },
    .{ .framework = "CoreML", .prefixes = &.{"ML"} },
    .{ .framework = "Vision", .prefixes = &.{"VN"} },
    .{ .framework = "Security", .prefixes = &.{"Sec"} },
    .{ .framework = "IOSurface", .prefixes = &.{"IOSurface"} },
    .{ .framework = "IOKit", .prefixes = &.{"IO"} },
    .{ .framework = "UserNotifications", .prefixes = &.{"UN"} },
    .{ .framework = "StoreKit", .prefixes = &.{"SK"} },
    .{ .framework = "CoreAudio", .prefixes = &.{"Audio"} },
    .{ .framework = "AudioToolbox", .prefixes = &.{"Audio"} },
};

fn prefixesFor(framework: []const u8) []const []const u8 {
    for (prefix_table) |e| {
        if (std.mem.eql(u8, e.framework, framework)) return e.prefixes;
    }
    return &.{};
}

// ---------------------------------------------------------------------------
// Pass 1: collect declarations

fn ensureFile(g: *Generator, stem: []const u8, framework: []const u8) void {
    const gop = g.files.getOrPut(g.gpa, stem) catch oom();
    if (gop.found_existing) return;
    const f = g.gpa.create(FileOut) catch oom();
    f.* = .{ .stem = stem, .framework = framework, .body = .{ .gpa = g.gpa }, .externs = .{ .gpa = g.gpa } };
    gop.value_ptr.* = f;
}

fn location(g: *Generator, c: clang.Cursor) Loc {
    var file: clang.File = null;
    g.lib.getFileLocation(g.lib.getCursorLocation(c), &file, null, null, null);
    const f = file orelse return .{};
    const key = @intFromPtr(f);
    if (g.file_locs.get(key)) |l| return l;
    const path = g.lib.str(g.gpa, g.lib.getFileName(file));
    const l = g.classifyPath(path);
    g.file_locs.put(g.gpa, key, l) catch oom();
    return l;
}

fn classifyPath(g: *Generator, path: []const u8) Loc {
    if (std.mem.endsWith(u8, path, umbrella_file_name)) return .{};
    var framework: []const u8 = "System";
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.endsWith(u8, part, ".framework")) framework = part[0 .. part.len - ".framework".len];
    }
    // NSObject and NSInteger live in libobjc's headers but are Foundation API.
    if (std.mem.endsWith(u8, path, "/usr/include/objc/NSObject.h") or
        std.mem.endsWith(u8, path, "/usr/include/objc/NSObjCRuntime.h")) framework = "Foundation";
    // Newer SDKs declare CGRect and friends in CoreFoundation; keep them in CoreGraphics.
    if (std.mem.endsWith(u8, path, "/CFCGTypes.h")) framework = "CoreGraphics";
    var stem: []const u8 = std.ascii.allocLowerString(g.gpa, framework) catch oom();
    if (naming.needsEscape(stem)) stem = g.concat(&.{ "fw_", stem });
    return .{ .framework = framework, .stem = stem, .skip = false };
}

pub fn collect(g: *Generator, tu: clang.Cursor) void {
    const lib = g.lib;
    for (lib.children(g.gpa, tu)) |c| {
        const kind: DeclKind = switch (c.kind) {
            CK.objc_interface_decl => .class,
            CK.objc_protocol_decl => .protocol,
            CK.struct_decl, CK.union_decl => .record,
            CK.enum_decl => .@"enum",
            CK.typedef_decl => .typedef,
            CK.function_decl => .function,
            CK.var_decl => .variable,
            CK.objc_category_decl => {
                g.addCategory(c);
                continue;
            },
            else => continue,
        };
        const loc = g.location(c);
        if (loc.skip) continue;
        const usr = lib.usr(g.gpa, c);
        if (usr.len == 0) continue;
        const is_def = lib.isCursorDefinition(c) != 0;
        if (g.by_usr.get(usr)) |idx| {
            // Prefer the definition over forward declarations.
            const d = &g.decls.items[idx];
            if (is_def and lib.isCursorDefinition(d.cursor) == 0) d.cursor = c;
            continue;
        }
        if (kind == .protocol and !is_def) continue;
        const anonymous = (kind == .record or kind == .@"enum") and lib.Cursor_isAnonymous(c) != 0;
        g.by_usr.put(g.gpa, usr, @intCast(g.decls.items.len)) catch oom();
        g.decls.append(g.gpa, .{
            .kind = kind,
            .cursor = c,
            .c_name = if (anonymous) "" else lib.spelling(g.gpa, c),
            .file = loc.stem,
            .framework = loc.framework,
            .requested = g.isRequested(loc.framework),
            .anonymous = anonymous,
        }) catch oom();
        g.ensureFile(loc.stem, loc.framework);
    }
    g.absorbTypedefs();
}

fn addCategory(g: *Generator, c: clang.Cursor) void {
    const loc = g.location(c);
    if (loc.skip or !g.isRequested(loc.framework)) return;
    for (g.lib.children(g.gpa, c)) |ch| {
        if (ch.kind != CK.objc_class_ref) continue;
        const class_usr = g.lib.usr(g.gpa, g.lib.getCursorReferenced(ch));
        const gop = g.categories.getOrPut(g.gpa, class_usr) catch oom();
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        gop.value_ptr.append(g.gpa, c) catch oom();
        return;
    }
}

/// `typedef struct _NSRange {...} NSRange;` and `typedef NS_ENUM(...)`: the
/// typedef and the tag become one Zig declaration named after the typedef.
fn absorbTypedefs(g: *Generator) void {
    const lib = g.lib;
    for (g.decls.items) |*d| {
        if (d.kind != .typedef) continue;
        var n: clang.Nullability = .invalid;
        const u = lib.desugar(lib.getTypedefDeclUnderlyingType(d.cursor), &n);
        if (u.kind != TK.record and u.kind != TK.@"enum") continue;
        const tag = lib.getTypeDeclaration(u);
        const tidx = g.by_usr.get(lib.usr(g.gpa, tag)) orelse continue;
        const t = &g.decls.items[tidx];
        if (t.typedef_name != null) continue;
        const same = t.c_name.len == 0 or
            std.mem.eql(u8, t.c_name, d.c_name) or
            (std.mem.startsWith(u8, t.c_name, "_") and std.mem.eql(u8, trimUnderscores(t.c_name), d.c_name));
        if (!same) continue;
        t.typedef_name = d.c_name;
        t.anonymous = false;
        d.absorbed_by = tidx;
    }
}

fn trimUnderscores(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and s[i] == '_') i += 1;
    return s[i..];
}

// ---------------------------------------------------------------------------
// Pass 2: names

fn claim(f: *FileOut, gpa: Allocator, want: []const u8, alt: []const u8, fallback: []const u8) []const u8 {
    const candidates = [_][]const u8{ want, alt, fallback };
    for (candidates) |cand| {
        if (cand.len == 0) continue;
        if (!f.names.contains(cand)) {
            f.names.put(gpa, cand, {}) catch oom();
            return cand;
        }
    }
    var k: usize = 2;
    while (true) : (k += 1) {
        const cand = std.fmt.allocPrint(gpa, "{s}{d}", .{ want, k }) catch oom();
        if (!f.names.contains(cand)) {
            f.names.put(gpa, cand, {}) catch oom();
            return cand;
        }
    }
}

fn assignNames(g: *Generator) void {
    // Names every file needs for itself.
    for (g.files.values()) |f| {
        f.names.put(g.gpa, "objc", {}) catch oom();
        f.names.put(g.gpa, "__externs", {}) catch oom();
        for (g.files.keys()) |stem| f.names.put(g.gpa, stem, {}) catch oom();
    }
    const order = [_]DeclKind{ .class, .record, .@"enum", .typedef, .protocol, .function, .variable };
    for (order) |kind| {
        for (g.decls.items) |*d| {
            if (d.kind != kind or d.absorbed_by != null) continue;
            const f = g.files.get(d.file).?;
            if (d.anonymous) {
                if (d.kind == .@"enum" and d.requested) g.nameAnonymousEnum(d, f);
                continue;
            }
            const base = d.typedef_name orelse d.c_name;
            const stripped = naming.stripPrefix(base, prefixesFor(d.framework));
            const want = switch (d.kind) {
                .class, .record, .@"enum", .typedef, .protocol => naming.pascal(g.gpa, stripped),
                .function => naming.camel(g.gpa, stripped),
                .variable => naming.snake(g.gpa, stripped),
            };
            const alt = if (d.kind == .protocol) g.concat(&.{ want, "Protocol" }) else "";
            d.zig_name = claim(f, g.gpa, want, alt, base);
        }
    }
}

fn nameAnonymousEnum(g: *Generator, d: *Decl, f: *FileOut) void {
    var names: std.ArrayList([]const u8) = .empty;
    for (g.lib.children(g.gpa, d.cursor)) |ch| {
        if (ch.kind != CK.enum_constant_decl) continue;
        if (g.lib.getCursorAvailability(ch) == .not_available) continue;
        const raw = g.lib.spelling(g.gpa, ch);
        const want = naming.snake(g.gpa, naming.stripPrefix(raw, prefixesFor(d.framework)));
        names.append(g.gpa, claim(f, g.gpa, want, "", raw)) catch oom();
    }
    d.const_names = names.items;
}

// ---------------------------------------------------------------------------
// Pass 3: emit

pub fn run(g: *Generator) void {
    g.assignNames();
    for (g.decls.items, 0..) |d, i| {
        if (!d.requested or d.absorbed_by != null) continue;
        if (g.lib.getCursorAvailability(d.cursor) == .not_available) continue;
        if (d.anonymous and d.kind != .@"enum") continue;
        g.enqueue(@intCast(i));
    }
    var qi: usize = 0;
    while (qi < g.queue.items.len) : (qi += 1) {
        g.renderDecl(g.queue.items[qi]);
    }
}

fn enqueue(g: *Generator, idx: u32) void {
    const d = &g.decls.items[idx];
    if (d.queued) return;
    d.queued = true;
    g.queue.append(g.gpa, idx) catch oom();
}

fn lookup(g: *Generator, c: clang.Cursor) ?u32 {
    if (g.lib.isNull(c)) return null;
    const u = g.lib.usr(g.gpa, c);
    if (u.len == 0) return null;
    return g.by_usr.get(u);
}

/// A reference to a declaration from the current file, queueing it for
/// emission if it hasn't been yet.
fn refIdx(g: *Generator, idx: u32) []const u8 {
    const d = g.decls.items[idx];
    if (d.absorbed_by) |t| return g.refIdx(t);
    g.enqueue(idx);
    const name = naming.ident(g.gpa, d.zig_name);
    if (std.mem.eql(u8, d.file, g.cur.stem)) return name;
    g.cur.imports.put(g.gpa, d.file, {}) catch oom();
    // Through the root module rather than a file-level alias, which a member
    // with the same name (`-[CWNetwork security]`) would make ambiguous.
    return g.concat(&.{ "darwin.", d.file, ".", name });
}

fn renderDecl(g: *Generator, idx: u32) void {
    const d = g.decls.items[idx];
    g.cur = g.files.get(d.file).?;
    switch (d.kind) {
        .class => g.renderClass(idx),
        .protocol => g.renderProtocol(idx),
        .record => g.renderRecord(idx),
        .@"enum" => if (d.anonymous) g.renderAnonymousEnum(idx) else g.renderEnum(idx),
        .typedef => g.renderTypedef(idx),
        .function => g.renderFunction(idx),
        .variable => g.renderVariable(idx),
    }
}

// ---------------------------------------------------------------------------
// Types

const Obj = struct {
    /// Zig type the pointer points to, e.g. "foundation.String", "Self", "objc.Object".
    target: []const u8,
    nullable: bool,
    is_string: bool,
};

const Ty = union(enum) {
    void,
    /// Objective-C BOOL: `bool` in the nice API, `objc.BOOL` at the ABI level.
    objc_bool,
    /// Used as-is in both the nice API and the ABI.
    plain: []const u8,
    /// An object pointer.
    object: Obj,
    unsupported: []const u8,
};

fn abi(g: *Generator, t: Ty) []const u8 {
    return switch (t) {
        .void => "void",
        .objc_bool => "objc.BOOL",
        .plain => |p| p,
        .object => |o| g.concat(&.{ "?*", o.target }),
        .unsupported => |u| u,
    };
}

fn builtinName(kind: c_int) ?[]const u8 {
    return switch (kind) {
        TK.bool_type => "bool",
        TK.char_u, TK.char_s, TK.uchar => "u8",
        TK.schar => "i8",
        TK.char16 => "u16",
        TK.char32 => "u32",
        TK.wchar => "i32",
        TK.short => "c_short",
        TK.ushort => "c_ushort",
        TK.int => "c_int",
        TK.uint => "c_uint",
        TK.long => "c_long",
        TK.ulong => "c_ulong",
        TK.longlong => "c_longlong",
        TK.ulonglong => "c_ulonglong",
        TK.int128 => "i128",
        TK.uint128 => "u128",
        TK.float => "f32",
        TK.double => "f64",
        TK.longdouble => "c_longdouble",
        TK.half, TK.float16 => "f16",
        else => null,
    };
}

fn isSignedKind(kind: c_int) bool {
    return switch (kind) {
        TK.char_s, TK.schar, TK.wchar, TK.short, TK.int, TK.long, TK.longlong, TK.int128 => true,
        else => false,
    };
}

/// Typedefs mapped straight to Zig types.
fn fixedTypedef(name: []const u8) ?[]const u8 {
    const Entry = struct { []const u8, []const u8 };
    const table = [_]Entry{
        .{ "int8_t", "i8" },         .{ "int16_t", "i16" },     .{ "int32_t", "i32" },   .{ "int64_t", "i64" },
        .{ "uint8_t", "u8" },        .{ "uint16_t", "u16" },    .{ "uint32_t", "u32" },  .{ "uint64_t", "u64" },
        .{ "size_t", "usize" },      .{ "ssize_t", "isize" },   .{ "intptr_t", "isize" }, .{ "uintptr_t", "usize" },
        .{ "ptrdiff_t", "isize" },   .{ "NSInteger", "isize" }, .{ "NSUInteger", "usize" }, .{ "CGFloat", "f64" },
        .{ "CFIndex", "isize" },     .{ "UInt8", "u8" },        .{ "SInt8", "i8" },      .{ "UInt16", "u16" },
        .{ "SInt16", "i16" },        .{ "UInt32", "u32" },      .{ "SInt32", "i32" },    .{ "UInt64", "u64" },
        .{ "SInt64", "i64" },        .{ "Float32", "f32" },     .{ "Float64", "f64" },   .{ "unichar", "u16" },
        .{ "UniChar", "u16" },       .{ "OSStatus", "i32" },
    };
    for (table) |e| {
        if (std.mem.eql(u8, e[0], name)) return e[1];
    }
    return null;
}

fn withNullability(g: *Generator, t: Ty, nullable: bool) Ty {
    switch (t) {
        .object => |o| {
            var o2 = o;
            o2.nullable = nullable;
            return .{ .object = o2 };
        },
        .plain => |p| {
            const bare = if (p.len > 0 and p[0] == '?') p[1..] else p;
            return .{ .plain = if (nullable) g.concat(&.{ "?", bare }) else bare };
        },
        else => return t,
    }
}

/// Classifies a C type. `self_ty` is what `instancetype` means here.
fn classify(g: *Generator, t_in: clang.Type, self_ty: []const u8) Ty {
    const lib = g.lib;
    var n: clang.Nullability = .invalid;
    const t = lib.desugar(t_in, &n);
    const nullable = n != .nonnull;
    switch (t.kind) {
        TK.void_type => return .void,
        TK.typedef => return g.classifyTypedef(t, n, self_ty),
        TK.objc_object_pointer => return g.classifyObjectPointer(t, nullable),
        TK.objc_id, TK.objc_type_param => return .{ .object = .{ .target = "objc.Object", .nullable = nullable, .is_string = false } },
        TK.objc_class => return .{ .plain = if (nullable) "?*objc.Class" else "*objc.Class" },
        TK.objc_sel => return .{ .plain = if (nullable) "?objc.SEL" else "objc.SEL" },
        TK.pointer => return g.classifyPointer(t, nullable, self_ty),
        TK.block_pointer => return g.classifyBlock(t, nullable, self_ty),
        TK.record, TK.@"enum" => return g.classifyTag(t),
        TK.constant_array => {
            const elem = g.classify(lib.getArrayElementType(t), self_ty);
            if (elem == .unsupported) return elem;
            return .{ .plain = g.fmt("[{d}]{s}", .{ lib.getArraySize(t), g.abi(elem) }) };
        },
        TK.incomplete_array => {
            const elem = g.classify(lib.getArrayElementType(t), self_ty);
            if (elem == .unsupported) return elem;
            return .{ .plain = g.concat(&.{ "[*]", g.abi(elem) }) };
        },
        TK.complex => {
            const elem = g.classify(lib.getElementType(t), self_ty);
            if (elem != .plain) return .{ .unsupported = lib.typeSpelling(g.gpa, t) };
            return .{ .plain = g.fmt("objc.Complex({s})", .{elem.plain}) };
        },
        TK.vector, TK.ext_vector => {
            const elem = g.classify(lib.getElementType(t), self_ty);
            if (elem != .plain) return .{ .unsupported = lib.typeSpelling(g.gpa, t) };
            return .{ .plain = g.fmt("@Vector({d}, {s})", .{ lib.getNumElements(t), elem.plain }) };
        },
        TK.function_proto, TK.function_no_proto => {
            const f = g.fnType(t, self_ty) orelse return .{ .unsupported = lib.typeSpelling(g.gpa, t) };
            return .{ .plain = f };
        },
        else => {
            if (builtinName(t.kind)) |b| return .{ .plain = b };
            return .{ .unsupported = lib.typeSpelling(g.gpa, t) };
        },
    }
}

/// Classifies a parameter type. Array parameters decay to pointers, as in C:
/// `uuid_t bytes` is `*[16]u8`, `NSRect rects[]` is `[*]Rect`.
fn classifyParam(g: *Generator, t_in: clang.Type) Ty {
    const lib = g.lib;
    var n: clang.Nullability = .invalid;
    const t = lib.desugar(t_in, &n);
    const canon = lib.getCanonicalType(t);
    if (canon.kind != TK.constant_array and canon.kind != TK.incomplete_array) return g.classify(t_in, "Self");
    const elem_t = lib.getArrayElementType(canon);
    const elem = g.classify(elem_t, "Self");
    if (elem == .unsupported) return elem;
    const is_const = lib.isConstQualifiedType(t) != 0 or lib.isConstQualifiedType(elem_t) != 0;
    const opt: []const u8 = if (n == .nonnull) "" else "?";
    const constq: []const u8 = if (is_const) "const " else "";
    if (canon.kind == TK.constant_array)
        return .{ .plain = g.fmt("{s}*{s}[{d}]{s}", .{ opt, constq, lib.getArraySize(canon), g.abi(elem) }) };
    return .{ .plain = g.concat(&.{ opt, "[*]", constq, g.abi(elem) }) };
}

fn classifyTypedef(g: *Generator, t: clang.Type, n: clang.Nullability, self_ty: []const u8) Ty {
    const lib = g.lib;
    const name = lib.str(g.gpa, lib.getTypedefName(t));
    if (std.mem.eql(u8, name, "BOOL")) return .objc_bool;
    if (std.mem.eql(u8, name, "instancetype"))
        return .{ .object = .{ .target = self_ty, .nullable = n != .nonnull, .is_string = false } };
    if (fixedTypedef(name)) |z| return .{ .plain = z };

    const canon = lib.getCanonicalType(t);
    if (canon.kind == TK.void_type) return .void;

    const decl = lib.getTypeDeclaration(t);
    const underlying = lib.getTypedefDeclUnderlyingType(decl);
    // Numeric typedef chains (NSStringEncoding -> NSUInteger -> unsigned long)
    // resolve to the first well-known name, else the builtin.
    if (builtinName(canon.kind)) |b| {
        if (lib.isNull(decl)) return .{ .plain = b };
        return g.classify(underlying, self_ty);
    }
    switch (canon.kind) {
        // Object, class, selector and block typedefs are looked through so the
        // nice API (subclass-accepting parameters, strings) still applies.
        TK.objc_object_pointer, TK.objc_id, TK.objc_class, TK.objc_sel, TK.block_pointer => {
            const inner = g.classify(underlying, self_ty);
            if (n == .invalid) return inner;
            return g.withNullability(inner, n != .nonnull);
        },
        else => {},
    }
    const idx = g.lookup(decl) orelse return g.classify(underlying, self_ty);
    const ref = g.refIdx(idx);
    if (canon.kind == TK.pointer) {
        return .{ .plain = if (n == .nonnull) ref else g.concat(&.{ "?", ref }) };
    }
    return .{ .plain = ref };
}

fn classifyObjectPointer(g: *Generator, t: clang.Type, nullable: bool) Ty {
    const lib = g.lib;
    // `__kindof NSWindow *` has an attributed pointee; look through it.
    var pn: clang.Nullability = .invalid;
    const pointee = lib.desugar(lib.getPointeeType(t), &pn);
    var base = pointee;
    if (pointee.kind == TK.objc_object) base = lib.Type_getObjCObjectBaseType(pointee);
    switch (base.kind) {
        TK.objc_interface => {
            const idx = g.lookup(lib.getTypeDeclaration(base)) orelse
                return .{ .object = .{ .target = "objc.Object", .nullable = nullable, .is_string = false } };
            const is_string = std.mem.eql(u8, g.decls.items[idx].c_name, "NSString");
            return .{ .object = .{ .target = g.refIdx(idx), .nullable = nullable, .is_string = is_string } };
        },
        TK.objc_class => return .{ .plain = if (nullable) "?*objc.Class" else "*objc.Class" },
        else => {
            // id<SomeProtocol>: use the protocol type when there's exactly one.
            if (pointee.kind == TK.objc_object and lib.Type_getNumObjCProtocolRefs(pointee) == 1) {
                const proto = lib.Type_getObjCProtocolDecl(pointee, 0);
                if (g.lookup(proto)) |idx| {
                    if (!std.mem.eql(u8, g.decls.items[idx].c_name, "NSObject"))
                        return .{ .object = .{ .target = g.refIdx(idx), .nullable = nullable, .is_string = false } };
                }
            }
            return .{ .object = .{ .target = "objc.Object", .nullable = nullable, .is_string = false } };
        },
    }
}

fn classifyPointer(g: *Generator, t: clang.Type, nullable: bool, self_ty: []const u8) Ty {
    const lib = g.lib;
    const pointee_raw = lib.getPointeeType(t);
    var cn: clang.Nullability = .invalid;
    const is_const = lib.isConstQualifiedType(pointee_raw) != 0 or lib.isConstQualifiedType(lib.desugar(pointee_raw, &cn)) != 0;
    const canon = lib.getCanonicalType(pointee_raw);
    const opt: []const u8 = if (nullable) "?" else "";
    const constq: []const u8 = if (is_const) "const " else "";

    if (is_const and (canon.kind == TK.char_s or canon.kind == TK.char_u))
        return .{ .plain = g.concat(&.{ opt, "[*:0]const u8" }) };
    if (canon.kind == TK.void_type)
        return .{ .plain = g.concat(&.{ opt, "*", constq, "anyopaque" }) };
    if (canon.kind == TK.function_proto or canon.kind == TK.function_no_proto) {
        var pn: clang.Nullability = .invalid;
        const f = g.fnType(lib.desugar(pointee_raw, &pn), self_ty) orelse
            return .{ .unsupported = lib.typeSpelling(g.gpa, t) };
        return .{ .plain = g.concat(&.{ opt, "*const ", f }) };
    }
    const inner = g.classify(pointee_raw, self_ty);
    switch (inner) {
        .unsupported => return inner,
        .void => return .{ .plain = g.concat(&.{ opt, "*", constq, "anyopaque" }) },
        else => {},
    }
    // `const T *` of a plain value is most often an input array.
    const many = is_const and builtinName(canon.kind) != null;
    return .{ .plain = g.concat(&.{ opt, if (many) "[*]" else "*", constq, g.abi(inner) }) };
}

fn classifyBlock(g: *Generator, t: clang.Type, nullable: bool, self_ty: []const u8) Ty {
    const lib = g.lib;
    var pn: clang.Nullability = .invalid;
    const proto = lib.desugar(lib.getPointeeType(t), &pn);
    const ret = g.classify(lib.getResultType(proto), self_ty);
    if (ret == .unsupported) return ret;
    var b: Buf = .{ .gpa = g.gpa };
    if (nullable) b.write("?");
    b.write("*const objc.Block(fn (");
    const count: usize = @intCast(@max(0, lib.getNumArgTypes(proto)));
    for (0..count) |i| {
        const a = g.classify(lib.getArgType(proto, @intCast(i)), self_ty);
        if (a == .unsupported) return a;
        if (i != 0) b.write(", ");
        b.write(g.abi(a));
    }
    b.print(") {s})", .{g.abi(ret)});
    return .{ .plain = b.items() };
}

/// `fn (A, B) callconv(.c) R` for a function type.
fn fnType(g: *Generator, proto: clang.Type, self_ty: []const u8) ?[]const u8 {
    const lib = g.lib;
    const ret = g.classify(lib.getResultType(proto), self_ty);
    if (ret == .unsupported) return null;
    var b: Buf = .{ .gpa = g.gpa };
    b.write("fn (");
    const count: usize = if (proto.kind == TK.function_proto) @intCast(@max(0, lib.getNumArgTypes(proto))) else 0;
    for (0..count) |i| {
        const a = g.classify(lib.getArgType(proto, @intCast(i)), self_ty);
        if (a == .unsupported) return null;
        if (i != 0) b.write(", ");
        b.write(g.abi(a));
    }
    if (proto.kind == TK.function_proto and lib.isFunctionTypeVariadic(proto) != 0) {
        b.write(if (count == 0) "..." else ", ...");
    }
    b.print(") callconv(.c) {s}", .{g.abi(ret)});
    return b.items();
}

fn classifyTag(g: *Generator, t: clang.Type) Ty {
    const lib = g.lib;
    var decl = lib.getTypeDeclaration(t);
    const def = lib.getCursorDefinition(decl);
    if (!lib.isNull(def)) decl = def;
    if (g.lookup(decl)) |idx| {
        const d = g.decls.items[idx];
        if (!d.anonymous) return .{ .plain = g.refIdx(idx) };
    }
    // Anonymous: inline the struct/union, or use the enum's integer type.
    if (t.kind == TK.@"enum") {
        const it = g.classify(lib.getEnumDeclIntegerType(decl), "Self");
        return if (it == .plain) it else .{ .plain = "c_int" };
    }
    if (lib.isNull(def)) return .{ .plain = "anyopaque" };
    return .{ .plain = g.recordBody(def, 0) };
}

// ---------------------------------------------------------------------------
// Docs

fn availabilityDoc(g: *Generator, c: clang.Cursor) ?[]const u8 {
    const lib = g.lib;
    var avail: [8]clang.PlatformAvailability = undefined;
    var always_deprecated: c_int = 0;
    const n = lib.getCursorPlatformAvailability(c, &always_deprecated, null, null, null, &avail, avail.len);
    const count: usize = @intCast(@min(@max(n, 0), avail.len));
    defer for (avail[0..count]) |*a| lib.disposeCXPlatformAvailability(a);
    for (avail[0..count]) |a| {
        const p = lib.getCString(a.platform) orelse continue;
        const plat = std.mem.span(p);
        const matches = std.mem.eql(u8, plat, g.platform) or
            (std.mem.eql(u8, g.platform, "macos") and std.mem.eql(u8, plat, "macosx"));
        if (!matches) continue;
        var b: Buf = .{ .gpa = g.gpa };
        if (a.introduced.major > 0) b.print("{s} {d}.{d}+", .{ g.platform, a.introduced.major, @max(a.introduced.minor, 0) });
        if (a.deprecated.major > 0) {
            if (b.items().len > 0) b.write(", ");
            b.print("deprecated in {d}.{d}", .{ a.deprecated.major, @max(a.deprecated.minor, 0) });
        }
        if (b.items().len > 0) return b.items();
    }
    if (always_deprecated != 0) return "deprecated";
    return null;
}

fn writeDeclDoc(g: *Generator, out: *Buf, indent: []const u8, c_name: []const u8, c: clang.Cursor) void {
    out.print("{s}/// `{s}`", .{ indent, c_name });
    if (g.availabilityDoc(c)) |a| out.print(" ({s})", .{a});
    out.write("\n");
}

// ---------------------------------------------------------------------------
// Classes and protocols

const Method = struct {
    cursor: clang.Cursor,
    selector: []const u8,
    is_class: bool,
    optional: bool,
    inherited_from: ?[]const u8,
    name: []const u8 = "",
    static_init: bool = false,
    error_transform: bool = false,
};

const MethodSet = struct {
    list: std.ArrayList(Method) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    blocked: std.StringHashMapUnmanaged(void) = .empty,
};

const Filter = enum { all, required };

/// Selectors covered by the helpers every generated class has.
fn isHelperSelector(sel: []const u8) bool {
    const skip = [_][]const u8{ "retain", "release", "autorelease", "retainCount", "dealloc", "class", "self", "zone" };
    for (skip) |s| {
        if (std.mem.eql(u8, s, sel)) return true;
    }
    return false;
}

fn returnsObject(g: *Generator, m: clang.Cursor) bool {
    const canon = g.lib.getCanonicalType(g.lib.getCursorResultType(m));
    return canon.kind == TK.objc_object_pointer or canon.kind == TK.objc_id;
}

fn addMethods(g: *Generator, set: *MethodSet, container: clang.Cursor, filter: Filter, inherited_from: ?[]const u8) void {
    const lib = g.lib;
    for (lib.children(g.gpa, container)) |ch| {
        if (ch.kind != CK.objc_instance_method_decl and ch.kind != CK.objc_class_method_decl) continue;
        const is_class = ch.kind == CK.objc_class_method_decl;
        const sel = lib.spelling(g.gpa, ch);
        const key = g.concat(&.{ if (is_class) "+" else "-", sel });
        if (set.seen.contains(key) or set.blocked.contains(key)) continue;
        if (lib.getCursorAvailability(ch) == .not_available) {
            set.blocked.put(g.gpa, key, {}) catch oom();
            continue;
        }
        const optional = lib.Cursor_isObjCOptional(ch) != 0;
        switch (filter) {
            .all => {},
            .required => if (optional) continue,
        }
        if (isHelperSelector(sel)) continue;
        set.seen.put(g.gpa, key, {}) catch oom();
        set.list.append(g.gpa, .{
            .cursor = ch,
            .selector = sel,
            .is_class = is_class,
            .optional = optional,
            .inherited_from = inherited_from,
        }) catch oom();
    }
}

fn referencedDefinition(g: *Generator, ref: clang.Cursor) ?clang.Cursor {
    const r = g.lib.getCursorReferenced(ref);
    if (g.lib.isNull(r)) return null;
    const d = g.lib.getCursorDefinition(r);
    return if (g.lib.isNull(d)) r else d;
}

fn superclassOf(g: *Generator, class: clang.Cursor) ?clang.Cursor {
    for (g.lib.children(g.gpa, class)) |ch| {
        if (ch.kind == CK.objc_super_class_ref) return g.referencedDefinition(ch);
    }
    return null;
}

fn categoriesOf(g: *Generator, class: clang.Cursor) []const clang.Cursor {
    const u = g.lib.usr(g.gpa, class);
    if (g.categories.get(u)) |list| return list.items;
    return &.{};
}

/// Adds the methods of the protocols `container` adopts (or, for a protocol,
/// extends), recursively. Classes take only `.required` ones.
fn addProtocolMethods(g: *Generator, set: *MethodSet, container: clang.Cursor, filter: Filter, depth: usize) void {
    if (depth > 8) return;
    for (g.lib.children(g.gpa, container)) |ch| {
        if (ch.kind != CK.objc_protocol_ref) continue;
        const proto = g.referencedDefinition(ch) orelse continue;
        g.addMethods(set, proto, filter, null);
        g.addProtocolMethods(set, proto, filter, depth + 1);
    }
}

fn collectClassMethods(g: *Generator, class: clang.Cursor) []Method {
    var set: MethodSet = .{};
    g.addMethods(&set, class, .all, null);
    for (g.categoriesOf(class)) |cat| g.addMethods(&set, cat, .all, null);
    g.addProtocolMethods(&set, class, .required, 0);
    for (g.categoriesOf(class)) |cat| g.addProtocolMethods(&set, cat, .required, 0);
    // Every superclass method is repeated on the subclass so it can be called
    // directly. Methods seen first win, so the subclass's own (possibly
    // narrower or unavailable) declarations take precedence, and
    // `instancetype` becomes the subclass.
    var sup = g.superclassOf(class);
    var guard: usize = 0;
    while (sup) |s| : (sup = g.superclassOf(s)) {
        guard += 1;
        if (guard > 64) break;
        const name = g.lib.spelling(g.gpa, s);
        g.addMethods(&set, s, .all, name);
        for (g.categoriesOf(s)) |cat| g.addMethods(&set, cat, .all, name);
        g.addProtocolMethods(&set, s, .required, 0);
        for (g.categoriesOf(s)) |cat| g.addProtocolMethods(&set, cat, .required, 0);
    }
    return set.list.items;
}

/// Does this method report failure through its return value and a trailing
/// `NSError **`? Same rule as Clang uses for Swift's `throws`: the last
/// parameter is `NSError **` and the method returns `BOOL` or an object,
/// unless the header opts out with `NS_SWIFT_NOTHROW`.
fn isErrorTransform(g: *Generator, m: Method) bool {
    const lib = g.lib;
    const nargs = lib.Cursor_getNumArguments(m.cursor);
    if (nargs <= 0) return false;
    const arg = lib.Cursor_getArgument(m.cursor, @intCast(nargs - 1));
    var n: clang.Nullability = .invalid;
    const t = lib.desugar(lib.getCursorType(arg), &n);
    if (t.kind != TK.pointer) return false;
    var n2: clang.Nullability = .invalid;
    const inner = lib.desugar(lib.getPointeeType(t), &n2);
    if (inner.kind != TK.objc_object_pointer) return false;
    const pointee = lib.getPointeeType(inner);
    if (pointee.kind != TK.objc_interface) return false;
    if (!std.mem.eql(u8, lib.typeSpelling(g.gpa, pointee), "NSError")) return false;
    const rc = lib.getCanonicalType(lib.getCursorResultType(m.cursor));
    const is_bool = rc.kind == TK.bool_type or rc.kind == TK.schar;
    if (!is_bool and rc.kind != TK.objc_object_pointer and rc.kind != TK.objc_id) return false;
    // `NS_SWIFT_NOTHROW` is `__attribute__((swift_error(none)))`: the return
    // value is a real answer (e.g. "is it reachable?"), not a failure flag.
    return !lib.hasToken(g.gpa, m.cursor, "NS_SWIFT_NOTHROW") and !lib.hasToken(g.gpa, m.cursor, "swift_error");
}

const reserved_members = [_][]const u8{ "Self", "Super", "objc_name", "objc_kind", "class", "protocol", "as", "retain", "release", "autorelease", "self", "implement", "Methods" };

/// Picks Zig names for the methods of one container.
fn nameMethods(g: *Generator, methods: []Method, members: *std.StringHashMapUnmanaged(void)) void {
    for (reserved_members) |r| members.put(g.gpa, r, {}) catch oom();
    for (methods) |*m| {
        m.static_init = !m.is_class and naming.isInitFamily(m.selector) and g.returnsObject(m.cursor);
        m.error_transform = g.isErrorTransform(m.*);
    }
    // Names the methods would get without any error-union renaming.
    var plain: std.StringHashMapUnmanaged(void) = .empty;
    for (methods) |m| plain.put(g.gpa, naming.methodName(g.gpa, m.selector, false), {}) catch oom();
    // Instance methods and initializers first so they keep the plain name
    // when a class method has the same selector.
    for ([_]bool{ false, true }) |class_pass| {
        for (methods) |*m| {
            if (m.is_class != class_pass) continue;
            var name = naming.methodName(g.gpa, m.selector, m.error_transform);
            // Like Swift, `fooAndReturnError:` only becomes `foo` if no other
            // method is called that (`commitEditing` vs `commitEditingAndReturnError:`).
            if (m.error_transform and plain.contains(name) and std.mem.endsWith(u8, m.selector, "AndReturnError:"))
                name = naming.methodName(g.gpa, m.selector, false);
            if (members.contains(name) and m.is_class) {
                var buf = g.concat(&.{ "class", name });
                const mutable = g.gpa.dupe(u8, buf) catch oom();
                mutable[5] = std.ascii.toUpper(mutable[5]);
                buf = mutable;
                name = buf;
            }
            while (members.contains(name)) name = g.concat(&.{ name, "_" });
            members.put(g.gpa, name, {}) catch oom();
            m.name = name;
        }
    }
}

fn paramName(g: *Generator, raw: []const u8, index: usize, members: *const std.StringHashMapUnmanaged(void), used: *std.StringHashMapUnmanaged(void)) []const u8 {
    var name = naming.snake(g.gpa, raw);
    if (name.len == 0) name = g.fmt("arg{d}", .{index});
    while (members.contains(name) or g.cur.names.contains(name) or used.contains(name) or std.mem.eql(u8, name, "self")) {
        name = g.concat(&.{ name, "_" });
    }
    used.put(g.gpa, name, {}) catch oom();
    return name;
}

const Param = struct { name: []const u8, ty: Ty };

fn errorTarget(g: *Generator, arg: clang.Cursor) []const u8 {
    var n: clang.Nullability = .invalid;
    const t = g.lib.desugar(g.lib.getCursorType(arg), &n);
    const inner = g.classify(g.lib.getPointeeType(t), "Self");
    return switch (inner) {
        .object => |o| o.target,
        else => "objc.Object",
    };
}

fn renderMethod(g: *Generator, out: *Buf, m: Method, members: *const std.StringHashMapUnmanaged(void), owner_c_name: []const u8) void {
    const lib = g.lib;
    const prefix: []const u8 = if (m.is_class) "+" else "-";
    if (lib.Cursor_isVariadic(m.cursor) != 0) {
        out.print("    // skipped {s}[{s} {s}]: variadic methods are not supported yet\n\n", .{ prefix, owner_c_name, m.selector });
        return;
    }
    const ret = g.classify(lib.getCursorResultType(m.cursor), "Self");
    if (ret == .unsupported) {
        out.print("    // skipped {s}[{s} {s}]: unsupported return type `{s}`\n\n", .{ prefix, owner_c_name, m.selector, ret.unsupported });
        return;
    }
    const nargs: usize = @intCast(@max(0, lib.Cursor_getNumArguments(m.cursor)));
    const nparams = if (m.error_transform) nargs - 1 else nargs;
    var params: std.ArrayList(Param) = .empty;
    var used: std.StringHashMapUnmanaged(void) = .empty;
    for (0..nparams) |i| {
        const a = lib.Cursor_getArgument(m.cursor, @intCast(i));
        const ty = g.classifyParam(lib.getCursorType(a));
        if (ty == .unsupported) {
            out.print("    // skipped {s}[{s} {s}]: unsupported parameter type `{s}`\n\n", .{ prefix, owner_c_name, m.selector, ty.unsupported });
            return;
        }
        if (ty == .void) return;
        const pname = g.paramName(lib.spelling(g.gpa, a), i, members, &used);
        params.append(g.gpa, .{ .name = naming.ident(g.gpa, pname), .ty = ty }) catch oom();
    }
    const err_target = if (m.error_transform)
        g.errorTarget(lib.Cursor_getArgument(m.cursor, @intCast(nargs - 1)))
    else
        "";

    // Ownership: Cocoa naming conventions plus explicit attributes.
    var owned = naming.isOwnedFamily(m.selector) or m.static_init;
    for (lib.children(g.gpa, m.cursor)) |ch| {
        if (ch.kind == CK.ns_returns_retained) owned = true;
        if (ch.kind == CK.ns_returns_not_retained) owned = false;
    }

    // Doc comment.
    out.print("    /// `{s}[{s} {s}]`\n", .{ prefix, m.inherited_from orelse owner_c_name, m.selector });
    if (g.availabilityDoc(m.cursor)) |a| out.print("    /// Availability: {s}\n", .{a});
    if (owned and ret != .void and ret != .objc_bool) out.write("    /// The caller owns the returned object (`release` it when done).\n");
    if (m.static_init) out.write("    /// Allocates and initializes a new instance (`[[Self alloc] init...]`).\n");
    if (m.error_transform) out.write("    /// On failure returns `error.NSError`; see `objc.lastError`.\n");
    if (m.optional) out.write("    /// Optional protocol method: the object may not implement it.\n");

    // Signature.
    const is_static = m.is_class or m.static_init;
    out.print("    pub fn {s}(", .{naming.ident(g.gpa, m.name)});
    var first = true;
    if (!is_static) {
        out.write("self: *Self");
        first = false;
    }
    for (params.items) |p| {
        if (!first) out.write(", ");
        first = false;
        const ty: []const u8 = switch (p.ty) {
            .objc_bool => "bool",
            .object => "anytype",
            .plain => |s| s,
            else => "void",
        };
        out.print("{s}: {s}", .{ p.name, ty });
    }
    const ret_ty: []const u8 = blk: {
        if (m.error_transform) {
            break :blk switch (ret) {
                .object => |o| g.concat(&.{ "objc.Error!*", o.target }),
                else => "objc.Error!void",
            };
        }
        break :blk switch (ret) {
            .void => "void",
            .objc_bool => "bool",
            .object => |o| g.concat(&.{ if (o.nullable) "?*" else "*", o.target }),
            .plain => |s| s,
            .unsupported => unreachable,
        };
    };
    out.print(") {s} {{\n", .{ret_ty});

    // Body: string temporaries.
    for (params.items, 0..) |p, i| {
        switch (p.ty) {
            .object => |o| if (o.is_string) {
                out.print("        const _a{d} = objc.stringArg({s}, {s}, {s});\n", .{ i, o.target, boolStr(o.nullable), p.name });
                out.print("        defer _a{d}.deinit();\n", .{i});
            },
            else => {},
        }
    }
    // The exact C signature of this message send.
    const ret_abi = g.abi(ret);
    out.write("        const _send: *const fn (");
    out.write(if (m.is_class) "*objc.Class" else "*Self");
    out.write(", objc.SEL");
    for (params.items) |p| out.print(", {s}", .{g.abi(p.ty)});
    if (m.error_transform) out.print(", *?*{s}", .{err_target});
    out.print(") callconv(.c) {s} = @ptrCast(objc.msgSendFn({s}));\n", .{ ret_abi, ret_abi });
    if (m.error_transform) out.print("        var _err: ?*{s} = null;\n", .{err_target});

    var call: Buf = .{ .gpa = g.gpa };
    const receiver: []const u8 = if (m.is_class) "Self.class()" else if (m.static_init) "objc.alloc(Self)" else "self";
    call.print("_send({s}, objc.sel(\"{s}\")", .{ receiver, m.selector });
    for (params.items, 0..) |p, i| {
        switch (p.ty) {
            .objc_bool => call.print(", objc.toBOOL({s})", .{p.name}),
            .object => |o| if (o.is_string)
                call.print(", _a{d}.ptr", .{i})
            else
                call.print(", objc.objectArg({s}, {s}, {s})", .{ o.target, boolStr(o.nullable), p.name }),
            else => call.print(", {s}", .{p.name}),
        }
    }
    if (m.error_transform) call.write(", &_err");
    call.write(")");

    if (ret == .void) {
        out.print("        {s};\n", .{call.items()});
    } else {
        out.print("        const _ret = {s};\n", .{call.items()});
        if (m.error_transform) {
            switch (ret) {
                .object => out.write("        if (_ret) |_r| return _r;\n        return objc.failWith(_err);\n"),
                else => out.write("        if (!objc.fromBOOL(_ret)) return objc.failWith(_err);\n"),
            }
        } else switch (ret) {
            .objc_bool => out.write("        return objc.fromBOOL(_ret);\n"),
            .object => |o| out.write(if (o.nullable) "        return _ret;\n" else "        return _ret.?;\n"),
            else => out.write("        return _ret;\n"),
        }
    }
    out.write("    }\n\n");
}

fn writeObjectHelpers(out: *Buf) void {
    out.write(
        \\    /// Statically checked upcast to a superclass (or `objc.Object`).
        \\    pub inline fn as(self: *Self, comptime T: type) *T {
        \\        return objc.upcast(T, self);
        \\    }
        \\    pub inline fn retain(self: *Self) *Self {
        \\        return objc.retainObject(self);
        \\    }
        \\    pub inline fn release(self: *Self) void {
        \\        objc.releaseObject(self);
        \\    }
        \\    pub inline fn autorelease(self: *Self) *Self {
        \\        return objc.autoreleaseObject(self);
        \\    }
        \\
        \\
    );
}

fn renderClass(g: *Generator, idx: u32) void {
    const d = g.decls.items[idx];
    const out = &g.cur.body;
    const super: []const u8 = blk: {
        const s = g.superclassOf(d.cursor) orelse break :blk "void";
        const sidx = g.lookup(s) orelse break :blk "objc.Object";
        break :blk g.refIdx(sidx);
    };
    g.writeDeclDoc(out, "", d.c_name, d.cursor);
    out.print("pub const {s} = opaque {{\n", .{naming.ident(g.gpa, d.zig_name)});
    out.write("    pub const Self = @This();\n");
    out.print("    pub const Super = {s};\n", .{super});
    out.print("    pub const objc_name = \"{s}\";\n", .{d.c_name});
    out.write("    pub const objc_kind: objc.Kind = .class;\n");
    out.print("    pub inline fn class() *objc.Class {{\n        return objc.getClass(\"{s}\");\n    }}\n", .{d.c_name});
    writeObjectHelpers(out);
    if (d.requested) {
        const methods = g.collectClassMethods(d.cursor);
        var members: std.StringHashMapUnmanaged(void) = .empty;
        g.nameMethods(methods, &members);
        for (methods) |m| g.renderMethod(out, m, &members, d.c_name);
    }
    out.write("};\n\n");
}

fn renderProtocol(g: *Generator, idx: u32) void {
    const d = g.decls.items[idx];
    const out = &g.cur.body;
    g.writeDeclDoc(out, "", g.concat(&.{ "@protocol ", d.c_name }), d.cursor);
    out.print("pub const {s} = opaque {{\n", .{naming.ident(g.gpa, d.zig_name)});
    out.write("    pub const Self = @This();\n");
    out.write("    pub const Super = void;\n");
    out.print("    pub const objc_name = \"{s}\";\n", .{d.c_name});
    out.write("    pub const objc_kind: objc.Kind = .protocol;\n");
    out.print("    pub inline fn protocol() ?*objc.Protocol {{\n        return objc.getProtocol(\"{s}\");\n    }}\n", .{d.c_name});
    writeObjectHelpers(out);
    if (d.requested) {
        var set: MethodSet = .{};
        g.addMethods(&set, d.cursor, .all, null);
        // Methods of the protocols this one extends (`MTLComputeCommandEncoder`
        // gets `-endEncoding` from `MTLCommandEncoder`).
        g.addProtocolMethods(&set, d.cursor, .all, 0);
        // Class methods and initializers can't be sent to a protocol-typed
        // value; initializers show up on the conforming classes instead.
        var methods: std.ArrayList(Method) = .empty;
        for (set.list.items) |m| {
            if (m.is_class or naming.isInitFamily(m.selector)) continue;
            methods.append(g.gpa, m) catch oom();
        }
        var members: std.StringHashMapUnmanaged(void) = .empty;
        g.nameMethods(methods.items, &members);
        for (methods.items) |m| g.renderMethod(out, m, &members, d.c_name);
        g.renderImplSignatures(out, methods.items);
    }
    out.write("};\n\n");
}

/// Emits what an implementation of each method must look like, so
/// `Proto.implement(.name, func)` can check `func` at compile time.
fn renderImplSignatures(g: *Generator, out: *Buf, methods: []const Method) void {
    out.write(
        \\    /// For `objc.defineClass`: `Self.implement(.methodName, func)` checks `func`
        \\    /// against the signature in `Methods` (receiver optional, see `objc.method`).
        \\    pub fn implement(comptime method_name: @EnumLiteral(), comptime impl_fn: anytype) objc.MethodImpl {
        \\        return objc.protocolMethod(Self, method_name, impl_fn);
        \\    }
        \\
        \\    /// The signatures implementations of this protocol's methods must have.
        \\    pub const Methods = struct {
        \\
    );
    var used: std.StringHashMapUnmanaged(void) = .empty;
    for (methods) |m| {
        var name = naming.methodName(g.gpa, m.selector, false);
        while (used.contains(name)) name = g.concat(&.{ name, "_" });
        used.put(g.gpa, name, {}) catch oom();
        const f = g.implFnType(m) orelse continue;
        out.print("        pub const {s}: objc.MethodSpec = .{{ .selector = \"{s}\", .Fn = {s} }};\n", .{ naming.ident(g.gpa, name), m.selector, f });
    }
    out.write("    };\n\n");
}

/// The Zig function type implementing method `m`, without the receiver:
/// `bool` for `BOOL`, `*T`/`?*T` for objects by their nullability, and no
/// error-union transform (the `NSError **` stays a parameter).
fn implFnType(g: *Generator, m: Method) ?[]const u8 {
    const lib = g.lib;
    if (lib.Cursor_isVariadic(m.cursor) != 0) return null;
    var b: Buf = .{ .gpa = g.gpa };
    b.write("fn (");
    const nargs: usize = @intCast(@max(0, lib.Cursor_getNumArguments(m.cursor)));
    for (0..nargs) |i| {
        const ty = g.classifyParam(lib.getCursorType(lib.Cursor_getArgument(m.cursor, @intCast(i))));
        if (i > 0) b.write(", ");
        b.write(g.implType(ty) orelse return null);
    }
    const ret = g.classify(lib.getCursorResultType(m.cursor), "Self");
    b.print(") {s}", .{g.implType(ret) orelse return null});
    return b.items();
}

fn implType(g: *Generator, t: Ty) ?[]const u8 {
    return switch (t) {
        .void => "void",
        .objc_bool => "bool",
        .object => |o| g.concat(&.{ if (o.nullable) "?*" else "*", o.target }),
        .plain => |p| p,
        .unsupported => null,
    };
}

// ---------------------------------------------------------------------------
// Structs, unions, enums, typedefs

fn recordBody(g: *Generator, def: clang.Cursor, depth: usize) []const u8 {
    const lib = g.lib;
    const kw: []const u8 = if (def.kind == CK.union_decl) "extern union" else "extern struct";
    var fields: std.ArrayList(Param) = .empty;
    var used: std.StringHashMapUnmanaged(void) = .empty;
    var opaque_layout = depth > 4;
    for (lib.children(g.gpa, def)) |ch| {
        if (ch.kind != CK.field_decl) continue;
        if (lib.Cursor_isBitField(ch) != 0) {
            opaque_layout = true;
            break;
        }
        // Flexible array members have no size of their own.
        if (lib.getCanonicalType(lib.getCursorType(ch)).kind == TK.incomplete_array) {
            opaque_layout = true;
            break;
        }
        const field_t = lib.getCursorType(ch);
        // Zig doesn't allow vectors in extern structs; store SIMD types
        // (`simd_float4x4`) as arrays with C's size and alignment instead.
        const ty: Ty = if (g.vectorStorage(lib.getCanonicalType(field_t))) |storage|
            .{ .plain = g.fmt("{s} align({d})", .{ storage, lib.Type_getAlignOf(field_t) }) }
        else
            g.classify(field_t, "Self");
        if (ty == .unsupported or ty == .void) {
            opaque_layout = true;
            break;
        }
        var name = naming.snake(g.gpa, lib.spelling(g.gpa, ch));
        if (name.len == 0) name = g.fmt("field{d}", .{fields.items.len});
        while (used.contains(name)) name = g.concat(&.{ name, "_" });
        used.put(g.gpa, name, {}) catch oom();
        fields.append(g.gpa, .{ .name = naming.ident(g.gpa, name), .ty = ty }) catch oom();
    }
    if (opaque_layout) {
        // Bitfields and unsupported fields: keep size and alignment only.
        const t = lib.getCursorType(def);
        const size = @max(lib.Type_getSizeOf(t), 0);
        const alignment = @max(lib.Type_getAlignOf(t), 1);
        return g.fmt("extern struct {{ _layout: [{d}]u8 align({d}) }}", .{ size, alignment });
    }
    var b: Buf = .{ .gpa = g.gpa };
    b.print("{s} {{\n", .{kw});
    const pad: [32]u8 = @splat(' ');
    const indent = pad[0..@min(pad.len, (depth + 1) * 4)];
    for (fields.items) |f| b.print("{s}{s}: {s},\n", .{ indent, f.name, g.abi(f.ty) });
    b.print("{s}}}", .{indent[0..@min(indent.len, depth * 4)]});
    return b.items();
}

/// For a vector type, or an array of them: the array type with the same
/// layout (`simd_float3` is `[4]f32`, padding included).
fn vectorStorage(g: *Generator, t: clang.Type) ?[]const u8 {
    const lib = g.lib;
    switch (t.kind) {
        TK.vector, TK.ext_vector => {
            const elem_t = lib.getCanonicalType(lib.getElementType(t));
            const elem = builtinName(elem_t.kind) orelse return null;
            const elem_size = lib.Type_getSizeOf(elem_t);
            if (elem_size <= 0) return null;
            return g.fmt("[{d}]{s}", .{ @divExact(lib.Type_getSizeOf(t), elem_size), elem });
        },
        TK.constant_array => {
            const inner = g.vectorStorage(lib.getCanonicalType(lib.getArrayElementType(t))) orelse return null;
            return g.fmt("[{d}]{s}", .{ lib.getArraySize(t), inner });
        },
        else => return null,
    }
}

fn renderRecord(g: *Generator, idx: u32) void {
    const d = g.decls.items[idx];
    const out = &g.cur.body;
    const lib = g.lib;
    const name = naming.ident(g.gpa, d.zig_name);
    const def = lib.getCursorDefinition(d.cursor);
    g.writeDeclDoc(out, "", d.typedef_name orelse d.c_name, d.cursor);
    if (lib.isNull(def)) {
        out.print("pub const {s} = opaque {{}};\n\n", .{name});
        return;
    }
    out.print("pub const {s} = {s};\n\n", .{ name, g.recordBody(def, 0) });
}

const EnumConst = struct { c_name: []const u8, value: u64, svalue: i64, cursor: clang.Cursor };

fn enumConstants(g: *Generator, def: clang.Cursor, signed: bool) []EnumConst {
    var list: std.ArrayList(EnumConst) = .empty;
    for (g.lib.children(g.gpa, def)) |ch| {
        if (ch.kind != CK.enum_constant_decl) continue;
        if (g.lib.getCursorAvailability(ch) == .not_available) continue;
        const sv: i64 = g.lib.getEnumConstantDeclValue(ch);
        const uv: u64 = if (signed) @bitCast(sv) else g.lib.getEnumConstantDeclUnsignedValue(ch);
        list.append(g.gpa, .{ .c_name = g.lib.spelling(g.gpa, ch), .value = uv, .svalue = sv, .cursor = ch }) catch oom();
    }
    return list.items;
}

fn renderEnum(g: *Generator, idx: u32) void {
    const d = g.decls.items[idx];
    const lib = g.lib;
    const out = &g.cur.body;
    var def = lib.getCursorDefinition(d.cursor);
    if (lib.isNull(def)) def = d.cursor;
    const int_t = lib.getEnumDeclIntegerType(def);
    const int_ty = switch (g.classify(int_t, "Self")) {
        // A `bool`-based C enum: Zig enums need an integer tag; C's bool is one byte.
        .plain => |p| if (std.mem.eql(u8, p, "bool")) "u8" else p,
        else => "c_int",
    };
    const signed = isSignedKind(lib.getCanonicalType(int_t).kind);
    const is_options = for (lib.children(g.gpa, def)) |ch| {
        if (ch.kind == CK.flag_enum) break !g.overrides.isPlainEnum(d.typedef_name orelse d.c_name);
    } else false;
    const consts = g.enumConstants(def, signed);
    var names: std.ArrayList([]const u8) = .empty;
    for (consts) |c| names.append(g.gpa, c.c_name) catch oom();
    const type_c_name = d.typedef_name orelse d.c_name;
    const common = naming.commonPrefixWords(g.gpa, names.items, type_c_name);
    var tags: std.ArrayList([]const u8) = .empty;
    var used: std.StringHashMapUnmanaged(void) = .empty;
    const helper_names = [_][]const u8{ "toInt", "fromInt", "merge", "intersect", "subtract", "complement", "contains", "IntType", "all_known", "Self" };
    for (helper_names) |h| used.put(g.gpa, h, {}) catch oom();
    for (names.items) |n| {
        var t = naming.snakeWords(g.gpa, naming.dropWords(g.gpa, n, common));
        if (t.len == 0) t = naming.snake(g.gpa, n);
        while (used.contains(t)) t = g.concat(&.{ t, "_" });
        used.put(g.gpa, t, {}) catch oom();
        tags.append(g.gpa, naming.ident(g.gpa, t)) catch oom();
    }
    const name = naming.ident(g.gpa, d.zig_name);
    g.writeDeclDoc(out, "", type_c_name, d.cursor);
    if (is_options) {
        g.renderOptions(out, name, type_c_name, int_t, consts, tags.items);
        return;
    }
    out.print("pub const {s} = enum({s}) {{\n", .{ name, int_ty });
    var seen_values: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    var aliases: Buf = .{ .gpa = g.gpa };
    for (consts, 0..) |c, i| {
        if (seen_values.get(c.value)) |first| {
            aliases.print("    pub const {s}: {s} = .{s};\n", .{ tags.items[i], name, tags.items[first] });
            continue;
        }
        seen_values.put(g.gpa, c.value, i) catch oom();
        if (signed) {
            out.print("    {s} = {d},\n", .{ tags.items[i], c.svalue });
        } else {
            out.print("    {s} = {d},\n", .{ tags.items[i], c.value });
        }
    }
    out.write("    _,\n");
    if (aliases.items().len > 0) {
        out.write("\n");
        out.write(aliases.items());
    }
    out.write("};\n\n");
}

/// NS_OPTIONS -> packed struct of bools, like vulkan-zig's flags. Bit ranges
/// listed in the overrides (`OptionField`) become typed enum fields instead.
fn renderOptions(g: *Generator, out: *Buf, name: []const u8, type_c_name: []const u8, int_t: clang.Type, consts: []const EnumConst, tags: []const []const u8) void {
    const bits_i = g.lib.Type_getSizeOf(int_t) * 8;
    const bits: usize = if (bits_i == 8 or bits_i == 16 or bits_i == 32 or bits_i == 64) @intCast(bits_i) else 64;
    const mask: u64 = lowBits(bits);

    // Assign constants to the hand-declared bit fields, checking that the
    // override still matches the SDK.
    const fields = g.overrides.optionFields(g.gpa, type_c_name);
    const field_of = g.gpa.alloc(?usize, consts.len) catch oom();
    @memset(field_of, null);
    // Values of `values_from` fields, from their own enums.
    const external = g.gpa.alloc([]const EnumConst, fields.len) catch oom();
    var field_bits: u64 = 0;
    for (fields, 0..) |f, fi| {
        external[fi] = &.{};
        if (f.values_from.len > 0) {
            const ext = g.enumConstantsByName(f.values_from) orelse
                overrideError("{s}.{s}: .values_from names {s}, which isn't an enum in the parsed headers", .{ type_c_name, f.name, f.values_from });
            var list: std.ArrayList(EnumConst) = .empty;
            for (ext) |c| {
                if (optionFieldMatches(f, c.c_name)) list.append(g.gpa, c) catch oom();
            }
            external[fi] = list.items;
        }
        if (@as(usize, f.shift) + f.bits > bits or f.bits == 0)
            overrideError("{s}.{s}: bits {d}..{d} don't fit in {d} bits", .{ type_c_name, f.name, f.shift, @as(usize, f.shift) + f.bits, bits });
        const fmask = lowBits(f.bits) << f.shift;
        if (fmask & field_bits != 0) overrideError("{s}.{s} overlaps another field", .{ type_c_name, f.name });
        field_bits |= fmask;
        var matched: usize = external[fi].len;
        for (external[fi]) |c| {
            if (c.value & mask & ~fmask != 0)
                overrideError("{s}.{s}: {s} = 0x{x} has bits outside the field (0x{x})", .{ type_c_name, f.name, c.c_name, c.value, fmask });
        }
        if (f.values_from.len == 0) for (consts, 0..) |c, i| {
            if (!optionFieldMatches(f, c.c_name)) continue;
            if (c.value & mask & ~fmask != 0)
                overrideError("{s}.{s}: {s} = 0x{x} has bits outside the field (0x{x}); add it to .skip or fix .shift/.bits", .{ type_c_name, f.name, c.c_name, c.value, fmask });
            field_of[i] = fi;
            matched += 1;
        };
        if (matched == 0) overrideError("{s}.{s}: no constant matches \"{s}...{s}\"", .{ type_c_name, f.name, f.prefix, f.suffix });
        for (f.only) |n| {
            for (consts) |c| {
                if (std.mem.eql(u8, c.c_name, n)) break;
            } else overrideError("{s}.{s}: .only lists {s}, which isn't a constant of the type", .{ type_c_name, f.name, n });
        }
    }

    // Single-bit constants outside the fields become bools; everything else
    // becomes a named value.
    var bit_names: [64]?[]const u8 = @splat(null);
    var extra: Buf = .{ .gpa = g.gpa };
    // Every bit some constant uses; `complement` stays within these.
    var known: u64 = 0;
    for (consts) |c| known |= c.value & mask;
    for (consts, 0..) |c, i| {
        const v = c.value & mask;
        if (field_of[i]) |fi| {
            const f = fields[fi];
            extra.print("    pub const {s}: {s} = .{{ .{s} = .{s} }};\n", .{ tags[i], name, naming.ident(g.gpa, f.name), g.optionFieldTag(f, c.c_name) });
        } else if (v != 0 and std.math.isPowerOfTwo(v) and v & field_bits == 0) {
            const bit: usize = @ctz(v);
            if (bit_names[bit] == null) {
                bit_names[bit] = tags[i];
                continue;
            }
            extra.print("    pub const {s}: {s} = .{{ .{s} = true }};\n", .{ tags[i], name, bit_names[bit].? });
        } else {
            extra.print("    pub const {s}: {s} = @bitCast(@as(u{d}, {d}));\n", .{ tags[i], name, bits, v });
        }
    }

    out.print("pub const {s} = packed struct(u{d}) {{\n", .{ name, bits });
    var bit: usize = 0;
    while (bit < bits) {
        if (fieldAt(fields, bit)) |f| {
            const fi = fieldIndex(fields, f);
            out.print("    {s}: {s} = {s},\n", .{ naming.ident(g.gpa, f.name), g.optionFieldType(f), g.optionFieldDefault(f, g.fieldValues(fi, consts, field_of, external[fi])) });
            bit += f.bits;
            continue;
        }
        if (bit_names[bit]) |n| {
            out.print("    {s}: bool = false,\n", .{n});
            bit += 1;
            continue;
        }
        const start = bit;
        while (bit < bits and bit_names[bit] == null and fieldAt(fields, bit) == null) bit += 1;
        out.print("    _{d}: u{d} = 0,\n", .{ start, bit - start });
    }
    for (fields, 0..) |f, fi| g.renderOptionFieldEnum(out, f, g.fieldValues(fi, consts, field_of, external[fi]));
    if (extra.items().len > 0) {
        out.write("\n");
        out.write(extra.items());
    }
    out.print(
        \\
        \\    pub const IntType = u{1d};
        \\
        \\    pub inline fn toInt(self: {0s}) u{1d} {{
        \\        return @bitCast(self);
        \\    }}
        \\    pub inline fn fromInt(value: u{1d}) {0s} {{
        \\        return @bitCast(value);
        \\    }}
        \\
    , .{ name, bits });
    if (fields.len > 0) {
        // Bitwise set operations would mix up the enum fields' values
        // (`managed | private` is `memoryless`); compare fields instead.
        out.write("};\n\n");
        return;
    }
    out.print(
        \\    /// Every bit the SDK defines for this type.
        \\    pub const all_known: {0s} = @bitCast(@as(u{1d}, 0x{2x}));
        \\    /// `a | b`
        \\    pub inline fn merge(a: {0s}, b: {0s}) {0s} {{
        \\        return @bitCast(a.toInt() | b.toInt());
        \\    }}
        \\    /// `a & b`
        \\    pub inline fn intersect(a: {0s}, b: {0s}) {0s} {{
        \\        return @bitCast(a.toInt() & b.toInt());
        \\    }}
        \\    /// `a & ~b`
        \\    pub inline fn subtract(a: {0s}, b: {0s}) {0s} {{
        \\        return @bitCast(a.toInt() & ~b.toInt());
        \\    }}
        \\    /// The known flags not set in `a`.
        \\    pub inline fn complement(a: {0s}) {0s} {{
        \\        return @bitCast(~a.toInt() & all_known.toInt());
        \\    }}
        \\    /// Are all flags of `b` set in `a`?
        \\    pub inline fn contains(a: {0s}, b: {0s}) bool {{
        \\        return (a.toInt() & b.toInt()) == b.toInt();
        \\    }}
        \\}};
        \\
        \\
    , .{ name, bits, known });
}

fn lowBits(n: usize) u64 {
    return if (n >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(n)) - 1;
}

fn isListed(list: []const []const u8, s: []const u8) bool {
    for (list) |x| {
        if (std.mem.eql(u8, x, s)) return true;
    }
    return false;
}

fn overrideError(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print("error: overrides: " ++ format ++ "\n", args);
    std.process.exit(1);
}

fn fieldIndex(fields: []const Overrides.OptionField, f: Overrides.OptionField) usize {
    for (fields, 0..) |x, i| {
        if (x.shift == f.shift) return i;
    }
    unreachable;
}

fn fieldAt(fields: []const Overrides.OptionField, bit: usize) ?Overrides.OptionField {
    for (fields) |f| {
        if (f.shift == bit) return f;
    }
    return null;
}

/// The nested enum's name: `StorageMode`, or `StorageModeField` if the file
/// already declares `StorageMode` (Zig doesn't allow the shadowing).
fn optionFieldType(g: *Generator, f: Overrides.OptionField) []const u8 {
    const t = naming.pascal(g.gpa, f.name);
    return if (g.cur.names.contains(t)) g.concat(&.{ t, "Field" }) else t;
}

/// `MTLResourceStorageModePrivate` with prefix `MTLResourceStorageMode` -> `private`.
fn optionFieldTag(g: *Generator, f: Overrides.OptionField, c_name: []const u8) []const u8 {
    var t = naming.snake(g.gpa, c_name[f.prefix.len .. c_name.len - f.suffix.len]);
    if (t.len == 0) t = "default";
    return naming.ident(g.gpa, t);
}

fn optionFieldMatches(f: Overrides.OptionField, c_name: []const u8) bool {
    if (c_name.len < f.prefix.len + f.suffix.len) return false;
    if (!std.mem.startsWith(u8, c_name, f.prefix) or !std.mem.endsWith(u8, c_name, f.suffix)) return false;
    if (f.only.len > 0 and !isListed(f.only, c_name)) return false;
    return !isListed(f.skip, c_name);
}

fn optionFieldValue(f: Overrides.OptionField, c: EnumConst) u64 {
    return (c.value >> f.shift) & lowBits(f.bits);
}

/// The constants that are values of field `fi`.
fn fieldValues(g: *Generator, fi: usize, consts: []const EnumConst, field_of: []const ?usize, external: []const EnumConst) []const EnumConst {
    if (external.len > 0) return external;
    var list: std.ArrayList(EnumConst) = .empty;
    for (consts, field_of) |c, owner| {
        if (owner == fi) list.append(g.gpa, c) catch oom();
    }
    return list.items;
}

/// The constants of the C enum named `c_name` (tag or typedef name).
fn enumConstantsByName(g: *Generator, c_name: []const u8) ?[]EnumConst {
    for (g.decls.items) |d| {
        if (d.kind != .@"enum") continue;
        const n = d.typedef_name orelse d.c_name;
        if (!std.mem.eql(u8, n, c_name) and !std.mem.eql(u8, d.c_name, c_name)) continue;
        var def = g.lib.getCursorDefinition(d.cursor);
        if (g.lib.isNull(def)) def = d.cursor;
        const signed = isSignedKind(g.lib.getCanonicalType(g.lib.getEnumDeclIntegerType(def)).kind);
        return g.enumConstants(def, signed);
    }
    return null;
}

/// The field's tag for 0 (unset), if it has one.
fn optionFieldDefault(g: *Generator, f: Overrides.OptionField, values: []const EnumConst) []const u8 {
    for (values) |c| {
        if (optionFieldValue(f, c) == 0) return g.concat(&.{ ".", g.optionFieldTag(f, c.c_name) });
    }
    return "@enumFromInt(0)";
}

/// `pub const StorageMode = enum(u4) { shared = 0, ... };` for one field.
fn renderOptionFieldEnum(g: *Generator, out: *Buf, f: Overrides.OptionField, values: []const EnumConst) void {
    out.print("\n    pub const {s} = enum(u{d}) {{\n", .{ g.optionFieldType(f), f.bits });
    var seen: std.AutoHashMapUnmanaged(u64, []const u8) = .empty;
    var used: std.StringHashMapUnmanaged(void) = .empty;
    var aliases: Buf = .{ .gpa = g.gpa };
    var count: u64 = 0;
    for (values) |c| {
        var tag = g.optionFieldTag(f, c.c_name);
        while (used.contains(tag)) tag = g.concat(&.{ tag, "_" });
        used.put(g.gpa, tag, {}) catch oom();
        const v = optionFieldValue(f, c);
        if (seen.get(v)) |first| {
            aliases.print("        pub const {s}: @This() = .{s};\n", .{ tag, first });
            continue;
        }
        seen.put(g.gpa, v, tag) catch oom();
        count += 1;
        out.print("        {s} = {d},\n", .{ tag, v });
    }
    if (f.bits >= 64 or count < (@as(u64, 1) << @intCast(f.bits))) out.write("        _,\n");
    if (aliases.items().len > 0) {
        out.write("\n");
        out.write(aliases.items());
    }
    out.write("    };\n");
}

fn renderAnonymousEnum(g: *Generator, idx: u32) void {
    const d = g.decls.items[idx];
    const lib = g.lib;
    const out = &g.cur.body;
    const int_t = lib.getEnumDeclIntegerType(d.cursor);
    const int_ty = switch (g.classify(int_t, "Self")) {
        .plain => |p| p,
        else => "c_int",
    };
    const signed = isSignedKind(lib.getCanonicalType(int_t).kind);
    const consts = g.enumConstants(d.cursor, signed);
    for (consts, 0..) |c, i| {
        if (i >= d.const_names.len) break;
        g.writeDeclDoc(out, "", c.c_name, c.cursor);
        const cname = naming.ident(g.gpa, d.const_names[i]);
        if (signed) {
            out.print("pub const {s}: {s} = {d};\n", .{ cname, int_ty, c.svalue });
        } else {
            out.print("pub const {s}: {s} = {d};\n", .{ cname, int_ty, c.value });
        }
    }
    out.write("\n");
}

fn renderTypedef(g: *Generator, idx: u32) void {
    const d = g.decls.items[idx];
    const lib = g.lib;
    const out = &g.cur.body;
    if (std.mem.eql(u8, d.c_name, "BOOL") or std.mem.eql(u8, d.c_name, "instancetype")) return;
    const canon = lib.getCanonicalType(lib.getCursorType(d.cursor));
    // Object typedefs (`typedef NSString *NSNotificationName`) are looked through.
    if (canon.kind == TK.objc_object_pointer or canon.kind == TK.objc_id) return;
    const ty = g.classify(lib.getTypedefDeclUnderlyingType(d.cursor), "Self");
    const text: []const u8 = switch (ty) {
        .void => "void",
        .objc_bool => "objc.BOOL",
        .plain => |p| if (p.len > 0 and p[0] == '?' and (canon.kind == TK.pointer or canon.kind == TK.block_pointer)) p[1..] else p,
        .object => return,
        .unsupported => |u| {
            out.print("// skipped typedef {s}: unsupported type `{s}`\n\n", .{ d.c_name, u });
            return;
        },
    };
    g.writeDeclDoc(out, "", d.c_name, d.cursor);
    out.print("pub const {s} = {s};\n\n", .{ naming.ident(g.gpa, d.zig_name), text });
}

// ---------------------------------------------------------------------------
// Functions and variables

fn renderFunction(g: *Generator, idx: u32) void {
    const d = g.decls.items[idx];
    const lib = g.lib;
    if (!d.requested) return;
    if (lib.Cursor_isFunctionInlined(d.cursor) != 0) return; // no symbol to link against
    const out = &g.cur.body;
    // `__attribute__((overloadable))` functions share a name and link under a
    // C++-mangled symbol; neither fits an `extern fn`.
    const mangled = lib.str(g.gpa, lib.Cursor_getMangling(d.cursor));
    if (std.mem.startsWith(u8, mangled, "_Z") or std.mem.startsWith(u8, mangled, "__Z")) {
        out.print("// skipped {s}: overloaded C function (`__attribute__((overloadable))`)\n\n", .{d.c_name});
        return;
    }
    const ret = g.classify(lib.getCursorResultType(d.cursor), "Self");
    if (ret == .unsupported) {
        out.print("// skipped {s}: unsupported return type `{s}`\n\n", .{ d.c_name, ret.unsupported });
        return;
    }
    var params: Buf = .{ .gpa = g.gpa };
    const nargs: usize = @intCast(@max(0, lib.Cursor_getNumArguments(d.cursor)));
    for (0..nargs) |i| {
        const ty = g.classifyParam(lib.getCursorType(lib.Cursor_getArgument(d.cursor, @intCast(i))));
        if (ty == .unsupported) {
            out.print("// skipped {s}: unsupported parameter type `{s}`\n\n", .{ d.c_name, ty.unsupported });
            return;
        }
        if (i != 0) params.write(", ");
        params.write(g.abi(ty));
    }
    if (lib.Cursor_isVariadic(d.cursor) != 0) params.write(if (nargs == 0) "..." else ", ...");
    const raw = naming.ident(g.gpa, d.c_name);
    g.cur.externs.print("    pub extern fn {s}({s}) callconv(.c) {s};\n", .{ raw, params.items(), g.abi(ret) });
    g.writeDeclDoc(out, "", d.c_name, d.cursor);
    out.print("pub const {s} = __externs.{s};\n\n", .{ naming.ident(g.gpa, d.zig_name), raw });
}

fn renderVariable(g: *Generator, idx: u32) void {
    const d = g.decls.items[idx];
    const lib = g.lib;
    if (!d.requested) return;
    const out = &g.cur.body;
    const t = lib.getCursorType(d.cursor);
    const name = naming.ident(g.gpa, d.zig_name);

    if (lib.Cursor_getStorageClass(d.cursor) == clang.storage_class_static) {
        // `static const NSInteger Foo = 3;` -> a plain constant.
        const canon = lib.getCanonicalType(t);
        if (builtinName(canon.kind) == null or canon.kind == TK.float or canon.kind == TK.double) return;
        const ty = g.classify(t, "Self");
        if (ty != .plain) return;
        const ev = lib.Cursor_Evaluate(d.cursor);
        if (ev == null) return;
        defer lib.EvalResult_dispose(ev);
        if (lib.EvalResult_getKind(ev) != clang.eval_int) return;
        g.writeDeclDoc(out, "", d.c_name, d.cursor);
        if (lib.EvalResult_isUnsignedInt(ev) != 0) {
            out.print("pub const {s}: {s} = {d};\n\n", .{ name, ty.plain, lib.EvalResult_getAsUnsigned(ev) });
        } else {
            out.print("pub const {s}: {s} = {d};\n\n", .{ name, ty.plain, lib.EvalResult_getAsLongLong(ev) });
        }
        return;
    }

    const ty = g.classify(t, "Self");
    const text: []const u8 = switch (ty) {
        .unsupported => |u| {
            out.print("// skipped {s}: unsupported type `{s}`\n\n", .{ d.c_name, u });
            return;
        },
        .void => return,
        .object => |o| g.concat(&.{ if (o.nullable) "?*" else "*", o.target }),
        else => g.abi(ty),
    };
    var cn: clang.Nullability = .invalid;
    const is_const = lib.isConstQualifiedType(t) != 0 or lib.isConstQualifiedType(lib.desugar(t, &cn)) != 0;
    const raw = naming.ident(g.gpa, d.c_name);
    g.cur.externs.print("    pub extern {s} {s}: {s};\n", .{ if (is_const) "const" else "var", raw, text });
    g.writeDeclDoc(out, "", d.c_name, d.cursor);
    out.print("pub const {s} = &__externs.{s};\n\n", .{ name, raw });
}

// ---------------------------------------------------------------------------
// Writing files

pub fn writeOutput(g: *Generator, io: std.Io, out_dir: []const u8) !void {
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, out_dir, .{});
    defer dir.close(io);

    var root: Buf = .{ .gpa = g.gpa };
    root.write("//! Generated by darwin-zig. Do not edit.\n\n");
    root.write("pub const objc = @import(\"objc\");\n");

    for (g.files.values()) |f| {
        if (f.body.items().len == 0 and f.externs.items().len == 0) continue;
        var src: Buf = .{ .gpa = g.gpa };
        src.print("//! Bindings for {s}. Generated by darwin-zig from the SDK headers. Do not edit.\n\n", .{f.framework});
        src.write("const objc = @import(\"objc\");\n");
        if (f.imports.count() > 0) src.write("const darwin = @import(\"darwin.zig\");\n");
        src.write("\n");
        src.write(f.body.items());
        if (f.externs.items().len > 0) {
            src.write("const __externs = struct {\n");
            src.write(f.externs.items());
            src.write("};\n");
        }
        const file_name = g.concat(&.{ f.stem, ".zig" });
        try dir.writeFile(io, .{ .sub_path = file_name, .data = src.items() });
        root.print("pub const {s} = @import(\"{s}\");\n", .{ f.stem, file_name });
    }
    try dir.writeFile(io, .{ .sub_path = "darwin.zig", .data = root.items() });
}
