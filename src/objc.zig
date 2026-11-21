//! Objective-C runtime support used by the generated darwin-zig bindings.
//!
//! Generated code only depends on the functions in this file. You normally
//! don't need it directly, except for:
//!   - `autoreleasePoolPush` / `autoreleasePoolPop`
//!   - `Block` (passing Zig callbacks to APIs that take blocks)
//!   - `defineClass` / `method` / `newInstance` (delegates and subclasses)
//!   - `cast` (checked downcasts) and `lastError` (details of an `error.NSError`)

const std = @import("std");
const builtin = @import("builtin");

// ---------------------------------------------------------------------------
// Basic runtime types

pub const Class = opaque {};
pub const Protocol = opaque {};
pub const Selector = opaque {};
pub const Ivar = opaque {};
pub const SEL = *Selector;
pub const IMP = *const fn () callconv(.c) void;

/// Objective-C `BOOL`. It is `bool` on arm64 and `signed char` on x86_64.
pub const BOOL = if (builtin.cpu.arch == .x86_64) i8 else bool;
pub const YES: BOOL = if (BOOL == bool) true else 1;
pub const NO: BOOL = if (BOOL == bool) false else 0;

pub inline fn toBOOL(b: bool) BOOL {
    return if (BOOL == bool) b else @intFromBool(b);
}

pub inline fn fromBOOL(b: BOOL) bool {
    return if (BOOL == bool) b else b != 0;
}

/// What kind of Objective-C type a generated opaque type represents.
pub const Kind = enum { class, protocol, id };

/// A plain Objective-C `id`: some object of unknown class.
pub const Object = opaque {
    pub const Self = @This();
    pub const Super = void;
    pub const objc_kind: Kind = .id;
    pub const objc_name = "id";

    pub inline fn retain(self: *Self) *Self {
        return retainObject(self);
    }
    pub inline fn release(self: *Self) void {
        releaseObject(self);
    }
    pub inline fn autorelease(self: *Self) *Self {
        return autoreleaseObject(self);
    }
};

/// C `_Complex T`: same layout and calling convention as a struct of two `T`s.
pub fn Complex(comptime T: type) type {
    return extern struct { re: T, im: T };
}

// ---------------------------------------------------------------------------
// libobjc / libSystem imports

extern "objc" fn objc_getClass(name: [*:0]const u8) ?*Class;
extern "objc" fn objc_getProtocol(name: [*:0]const u8) ?*Protocol;
extern "objc" fn sel_registerName(name: [*:0]const u8) ?SEL;
extern "objc" fn objc_msgSend() void;
extern "objc" fn objc_msgSend_stret() void; // x86_64 only, referenced only there
extern "objc" fn objc_msgSend_fpret() void; // x86_64 only, referenced only there
extern "objc" fn objc_retain(obj: ?*anyopaque) ?*anyopaque;
extern "objc" fn objc_release(obj: ?*anyopaque) void;
extern "objc" fn objc_autorelease(obj: ?*anyopaque) ?*anyopaque;
extern "objc" fn objc_autoreleasePoolPush() ?*anyopaque;
extern "objc" fn objc_autoreleasePoolPop(pool: ?*anyopaque) void;
extern "objc" fn objc_allocateClassPair(superclass: ?*Class, name: [*:0]const u8, extra_bytes: usize) ?*Class;
extern "objc" fn objc_registerClassPair(cls: *Class) void;
extern "objc" fn class_addMethod(cls: *Class, name: SEL, imp: IMP, types: [*:0]const u8) BOOL;
extern "objc" fn class_addProtocol(cls: *Class, protocol: *Protocol) BOOL;
extern "objc" fn class_addIvar(cls: *Class, name: [*:0]const u8, size: usize, alignment: u8, types: [*:0]const u8) BOOL;
extern "objc" fn class_getInstanceVariable(cls: ?*Class, name: [*:0]const u8) ?*Ivar;
extern "objc" fn ivar_getOffset(v: *Ivar) isize;
extern "objc" fn object_getClass(obj: ?*anyopaque) ?*Class;

const MethodDescription = extern struct {
    name: ?SEL,
    types: ?[*:0]const u8,
};
extern "objc" fn protocol_getMethodDescription(p: *Protocol, sel: SEL, is_required: BOOL, is_instance: BOOL) MethodDescription;

extern "c" var _NSConcreteStackBlock: [32]?*anyopaque;

// ---------------------------------------------------------------------------
// Selector, class and protocol lookup (cached per name)

