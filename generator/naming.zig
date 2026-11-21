//! Name translation: Apple's C/Objective-C names to Zig-style names.
//!
//!   types      NSURLSession          -> UrlSession        (prefix stripped, PascalCase)
//!   methods    initWithContentsOfURL:error: -> initWithContentsOfUrl
//!   functions  CGRectMake            -> rectMake          (prefix stripped, camelCase)
//!   constants  NSFontAttributeName   -> font_attribute_name
//!   enum tags  NSBackingStoreBuffered -> .buffered        (common prefix stripped)
//!   fields / parameters  contentRect -> content_rect

const std = @import("std");
const Allocator = std.mem.Allocator;

fn oom() noreturn {
    @panic("out of memory");
}

/// Splits an identifier into words (strip framework prefixes first, since
/// "NSURLSession" splits as "NSURL", "Session"):
///   "initWithContentsOfURL" -> init With Contents Of URL
///   "UTF8String" -> UTF8 String,  "Texture2DArray" -> Texture 2D Array
pub fn splitWords(gpa: Allocator, name: []const u8) [][]const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < name.len) {
        if (name[i] == '_' or name[i] == '-' or name[i] == ' ') {
            i += 1;
            continue;
        }
        const start = i;
        const c = name[i];
        if (std.ascii.isUpper(c)) {
            // Run of capitals: "URL" in "URLSession" ends before the "S" of "Session".
            var j = i + 1;
            while (j < name.len and std.ascii.isUpper(name[j])) j += 1;
            if (j < name.len and std.ascii.isLower(name[j])) {
                if (j - i > 1) {
                    j -= 1; // acronym followed by a capitalized word
                } else {
                    while (j < name.len and std.ascii.isLower(name[j])) j += 1;
                }
            }
            i = j;
        } else if (std.ascii.isLower(c)) {
            var j = i + 1;
            while (j < name.len and std.ascii.isLower(name[j])) j += 1;
            i = j;
        } else if (std.ascii.isDigit(c)) {
            var j = i + 1;
            while (j < name.len and std.ascii.isDigit(name[j])) j += 1;
            // "2D", "3D": keep the dimension letter with the number.
            if (j < name.len and name[j] == 'D' and (j + 1 >= name.len or !std.ascii.isLower(name[j + 1]))) j += 1;
            i = j;
        } else {
            i += 1;
            continue;
        }
        // Digits directly after a word belong to it ("UTF8", "Base64", "Float32").
        if (!std.ascii.isDigit(c) and i < name.len and std.ascii.isDigit(name[i])) {
            var j = i;
            while (j < name.len and std.ascii.isDigit(name[j])) j += 1;
            const followed_by_dim = j < name.len and name[j] == 'D' and (j + 1 >= name.len or !std.ascii.isLower(name[j + 1]));
            if (!followed_by_dim) i = j;
        }
        words.append(gpa, name[start..i]) catch oom();
    }
    // "sRGB", "iOS", "macOS": a short lowercase word glued to an acronym is one word.
    var out: std.ArrayList([]const u8) = .empty;
    var k: usize = 0;
    while (k < words.items.len) : (k += 1) {
        const w = words.items[k];
        if (k + 1 < words.items.len) {
            const nx = words.items[k + 1];
            const adjacent = w.ptr + w.len == nx.ptr;
            const lower = for (w) |ch| {
                if (!std.ascii.isLower(ch)) break false;
            } else true;
            const acronym = for (nx) |ch| {
                if (!std.ascii.isUpper(ch)) break false;
            } else true;
            if (adjacent and lower and acronym and (w.len == 1 or std.mem.eql(u8, nx, "OS"))) {
                out.append(gpa, w.ptr[0 .. w.len + nx.len]) catch oom();
                k += 1;
                continue;
            }
        }
        out.append(gpa, w) catch oom();
    }
    return out.items;
}

fn appendLower(gpa: Allocator, out: *std.ArrayList(u8), w: []const u8) void {
    for (w) |ch| out.append(gpa, std.ascii.toLower(ch)) catch oom();
}

fn appendCapitalized(gpa: Allocator, out: *std.ArrayList(u8), w: []const u8) void {
    for (w, 0..) |ch, k| out.append(gpa, if (k == 0) std.ascii.toUpper(ch) else std.ascii.toLower(ch)) catch oom();
}

