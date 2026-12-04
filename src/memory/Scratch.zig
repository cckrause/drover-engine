//! The scratch step: short work whose memory is gone right after use, such
//! as saving, loading a save, a playing movie or archive bytes borrowed
//! until they are parsed.
//!
//! The step opens when the first holder takes it and closes when the last
//! one gives it back. Holders nest in the order they come, so a borrow made
//! while a save runs goes on top of the save's memory. While the step is
//! open the game step below it cannot grow.
//!
//! A job (saving or loading a save) holds it with `begin` and `end`; when it
//! runs out, `explain` turns the failure into an error that names the job.

const Scratch = @This();
const builtin = @import("builtin");
const std = @import("std");

const Block = @import("Block.zig");

block: *Block,
step: ?*Block.Step = null,
holders: u32 = 0,
job: ?Job = null,
/// The block's failure count when the running job began.
failures_at_begin: usize = 0,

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

pub fn init(block: *Block) Scratch {
    return .{ .block = block };
}

/// Holds the scratch step, opening it if no one holds it yet.
pub fn take(self: *Scratch) std.mem.Allocator {
    if (self.holders == 0) self.step = self.block.open(.scratch);

    self.holders += 1;

    return self.step.?.allocator();
}

/// Lets go of the scratch step; the last holder closes it, and everything
/// taken in it is gone.
pub fn give(self: *Scratch) void {
    std.debug.assert(self.holders > 0);

    self.holders -= 1;
    if (self.holders > 0) return;

    self.block.close(self.step.?);
    self.step = null;
}

/// The open scratch step's memory, for a holder giving back what it took.
pub fn memory(self: *const Scratch) std.mem.Allocator {
    return self.step.?.allocator();
}

/// Starts `job`. Only one job runs at a time.
pub fn begin(self: *Scratch, job: Job) std.mem.Allocator {
    std.debug.assert(self.job == null);

    self.job = job;
    self.failures_at_begin = self.block.failures;

    return self.take();
}

/// Ends the running job and gives back the step it held.
pub fn end(self: *Scratch) void {
    std.debug.assert(self.job != null);

    self.job = null;
    self.give();
}

/// Short work, such as one frame of play, that gives back everything it took
/// when it ends, also while another holder keeps the step open.
pub const Borrow = struct {
    scratch: *Scratch,
    holders: u32,
    start: Block.Mark,

    pub fn memory(self: Borrow) std.mem.Allocator {
        return self.scratch.memory();
    }

    /// Everything taken since `borrow` is gone. Holders that came after it
    /// must have let go already.
    pub fn end(self: Borrow) void {
        std.debug.assert(self.scratch.holders == self.holders);

        self.scratch.rewind(self.start);
        self.scratch.give();
    }
};

pub fn borrow(self: *Scratch) Borrow {
    _ = self.take();

    std.debug.assert(self.holders > 0);
    std.debug.assert(self.step.?.is_open);

    return .{ .scratch = self, .holders = self.holders, .start = self.mark() };
}

/// Everything taken after `mark` can be given back with `rewind`.
pub fn mark(self: *const Scratch) Block.Mark {
    return self.block.mark(self.step.?);
}

/// Gives back everything taken since `to`; pointers to it are invalid.
pub fn rewind(self: *Scratch, to: Block.Mark) void {
    self.block.rewind(self.step.?, to);
}

/// Passes `err` on, unless it came from the scratch step running out while
/// the job ran: then it is the running job's own "scratch full" error.
pub fn explain(self: *const Scratch, err: anytype) (@TypeOf(err) || Error) {
    const job = self.job orelse return err;

    if (err != error.OutOfMemory) return err;
    if (self.block.failures == self.failures_at_begin) return err;

    const failure = self.block.last_failure orelse return err;

    if (failure.step != .scratch) return err;

    // Tests check the error itself; a logged error would fail them.
    if (!builtin.is_test) std.log.err("while {s}: {f}", .{ @tagName(job), failure });

    return job.fullError();
}

const testing = std.testing;

fn testBlock(block: *Block, storage: []u8) void {
    block.init(storage, .{ .budget = storage.len, .setting = .fixed });
}

test "the step opens for the first holder and closes after the last" {
    var storage: [256]u8 align(16) = undefined;
    var block: Block = undefined;

    testBlock(&block, &storage);

    var scratch = Scratch.init(&block);
    const job = scratch.begin(.saving);

    _ = try job.alloc(u8, 40);

    const held = scratch.take();

    _ = try held.alloc(u8, 8);

    scratch.give();

    try testing.expect(block.get(.scratch).is_open);

    scratch.end();

    try testing.expect(!block.get(.scratch).is_open);
    try testing.expectEqual(@as(usize, 0), block.bottom);
    try testing.expectEqual(@as(usize, 48), block.get(.scratch).peak);
}

test "rewinding gives back only what came after the mark" {
    var storage: [256]u8 align(16) = undefined;
    var block: Block = undefined;

    testBlock(&block, &storage);

    var scratch = Scratch.init(&block);
    const a = scratch.begin(.saving);
    defer scratch.end();

    const kept = try a.alloc(u8, 16);
    const before = scratch.mark();

    _ = try a.alloc(u8, 48);

    scratch.rewind(before);

    try testing.expectEqual(@as(usize, 16), block.bottom);
    try testing.expectEqual(@as(usize, 16), kept.len);
}

test "running out names the job" {
    var storage: [64]u8 align(16) = undefined;
    var block: Block = undefined;

    testBlock(&block, &storage);

    var scratch = Scratch.init(&block);
    const a = scratch.begin(.loading_save);
    defer scratch.end();

    _ = try a.alloc(u8, 48);

    const failed: anyerror = if (a.alloc(u8, 32)) |_| error.TestUnexpectedResult else |err| err;

    try testing.expectError(
        error.ScratchFullWhileLoadingSave,
        @as(anyerror!void, scratch.explain(failed)),
    );

    try testing.expectError(
        error.InvalidSavedActorCount,
        @as(anyerror!void, scratch.explain(@as(anyerror, error.InvalidSavedActorCount))),
    );
}

test "a borrow gives back what it took while a job holds the step" {
    var storage: [256]u8 align(16) = undefined;
    var block: Block = undefined;

    testBlock(&block, &storage);

    var scratch = Scratch.init(&block);
    const job = scratch.begin(.saving);

    _ = try job.alloc(u8, 32);

    for (0..3) |_| {
        const work = scratch.borrow();
        defer work.end();

        _ = try work.memory().alloc(u8, 64);
    }

    try testing.expectEqual(@as(usize, 32), block.bottom);
    scratch.end();
    try testing.expect(!block.get(.scratch).is_open);
}