/// Returns the selector for `name`, registering it once and caching it.
pub fn sel(comptime name: [:0]const u8) SEL {
    const Cache = struct {
        // Referencing `name` makes this a distinct type (and variable) per selector.
        const key = name;
        var value: usize = 0;
    };
    const cached = @atomicLoad(usize, &Cache.value, .monotonic);
    if (cached != 0) return @ptrFromInt(cached);
    const s = sel_registerName(Cache.key.ptr) orelse @panic("sel_registerName failed: " ++ name);
    @atomicStore(usize, &Cache.value, @intFromPtr(s), .monotonic);
    return s;
}

/// Returns the class object for `name`, panicking if the class isn't loaded.
pub fn getClass(comptime name: [:0]const u8) *Class {
    const Cache = struct {
        const key = name;
        var value: usize = 0;
    };
    const cached = @atomicLoad(usize, &Cache.value, .monotonic);
    if (cached != 0) return @ptrFromInt(cached);
    const c = objc_getClass(Cache.key.ptr) orelse @panic("Objective-C class not found (is its framework linked?): " ++ name);
    @atomicStore(usize, &Cache.value, @intFromPtr(c), .monotonic);
    return c;
}

/// Returns the protocol object for `name`. Protocols are only registered at
/// runtime if some loaded code references them, so this can return null.
pub fn getProtocol(comptime name: [:0]const u8) ?*Protocol {
    return objc_getProtocol(name.ptr);
}

// ---------------------------------------------------------------------------
// Message sending

/// Returns the right `objc_msgSend` variant for a method returning `R`.
/// Generated code casts the result to the exact function type of the method.
pub fn msgSendFn(comptime R: type) *const fn () callconv(.c) void {
    if (builtin.cpu.arch == .x86_64) {
        if (R == c_longdouble) return @ptrCast(&objc_msgSend_fpret);
        switch (@typeInfo(R)) {
            .@"struct" => |s| if (s.layout != .@"packed" and @sizeOf(R) > 16) return @ptrCast(&objc_msgSend_stret),
            .@"union" => if (@sizeOf(R) > 16) return @ptrCast(&objc_msgSend_stret),
            else => {},
        }
    }
    return @ptrCast(&objc_msgSend);
}

/// `[T alloc]`
pub fn alloc(comptime T: type) *T {
    const send: *const fn (*Class, SEL) callconv(.c) ?*T = @ptrCast(&objc_msgSend);
    return send(T.class(), sel("alloc")).?;
}

// ---------------------------------------------------------------------------
// Memory management

pub inline fn retainObject(obj: anytype) @TypeOf(obj) {
    const r = objc_retain(@ptrCast(obj)).?;
    return @ptrCast(r);
}

pub inline fn releaseObject(obj: anytype) void {
    objc_release(@ptrCast(obj));
}

pub inline fn autoreleaseObject(obj: anytype) @TypeOf(obj) {
    const r = objc_autorelease(@ptrCast(obj)).?;
    return @ptrCast(r);
}

pub const AutoreleasePool = ?*anyopaque;

/// `@autoreleasepool {` — pair with `autoreleasePoolPop`, usually via `defer`.
pub inline fn autoreleasePoolPush() AutoreleasePool {
    return objc_autoreleasePoolPush();
}

pub inline fn autoreleasePoolPop(pool: AutoreleasePool) void {
    objc_autoreleasePoolPop(pool);
}

// ---------------------------------------------------------------------------
// Type relationships (used for compile-time checked upcasts)

fn isObjectType(comptime T: type) bool {
    if (@typeInfo(T) != .@"opaque") return false;
    return @hasDecl(T, "objc_kind");
}

fn isBlockType(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    return @hasDecl(T, "is_objc_block");
}

/// True if `Sub` is `Base` or inherits from it (following the generated `Super` decls).
pub fn isSubclassOf(comptime Sub: type, comptime Base: type) bool {
    if (Sub == Base) return true;
    if (!isObjectType(Sub) or !@hasDecl(Sub, "Super")) return false;
    if (Sub.Super == void) return false;
    return isSubclassOf(Sub.Super, Base);
}

fn checkArg(comptime T: type, comptime U: type) void {
    if (!isObjectType(U))
        @compileError("expected a pointer to an Objective-C object for a parameter of type *" ++ @typeName(T) ++ ", found *" ++ @typeName(U));
    // `id` and protocol-typed parameters accept any object, as in Objective-C.
    if (T.objc_kind != .class) return;
    // An `id` (or protocol) value can be passed anywhere, unchecked, as in Objective-C.
    if (U.objc_kind != .class) return;
    if (!isSubclassOf(U, T))
        @compileError(@typeName(U) ++ " is not a subclass of " ++ @typeName(T));
}