pub fn pascalWords(gpa: Allocator, words: []const []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (words) |w| appendCapitalized(gpa, &out, w);
    return out.items;
}

pub fn camelWords(gpa: Allocator, words: []const []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (words, 0..) |w, k| {
        if (k == 0) appendLower(gpa, &out, w) else appendCapitalized(gpa, &out, w);
    }
    return out.items;
}

pub fn snakeWords(gpa: Allocator, words: []const []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (words, 0..) |w, k| {
        if (k != 0) out.append(gpa, '_') catch oom();
        appendLower(gpa, &out, w);
    }
    return out.items;
}

pub fn pascal(gpa: Allocator, name: []const u8) []const u8 {
    return pascalWords(gpa, splitWords(gpa, name));
}

pub fn camel(gpa: Allocator, name: []const u8) []const u8 {
    return camelWords(gpa, splitWords(gpa, name));
}

pub fn snake(gpa: Allocator, name: []const u8) []const u8 {
    return snakeWords(gpa, splitWords(gpa, name));
}

/// Removes the first matching prefix (e.g. "NS", "CG", "kCF") if what follows
/// starts a new word. Returns the name unchanged otherwise.
pub fn stripPrefix(name: []const u8, prefixes: []const []const u8) []const u8 {
    var n = name;
    while (n.len > 0 and n[0] == '_') n = n[1..];
    // Constants like kCFAllocatorDefault / kCGColorSpaceSRGB.
    if (n.len > 2 and n[0] == 'k' and std.ascii.isUpper(n[1])) {
        const rest = stripPrefix(n[1..], prefixes);
        if (rest.len != n.len - 1) return rest;
    }
    for (prefixes) |p| {
        if (n.len > p.len and std.mem.startsWith(u8, n, p)) {
            const next = n[p.len];
            if (std.ascii.isUpper(next)) return n[p.len..];
        }
    }
    return n;
}

/// Method name from a selector: pieces are joined in camelCase.
///   "initWithContentRect:styleMask:backing:defer:" -> "initWithContentRectStyleMaskBackingDefer"
/// `drop_last` removes the final piece (used for a trailing `error:`).
/// `error_transform`: the trailing `NSError **` parameter becomes an error
/// union, so its selector piece is dropped like Swift does (`writeToFile:atomically:error:`
/// -> `writeToFileAtomically`, `closeAndReturnError:` -> `close`).
pub fn methodName(gpa: Allocator, selector: []const u8, error_transform: bool) []const u8 {
    var pieces: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, selector, ':');
    while (it.next()) |p| {
        if (p.len != 0) pieces.append(gpa, p) catch oom();
    }
    if (error_transform and pieces.items.len > 0) {
        const last = &pieces.items[pieces.items.len - 1];
        const suffix = "AndReturnError";
        if (std.mem.eql(u8, last.*, "error") and pieces.items.len > 1) {
            pieces.items.len -= 1;
        } else if (std.mem.endsWith(u8, last.*, suffix) and last.len > suffix.len) {
            last.* = last.*[0 .. last.len - suffix.len];
        }
    }
    var words: std.ArrayList([]const u8) = .empty;
    for (pieces.items) |p| words.appendSlice(gpa, splitWords(gpa, p)) catch oom();
    if (words.items.len == 0) return "method";
    return camelWords(gpa, words.items);
}

/// The method's name from the first part of its selector only, without the
/// argument labels: `newBufferWithBytes:length:options:` -> `newBufferWithBytes`.
/// With `error_transform`, a single `fooAndReturnError:` part becomes `foo`.
/// Callers fall back to `methodName` when two methods would share a name.
pub fn baseMethodName(gpa: Allocator, selector: []const u8, error_transform: bool) []const u8 {
    const colon = std.mem.indexOfScalar(u8, selector, ':') orelse return methodName(gpa, selector, error_transform);
    const first = selector[0..colon];
    const only_one = colon == selector.len - 1;
    return methodName(gpa, if (only_one) selector else first, error_transform and only_one);
}

/// Cocoa method families whose results the caller owns (+1).
pub fn isOwnedFamily(selector: []const u8) bool {
    var s = selector;
    while (s.len > 0 and s[0] == '_') s = s[1..];
    const families = [_][]const u8{ "alloc", "new", "copy", "mutableCopy", "init" };
    for (families) |f| {
        if (std.mem.startsWith(u8, s, f)) {
            if (s.len == f.len) return true;
            const next = s[f.len];
            if (!std.ascii.isLower(next)) return true;
        }
    }
    return false;
}

