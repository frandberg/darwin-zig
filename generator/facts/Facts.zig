//! Everything the bindings are generated from, as extracted from the SDK
//! headers by libclang: declarations in translation-unit order and a table of
//! types that mirrors libclang's type graph (sugar included).
//!
//! Type and declaration fields hold the results of the libclang queries the
//! generator needs, so the generator never talks to libclang itself.

const std = @import("std");

const Facts = @This();

/// Index into `types`. 0 is the invalid type (what libclang returns when a
/// query doesn't apply).
pub const TypeRef = u32;
pub const invalid_type: TypeRef = 0;

pub const Nullability = enum(c_int) { nonnull = 0, nullable = 1, unspecified = 2, invalid = 3, nullable_result = 4, _ };

pub const Type = struct {
    /// libclang's CXTypeKind.
    kind: c_int,
    spelling: []const u8 = "",
    canonical: TypeRef = invalid_type,
    is_const: bool = false,
    is_volatile: bool = false,
    is_restrict: bool = false,
    /// `clang_Type_getSizeOf` / `getAlignOf`; negative values are libclang's error codes.
    size: i64 = -1,
    alignment: i64 = -1,
    /// Attributed and unexposed (macro-qualified) types: the attribute's
    /// nullability and the type it applies to.
    nullability: Nullability = .invalid,
    modified: TypeRef = invalid_type,
    /// Elaborated types (`struct S`): the named type.
    named: TypeRef = invalid_type,
    pointee: TypeRef = invalid_type,
    /// Typedefs: the typedef's name and the underlying type of its declaration.
    typedef_name: []const u8 = "",
    underlying: TypeRef = invalid_type,
    /// Key (USR) of the declaration, for typedefs, records, enums, ObjC
    /// interfaces and type parameters. Empty if there is none.
    decl: []const u8 = "",
    /// ObjC object types (`id<P>`, `NSArray<T> *`'s pointee).
    base: TypeRef = invalid_type,
    protocols: []const []const u8 = &.{},
    type_args: []const TypeRef = &.{},
    /// Arrays, vectors and complex types.
    element: TypeRef = invalid_type,
    count: i64 = -1,
    /// Function types.
    result: TypeRef = invalid_type,
    params: []const TypeRef = &.{},
    variadic: bool = false,
    /// `_Atomic(T)`.
    value: TypeRef = invalid_type,
};

pub const Kind = enum { class, category, protocol, record, @"enum", typedef, function, variable };

pub const Version = struct {
    major: i32 = -1,
    minor: i32 = -1,
    subminor: i32 = -1,
};

pub const Platform = struct {
    name: []const u8,
    introduced: Version = .{},
    deprecated: Version = .{},
    obsoleted: Version = .{},
    unavailable: bool = false,
};

pub const Availability = struct {
    pub const State = enum(c_int) { available = 0, deprecated = 1, not_available = 2, not_accessible = 3, _ };
    state: State = .available,
    /// In libclang's order.
    platforms: []const Platform = &.{},
    always_deprecated: bool = false,
    always_unavailable: bool = false,
};

pub const Loc = struct {
    /// Index into `files`.
    file: u32,
    line: u32,
    column: u32,
};

pub const Param = struct {
    name: []const u8,
    type: TypeRef,
};

/// Attribute cursor kinds on a declaration (CXCursorKind, 400...), in order.
pub const Attr = c_int;

pub const Method = struct {
    selector: []const u8,
    class_method: bool = false,
    optional: bool = false,
    line: u32 = 0,
    result: TypeRef = invalid_type,
    params: []const Param = &.{},
    variadic: bool = false,
    attrs: []const Attr = &.{},
    /// The Swift error convention when the header sets it: "none" for
    /// `NS_SWIFT_NOTHROW`, else the argument of `swift_error(...)`. Recorded
    /// for methods whose last parameter is a pointer to an object pointer.
    swift_error: []const u8 = "",
    avail: Availability = .{},
};

pub const Field = struct {
    name: []const u8,
    type: TypeRef,
    bitfield: bool = false,
};