/// Statically checked upcast: `button.as(appkit.View)`.
pub inline fn upcast(comptime T: type, obj: anytype) *T {
    const P = @typeInfo(@TypeOf(obj)).pointer.child;
    comptime checkArg(T, P);
    return @ptrCast(obj);
}

/// Checked downcast using `isKindOfClass:` (classes) or `conformsToProtocol:`
/// (protocols): `objc.cast(foundation.String, obj)`.
pub fn cast(comptime T: type, obj: anytype) ?*T {
    const raw: ?*anyopaque = @ptrCast(obj);
    const o = raw orelse return null;
    const send: *const fn (*anyopaque, SEL, ?*anyopaque) callconv(.c) BOOL = @ptrCast(&objc_msgSend);
    const ok: bool = switch (T.objc_kind) {
        .class => fromBOOL(send(o, sel("isKindOfClass:"), T.class())),
        .protocol => if (T.protocol()) |p| fromBOOL(send(o, sel("conformsToProtocol:"), p)) else false,
        .id => true,
    };
    return if (ok) @ptrCast(o) else null;
}

// ---------------------------------------------------------------------------
// Argument conversion used by generated methods

/// Converts a method argument to an object pointer of type `T`. Accepts:
///   - `*U` where `U` is `T` or a subclass (checked at compile time)
///   - `?*U` (only for nullable parameters)
///   - `null` (only for nullable parameters)
///   - a pointer to an object pointer, e.g. an extern constant like
///     `foundation.default_run_loop_mode`
pub inline fn objectArg(comptime T: type, comptime nullable: bool, arg: anytype) if (nullable) ?*T else *T {
    const A = @TypeOf(arg);
    if (A == @TypeOf(null)) {
        if (!nullable) @compileError("null passed for a non-optional parameter of type *" ++ @typeName(T));
        return null;
    }
    switch (@typeInfo(A)) {
        .pointer => |p| {
            if (p.size != .one) @compileError("expected a single-item pointer for parameter of type *" ++ @typeName(T) ++ ", found " ++ @typeName(A));
            switch (@typeInfo(p.child)) {
                .pointer, .optional => return objectArg(T, nullable, arg.*),
                else => {},
            }
            comptime checkArg(T, p.child);
            const out: *T = @ptrCast(@constCast(arg));
            return out;
        },
        .optional => |o| {
            if (!nullable) @compileError("optional passed for a non-optional parameter of type *" ++ @typeName(T) ++ "; unwrap it first");
            const P = @typeInfo(o.child);
            if (P != .pointer) @compileError("expected an optional object pointer for parameter of type *" ++ @typeName(T) ++ ", found " ++ @typeName(A));
            comptime checkArg(T, P.pointer.child);
            return @ptrCast(arg);
        },
        else => @compileError("expected an Objective-C object pointer for parameter of type *" ++ @typeName(T) ++ ", found " ++ @typeName(A)),
    }
}

/// A converted string argument. If it was created from a Zig slice it is
/// released by `deinit`.
pub fn StringArg(comptime T: type, comptime nullable: bool) type {
    return struct {
        ptr: if (nullable) ?*T else *T,
        owned: bool,

        pub inline fn deinit(self: @This()) void {
            if (self.owned) releaseObject(self.ptr);
        }
    };
}

fn isByteSlice(comptime A: type) bool {
    switch (@typeInfo(A)) {
        .pointer => |p| switch (p.size) {
            .slice => return p.child == u8,
            .one => return switch (@typeInfo(p.child)) {
                .array => |a| a.child == u8,
                else => false,
            },
            else => return false,
        },
        else => return false,
    }
}

/// Converts a method argument to an `NSString`. Accepts everything
/// `objectArg` accepts, plus any `[]const u8`-like value (string literals,
/// slices), which is copied into a temporary `NSString`.
pub inline fn stringArg(comptime T: type, comptime nullable: bool, arg: anytype) StringArg(T, nullable) {
    const A = @TypeOf(arg);
    if (A == @TypeOf(null)) {
        if (!nullable) @compileError("null passed for a non-optional string parameter");
        return .{ .ptr = null, .owned = false };
    }
    if (comptime isByteSlice(A)) {
        return .{ .ptr = makeString(T, arg), .owned = true };
    }
    if (@typeInfo(A) == .optional) {
        if (comptime isByteSlice(@typeInfo(A).optional.child)) {
            if (!nullable) @compileError("optional passed for a non-optional string parameter; unwrap it first");
            if (arg) |s| return .{ .ptr = makeString(T, s), .owned = true };
            return .{ .ptr = null, .owned = false };
        }
    }
    return .{ .ptr = objectArg(T, nullable, arg), .owned = false };
}