pub fn isInitFamily(selector: []const u8) bool {
    if (!std.mem.startsWith(u8, selector, "init")) return false;
    if (selector.len == 4) return true;
    const next = selector[4];
    return !std.ascii.isLower(next);
}

/// True if `name` can't be used as a bare Zig identifier.
pub fn needsEscape(name: []const u8) bool {
    if (name.len == 0) return true;
    if (std.zig.Token.getKeyword(name) != null) return true;
    if (std.zig.primitives.isPrimitive(name)) return true;
    if (!std.zig.isValidId(name)) return true;
    return false;
}

/// Returns `name` or `@"name"` as needed.
pub fn ident(gpa: Allocator, name: []const u8) []const u8 {
    if (!needsEscape(name)) return name;
    return std.fmt.allocPrint(gpa, "@\"{s}\"", .{name}) catch oom();
}

/// Strips the words shared by all `names` (and keeps at least one word each).
/// Used for enum tags: NSWindowStyleMaskTitled, NSWindowStyleMaskClosable -> titled, closable.
pub fn commonPrefixWords(gpa: Allocator, names: []const []const u8, type_name: []const u8) usize {
    if (names.len == 0) return 0;
    const first = splitWords(gpa, names[0]);
    var common: usize = first.len;
    if (names.len == 1) {
        // Single constant: strip only what it shares with the type name.
        const tw = splitWords(gpa, type_name);
        common = 0;
        while (common < first.len and common < tw.len and std.mem.eql(u8, first[common], tw[common])) common += 1;
    } else {
        for (names[1..]) |n| {
            const w = splitWords(gpa, n);
            var k: usize = 0;
            while (k < common and k < w.len and std.mem.eql(u8, first[k], w[k])) k += 1;
            common = k;
        }
    }
    // Every name must keep at least one word, and shouldn't start with a digit.
    while (common > 0) {
        var ok = true;
        for (names) |n| {
            const w = splitWords(gpa, n);
            if (w.len <= common or std.ascii.isDigit(w[common][0])) {
                ok = false;
                break;
            }
        }
        if (ok) break;
        common -= 1;
    }
    return common;
}

pub fn dropWords(gpa: Allocator, name: []const u8, count: usize) [][]const u8 {
    const w = splitWords(gpa, name);
    return w[@min(count, w.len)..];
}

test methodName {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("addObserverSelectorNameObject", methodName(a, "addObserver:selector:name:object:", false));
    try std.testing.expectEqualStrings("writeToFileAtomically", methodName(a, "writeToFile:atomically:error:", true));
    try std.testing.expectEqualStrings("close", methodName(a, "closeAndReturnError:", true));
    try std.testing.expectEqualStrings("readDataToEndOfFile", methodName(a, "readDataToEndOfFileAndReturnError:", true));
    try std.testing.expectEqualStrings("closeAndReturnError", methodName(a, "closeAndReturnError:", false));
}

test splitWords {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("urlSession", camel(a, "URLSession"));
    try std.testing.expectEqualStrings("initWithContentsOfUrl", camel(a, "initWithContentsOfURL"));
    try std.testing.expectEqualStrings("utf8_string", snake(a, "UTF8String"));
    try std.testing.expectEqualStrings("Texture2dArray", pascal(a, "Texture2DArray"));
    try std.testing.expectEqualStrings("Rect", pascal(a, stripPrefix("CGRect", &.{"CG"})));
    try std.testing.expectEqualStrings("allocator_default", snake(a, stripPrefix("kCFAllocatorDefault", &.{"CF"})));
}

test baseMethodName {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("newBufferWithBytes", baseMethodName(a, "newBufferWithBytes:length:options:", false));
    try std.testing.expectEqualStrings("writeToUrl", baseMethodName(a, "writeToURL:options:error:", true));
    try std.testing.expectEqualStrings("commitEditing", baseMethodName(a, "commitEditingAndReturnError:", true));
    try std.testing.expectEqualStrings("setTitle", baseMethodName(a, "setTitle:", false));
    try std.testing.expectEqualStrings("title", baseMethodName(a, "title", false));
}
