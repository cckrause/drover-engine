//! Resolve build-selected limits in the target compilation, never by the
//! host's pointer size. Profiles contain fixed-width counts and byte limits.

const std = @import("std");

const options = @import("build_options");

const profiles = @import("profiles.zig");

pub const profile = std.meta.stringToEnum(profiles.Profile, options.memory_profile) orelse
    @compileError("Unknown memory profile");

pub const current = profiles.get(profile);
pub const heap_bytes: usize = @intCast(current.heap_bytes);
pub const small_heap_bytes: usize = @intCast(current.small_heap_bytes);
/// The block's budget: the whole heap minus the small heap.
pub const block_bytes: usize = heap_bytes - small_heap_bytes;
/// The addresses the block takes at startup for the selected setting.
pub const block_range_bytes: usize = switch (current.setting) {
    .fixed => block_bytes,
    .growing => @intCast(if (@bitSizeOf(usize) == 64)
        current.growing_range_bytes_64
    else
        current.growing_range_bytes_32),
};

comptime {
    if (current.heap_bytes > std.math.maxInt(usize))
        @compileError("Memory profile does not fit the target address space");
    if (!std.math.isPowerOfTwo(current.heap_bytes) or current.heap_bytes < 256)
        @compileError("Memory profile requires a power-of-two heap of at least 256 bytes");
    if (!std.math.isPowerOfTwo(current.small_heap_bytes) or current.small_heap_bytes >= current.heap_bytes)
        @compileError("The small heap must be a power of two below the whole heap");
    if (current.growing_range_bytes_64 > std.math.maxInt(u64) / 2 or
        current.growing_range_bytes_32 > std.math.maxInt(u32))
        @compileError("Growing range does not fit its pointer size");
    if (current.setting == .growing and block_range_bytes < block_bytes)
        @compileError("Growing range is smaller than the block's budget");
    if (current.resource_bytes > current.heap_bytes or current.movie_input_bytes > current.heap_bytes)
        @compileError("Subsystem storage exceeds the memory profile heap");
    if (current.resource_handles == 0 or current.sound_instances < 2 or
        current.sound_voices == 0 or current.sound_voices >= current.sound_instances)
        @compileError("Memory profile has invalid pool capacities");
}