const NSUTF8StringEncoding: usize = 4;

/// Creates a new (+1) `NSString` from UTF-8 bytes.
pub fn makeString(comptime T: type, s: []const u8) *T {
    const send_alloc: *const fn (*Class, SEL) callconv(.c) ?*anyopaque = @ptrCast(&objc_msgSend);
    const send_init: *const fn (?*anyopaque, SEL, [*]const u8, usize, usize) callconv(.c) ?*T = @ptrCast(&objc_msgSend);
    const obj = send_alloc(getClass("NSString"), sel("alloc"));
    return send_init(obj, sel("initWithBytes:length:encoding:"), s.ptr, s.len, NSUTF8StringEncoding).?;
}

/// Returns the UTF-8 contents of an `NSString`. The memory is owned by the
/// string (or the current autorelease pool), so copy it if you keep it around.
pub fn stringSlice(str: anytype) [:0]const u8 {
    const send: *const fn (*anyopaque, SEL) callconv(.c) ?[*:0]const u8 = @ptrCast(&objc_msgSend);
    const p = send(@ptrCast(str), sel("UTF8String")) orelse return "";
    return std.mem.span(p);
}

// ---------------------------------------------------------------------------
// NSError out-parameters

/// The error returned by methods that report failure through an `NSError **`
/// out-parameter. Use `lastError` to get the `NSError` object itself.
pub const Error = error{NSError};

threadlocal var last_error: ?*anyopaque = null;

/// Used by generated code: records the `NSError` and returns `error.NSError`.
pub fn failWith(err: anytype) Error {
    last_error = @ptrCast(err);
    return error.NSError;
}

/// The `NSError` of the last failed call on this thread, if the method
/// provided one. Pass `foundation.Error` as `T`.
///
/// Works like `errno`: every `error.NSError` sets it (to null when the method
/// failed without giving a reason), and nothing else clears it, so read it
/// right in the `catch`. The object is autoreleased: it stays valid until the
/// enclosing autorelease pool is popped; `retain` it to keep it longer.
pub fn lastError(comptime T: type) ?*T {
    return @ptrCast(last_error);
}

/// The code of `lastError` as `E`, if the error belongs to `domain`:
///
///     catch |err| {
///         if (objc.errorCode(metal.LibraryError, metal.library_error_domain)) |code| switch (code) {
///             .compile_failure => ...,
///             else => {},
///         };
///         if (objc.errorCode(isize, foundation.cocoa_error_domain) == foundation.file_read_no_such_file_error) ...
///     }
///
/// `E` is a generated code enum, or an integer type for domains whose codes
/// are plain constants (like Foundation's). Returns null if there is no
/// error, it comes from another domain, or its code doesn't fit in `E`.
pub fn errorCode(comptime E: type, domain: anytype) ?E {
    const err = last_error orelse return null;
    const want = objectArg(Object, false, domain);
    const send_domain: *const fn (*anyopaque, SEL) callconv(.c) ?*Object = @ptrCast(&objc_msgSend);
    const send_equal: *const fn (*Object, SEL, *Object) callconv(.c) BOOL = @ptrCast(&objc_msgSend);
    const send_code: *const fn (*anyopaque, SEL) callconv(.c) isize = @ptrCast(&objc_msgSend);
    const have = send_domain(err, sel("domain")) orelse return null;
    if (!fromBOOL(send_equal(have, sel("isEqualToString:"), want))) return null;
    const code = send_code(err, sel("code"));
    return switch (@typeInfo(E)) {
        .int => std.math.cast(E, code),
        .@"enum" => std.enums.fromInt(E, code),
        else => @compileError("errorCode: expected an enum or integer type for the code, found " ++ @typeName(E)),
    };
}

// ---------------------------------------------------------------------------
// Blocks

const BlockDescriptor = extern struct {
    reserved: c_ulong,
    size: c_ulong,
};

