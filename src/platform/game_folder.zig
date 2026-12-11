//! The folder that holds REGISTRY.INI and SAVE/. On a computer it is the
//! program's own folder, as the original keeps them. In the browser it is
//! the page's storage folder, which the page makes the current directory and
//! writes back to the browser's storage when told.

const builtin = @import("builtin");
const std = @import("std");

const in_browser = builtin.os.tag == .emscripten;

/// The browser's storage folder; the installed game sits in it too.
pub const browser_storage = "/drover";

extern fn drover_storage_flush() void;

/// The folder's path, in `a`.
pub fn pathAlloc(io: std.Io, a: std.mem.Allocator) ![]u8 {
    if (in_browser) return a.dupe(u8, browser_storage);

    return std.process.executableDirPathAlloc(io, a);
}

/// Keeps what was just written there past this visit; nothing to do outside
/// the browser.
pub fn written() void {
    if (in_browser) drover_storage_flush();
}
