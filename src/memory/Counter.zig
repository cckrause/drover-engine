//! Counts what goes through an allocator, from any thread: the bytes out now
//! and the most that were out at once. Measures what SDL, ENet and `std.Io`
//! need, the users of the small heap.

const Counter = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

parent: Allocator,
bytes: std.atomic.Value(usize) = .init(0),
peak: std.atomic.Value(usize) = .init(0),

pub fn init(parent: Allocator) Counter {
    return .{ .parent = parent };
}

/// The counter must stay at its address while the allocator is in use.
/// Calls go through a function table: Zig's allocator interface needs one,
/// an exception to avoiding calls through pointers.
pub fn allocator(counter: *Counter) Allocator {
    return .{ .ptr = counter, .vtable = &.{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    } };
}

fn grow(counter: *Counter, bytes: usize) void {
    const now = counter.bytes.fetchAdd(bytes, .monotonic) + bytes;

    _ = counter.peak.fetchMax(now, .monotonic);
}

fn shrink(counter: *Counter, bytes: usize) void {
    const before = counter.bytes.fetchSub(bytes, .monotonic);

    std.debug.assert(before >= bytes);
}

fn change(counter: *Counter, old: usize, new: usize) void {
    if (new > old) counter.grow(new - old) else counter.shrink(old - new);
}

fn alloc(raw: *anyopaque, length: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    const counter: *Counter = @ptrCast(@alignCast(raw));

    std.debug.assert(length > 0);

    const memory = counter.parent.rawAlloc(length, alignment, ra) orelse return null;

    std.debug.assert(alignment.check(@intFromPtr(memory)));
    counter.grow(length);

    return memory;
}

fn resize(raw: *anyopaque, memory: []u8, alignment: Alignment, length: usize, ra: usize) bool {
    const counter: *Counter = @ptrCast(@alignCast(raw));

    std.debug.assert(memory.len > 0 and length > 0);

    if (!counter.parent.rawResize(memory, alignment, length, ra)) return false;

    counter.change(memory.len, length);

    return true;
}

fn remap(raw: *anyopaque, memory: []u8, alignment: Alignment, length: usize, ra: usize) ?[*]u8 {
    const counter: *Counter = @ptrCast(@alignCast(raw));

    std.debug.assert(memory.len > 0 and length > 0);

    const moved = counter.parent.rawRemap(memory, alignment, length, ra) orelse return null;

    std.debug.assert(alignment.check(@intFromPtr(moved)));
    counter.change(memory.len, length);

    return moved;
}

fn free(raw: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
    const counter: *Counter = @ptrCast(@alignCast(raw));

    std.debug.assert(memory.len > 0);

    counter.parent.rawFree(memory, alignment, ra);
    counter.shrink(memory.len);
}

test "the counter keeps the bytes out now and the most at once" {
    var counter = Counter.init(std.testing.allocator);
    const a = counter.allocator();
    const first = try a.alloc(u8, 100);
    var second = try a.alloc(u8, 50);

    a.free(first);
    second = try a.realloc(second, 80);

    try std.testing.expectEqual(@as(usize, 80), counter.bytes.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 150), counter.peak.load(.monotonic));

    a.free(second);
    try std.testing.expectEqual(@as(usize, 0), counter.bytes.load(.monotonic));
}
