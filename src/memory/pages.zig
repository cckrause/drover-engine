//! The block's range of addresses, taken from the system once at startup.
//! The system hands out real memory page by page where the game writes, so
//! a large range for the growing setting costs nothing until it is used.

const builtin = @import("builtin");
const std = @import("std");

const page_alignment: std.mem.Alignment = .fromByteUnits(std.heap.page_size_min);

/// Takes `bytes` of addresses, a whole number of pages.
pub fn take(bytes: usize) error{OutOfMemory}![]align(std.heap.page_size_min) u8 {
    std.debug.assert(bytes > 0);
    std.debug.assert(bytes % std.heap.pageSize() == 0);

    return std.heap.page_allocator.alignedAlloc(u8, page_alignment, bytes);
}

pub fn giveBack(range: []align(std.heap.page_size_min) u8) void {
    std.debug.assert(range.len > 0);

    std.heap.page_allocator.free(range);
}

/// Hands the whole pages inside `memory` back to the system; the addresses
/// stay the block's and read as zero or old bytes until written again.
/// Returns how many bytes went back: none when the system refuses, so the
/// report shows that the pages stayed.
pub fn release(memory: []u8) usize {
    const page = std.heap.pageSize();
    const start = std.mem.alignForward(usize, @intFromPtr(memory.ptr), page);
    const end = std.mem.alignBackward(usize, @intFromPtr(memory.ptr) + memory.len, page);

    if (end <= start) return 0;

    const advice = switch (builtin.os.tag) {
        // What the system allocator uses: the pages leave the process's
        // count right away.
        .macos => std.c.MADV.FREE_REUSABLE,
        .linux => std.os.linux.MADV.DONTNEED,
        // TODO: Decommit on Windows when the growing setting is built there.
        else => return 0,
    };

    std.posix.madvise(@ptrFromInt(start), end - start, advice) catch return 0;

    return end - start;
}
