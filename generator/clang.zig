//! Minimal libclang bindings, loaded at runtime with dlopen so the generator
//! doesn't need libclang headers or import libraries at build time.
//! On macOS libclang ships with Xcode / the Command Line Tools.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Index = ?*anyopaque;
pub const TranslationUnit = ?*anyopaque;
pub const File = ?*anyopaque;
pub const Diagnostic = ?*anyopaque;
pub const EvalResult = ?*anyopaque;

pub const Cursor = extern struct {
    kind: c_int,
    xdata: c_int,
    data: [3]?*const anyopaque,
};

pub const Type = extern struct {
    kind: c_int,
    data: [2]?*anyopaque,
};

pub const String = extern struct {
    data: ?*const anyopaque,
    private_flags: c_uint,
};

pub const SourceLocation = extern struct {
    ptr_data: [2]?*const anyopaque,
    int_data: c_uint,
};

pub const SourceRange = extern struct {
    ptr_data: [2]?*const anyopaque,
    begin_int_data: c_uint,
    end_int_data: c_uint,
};

pub const Token = extern struct {
    int_data: [4]c_uint,
    ptr_data: ?*anyopaque,
};

pub const UnsavedFile = extern struct {
    filename: [*:0]const u8,
    contents: [*]const u8,
    length: c_ulong,
};

pub const Version = extern struct {
    major: c_int,
    minor: c_int,
    subminor: c_int,
};

pub const PlatformAvailability = extern struct {
    platform: String,
    introduced: Version,
    deprecated: Version,
    obsoleted: Version,
    unavailable: c_int,
    message: String,
};

pub const Visitor = *const fn (Cursor, Cursor, ?*anyopaque) callconv(.c) c_int;

/// Cursor kinds (CXCursorKind). Values verified against libclang 18.
pub const CursorKind = struct {
    pub const struct_decl = 2;
    pub const union_decl = 3;
    pub const enum_decl = 5;
    pub const field_decl = 6;
    pub const enum_constant_decl = 7;
    pub const function_decl = 8;
    pub const var_decl = 9;
    pub const parm_decl = 10;
    pub const objc_interface_decl = 11;
    pub const objc_category_decl = 12;
    pub const objc_protocol_decl = 13;
    pub const objc_property_decl = 14;
    pub const objc_instance_method_decl = 16;
    pub const objc_class_method_decl = 17;
    pub const typedef_decl = 20;
    pub const objc_super_class_ref = 40;
    pub const objc_protocol_ref = 41;
    pub const objc_class_ref = 42;
    pub const type_ref = 43;
    pub const ns_returns_retained = 420;
    pub const ns_returns_not_retained = 421;
    pub const flag_enum = 437;
};

/// Type kinds (CXTypeKind). Values verified against libclang 18.
pub const TypeKind = struct {
    pub const invalid = 0;
    pub const unexposed = 1;
    pub const void_type = 2;
    pub const bool_type = 3;
    pub const char_u = 4;
    pub const uchar = 5;
    pub const char16 = 6;
    pub const char32 = 7;
    pub const ushort = 8;
    pub const uint = 9;
    pub const ulong = 10;
    pub const ulonglong = 11;
    pub const uint128 = 12;
    pub const char_s = 13;
    pub const schar = 14;
    pub const wchar = 15;
    pub const short = 16;
    pub const int = 17;
    pub const long = 18;
    pub const longlong = 19;
    pub const int128 = 20;
    pub const float = 21;
    pub const double = 22;
    pub const longdouble = 23;
    pub const objc_id = 27;
    pub const objc_class = 28;
    pub const objc_sel = 29;
    pub const half = 31;
    pub const float16 = 32;
    pub const complex = 100;
    pub const pointer = 101;
    pub const block_pointer = 102;
    pub const record = 105;
    pub const @"enum" = 106;
    pub const typedef = 107;
    pub const objc_interface = 108;
    pub const objc_object_pointer = 109;
    pub const function_no_proto = 110;
    pub const function_proto = 111;
    pub const constant_array = 112;
    pub const vector = 113;
    pub const incomplete_array = 114;
    pub const elaborated = 119;
    pub const objc_object = 161;
    pub const objc_type_param = 162;
    pub const attributed = 163;
    pub const variable_array = 115;
    pub const dependent_sized_array = 116;
    pub const ext_vector = 176;
    pub const atomic = 177;
};

