//! Tells whether the game's window is out of sight, behind other windows.
//!
//! macOS makes a program wait up to a second for each picture it shows in a
//! covered window. A network game must not stand still for that long, so
//! such pictures are left out and the game goes on without them.

const builtin = @import("builtin");
const std = @import("std");

const Object = *opaque {};

extern fn objc_getClass(name: [*:0]const u8) ?Object;
extern fn sel_registerName(name: [*:0]const u8) Object;
extern fn objc_msgSend() void;

/// Set in macOS's answer while some part of a window of the program shows.
const visible: usize = 1 << 1;

/// `driver` is SDL's name for the way it opened the window: a window that
/// never was on the screen is not covered either.
pub fn isCovered(driver: []const u8) bool {
    if (comptime builtin.os.tag != .macos) return false;
    if (!std.mem.eql(u8, driver, "cocoa")) return false;

    const class = objc_getClass("NSApplication") orelse return false;
    const askObject: *const fn (Object, Object) callconv(.c) ?Object = @ptrCast(&objc_msgSend);
    const askNumber: *const fn (Object, Object) callconv(.c) usize = @ptrCast(&objc_msgSend);
    const program = askObject(class, sel_registerName("sharedApplication")) orelse return false;

    return askNumber(program, sel_registerName("occlusionState")) & visible == 0;
}
