//! Opens an AppKit window and quits when it is closed.
//!
//!     zig build run-window

const std = @import("std");
const darwin = @import("darwin");
const objc = darwin.objc;
const foundation = darwin.foundation;
const appkit = darwin.appkit;

/// `-[NSApplicationDelegate applicationShouldTerminateAfterLastWindowClosed:]`
fn shouldTerminateAfterLastWindowClosed(_: *appkit.Application) bool {
    return true;
}

pub fn main() void {
    const pool = objc.autoreleasePoolPush();
    defer objc.autoreleasePoolPop(pool);

    const app = appkit.Application.sharedApplication();
    _ = app.setActivationPolicy(.regular);

    // A delegate class defined at runtime from Zig functions.
    const Delegate = objc.defineClass("ZigWindowExampleDelegate", foundation.Object, &.{"NSApplicationDelegate"}, &.{
        appkit.ApplicationDelegate.implement(.applicationShouldTerminateAfterLastWindowClosed, shouldTerminateAfterLastWindowClosed),
    });
    const delegate = objc.newInstance(Delegate, null);
    app.setDelegate(delegate);

    const window = appkit.Window.initWithContentRectStyleMaskBackingDefer(
        .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 640, .height = 400 } },
        .{ .titled = true, .closable = true, .miniaturizable = true, .resizable = true },
        .buffered,
        false,
    );
    window.setTitle("Hello from Zig");
    window.center();
    window.makeKeyAndOrderFront(null);

    // Foundation: an NSError out-parameter becomes an error union.
    if (foundation.String.initWithContentsOfFileEncoding("/etc/hosts", foundation.utf8_string_encoding)) |hosts| {
        defer hosts.release();
        std.debug.print("/etc/hosts is {d} UTF-16 units long\n", .{hosts.length()});
    } else |err| {
        std.debug.print("could not read /etc/hosts: {s}\n", .{@errorName(err)});
    }

    app.activateIgnoringOtherApps(true);
    app.run();
}