/// A block literal that can be passed to APIs taking blocks.
/// `Fn` is the block's signature, e.g. `fn (isize, ?*foundation.String) void`.
///
///     var ctx: MyState = ...;
///     const blk = objc.Block(fn (bool) void).init(&ctx, MyState.onDone);
///     thing.doSomething(&blk);
///
/// The block is created on the stack; Objective-C APIs that keep a block copy
/// it, but the copy still points at `context`, so `context` must outlive any
/// use of the block. Pass `null` as the context for functions without one.
pub fn Block(comptime Fn: type) type {
    const info = @typeInfo(Fn).@"fn";
    const Ret = info.return_type.?;
    const params = info.param_types;

    return extern struct {
        const Self = @This();
        pub const is_objc_block = true;

        isa: ?*anyopaque,
        flags: c_int,
        reserved: c_int,
        invoke: *const anyopaque,
        descriptor: *const BlockDescriptor,
        context: ?*anyopaque,

        const descriptor_value: BlockDescriptor = .{ .reserved = 0, .size = @sizeOf(Self) };

        fn P(comptime i: usize) type {
            return params[i].?;
        }

        fn Trampoline(comptime Ctx: type, comptime func: anytype) type {
            return struct {
                inline fn call(b: *const Self, args: anytype) Ret {
                    if (Ctx == @TypeOf(null)) {
                        return @call(.auto, func, args);
                    } else {
                        const ctx: Ctx = @ptrCast(@alignCast(b.context.?));
                        return @call(.auto, func, .{ctx} ++ args);
                    }
                }
                fn invoke0(b: *const Self) callconv(.c) Ret {
                    return call(b, .{});
                }
                fn invoke1(b: *const Self, a0: P(0)) callconv(.c) Ret {
                    return call(b, .{a0});
                }
                fn invoke2(b: *const Self, a0: P(0), a1: P(1)) callconv(.c) Ret {
                    return call(b, .{ a0, a1 });
                }
                fn invoke3(b: *const Self, a0: P(0), a1: P(1), a2: P(2)) callconv(.c) Ret {
                    return call(b, .{ a0, a1, a2 });
                }
                fn invoke4(b: *const Self, a0: P(0), a1: P(1), a2: P(2), a3: P(3)) callconv(.c) Ret {
                    return call(b, .{ a0, a1, a2, a3 });
                }
                fn invoke5(b: *const Self, a0: P(0), a1: P(1), a2: P(2), a3: P(3), a4: P(4)) callconv(.c) Ret {
                    return call(b, .{ a0, a1, a2, a3, a4 });
                }
                fn invoke6(b: *const Self, a0: P(0), a1: P(1), a2: P(2), a3: P(3), a4: P(4), a5: P(5)) callconv(.c) Ret {
                    return call(b, .{ a0, a1, a2, a3, a4, a5 });
                }
                const ptr: *const anyopaque = switch (params.len) {
                    0 => @ptrCast(&invoke0),
                    1 => @ptrCast(&invoke1),
                    2 => @ptrCast(&invoke2),
                    3 => @ptrCast(&invoke3),
                    4 => @ptrCast(&invoke4),
                    5 => @ptrCast(&invoke5),
                    6 => @ptrCast(&invoke6),
                    else => @compileError("blocks with more than 6 parameters are not supported yet"),
                };
            };
        }

        /// `context` is a pointer passed as the first argument to `func`, or
        /// `null` if `func` takes only the block's parameters.
        pub fn init(context: anytype, comptime func: anytype) Self {
            const Ctx = @TypeOf(context);
            return .{
                .isa = @ptrCast(&_NSConcreteStackBlock),
                .flags = 0,
                .reserved = 0,
                .invoke = Trampoline(Ctx, func).ptr,
                .descriptor = &descriptor_value,
                .context = if (Ctx == @TypeOf(null)) null else @ptrCast(@constCast(context)),
            };
        }
    };
}

// ---------------------------------------------------------------------------
// Defining classes at runtime (delegates, subclasses)

const context_ivar = "zig_context";

pub const MethodImpl = struct {
    selector: [:0]const u8,
    imp: IMP,
    types: [:0]const u8,
};

