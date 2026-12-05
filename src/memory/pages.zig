//! The block's range of addresses, taken from the system once at startup.
//! On macOS and Linux the system hands out real memory page by page where
//! the game writes, so a large range for the growing setting costs nothing
//! until it is used. Windows commits the whole range up front.
//! In the browser, emscripten owns the page's memory: its allocator hands out
//! ranges from the fixed memory the page starts with. Zig's own wasm page
//! allocator would grow that memory behind emscripten's back.
//! TODO: Reserve without committing on Windows when the growing setting is
//! built there, and decommit in `release`.

const builtin = @import("builtin");
const std = @import("std");

const page_alignment: std.mem.Alignment = .fromByteUnits(std.heap.page_size_min);

/// Where whole pages come from: the system's pages, or emscripten's allocator
/// in the browser.
pub const system: std.mem.Allocator = if (builtin.os.tag == .emscripten)
    std.heap.c_allocator
else
    std.heap.page_allocator;

/// Takes `bytes` of addresses, a whole number of pages.
pub fn take(bytes: usize) error{OutOfMemory}![]align(std.heap.page_size_min) u8 {
    std.debug.assert(bytes > 0);
    std.debug.assert(bytes % std.heap.pageSize() == 0);

    return system.alignedAlloc(u8, page_alignment, bytes);
}

pub fn giveBack(range: []align(std.heap.page_size_min) u8) void {
    std.debug.assert(range.len > 0);

    system.free(range);
}

/// Hands the whole pages inside `memory` back to the system; the addresses
/// stay the block's and read as zero or old bytes until written again.
/// Returns the pages that went back: none when the system refuses, so the
/// report shows that the pages stayed.
pub fn release(memory: []u8) []u8 {
    const page = std.heap.pageSize();
    const start = std.mem.alignForward(usize, @intFromPtr(memory.ptr), page);
    const end = std.mem.alignBackward(usize, @intFromPtr(memory.ptr) + memory.len, page);
    const none = memory[0..0];

    if (end <= start) return none;

    std.debug.assert(start >= @intFromPtr(memory.ptr));
    std.debug.assert(end - start <= memory.len);

    const advice = switch (builtin.os.tag) {
        // What the system allocator uses: the pages leave the process's
        // count right away, until `reuse` marks them taken again.
        .macos => std.c.MADV.FREE_REUSABLE,
        .linux => std.os.linux.MADV.DONTNEED,
        else => return none,
    };

    const pages: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(start);

    std.posix.madvise(pages, end - start, advice) catch return none;

    return pages[0 .. end - start];
}

/// Marks pages that `release` handed back as in use again before they are
/// written. macOS leaves pages written after `FREE_REUSABLE` out of the
/// process's count until this runs, so system tools would show too little.
/// `memory` starts and ends on page bounds. Other systems need nothing.
pub fn reuse(memory: []u8) void {
    const page = std.heap.pageSize();

    std.debug.assert(memory.len > 0);
    std.debug.assert(std.mem.isAligned(@intFromPtr(memory.ptr), page));
    std.debug.assert(std.mem.isAligned(memory.len, page));

    if (builtin.os.tag != .macos) return;

    const pages: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(memory.ptr));

    // A refusal only leaves the system's count low; the block's own counts
    // and the memory itself are unaffected.
    std.posix.madvise(pages, memory.len, std.c.MADV.FREE_REUSE) catch {};
}
