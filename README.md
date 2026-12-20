# darwin-zig

Idiomatic Zig bindings for Apple's frameworks (Foundation, AppKit, Metal, …),
generated at build time from the SDK on your machine — in the spirit of
[vulkan-zig](https://github.com/Snektron/vulkan-zig).

```zig
const darwin = @import("darwin");
const foundation = darwin.foundation;
const appkit = darwin.appkit;

const app = appkit.Application.sharedApplication();
_ = app.setActivationPolicy(.regular);

const window = appkit.Window.initWithContentRectStyleMaskBackingDefer(
    .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 640, .height = 400 } },
    .{ .titled = true, .closable = true, .resizable = true },
    .buffered,
    false,
);
window.setTitle("Hello from Zig");
window.makeKeyAndOrderFront(null);

const text = try foundation.String.initWithContentsOfFileEncoding("/etc/hosts", foundation.utf8_string_encoding);
defer text.release();
```

No `objc_msgSend`, selectors or `id` in user code; those live in the generated
code and a small runtime module (`src/objc.zig`).

> **Status: early.** Requires Zig 0.17. Bindings for 217 of the 219 macOS SDK
> frameworks with Objective-C/C headers generate and type-check (every
> declaration, arm64 and x86_64); the exceptions are DriverKit (C++ headers)
> and Tk (needs X11). The examples run on macOS (arm64). Generic methods (those
> with `anytype` parameters) are only compiled when used, so expect rough
> edges there.

## Using it

```zig
// build.zig
const darwin = b.dependency("darwin_zig", .{
    .target = target,
    .optimize = optimize,
    .frameworks = @as([]const []const u8, &.{ "Foundation", "AppKit" }),
});
exe.root_module.addImport("darwin", darwin.module("darwin"));
```

Options: `frameworks`, `sdk` (default `xcrun --show-sdk-path`), `libclang`
(default: from the Xcode toolchain), `clang-target` (default
`arm64-apple-macos14.0`), `extractor` and `generator` (prebuilt tools to run
instead of building them) and `tool-target` (what the tools are built for,
default the build machine).

In this repo:

| Command | What it does |
|---|---|
| `zig build gen` | Generates the bindings into `zig-out/darwin/` so you can read them |
| `zig build run-window` | Runs `examples/window.zig` (AppKit window + delegate) |
| `zig build run-metal` | Runs `examples/metal_compute.zig` (adds two arrays on the GPU and checks the result) |
| `zig build test-runtime` | Calls Foundation and Metal through slice parameters (`examples/runtime_test.zig`) |
| `zig build test` | Naming unit tests, and bindings for apple-api-registry's fixture facts and semantics compared with `test/expected/fixture` and type-checked (no SDK needed) |
| `zig build update-fixtures` | Regenerates `test/expected/fixture` after an intended output change |
| `tools/golden.sh DIR Framework...` | Generates bindings and a SHA-256 manifest, to check that a change keeps the output identical |
| `tools/sweep.sh DIR` | Generates and type-checks every framework in the SDK for arm64 and x86_64, and counts skipped declarations |

## How it works

1. **Extract.** [apple-api-registry](../apple-api-registry)'s `apple-api
   extract` parses one translation unit that `#import`s each requested
   framework with libclang (from Xcode, loaded at run time) and writes the
   **facts**: every declaration and type, as JSON. darwin-zig depends on the
   registry (`build.zig.zon`) and runs it at build time; `--semantics`
   passes the registry's hand-written entries, such as IOKit's headers.
   The generator gets the same semantics (see [Semantics](#semantics)).
2. **Collect.** The generator (`generator/`, no libclang) reads the facts,
   records which framework each declaration comes from (by header), and
   merges categories into their classes.
3. **Name.** Prefixes are stripped and names follow Zig style: one
   namespace per framework, with conflicts resolved per file.
4. **Emit.** It writes one `.zig` file per framework. Requested frameworks
   are emitted in full. Anything they reference from other frameworks
   (`CGRect`, `CALayer`, …) is pulled in on demand.

## Translation rules

| Objective-C / C | Zig |
|---|---|
| `NSWindow` (AppKit) | `appkit.Window`, an `opaque` with methods, `Super`, `as()`, `retain/release` |
| `-setTitle:` / `title` property | `window.setTitle("…")`, `window.title()` |
| `-initWithContentRect:styleMask:…` | `Window.initWithContentRectStyleMask…(…)`, which does alloc + init and returns a +1 object |
| selectors with several parts: `-newBufferWithBytes:length:options:` | named by the first part, `device.newBufferWithBytes(…)`, when that is unambiguous. Otherwise every part stays: `initWithContentRect:styleMask:backing:defer:` has a `…:screen:` sibling, so it's `initWithContentRectStyleMaskBackingDefer`. This is decided once per selector, where it is first declared, so subclasses and adopters use the same name. The doc comment always shows the full selector. |
| inherited methods | repeated on every subclass (`button.setFrame(…)`, no `as()` needed); `instancetype` becomes the subclass, and the subclass's own redeclarations win |
| `_Nullable` / `_Nonnull` | `?*T` / `*T` (unannotated is treated as nullable) |
| object parameters | `anytype`: takes the class or any subclass (checked at compile time), `null` if nullable |
| `NSString *` parameters | also accept `[]const u8` / string literals (a temporary `NSString` is made and released) |
| `BOOL` | `bool` |
| trailing `NSError **` + `BOOL`/object return (Swift's `throws` rule) | `objc.Error!void` / `objc.Error!*T`; details via `objc.lastError(foundation.Error)`. `NS_SWIFT_NOTHROW` methods are left alone. The `error:` piece is dropped from the name, and `fooAndReturnError:` becomes `foo` unless that name is taken |
| `NS_ENUM` | non-exhaustive `enum(T)` with stripped tag names (`.buffered`) |
| `NS_OPTIONS` | `packed struct` of `bool`s (`.{ .titled = true }`) as in vulkan-zig, with `toInt/fromInt/merge/intersect/subtract/complement/contains`, `IntType` and `all_known` |
| `NS_OPTIONS` with small enums packed into bit ranges (`option_field` semantics) | typed enum fields: `.{ .storage_mode = .private }`, `.{ .by = .words, .reverse = true }`; the old constant names still work |
| anonymous enums | `pub const utf8_string_encoding: usize = 4;` |
| structs | `extern struct` with snake_case fields (bitfield structs keep size/alignment only) |
| `typedef CGRect NSRect` | `pub const Rect = coregraphics.Rect;` |
| `NSInteger`, `CGFloat`, `uint32_t`, … | `isize`, `f64`, `u32`, … |
| C functions | `foundation.stringFromClass(…)` (prefix stripped, camelCase); `static inline` functions are skipped |
| `extern NSString *const X` | `pub const x = &…;` (object parameters accept these pointers directly) |
| blocks | `*const objc.Block(fn (Args…) Ret)` |
| `id<Protocol>` | the protocol type, with its methods and those of the protocols it extends callable |
| `@protocol` (implementing it) | `Proto.Methods.x` holds each method's selector and expected `fn` type; `Proto.implement(.x, f)` checks `f` against it |
| pointer + length parameters (`slice` semantics): `-[NSData initWithBytes:length:]`, `CGContextFillRects(c, rects, count)` | one Zig slice per pointer: `Data.initWithBytesLength(bytes)`, `cgContextFillRects(c, rects)`; pointers that share a length must have the same `.len` (checked) |
| `NSRange`, `CFRange` (any struct of `location` and `length`) | `.fromSlice(location, items)` for methods that take a pointer and a range: `encoder.setBuffersOffsetsWithRange(&buffers, &offsets, .fromSlice(0, &buffers))` |
| `id`, generics (`ObjectType`) | `*objc.Object`; use `objc.cast(T, obj)` for a checked downcast |

Method names are the selector pieces joined in camelCase, so you can find
them from Apple's documentation: `addObserver:selector:name:object:` becomes
`addObserverSelectorNameObject`. A trailing `error:` piece is dropped when
it's turned into an error union.

## Runtime helpers (`darwin.objc`)

- `autoreleasePoolPush()` / `autoreleasePoolPop(pool)`
- `cast(T, obj) ?*T`: checked downcast (`isKindOfClass:` / `conformsToProtocol:`)
- `Block(fn (…) R).init(&context, func)`: pass Zig callbacks to block APIs
- `defineClass(name, Super, protocols, methods)` + `method(sel, fn)` +
  `newInstance(cls, context)` + `getContext(T, obj)`: delegates and subclasses.
  Methods are plain Zig functions (`fn (state: *State, sender: *appkit.Application) bool`);
  the C ABI wrapper, `BOOL` conversion and nil checks are generated by `method`.
  For protocol methods prefer `appkit.ApplicationDelegate.implement(.applicationDockMenu, f)`:
  it checks `f` at compile time against the header's signature (each protocol's
  `Methods` namespace), including which parameters may be nil.
- `lastError(foundation.Error)`: the `NSError` behind the last `error.NSError`.
  Like `errno`: read it in the `catch`; it's autoreleased, so it's valid until the pool pops
- `errorCode(E, domain)`: the last error's code as `E` if it's from `domain`, e.g.
  `errorCode(metal.LibraryError, metal.library_error_domain)` or
  `errorCode(isize, foundation.cocoa_error_domain) == foundation.file_read_no_such_file_error`.
  Apple doesn't declare which errors a method can return, so there are no per-method error sets
- `stringSlice(str)`: UTF-8 contents of an `NSString`

## API notes

Headers are parsed as clang modules so that the SDK's API notes apply: YAML
files Apple ships next to the headers (`Foundation.apinotes`, ...) with
corrections the headers themselves don't carry, mainly nullability. Swift
sees the same corrections, so a method that is non-optional in Swift is
non-optional here too (in AppKit, 2,800 fewer optional return values).
`apple-api extract --no-api-notes` turns this off; `--module-cache DIR`
picks clang's module cache (default: clang's own).

## Semantics

Some things the headers don't say reliably. vulkan-zig gets them from the
Vulkan registry; here they come from
[apple-api-registry](../apple-api-registry)'s hand-written **semantics**,
one JSON file per framework (`semantics/Metal.json`), each entry with
evidence that points at the header that justifies it. The generator uses an
entry instead of its own guess wherever one applies, and fails on kinds it
doesn't know. It uses:

- **`option_field`**: a small enum packed into a range of bits of an
  option set, like the storage mode in bits 4-7 of `MTLResourceOptions`:
  ```json
  {"kind":"option_field","type":"MTLResourceOptions","name":"storage_mode","prefix":"MTLResourceStorageMode","shift":4,"bits":4,"evidence":[{"header":"Metal/MTLResource.h","symbols":["MTLResourceStorageModeShift","MTLResourceStorageModeMask"]}]}
  ```
  Values are the constants matching `prefix`/`suffix` (or `only`), or the
  constants of another enum (`values_from`, as in `CGBitmapInfo`).
- **`plain_enum`**: types declared as option sets that are really a single
  value (`SecPadding`).
- **`header_owner`**: headers whose declarations belong to another
  framework (`objc/NSObject.h` is Foundation, `CoreFoundation/CFCGTypes.h`
  is CoreGraphics).
- **`slice`**: pointer parameters whose length is another parameter. The
  pointers become Zig slices and the length parameter disappears:
  ```json
  {"kind":"slice","method":"-[MTLDevice newBufferWithBytes:length:options:]","pointers":["pointer"],"length":"length","unit":"bytes"}
  ```
  ```zig
  const buffer = device.newBufferWithBytes(std.mem.asBytes(&values), .storage_mode_shared);
  ```
  A `void *` takes `[]const u8` (`unit: bytes`); a typed pointer takes
  `[]const T`, or `[]T` when the callee writes to it. An entry for a method
  applies to every class that inherits or redeclares it and every class
  adopting the protocol that declares it. C functions with entries get a
  `pub fn` wrapper. Every candidate in Foundation, Metal and CoreGraphics
  has been reviewed (`not_slice` records the rejected ones, such as the
  `NoCopy` initializers, which keep the pointer).

`apple-api validate` checks every entry against the SDK (a constant outside
its field's bits, overlapping fields, a prefix that matches nothing, an
entry no longer needed, evidence that isn't in the header), and the
generator repeats the option-field checks, so an SDK update can't silently
make them wrong. `--semantics DIR` can be given more than once to add your
own.

Every option set in the macOS SDK has been reviewed: 610 sets, of which the 55
that looked suspicious (multi-bit values, masks, shifted values) were checked
against their headers. Entries were needed for 18 of them; the rest are
ordinary flags whose extra constants are masks or combinations.

## Known gaps / next steps

- **More semantics**: slices for the frameworks not yet reviewed
  (`apple-api review slices --unreviewed AppKit`), method renames, wrong
  nullability.
- **Generics**: `NSArray<NSString *>` is just `*foundation.Array` for now.
- **Variadic methods** (`stringWithFormat:`) are skipped.
- **C pointers** without a `slice` entry are `*T`, except `const` pointers to
  numbers (`[*]const T`) and C strings (`[*:0]const u8`).
- **Methods that take a pointer and an `NSRange`** (`setBuffers:offsets:withRange:`)
  keep raw pointers; `Range.fromSlice` builds the range from a slice.
- **Swift-only frameworks** (SwiftUI, … 72 in the macOS SDK) are out of scope,
  as are DriverKit (C++) and Tk (needs X11 headers).
- iOS should mostly work with `-Dclang-target=arm64-apple-ios17.0`, but it's untested.

## Legal note

Bindings are generated locally from the SDK you have installed. The repository
contains no Apple headers, documentation text or SDK files, and the generated
files carry no doc comments copied from the headers (only selectors, names and
availability).