pub const EnumConstant = struct {
    name: []const u8,
    /// Exact value: signed for enums with a signed integer type, else unsigned.
    value: i128,
    line: u32 = 0,
    avail: Availability = .{},
};

pub const Storage = enum { none, @"extern", static, other };

pub const Decl = struct {
    kind: Kind,
    /// Unique key: the USR, or for declarations without one `anon:<file>:<line>:<col>`.
    usr: []const u8,
    /// Spelling; empty for anonymous records and enums.
    name: []const u8 = "",
    anonymous: bool = false,
    /// Where the declaration was first seen. Its data comes from the
    /// definition, if there is one.
    loc: Loc,
    def_loc: ?Loc = null,
    /// Records and enums: whether a definition exists.
    defined: bool = true,
    avail: Availability = .{},

    // Classes, categories and protocols.
    /// Class: the superclass. Category: the extended class. (Keys.)
    super: []const u8 = "",
    protocols: []const []const u8 = &.{},
    methods: []const Method = &.{},

    // Records.
    is_union: bool = false,
    /// The declaration's type: records (size/alignment), typedefs, variables.
    type: TypeRef = invalid_type,
    fields: []const Field = &.{},

    // Enums.
    int_type: TypeRef = invalid_type,
    flag_enum: bool = false,
    constants: []const EnumConstant = &.{},

    // Typedefs.
    underlying: TypeRef = invalid_type,

    // Functions.
    result: TypeRef = invalid_type,
    params: []const Param = &.{},
    variadic: bool = false,
    is_inline: bool = false,
    /// The linker symbol, if it isn't the C name with a leading underscore.
    mangled: []const u8 = "",

    // Variables.
    storage: Storage = .none,
    /// Static variables whose initializer evaluates to an integer.
    value: ?i128 = null,
};

pub const File = struct {
    /// Include-style name: `AppKit/NSWindow.h`, `objc/NSObject.h`, or an
    /// absolute path for headers outside the SDK and frameworks.
    name: []const u8,
    /// The innermost `X.framework` the header is in, or empty.
    framework: []const u8 = "",
};

pub const Header = struct {
    format: u32 = 1,
    clang: []const u8 = "",
    sdk: []const u8 = "",
    target: []const u8 = "",
    api_notes: bool = true,
    requested: []const []const u8 = &.{},
    imports: []const []const u8 = &.{},
};

header: Header = .{},
files: []const File = &.{},
/// Top-level declarations in translation-unit order.
decls: []const Decl = &.{},
/// Records and enums referenced from types that aren't top-level declarations
/// (nested and anonymous ones), sorted by key.
nested: []const Decl = &.{},
/// `types[0]` is the invalid type.
types: []const Type = &.{},

/// Key -> declaration, over `decls` and `nested`.
by_key: std.StringHashMapUnmanaged(*const Decl) = .empty,

pub fn index(f: *Facts, gpa: std.mem.Allocator) !void {
    f.by_key = .empty;
    for (f.decls) |*d| try f.by_key.put(gpa, d.usr, d);
    for (f.nested) |*d| try f.by_key.put(gpa, d.usr, d);
}

pub fn ty(f: *const Facts, r: TypeRef) *const Type {
    return &f.types[r];
}

pub fn decl(f: *const Facts, key: []const u8) ?*const Decl {
    if (key.len == 0) return null;
    return f.by_key.get(key);
}

/// Looks through attributed, macro-qualified and elaborated sugar, returning
/// the first (outermost) nullability found.
pub fn desugar(f: *const Facts, r_in: TypeRef, nullability: *Nullability) TypeRef {
    const TK = @import("../clang.zig").TypeKind;
    var r = r_in;
    while (true) {
        const t = f.ty(r);
        switch (t.kind) {
            TK.attributed => {
                if (nullability.* == .invalid and t.nullability != .invalid) nullability.* = t.nullability;
                r = t.modified;
            },
            TK.elaborated => r = t.named,
            TK.unexposed => {
                if (t.modified == invalid_type) return r;
                if (nullability.* == .invalid and t.nullability != .invalid) nullability.* = t.nullability;
                r = t.modified;
            },
            else => return r,
        }
    }
}
