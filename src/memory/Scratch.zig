//! One shared scratch memory: a fixed block made once at startup and lent
//! to one job at a time, the way the frame drawing storage is lent to each
//! level. A job borrows it with `begin`, and everything the job took is
//! given back at `end`. Nothing in it lasts past the job.
//!
//! When a request does not fit, the allocator fails like any other and
//! remembers it; `explain` then turns that failure into an error that says
//! the scratch memory is full and names the job that ran out.

const Scratch = @This();
const builtin = @import("builtin");
const std = @import("std");
const Alignment = std.mem.Alignment;
const FixedBufferAllocator = std.heap.FixedBufferAllocator;

buffer: FixedBufferAllocator,
job: ?Job = null,
/// The most any job has had out at once, for the memory report and tests.
peak: usize = 0,
/// How many more bytes the request that did not fit needed, until the job ends.
short_by: ?usize = null,

pub const Job = enum {
    saving,
    loading_save,

    fn fullError(job: Job) Error {
        return switch (job) {
            .saving => error.ScratchFullWhileSaving,
            .loading_save => error.ScratchFullWhileLoadingSave,
        };
    }
};

pub const Error = error{ ScratchFullWhileSaving, ScratchFullWhileLoadingSave };

/// A point to give memory back to with `rewind`.
pub const Mark = struct { end_index: usize };

/// Lends out `storage`, which must outlive the scratch memory.
pub fn init(storage: []u8) Scratch {
    std.debug.assert(storage.len > 0);

    return .{ .buffer = .init(storage) };
}

pub fn capacity(self: *const Scratch) usize {
    return self.buffer.buffer.len;
}

/// Starts `job`. Only one job holds the scratch memory at a time.
pub fn begin(self: *Scratch, job: Job) std.mem.Allocator {
    std.debug.assert(self.job == null);
    std.debug.assert(self.buffer.end_index == 0);

    self.job = job;
    self.short_by = null;

    return .{ .ptr = self, .vtable = &.{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    } };
}

/// Ends the running job and takes back everything it borrowed. Every
/// pointer into the scratch memory is invalid afterwards.
pub fn end(self: *Scratch) void {
    std.debug.assert(self.job != null);
    std.debug.assert(self.buffer.end_index <= self.capacity());

    self.peak = @max(self.peak, self.buffer.end_index);
    self.buffer.reset();
    self.job = null;
}

/// Everything borrowed after `mark` can be given back with `rewind`, so a
/// job that repeats a step for each actor needs room for one step only.
pub fn mark(self: *const Scratch) Mark {
    std.debug.assert(self.job != null);

    return .{ .end_index = self.buffer.end_index };
}

/// Gives back everything borrowed since `to`; pointers to it are invalid.
pub fn rewind(self: *Scratch, to: Mark) void {
    std.debug.assert(self.job != null);
    std.debug.assert(to.end_index <= self.buffer.end_index);

    self.peak = @max(self.peak, self.buffer.end_index);
    self.buffer.end_index = to.end_index;
}

/// Passes `err` on, unless it came from the scratch memory running out:
/// then it is the running job's own "scratch full" error.
pub fn explain(self: *const Scratch, err: anytype) (@TypeOf(err) || Error) {
    const job = self.job orelse return err;
    const missing = self.short_by orelse return err;

    if (err != error.OutOfMemory) return err;

    // Tests check the error itself; a logged error would fail them.
    if (!builtin.is_test) std.log.err("scratch memory full while {s}: {d} more bytes needed, it holds {d}", .{
        @tagName(job),
        missing,
        self.capacity(),
    });

    return job.fullError();
}

fn alloc(raw: *anyopaque, length: usize, alignment: Alignment, return_address: usize) ?[*]u8 {
    const self: *Scratch = @ptrCast(@alignCast(raw));

    std.debug.assert(self.job != null);

    const result = FixedBufferAllocator.alloc(&self.buffer, length, alignment, return_address);

    if (result == null) self.short_by = (self.buffer.end_index + length) -| self.capacity();

    return result;
}

fn resize(
    raw: *anyopaque,
    memory: []u8,
    alignment: Alignment,
    length: usize,
    return_address: usize,
) bool {
    const self: *Scratch = @ptrCast(@alignCast(raw));

    std.debug.assert(self.job != null);

    const resized = FixedBufferAllocator.resize(
        &self.buffer,
        memory,
        alignment,
        length,
        return_address,
    );

    if (!resized and length > memory.len and self.buffer.isLastAllocation(memory))
        self.short_by = (self.buffer.end_index + length - memory.len) -| self.capacity();

    return resized;
}

fn remap(
    raw: *anyopaque,
    memory: []u8,
    alignment: Alignment,
    length: usize,
    return_address: usize,
) ?[*]u8 {
    return if (resize(raw, memory, alignment, length, return_address)) memory.ptr else null;
}

fn free(raw: *anyopaque, memory: []u8, alignment: Alignment, return_address: usize) void {
    const self: *Scratch = @ptrCast(@alignCast(raw));

    std.debug.assert(self.job != null);

    FixedBufferAllocator.free(&self.buffer, memory, alignment, return_address);
}

test "a job gives back everything it borrowed when it ends" {
    var storage: [64]u8 = undefined;
    var scratch = Scratch.init(&storage);
    const a = scratch.begin(.saving);

    _ = try a.alloc(u8, 40);
    scratch.end();

    try std.testing.expectEqual(@as(usize, 40), scratch.peak);

    const again = scratch.begin(.loading_save);
    defer scratch.end();

    _ = try again.alloc(u8, 64);
}

test "rewinding gives back only what came after the mark" {
    var storage: [64]u8 = undefined;
    var scratch = Scratch.init(&storage);
    const a = scratch.begin(.saving);
    defer scratch.end();

    const kept = try a.alloc(u8, 16);
    const before = scratch.mark();

    _ = try a.alloc(u8, 48);
    scratch.rewind(before);

    try std.testing.expectEqual(@as(usize, 16), scratch.buffer.end_index);
    try std.testing.expectEqual(@as(usize, 16), kept.len);

    _ = try a.alloc(u8, 48);
}

test "running out names the scratch memory and the job" {
    var storage: [32]u8 = undefined;
    var scratch = Scratch.init(&storage);
    const a = scratch.begin(.loading_save);
    defer scratch.end();

    _ = try a.alloc(u8, 24);

    const failed: anyerror = if (a.alloc(u8, 16)) |_| error.TestUnexpectedResult else |err| err;

    try std.testing.expectEqual(@as(?usize, 8), scratch.short_by);
    try std.testing.expectError(
        error.ScratchFullWhileLoadingSave,
        @as(anyerror!void, scratch.explain(failed)),
    );

    try std.testing.expectError(
        error.InvalidSavedActorCount,
        @as(anyerror!void, scratch.explain(@as(anyerror, error.InvalidSavedActorCount))),
    );
}