/// Describes one method for `defineClass`. `func` is a plain Zig function
/// taking the selector's arguments, optionally preceded by the receiver:
///
///     fn shouldTerminate(sender: *appkit.Application) bool
///     fn shouldTerminate(state: *State, sender: *appkit.Application) bool
///     fn shouldTerminate(self: *objc.Object, sender: *appkit.Application) bool
///
/// A receiver of an Objective-C type gets the object itself; a pointer to any
/// other type gets the Zig context given to `newInstance`. `bool` stands for
/// `BOOL`, and a non-optional object parameter is checked for nil (declare
/// it `?*T` if the caller may pass nil). Functions already written against
/// the C ABI (`self, SEL, args...` with `callconv(.c)`) are used as-is.
pub fn method(comptime selector: [:0]const u8, comptime func: anytype) MethodImpl {
    const F = @TypeOf(func);
    const params = @typeInfo(F).@"fn".param_types;
    const nargs = comptime std.mem.count(u8, selector, ":");
    if (params.len == nargs + 2 and params[1] == SEL) {
        return .{ .selector = selector, .imp = @ptrCast(&func), .types = comptime encodeMethod(F, 2) };
    }
    const has_receiver = params.len == nargs + 1;
    if (!has_receiver and params.len != nargs)
        @compileError(std.fmt.comptimePrint("method for '{s}' takes {d} arguments (plus an optional receiver), but the function has {d} parameters", .{ selector, nargs, params.len }));
    return .{
        .selector = selector,
        .imp = MethodTrampoline(func, has_receiver).imp,
        .types = comptime encodeMethod(F, @intFromBool(has_receiver)),
    };
}

/// The signature a protocol declares for one of its methods, as emitted in a
/// generated protocol's `Methods` namespace.
pub const MethodSpec = struct {
    selector: [:0]const u8,
    /// The implementation's type without the receiver, e.g. `fn (*appkit.Application) bool`.
    Fn: type,
};

/// Used by generated protocols' `implement`: like `method`, but checks `func`
/// against the signature `Proto` declares for the method called `name`.
pub fn protocolMethod(comptime Proto: type, comptime name: @EnumLiteral(), comptime func: anytype) MethodImpl {
    const method_name = @tagName(name);
    if (!@hasDecl(Proto.Methods, method_name))
        @compileError(Proto.objc_name ++ " has no method named '" ++ method_name ++ "'");
    const spec: MethodSpec = @field(Proto.Methods, method_name);
    comptime checkImplementation(Proto.objc_name, spec, @TypeOf(func));
    return method(spec.selector, func);
}

fn checkImplementation(comptime proto_name: []const u8, comptime spec: MethodSpec, comptime F: type) void {
    const want = @typeInfo(spec.Fn).@"fn";
    const have = @typeInfo(F).@"fn";
    const where = "implementation of -[" ++ proto_name ++ " " ++ spec.selector ++ "]";
    if (have.param_types.len != want.param_types.len and have.param_types.len != want.param_types.len + 1)
        @compileError(std.fmt.comptimePrint("{s} must have the signature {s} (optionally preceded by a receiver), found {s}", .{ where, @typeName(spec.Fn), @typeName(F) }));
    const first = have.param_types.len - want.param_types.len;
    for (want.param_types, have.param_types[first..], 0..) |w, h, i| {
        // The implementation may accept more than the protocol promises
        // (a superclass, or nil); never less.
        if (!acceptsValue(h.?, w.?)) @compileError(std.fmt.comptimePrint("{s}: argument {d} is declared {s}, but the protocol passes {s}{s}", .{
            where, i + 1, @typeName(h.?), @typeName(w.?), if (isNullableObjectOf(w.?, h.?)) " (it may be nil; declare it as " ++ @typeName(w.?) ++ ")" else "",
        }));
    }
    const wr = want.return_type.?;
    const hr = have.return_type.?;
    if (!acceptsValue(wr, hr))
        @compileError(where ++ " must return " ++ @typeName(wr) ++ ", found " ++ @typeName(hr));
}

/// Can a value of type `From` be used where `To` is expected? Object
/// pointers may widen to a superclass and to an optional.
fn acceptsValue(comptime To: type, comptime From: type) bool {
    if (To == From) return true;
    const to = objectPointee(To) orelse return false;
    const from = objectPointee(From) orelse return false;
    if (from.nullable and !to.nullable) return false;
    return isSubclassOf(from.T, to.T) or to.T == Object;
}

fn isNullableObjectOf(comptime Nullable: type, comptime NonNull: type) bool {
    const n = objectPointee(Nullable) orelse return false;
    const nn = objectPointee(NonNull) orelse return false;
    return n.nullable and !nn.nullable;
}

fn objectPointee(comptime P: type) ?struct { T: type, nullable: bool } {
    const nullable = @typeInfo(P) == .optional;
    const Ptr = if (nullable) @typeInfo(P).optional.child else P;
    switch (@typeInfo(Ptr)) {
        .pointer => |p| if (p.size == .one and isObjectType(p.child)) return .{ .T = p.child, .nullable = nullable },
        else => {},
    }
    return null;
}

