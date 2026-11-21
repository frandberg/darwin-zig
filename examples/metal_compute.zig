//! Adds two arrays on the GPU with a Metal compute kernel and checks the result.
//!
//!     zig build run-metal

const std = @import("std");
const darwin = @import("darwin");
const objc = darwin.objc;
const foundation = darwin.foundation;
const metal = darwin.metal;

const shader_source =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\
    \\kernel void add(device const float *a [[buffer(0)]],
    \\                device const float *b [[buffer(1)]],
    \\                device float *out [[buffer(2)]],
    \\                uint i [[thread_position_in_grid]]) {
    \\    out[i] = a[i] + b[i];
    \\}
;

const count = 1 << 16;

pub fn main() !void {
    const pool = objc.autoreleasePoolPush();
    defer objc.autoreleasePoolPop(pool);

    const device = metal.createSystemDefaultDevice() orelse return error.NoMetalDevice;
    defer device.release();
    std.debug.print("GPU: {s}\n", .{objc.stringSlice(device.name())});

    // Compile the kernel. An NSError out-parameter becomes an error union.
    const library = device.newLibraryWithSourceOptions(shader_source, null) catch |err| {
        if (objc.lastError(foundation.Error)) |e| std.debug.print("shader error: {s}\n", .{objc.stringSlice(e.localizedDescription())});
        return err;
    };
    defer library.release();
    const function = library.newFunctionWithName("add") orelse return error.KernelNotFound;
    defer function.release();
    const pipeline = try device.newComputePipelineStateWithFunction(function);
    defer pipeline.release();

    // Inputs and output live in memory shared by the CPU and the GPU.
    var a: [count]f32 = undefined;
    var b: [count]f32 = undefined;
    for (&a, &b, 0..) |*x, *y, i| {
        x.* = @floatFromInt(i);
        y.* = @floatFromInt(2 * i);
    }
    const a_buf = device.newBufferWithBytes(std.mem.asBytes(&a), .storage_mode_shared) orelse return error.OutOfMemory;
    defer a_buf.release();
    const b_buf = device.newBufferWithBytes(std.mem.asBytes(&b), .storage_mode_shared) orelse return error.OutOfMemory;
    defer b_buf.release();
    const out_buf = device.newBufferWithLengthOptions(@sizeOf(@TypeOf(a)), .storage_mode_shared) orelse return error.OutOfMemory;
    defer out_buf.release();

    // Encode one dispatch with a thread per element, run it and wait.
    const queue = device.newCommandQueue() orelse return error.NoCommandQueue;
    defer queue.release();
    const commands = queue.commandBuffer() orelse return error.NoCommandBuffer;
    const encoder = commands.computeCommandEncoder() orelse return error.NoEncoder;
    encoder.setComputePipelineState(pipeline);
    // Buffers 0, 1 and 2 in one call: a pointer and an NSRange.
    var buffers = [_]?*metal.Buffer{ a_buf, b_buf, out_buf };
    var offsets = [_]c_ulong{ 0, 0, 0 };
    encoder.setBuffersOffsetsWithRange(&buffers, &offsets, .fromSlice(0, &buffers));
    const group_width = @min(pipeline.maxTotalThreadsPerThreadgroup(), count);
    encoder.dispatchThreads(
        .{ .width = count, .height = 1, .depth = 1 },
        .{ .width = group_width, .height = 1, .depth = 1 },
    );
    encoder.endEncoding();
    commands.commit();
    commands.waitUntilCompleted();
    if (commands.status() != .completed) return error.GpuCommandFailed;

    const out: [*]const f32 = @ptrCast(@alignCast(out_buf.contents()));
    for (out[0..count], 0..) |v, i| {
        const expected: f32 = @floatFromInt(3 * i);
        if (v != expected) {
            std.debug.print("mismatch at {d}: got {d}, expected {d}\n", .{ i, v, expected });
            return error.WrongResult;
        }
    }
    std.debug.print("added {d} floats on the GPU, all correct (out[{d}] = {d})\n", .{ count, count - 1, out[count - 1] });
}