pub const Nullability = enum(c_int) {
    nonnull = 0,
    nullable = 1,
    unspecified = 2,
    invalid = 3,
    nullable_result = 4,
    _,
};

pub const Availability = enum(c_int) {
    available = 0,
    deprecated = 1,
    not_available = 2,
    not_accessible = 3,
    _,
};

/// Parse options (CXTranslationUnit_*).
pub const parse_skip_function_bodies = 0x40;
pub const parse_include_attributed_types = 0x1000;
pub const parse_visit_implicit_attributes = 0x2000;

pub const storage_class_static = 3;
pub const eval_int = 1;

pub const Lib = struct {
    dl: std.DynLib,

    createIndex: *const fn (c_int, c_int) callconv(.c) Index,
    parseTranslationUnit2: *const fn (Index, [*:0]const u8, [*]const [*:0]const u8, c_int, [*]UnsavedFile, c_uint, c_uint, *TranslationUnit) callconv(.c) c_int,
    getNumDiagnostics: *const fn (TranslationUnit) callconv(.c) c_uint,
    getDiagnostic: *const fn (TranslationUnit, c_uint) callconv(.c) Diagnostic,
    getDiagnosticSeverity: *const fn (Diagnostic) callconv(.c) c_int,
    formatDiagnostic: *const fn (Diagnostic, c_uint) callconv(.c) String,
    disposeDiagnostic: *const fn (Diagnostic) callconv(.c) void,
    getTranslationUnitCursor: *const fn (TranslationUnit) callconv(.c) Cursor,
    visitChildren: *const fn (Cursor, Visitor, ?*anyopaque) callconv(.c) c_uint,

    getCString: *const fn (String) callconv(.c) ?[*:0]const u8,
    disposeString: *const fn (String) callconv(.c) void,

    getCursorSpelling: *const fn (Cursor) callconv(.c) String,
    getCursorUSR: *const fn (Cursor) callconv(.c) String,
    getCursorLocation: *const fn (Cursor) callconv(.c) SourceLocation,
    getCursorExtent: *const fn (Cursor) callconv(.c) SourceRange,
    Cursor_getTranslationUnit: *const fn (Cursor) callconv(.c) TranslationUnit,
    tokenize: *const fn (TranslationUnit, SourceRange, *?[*]Token, *c_uint) callconv(.c) void,
    getTokenSpelling: *const fn (TranslationUnit, Token) callconv(.c) String,
    disposeTokens: *const fn (TranslationUnit, ?[*]Token, c_uint) callconv(.c) void,
    getFileLocation: *const fn (SourceLocation, ?*File, ?*c_uint, ?*c_uint, ?*c_uint) callconv(.c) void,
    getFileName: *const fn (File) callconv(.c) String,
    isCursorDefinition: *const fn (Cursor) callconv(.c) c_uint,
    getCursorDefinition: *const fn (Cursor) callconv(.c) Cursor,
    getCursorReferenced: *const fn (Cursor) callconv(.c) Cursor,
    Cursor_isNull: *const fn (Cursor) callconv(.c) c_int,
    getCursorType: *const fn (Cursor) callconv(.c) Type,
    getCursorResultType: *const fn (Cursor) callconv(.c) Type,
    getTypedefDeclUnderlyingType: *const fn (Cursor) callconv(.c) Type,
    getEnumDeclIntegerType: *const fn (Cursor) callconv(.c) Type,
    getEnumConstantDeclValue: *const fn (Cursor) callconv(.c) c_longlong,
    getEnumConstantDeclUnsignedValue: *const fn (Cursor) callconv(.c) c_ulonglong,
    Cursor_getNumArguments: *const fn (Cursor) callconv(.c) c_int,
    Cursor_getArgument: *const fn (Cursor, c_uint) callconv(.c) Cursor,
    Cursor_isVariadic: *const fn (Cursor) callconv(.c) c_uint,
    Cursor_isFunctionInlined: *const fn (Cursor) callconv(.c) c_uint,
    Cursor_getMangling: *const fn (Cursor) callconv(.c) String,
    Cursor_isObjCOptional: *const fn (Cursor) callconv(.c) c_uint,
    Cursor_isBitField: *const fn (Cursor) callconv(.c) c_uint,
    Cursor_isAnonymous: *const fn (Cursor) callconv(.c) c_uint,
    Cursor_getStorageClass: *const fn (Cursor) callconv(.c) c_int,
    Cursor_Evaluate: *const fn (Cursor) callconv(.c) EvalResult,
    EvalResult_getKind: *const fn (EvalResult) callconv(.c) c_int,
    EvalResult_isUnsignedInt: *const fn (EvalResult) callconv(.c) c_uint,
    EvalResult_getAsLongLong: *const fn (EvalResult) callconv(.c) c_longlong,
    EvalResult_getAsUnsigned: *const fn (EvalResult) callconv(.c) c_ulonglong,
    EvalResult_dispose: *const fn (EvalResult) callconv(.c) void,
    getCursorAvailability: *const fn (Cursor) callconv(.c) Availability,
    getCursorPlatformAvailability: *const fn (Cursor, ?*c_int, ?*String, ?*c_int, ?*String, ?[*]PlatformAvailability, c_int) callconv(.c) c_int,
    disposeCXPlatformAvailability: *const fn (*PlatformAvailability) callconv(.c) void,

    getTypeSpelling: *const fn (Type) callconv(.c) String,
    getTypedefName: *const fn (Type) callconv(.c) String,
    getCanonicalType: *const fn (Type) callconv(.c) Type,
    getPointeeType: *const fn (Type) callconv(.c) Type,
    getTypeDeclaration: *const fn (Type) callconv(.c) Cursor,
    getResultType: *const fn (Type) callconv(.c) Type,
    getNumArgTypes: *const fn (Type) callconv(.c) c_int,
    getArgType: *const fn (Type, c_uint) callconv(.c) Type,
    isFunctionTypeVariadic: *const fn (Type) callconv(.c) c_uint,
    getArrayElementType: *const fn (Type) callconv(.c) Type,
    getArraySize: *const fn (Type) callconv(.c) c_longlong,
    getElementType: *const fn (Type) callconv(.c) Type,
    getNumElements: *const fn (Type) callconv(.c) c_longlong,
    isConstQualifiedType: *const fn (Type) callconv(.c) c_uint,
    isVolatileQualifiedType: *const fn (Type) callconv(.c) c_uint,
    isRestrictQualifiedType: *const fn (Type) callconv(.c) c_uint,
    Type_getNumObjCTypeArgs: *const fn (Type) callconv(.c) c_uint,
    Type_getObjCTypeArg: *const fn (Type, c_uint) callconv(.c) Type,
    Type_getValueType: *const fn (Type) callconv(.c) Type,
    getClangVersion: *const fn () callconv(.c) String,
    Type_getNullability: *const fn (Type) callconv(.c) Nullability,
    Type_getModifiedType: *const fn (Type) callconv(.c) Type,
    Type_getNamedType: *const fn (Type) callconv(.c) Type,
    Type_getObjCObjectBaseType: *const fn (Type) callconv(.c) Type,
    Type_getNumObjCProtocolRefs: *const fn (Type) callconv(.c) c_uint,
    Type_getObjCProtocolDecl: *const fn (Type, c_uint) callconv(.c) Cursor,
    Type_getSizeOf: *const fn (Type) callconv(.c) c_longlong,
    Type_getAlignOf: *const fn (Type) callconv(.c) c_longlong,

    pub fn load(path: []const u8) !Lib {
        var lib: Lib = undefined;
        lib.dl = try std.DynLib.open(path);
        const info = @typeInfo(Lib).@"struct";
        inline for (info.field_names, info.field_types) |name, T| {
            if (comptime std.mem.eql(u8, name, "dl")) continue;
            @field(lib, name) = lib.dl.lookup(T, "clang_" ++ name) orelse {
                std.debug.print("libclang at {s} is missing clang_{s}\n", .{ path, name });
                return error.MissingLibclangSymbol;
            };
        }
        return lib;
    }

    // -- helpers -------------------------------------------------------------

    /// Copies a CXString into `gpa` and disposes it.
    pub fn str(self: *const Lib, gpa: Allocator, s: String) []const u8 {
        defer self.disposeString(s);
        const p = self.getCString(s) orelse return "";
        return gpa.dupe(u8, std.mem.span(p)) catch @panic("out of memory");
    }

    pub fn spelling(self: *const Lib, gpa: Allocator, c: Cursor) []const u8 {
        return self.str(gpa, self.getCursorSpelling(c));
    }

    pub fn usr(self: *const Lib, gpa: Allocator, c: Cursor) []const u8 {
        return self.str(gpa, self.getCursorUSR(c));
    }

    pub fn typeSpelling(self: *const Lib, gpa: Allocator, t: Type) []const u8 {
        return self.str(gpa, self.getTypeSpelling(t));
    }

    /// Does the source text of `c` (after macro use, before expansion)
    /// contain the identifier `ident`?
    pub fn hasToken(self: *const Lib, gpa: Allocator, c: Cursor, ident: []const u8) bool {
        const tu = self.Cursor_getTranslationUnit(c);
        var tokens: ?[*]Token = null;
        var n: c_uint = 0;
        self.tokenize(tu, self.getCursorExtent(c), &tokens, &n);
        defer self.disposeTokens(tu, tokens, n);
        const list = tokens orelse return false;
        for (list[0..n]) |t| {
            if (std.mem.eql(u8, self.str(gpa, self.getTokenSpelling(tu, t)), ident)) return true;
        }
        return false;
    }

    /// The spellings of the tokens in the source text of `c`.
    pub fn tokenSpellings(self: *const Lib, gpa: Allocator, c: Cursor) []const []const u8 {
        const tu = self.Cursor_getTranslationUnit(c);
        var tokens: ?[*]Token = null;
        var n: c_uint = 0;
        self.tokenize(tu, self.getCursorExtent(c), &tokens, &n);
        defer self.disposeTokens(tu, tokens, n);
        const list = tokens orelse return &.{};
        const out = gpa.alloc([]const u8, n) catch @panic("out of memory");
        for (out, list[0..n]) |*o, t| o.* = self.str(gpa, self.getTokenSpelling(tu, t));
        return out;
    }

    pub fn isNull(self: *const Lib, c: Cursor) bool {
        return self.Cursor_isNull(c) != 0;
    }

    /// Returns the direct children of `c`.
    pub fn children(self: *const Lib, gpa: Allocator, c: Cursor) []Cursor {
        const Ctx = struct {
            gpa: Allocator,
            list: std.ArrayList(Cursor) = .empty,

            fn visit(child: Cursor, parent: Cursor, data: ?*anyopaque) callconv(.c) c_int {
                _ = parent;
                const ctx: *@This() = @ptrCast(@alignCast(data.?));
                ctx.list.append(ctx.gpa, child) catch @panic("out of memory");
                return 1; // CXChildVisit_Continue
            }
        };
        var ctx: Ctx = .{ .gpa = gpa };
        _ = self.visitChildren(c, Ctx.visit, &ctx);
        return ctx.list.items;
    }

    /// Strips attributed (nullability etc.) and elaborated sugar, returning
    /// the outermost nullability found.
    pub fn desugar(self: *const Lib, t_in: Type, nullability: *Nullability) Type {
        var t = t_in;
        while (true) {
            switch (t.kind) {
                TypeKind.attributed => {
                    const n = self.Type_getNullability(t);
                    if (nullability.* == .invalid and n != .invalid) nullability.* = n;
                    t = self.Type_getModifiedType(t);
                },
                TypeKind.elaborated => t = self.Type_getNamedType(t),
                // Attribute macros in type position (`id foo API_AVAILABLE(...)`)
                // are MacroQualifiedType, which libclang doesn't expose; its
                // modified type is the type underneath.
                TypeKind.unexposed => {
                    const m = self.Type_getModifiedType(t);
                    if (m.kind == TypeKind.invalid) return t;
                    const n = self.Type_getNullability(t);
                    if (nullability.* == .invalid and n != .invalid) nullability.* = n;
                    t = m;
                },
                else => return t,
            }
        }
    }
};