/// The C ABI type standing in for `T` in a method implementation.
fn MethodAbi(comptime T: type) type {
    if (T == bool) return BOOL;
    return switch (@typeInfo(T)) {
        .pointer => |p| if (p.size == .one and isObjectType(p.child)) ?T else T,
        else => T,
    };
}

inline fn fromMethodAbi(comptime T: type, v: MethodAbi(T)) T {
    if (T == bool) return fromBOOL(v);
    if (MethodAbi(T) != T) return v orelse @panic("nil passed for a non-optional object parameter of type " ++ @typeName(T));
    return v;
}

inline fn toMethodAbi(comptime T: type, v: T) MethodAbi(T) {
    if (T == bool) return toBOOL(v);
    return v;
}

fn MethodTrampoline(comptime func: anytype, comptime has_receiver: bool) type {
    const F = @TypeOf(func);
    const info = @typeInfo(F).@"fn";
    const UserRet = info.return_type.?;
    if (@typeInfo(UserRet) == .error_union)
        @compileError("Objective-C methods can't return Zig errors; handle them inside " ++ @typeName(F));
    const Ret = MethodAbi(UserRet);
    const first: usize = @intFromBool(has_receiver);
    const nargs = info.param_types.len - first;

    return struct {
        fn A(comptime i: usize) type {
            return MethodAbi(info.param_types[first + i].?);
        }

        inline fn call(self: *Object, args: anytype) Ret {
            var user_args: std.meta.ArgsTuple(F) = undefined;
            if (has_receiver) {
                const R = info.param_types[0].?;
                const Child = @typeInfo(R).pointer.child;
                user_args[0] = if (comptime isObjectType(Child))
                    @ptrCast(self)
                else
                    getContext(Child, self) orelse @panic("no Zig context of type " ++ @typeName(Child) ++ " (pass one to newInstance)");
            }
            inline for (0..nargs) |i| user_args[first + i] = fromMethodAbi(info.param_types[first + i].?, args[i]);
            return toMethodAbi(UserRet, @call(.auto, func, user_args));
        }

        fn invoke0(self: *Object, _: SEL) callconv(.c) Ret {
            return call(self, .{});
        }
        fn invoke1(self: *Object, _: SEL, a0: A(0)) callconv(.c) Ret {
            return call(self, .{a0});
        }
        fn invoke2(self: *Object, _: SEL, a0: A(0), a1: A(1)) callconv(.c) Ret {
            return call(self, .{ a0, a1 });
        }
        fn invoke3(self: *Object, _: SEL, a0: A(0), a1: A(1), a2: A(2)) callconv(.c) Ret {
            return call(self, .{ a0, a1, a2 });
        }
        fn invoke4(self: *Object, _: SEL, a0: A(0), a1: A(1), a2: A(2), a3: A(3)) callconv(.c) Ret {
            return call(self, .{ a0, a1, a2, a3 });
        }
        fn invoke5(self: *Object, _: SEL, a0: A(0), a1: A(1), a2: A(2), a3: A(3), a4: A(4)) callconv(.c) Ret {
            return call(self, .{ a0, a1, a2, a3, a4 });
        }
        fn invoke6(self: *Object, _: SEL, a0: A(0), a1: A(1), a2: A(2), a3: A(3), a4: A(4), a5: A(5)) callconv(.c) Ret {
            return call(self, .{ a0, a1, a2, a3, a4, a5 });
        }
        const imp: IMP = switch (nargs) {
            0 => @ptrCast(&invoke0),
            1 => @ptrCast(&invoke1),
            2 => @ptrCast(&invoke2),
            3 => @ptrCast(&invoke3),
            4 => @ptrCast(&invoke4),
            5 => @ptrCast(&invoke5),
            6 => @ptrCast(&invoke6),
            else => @compileError("methods with more than 6 arguments are not supported yet"),
        };
    };
}

