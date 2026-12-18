//! Calls real Foundation and Metal APIs through the slice parameters that
//! apple-api-registry's `slice` semantics give them, and checks the results;
//! and links a framework of headers alone beside them. Run with
//! `zig build test-runtime`.

const std = @import("std");
const darwin = @import("darwin");
const objc = darwin.objc;
const foundation = darwin.foundation;
const metal = darwin.metal;

test "a framework of headers alone gives its constants, and links beside the rest" {
    // CoreAudioTypes has no binary in the SDK: linking it would fail the whole test binary.
    try std.testing.expectEqual(@as(u32, std.mem.readInt(u32, "lpcm", .big)), darwin.coreaudiotypes.format_linear_pcm);
    try std.testing.expectEqual(darwin.coreaudiotypes.format_flag_is_float | darwin.coreaudiotypes.format_flag_is_packed, darwin.coreaudiotypes.format_flags_native_float_packed);
}

test "NSData from a byte slice, and back into a buffer" {
    const pool = objc.autoreleasePoolPush();
    defer objc.autoreleasePoolPop(pool);
    const bytes = "hello, slices";
    const data = foundation.Data.dataWithBytes(bytes);
    try std.testing.expectEqual(bytes.len, data.length());
    var buf: [bytes.len]u8 = undefined;
    data.getBytesLength(&buf);
    try std.testing.expectEqualStrings(bytes, &buf);
}

test "NSMutableData appends a slice" {
    const pool = objc.autoreleasePoolPush();
    defer objc.autoreleasePoolPop(pool);
    const data = foundation.MutableData.dataWithLength(0) orelse return error.OutOfMemory;
    data.appendBytes("abc");
    data.appendBytes("de");
    try std.testing.expectEqual(@as(usize, 5), data.length());
}

test "NSArray from a slice of objects" {
    const pool = objc.autoreleasePoolPush();
    defer objc.autoreleasePoolPop(pool);
    const a = objc.makeString(foundation.String, "a");
    const b = objc.makeString(foundation.String, "b");
    const array = foundation.Array.arrayWithObjectsCount(&.{ @ptrCast(a), @ptrCast(b) });
    try std.testing.expectEqual(@as(usize, 2), array.count());
    try std.testing.expectEqual(@as(*objc.Object, @ptrCast(b)), array.objectAtIndex(1));
}

test "NSDictionary: two slices for one count" {
    const pool = objc.autoreleasePoolPush();
    defer objc.autoreleasePoolPop(pool);
    const keys = [_]?*foundation.Copying{ @ptrCast(objc.makeString(foundation.String, "one")), @ptrCast(objc.makeString(foundation.String, "two")) };
    const values = [_]?*objc.Object{ @ptrCast(objc.makeString(foundation.String, "1")), @ptrCast(objc.makeString(foundation.String, "2")) };
    const dict = foundation.Dictionary.dictionaryWithObjectsForKeysCount(&values, &keys);
    try std.testing.expectEqual(@as(usize, 2), dict.count());

    // And out again, into two buffers of the dictionary's size.
    var got_keys: [2]?*objc.Object = undefined;
    var got_values: [2]?*objc.Object = undefined;
    dict.getObjectsAndKeysCount(&got_values, &got_keys);
    for (got_keys, got_values) |k, v| try std.testing.expectEqual(dict.objectForKey(k.?), v);
}

test "NSString.getCString fills a buffer up to its length" {
    const pool = objc.autoreleasePoolPush();
    defer objc.autoreleasePoolPop(pool);
    const s = objc.makeString(foundation.String, "zig");
    var buf: [16]u8 = undefined;
    try std.testing.expect(s.getCStringMaxLengthEncoding(&buf, foundation.utf8_string_encoding));
    try std.testing.expectEqualStrings("zig", std.mem.sliceTo(&buf, 0));
    // Too small for "zig" and its terminator: fails instead of overflowing.
    var small: [3]u8 = undefined;
    try std.testing.expect(!s.getCStringMaxLengthEncoding(&small, foundation.utf8_string_encoding));
}

test "NSString from UTF-16 characters" {
    const pool = objc.autoreleasePoolPush();
    defer objc.autoreleasePoolPop(pool);
    const chars = std.unicode.utf8ToUtf16LeStringLiteral("héllo");
    const s = foundation.String.stringWithCharacters(chars);
    try std.testing.expectEqual(chars.len, s.length());
}

test "a slice for a pointer + NSRange method" {
    const pool = objc.autoreleasePoolPush();
    defer objc.autoreleasePoolPop(pool);
    const s = objc.makeString(foundation.String, "range");
    var buf: [3]u16 = undefined;
    // -getCharacters:range: with the range {1, buf.len}.
    s.getCharactersRange(&buf, 1);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("ang"), &buf);
}

test "NSRange.fromSlice" {
    const items = [_]u8{ 1, 2, 3 };
    const r: foundation.Range = .fromSlice(4, &items);
    try std.testing.expectEqual(@as(usize, 4), r.location);
    try std.testing.expectEqual(@as(usize, 3), r.length);
}

test "NSData.getBytes into a slice for a range" {
    const pool = objc.autoreleasePoolPush();
    defer objc.autoreleasePoolPop(pool);
    const data = foundation.Data.dataWithBytes("0123456789");
    var buf: [4]u8 = undefined;
    data.getBytesRange(&buf, 3);
    try std.testing.expectEqualStrings("3456", &buf);
}

test "NSIndexPath from a slice of indexes" {
    const pool = objc.autoreleasePoolPush();
    defer objc.autoreleasePoolPop(pool);
    const path = foundation.IndexPath.indexPathWithIndexes(&.{ 3, 1, 4 });
    try std.testing.expectEqual(@as(usize, 3), path.length());
    try std.testing.expectEqual(@as(usize, 4), path.indexAtPosition(2));
}

test "Metal buffer from a byte slice" {
    const pool = objc.autoreleasePoolPush();
    defer objc.autoreleasePoolPop(pool);
    const device = metal.createSystemDefaultDevice() orelse return error.SkipZigTest;
    defer device.release();
    const values = [_]f32{ 1, 2, 3, 4 };
    const buffer = device.newBufferWithBytes(std.mem.asBytes(&values), .storage_mode_shared) orelse return error.OutOfMemory;
    defer buffer.release();
    try std.testing.expectEqual(@sizeOf(@TypeOf(values)), buffer.length());
    const contents: *const [4]f32 = @ptrCast(@alignCast(buffer.contents()));
    try std.testing.expectEqualSlices(f32, &values, contents);
}