/// Creates (once) and registers a new Objective-C class. Every instance gets
/// a pointer-sized slot for Zig state, see `newInstance` and `getContext`.
/// Method type encodings are taken from the listed protocols when they
/// declare the selector, otherwise derived from the Zig function type.
pub fn defineClass(
    comptime name: [:0]const u8,
    comptime Super: type,
    comptime protocols: []const [:0]const u8,
    comptime methods: []const MethodImpl,
) *Class {
    if (objc_getClass(name.ptr)) |existing| return existing;
    const cls = objc_allocateClassPair(Super.class(), name.ptr, 0) orelse
        @panic("objc_allocateClassPair failed for " ++ name);
    _ = class_addIvar(cls, context_ivar, @sizeOf(usize), 3, "^v");

    inline for (protocols) |pname| {
        if (objc_getProtocol(pname.ptr)) |p| _ = class_addProtocol(cls, p);
    }
    inline for (methods) |m| {
        const s = sel(m.selector);
        var types: [*:0]const u8 = m.types.ptr;
        inline for (protocols) |pname| {
            if (objc_getProtocol(pname.ptr)) |p| {
                for ([_]BOOL{ YES, NO }) |required| {
                    const d = protocol_getMethodDescription(p, s, required, YES);
                    if (d.types) |t| types = t;
                }
            }
        }
        _ = class_addMethod(cls, s, m.imp, types);
    }
    objc_registerClassPair(cls);
    return cls;
}

/// `[[cls alloc] init]` and stores `context` in the instance's Zig slot.
pub fn newInstance(cls: *Class, context: ?*anyopaque) *Object {
    const send_alloc: *const fn (*Class, SEL) callconv(.c) ?*Object = @ptrCast(&objc_msgSend);
    const send_init: *const fn (*Object, SEL) callconv(.c) ?*Object = @ptrCast(&objc_msgSend);
    const obj = send_init(send_alloc(cls, sel("alloc")).?, sel("init")).?;
    setContext(obj, context);
    return obj;
}

fn contextSlot(obj: anytype) ?*?*anyopaque {
    const raw: *anyopaque = @ptrCast(obj);
    const ivar = class_getInstanceVariable(object_getClass(raw), context_ivar) orelse return null;
    const offset: usize = @intCast(ivar_getOffset(ivar));
    return @ptrFromInt(@intFromPtr(raw) + offset);
}

pub fn setContext(obj: anytype, context: ?*anyopaque) void {
    if (contextSlot(obj)) |slot| slot.* = context;
}

/// Returns the Zig state stored with `newInstance`/`setContext`.
pub fn getContext(comptime T: type, obj: anytype) ?*T {
    const slot = contextSlot(obj) orelse return null;
    return @ptrCast(@alignCast(slot.*));
}

/// Type encoding of a method implemented by `F`, whose method arguments start
/// at parameter `first`.
fn encodeMethod(comptime F: type, comptime first: usize) [:0]const u8 {
    const info = @typeInfo(F).@"fn";
    comptime var e: [:0]const u8 = encodeType(info.return_type.?) ++ "@:";
    inline for (info.param_types[first..]) |p| e = e ++ encodeType(p.?);
    return e;
}

fn encodeType(comptime T: type) [:0]const u8 {
    return switch (@typeInfo(T)) {
        .void => "v",
        // `bool` in a method implementation stands for `BOOL`.
        .bool => if (BOOL == bool) "B" else "c",
        .int => |i| switch (i.bits) {
            8 => if (i.signedness == .signed) "c" else "C",
            16 => if (i.signedness == .signed) "s" else "S",
            32 => if (i.signedness == .signed) "i" else "I",
            64 => if (i.signedness == .signed) "q" else "Q",
            else => "?",
        },
        .float => |f| switch (f.bits) {
            32 => "f",
            64 => "d",
            else => "D",
        },
        .pointer => |p| if (p.child == Class)
            "#"
        else if (p.child == Selector)
            ":"
        else if (isObjectType(p.child))
            "@"
        else if (isBlockType(p.child))
            "@?"
        else
            "^v",
        .optional => |o| encodeType(o.child),
        .@"enum" => |en| encodeType(en.tag_type),
        .@"struct" => |s| if (s.layout == .@"packed") encodeType(s.backing_integer.?) else blk: {
            comptime var e: [:0]const u8 = "{?=";
            inline for (s.field_types) |F| e = e ++ encodeType(F);
            break :blk e ++ "}";
        },
        else => "?",
    };
}

/// The common length of slices passed for one C length parameter: `slices`
/// is a tuple of slices and optional slices, and null ones don't count.
/// Panics if two lengths differ.
pub fn sliceLen(slices: anytype) usize {
    var len: ?usize = null;
    inline for (slices) |s| {
        const n: ?usize = switch (@typeInfo(@TypeOf(s))) {
            .optional => if (s) |x| x.len else null,
            else => s.len,
        };
        if (n) |v| {
            if (len) |l| {
                if (l != v) @panic("slices passed for the same C length must have the same length");
            } else len = v;
        }
    }
    return len orelse 0;
}
