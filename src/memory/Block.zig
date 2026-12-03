//! The one block of memory taken at startup, lent out from both ends by
//! what is running.
//!
//! ```
//! bottom end, grows up →                           ← top end, grows down
//! [ run | game | scratch ........ free ........ activity | level ]
//! ```
//!
//! A step is one lifetime on one end. Opening it remembers where its end
//! stands; closing it moves the end back there, so everything taken in the
//! step goes at once. Steps on one end close in reverse order, and only the
//! top step of an end takes memory. Requests are padded only to their
//! alignment.
//!
//! Each step gives out a normal `std.mem.Allocator`. A free gives bytes back
//! only when they are the last thing taken in the step; otherwise they stay
//! until the step closes and count as wasted. A resize changes only the last
//! thing taken. Lists that grow by copying leave their old copy as waste.
//!
//! Main thread only: the audio callback reads memory taken earlier and never
//! takes new memory. The block must stay at its address once `init` ran.

const Block = @This();
const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const pages = @import("pages.zig");
const Setting = @import("profiles.zig").Setting;

memory: []u8,
/// Bytes both ends may hold together before passing the budget.
budget: usize,
setting: Setting,
/// Offset the bottom end has reached; everything below it is taken.
bottom: usize,
/// Offset the top end has reached; everything from it upward is taken.
top: usize,
/// The open step at each end that takes memory, if any.
bottom_step: ?Name,
top_step: ?Name,
steps: [step_count]Step,
/// The most both ends held at once.
peak: usize,
failures: usize,
/// What the first request that did not fit asked for, and where.
first_failure: ?Failure,
/// The latest request that did not fit.
last_failure: ?Failure,
/// Bytes handed back to the system by closing steps (growing setting).
returned_bytes: usize,
thread: Thread,

/// Bytes a closed step's memory is filled with in debug builds, so a pointer
/// kept past the close reads garbage instead of old data that looks right.
pub const closed_fill: u8 = 0xdd;

/// How many labelled parts one step can count; the first is "unlabelled".
pub const max_parts = 16;

const step_count = @typeInfo(Name).@"enum".fields.len;
const Thread = if (std.debug.runtime_safety) std.Thread.Id else void;

pub const End = enum { bottom, top };

pub const Name = enum {
    run,
    game,
    scratch,
    level,
    menu,
    options,
    saving,

    pub fn end(name: Name) End {
        return switch (name) {
            .run, .game, .scratch => .bottom,
            .level, .menu, .options, .saving => .top,
        };
    }

    /// A step opens only above steps of a lower rank on its end: game on
    /// run, scratch on either; level first, the popup menu on it, options or
    /// saving on the menu or straight on the level.
    fn rank(name: Name) u8 {
        return switch (name) {
            .run, .level => 0,
            .game, .menu => 1,
            .scratch, .options, .saving => 2,
        };
    }
};

pub const Step = struct {
    block: *Block,
    name: Name,
    is_open: bool = false,
    /// Offset its end stood at when the step opened.
    start: usize = 0,
    /// The step under it on the same end, if any.
    below: ?Name = null,
    /// Bytes from `start` to where its end stands, alignment padding included.
    held: usize = 0,
    /// The most this step has held, over every time it was open.
    peak: usize = 0,
    /// Bytes freed or left behind that stay taken until the step closes.
    wasted: usize = 0,
    /// The most `wasted` reached, over every time the step was open.
    most_wasted: usize = 0,
    /// Growing setting: how far the block passed its budget while this step
    /// took memory.
    over_budget: usize = 0,
    parts: [max_parts]Part = undefined,
    part_count: u8 = 0,

    /// Memory counted as this step's unlabelled part.
    pub fn allocator(step: *Step) Allocator {
        std.debug.assert(step.part_count > 0);

        return step.parts[0].allocator();
    }

    /// Memory counted under `name`, a label kept for the whole run such as
    /// "geometry" or "actors". The report shows each label's bytes.
    pub fn allocatorFor(step: *Step, name: []const u8) Allocator {
        std.debug.assert(name.len > 0);

        for (step.parts[0..step.part_count]) |*part| {
            if (std.mem.eql(u8, part.name, name)) return part.allocator();
        }

        // A step's labels are fixed in the source; more is a deliberate change.
        std.debug.assert(step.part_count < max_parts);

        step.parts[step.part_count] = .{ .step = step, .name = name };
        step.part_count += 1;

        return step.parts[step.part_count - 1].allocator();
    }
};

/// Bytes one label of a step holds now, not counting what it wasted.
pub const Part = struct {
    step: *Step,
    name: []const u8,
    bytes: usize = 0,
    peak: usize = 0,

    fn allocator(part: *Part) Allocator {
        return .{ .ptr = part, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }
};

/// A request that did not fit.
pub const Failure = struct {
    step: Name,
    asked: usize,
    /// What the step held when it asked.
    held: usize,
    /// What was left between the two ends.
    free_between: usize,

    /// "level step full: asked 1.2 MiB, level holds 18.3 MiB, 0.4 MiB free
    /// between the ends"
    pub fn format(failure: Failure, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const name = @tagName(failure.step);

        try writer.print("{s} step full: asked {f}, {s} holds {f}, {f} free between the ends", .{
            name,
            Size{ .bytes = failure.asked },
            name,
            Size{ .bytes = failure.held },
            Size{ .bytes = failure.free_between },
        });
    }
};

/// A byte count for people: bytes, KiB or MiB with one decimal.
pub const Size = struct {
    bytes: u64,

    pub fn format(size: Size, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const bytes: f64 = @floatFromInt(size.bytes);

        if (size.bytes < 1024) return writer.print("{d} bytes", .{size.bytes});
        if (size.bytes < 1024 * 1024) return writer.print("{d:.1} KiB", .{bytes / 1024});

        try writer.print("{d:.1} MiB", .{bytes / (1024 * 1024)});
    }
};

pub const Options = struct {
    budget: usize,
    setting: Setting,
};

/// Lends out `memory`. With the fixed setting it is exactly the budget; with
/// the growing setting it may be far larger, and the ends grow past the
/// budget into it. `memory` must outlive the block.
pub fn init(block: *Block, memory: []u8, options: Options) void {
    std.debug.assert(options.budget > 0);
    std.debug.assert(switch (options.setting) {
        .fixed => memory.len == options.budget,
        .growing => memory.len >= options.budget,
    });

    block.* = .{
        .memory = memory,
        .budget = options.budget,
        .setting = options.setting,
        .bottom = 0,
        .top = memory.len,
        .bottom_step = null,
        .top_step = null,
        .steps = undefined,
        .peak = 0,
        .failures = 0,
        .first_failure = null,
        .last_failure = null,
        .returned_bytes = 0,
        .thread = if (std.debug.runtime_safety) std.Thread.getCurrentId(),
    };

    for (&block.steps, 0..) |*step, index| {
        step.* = .{ .block = block, .name = @enumFromInt(index) };
        step.parts[0] = .{ .step = step, .name = "unlabelled" };
        step.part_count = 1;
    }
}

/// Opens `name` on its end, above the step there now. Opening a step that is
/// open, or one that ranks below the step it would sit on, is a bug.
pub fn open(block: *Block, name: Name) *Step {
    block.checkThread();

    const step = &block.steps[@intFromEnum(name)];
    const current = block.topStep(name.end());

    std.debug.assert(!step.is_open);

    if (current) |below| std.debug.assert(below.rank() < name.rank());

    step.is_open = true;
    step.below = current;
    step.start = block.cursor(name.end());
    step.held = 0;
    step.wasted = 0;

    for (step.parts[0..step.part_count]) |*part| part.bytes = 0;

    block.setTopStep(name.end(), name);

    return step;
}

/// Closes `step`, which must be the top of its end, and gives back all it
/// took. Pointers into it are invalid afterwards.
pub fn close(block: *Block, step: *Step) void {
    block.checkThread();

    const end = step.name.end();

    std.debug.assert(step.is_open);
    std.debug.assert(block.topStep(end) == step.name);

    const region = switch (end) {
        .bottom => block.memory[step.start..block.bottom],
        .top => block.memory[block.top..step.start],
    };

    std.debug.assert(region.len == step.held);

    if (std.debug.runtime_safety) @memset(region, closed_fill);

    if (block.setting == .growing) block.returned_bytes += pages.release(region);

    switch (end) {
        .bottom => block.bottom = step.start,
        .top => block.top = step.start,
    }

    block.setTopStep(end, step.below);

    step.most_wasted = @max(step.most_wasted, step.wasted);
    step.is_open = false;
    step.held = 0;
}

/// Where a step stands, to give back everything taken after it with
/// `rewind`, so a job that repeats for each actor needs room for one only.
pub const Mark = struct {
    name: Name,
    held: usize,
    wasted: usize,
    part_count: u8,
    part_bytes: [max_parts]usize,
};

pub fn mark(block: *const Block, step: *const Step) Mark {
    std.debug.assert(step.is_open);
    std.debug.assert(block.topStep(step.name.end()) == step.name);

    var result: Mark = .{
        .name = step.name,
        .held = step.held,
        .wasted = step.wasted,
        .part_count = step.part_count,
        .part_bytes = undefined,
    };

    for (step.parts[0..step.part_count], 0..) |part, index| result.part_bytes[index] = part.bytes;

    return result;
}

/// Gives back everything `step` took since `to`; pointers to it are invalid.
/// A label added since the mark keeps its name with no bytes.
pub fn rewind(block: *Block, step: *Step, to: Mark) void {
    block.checkThread();
    std.debug.assert(step.is_open and step.name == to.name);
    std.debug.assert(block.topStep(step.name.end()) == step.name);
    std.debug.assert(to.held <= step.held);

    const region = switch (step.name.end()) {
        .bottom => block.memory[step.start + to.held .. block.bottom],
        .top => block.memory[block.top .. step.start - to.held],
    };

    if (std.debug.runtime_safety) @memset(region, closed_fill);

    switch (step.name.end()) {
        .bottom => block.bottom = step.start + to.held,
        .top => block.top = step.start - to.held,
    }

    step.held = to.held;
    step.most_wasted = @max(step.most_wasted, step.wasted);
    step.wasted = to.wasted;

    for (step.parts[0..step.part_count], 0..) |*part, index| {
        part.bytes = if (index < to.part_count) to.part_bytes[index] else 0;
    }
}

pub fn get(block: *const Block, name: Name) *const Step {
    return &block.steps[@intFromEnum(name)];
}

/// Bytes both ends hold now.
pub fn held(block: *const Block) usize {
    std.debug.assert(block.bottom <= block.top);

    return block.bottom + (block.memory.len - block.top);
}

fn topStep(block: *const Block, end: End) ?Name {
    return switch (end) {
        .bottom => block.bottom_step,
        .top => block.top_step,
    };
}

fn setTopStep(block: *Block, end: End, name: ?Name) void {
    switch (end) {
        .bottom => block.bottom_step = name,
        .top => block.top_step = name,
    }
}

fn cursor(block: *const Block, end: End) usize {
    return switch (end) {
        .bottom => block.bottom,
        .top => block.top,
    };
}

fn checkThread(block: *const Block) void {
    if (std.debug.runtime_safety) std.debug.assert(block.thread == std.Thread.getCurrentId());
}

/// Only the step at the top of its end may take memory.
fn takingStep(part: *Part) *Step {
    const step = part.step;

    step.block.checkThread();
    std.debug.assert(step.is_open);
    std.debug.assert(step.block.topStep(step.name.end()) == step.name);

    return step;
}

/// Whether `memory` is the last thing `step` took, so its end can move.
fn isLast(block: *const Block, step: *const Step, memory: []const u8) bool {
    if (block.topStep(step.name.end()) != step.name) return false;

    const base = @intFromPtr(block.memory.ptr);
    const address = @intFromPtr(memory.ptr);

    return switch (step.name.end()) {
        .bottom => address + memory.len == base + block.bottom,
        .top => address == base + block.top,
    };
}

/// Moves `end` past `length` bytes at `alignment`; null if the ends would cross.
fn take(block: *Block, end: End, length: usize, alignment: Alignment) ?[*]u8 {
    const base = @intFromPtr(block.memory.ptr);
    const low = base + block.bottom;
    const high = base + block.top;

    if (length > high - low) return null;

    switch (end) {
        .bottom => {
            const start = alignment.forward(low);

            if (start > high or length > high - start) return null;

            block.bottom = start + length - base;

            return @ptrFromInt(start);
        },
        .top => {
            const start = alignment.backward(high - length);

            if (start < low) return null;

            block.top = start - base;

            return @ptrFromInt(start);
        },
    }
}

/// After the step's end moved: its held bytes, its peak and the block's.
fn noteUse(block: *Block, step: *Step) void {
    step.held = switch (step.name.end()) {
        .bottom => block.bottom - step.start,
        .top => step.start - block.top,
    };

    step.peak = @max(step.peak, step.held);

    const total = block.held();

    block.peak = @max(block.peak, total);

    if (total > block.budget) step.over_budget = @max(step.over_budget, total - block.budget);
}

fn recordFailure(block: *Block, step: *const Step, asked: usize) void {
    block.failures += 1;
    block.last_failure = .{
        .step = step.name,
        .asked = asked,
        .held = step.held,
        .free_between = block.top - block.bottom,
    };

    if (block.first_failure == null) block.first_failure = block.last_failure;
}

fn addBytes(part: *Part, bytes: usize) void {
    part.bytes += bytes;
    part.peak = @max(part.peak, part.bytes);
}

fn alloc(raw: *anyopaque, length: usize, alignment: Alignment, _: usize) ?[*]u8 {
    const part: *Part = @ptrCast(@alignCast(raw));
    const step = takingStep(part);
    const block = step.block;

    std.debug.assert(length > 0);

    const memory = block.take(step.name.end(), length, alignment) orelse {
        block.recordFailure(step, length);
        return null;
    };

    block.noteUse(step);
    addBytes(part, length);

    return memory;
}

fn resize(raw: *anyopaque, memory: []u8, alignment: Alignment, length: usize, _: usize) bool {
    const part: *Part = @ptrCast(@alignCast(raw));
    const step = takingStep(part);
    const block = step.block;

    std.debug.assert(memory.len > 0 and length > 0);
    std.debug.assert(alignment.check(@intFromPtr(memory.ptr)));

    if (length <= memory.len) {
        shrink(block, step, memory, length);
        part.bytes -= memory.len - length;

        return true;
    }

    if (step.name.end() != .bottom or !block.isLast(step, memory)) return false;

    const extra = length - memory.len;

    if (extra > block.top - block.bottom) return false;

    block.bottom += extra;

    block.noteUse(step);
    addBytes(part, extra);

    return true;
}

/// The last thing at the bottom end gives its tail back; any other shrink
/// keeps the tail taken as waste until the step closes.
fn shrink(block: *Block, step: *Step, memory: []u8, length: usize) void {
    const tail = memory.len - length;

    std.debug.assert(length <= memory.len);

    if (step.name.end() == .bottom and block.isLast(step, memory)) {
        block.bottom -= tail;
        block.noteUse(step);
    } else {
        step.wasted += tail;
    }
}

/// As `resize`, and at the top end the last thing grows by moving down.
fn remap(raw: *anyopaque, memory: []u8, alignment: Alignment, length: usize, ra: usize) ?[*]u8 {
    if (resize(raw, memory, alignment, length, ra)) return memory.ptr;

    const part: *Part = @ptrCast(@alignCast(raw));
    const step = part.step;
    const block = step.block;

    if (step.name.end() != .top or !block.isLast(step, memory)) return null;

    std.debug.assert(length > memory.len);

    const base = @intFromPtr(block.memory.ptr);
    const room = @intFromPtr(memory.ptr) - (base + block.bottom);

    if (length - memory.len > room) return null;

    const start = alignment.backward(@intFromPtr(memory.ptr) + memory.len - length);

    if (start < base + block.bottom) return null;

    const moved: [*]u8 = @ptrFromInt(start);

    std.mem.copyForwards(u8, moved[0..memory.len], memory);
    block.top = start - base;

    block.noteUse(step);
    addBytes(part, length - memory.len);

    return moved;
}

fn free(raw: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
    const part: *Part = @ptrCast(@alignCast(raw));
    const step = part.step;
    const block = step.block;

    block.checkThread();
    std.debug.assert(step.is_open);
    std.debug.assert(part.bytes >= memory.len);

    part.bytes -= memory.len;

    if (!block.isLast(step, memory)) {
        step.wasted += memory.len;
        return;
    }

    const base = @intFromPtr(block.memory.ptr);

    switch (step.name.end()) {
        .bottom => block.bottom = @intFromPtr(memory.ptr) - base,
        .top => block.top = @intFromPtr(memory.ptr) + memory.len - base,
    }

    block.noteUse(step);
}

const testing = std.testing;

fn testBlock(block: *Block, memory: []u8) void {
    block.init(memory, .{ .budget = memory.len, .setting = .fixed });
}

test "block steps take from both ends and give everything back on close" {
    var memory: [256]u8 align(16) = undefined;
    var block: Block = undefined;

    testBlock(&block, &memory);

    const run = block.open(.run);
    const level = block.open(.level);
    const low = try run.allocator().alloc(u8, 40);
    const high = try level.allocator().alloc(u8, 60);

    try testing.expectEqual(@intFromPtr(&memory), @intFromPtr(low.ptr));
    try testing.expectEqual(@intFromPtr(&memory) + 196, @intFromPtr(high.ptr));
    try testing.expectEqual(@as(usize, 100), block.held());

    const menu = block.open(.menu);

    _ = try menu.allocator().alloc(u8, 30);

    block.close(menu);
    try testing.expectEqual(@as(usize, 196), block.top);
    try testing.expectEqual(@as(usize, 30), block.get(.menu).peak);

    block.close(level);
    block.close(run);
    try testing.expectEqual(@as(usize, 0), block.held());
    try testing.expectEqual(@as(usize, 130), block.peak);

    if (std.debug.runtime_safety) try testing.expectEqual(closed_fill, memory[200]);
}

test "block steps pad requests only to their alignment" {
    var memory: [256]u8 align(64) = undefined;
    var block: Block = undefined;

    testBlock(&block, &memory);

    const game = block.open(.game);
    const level = block.open(.level);

    _ = try game.allocator().alloc(u8, 3);
    _ = try game.allocator().alignedAlloc(u8, .@"16", 5);

    try testing.expectEqual(@as(usize, 21), game.held);

    _ = try level.allocator().alloc(u8, 7);
    _ = try level.allocator().alignedAlloc(u32, .@"16", 1);

    try testing.expectEqual(@as(usize, 256 - 240), level.held);

    block.close(level);
    block.close(game);
}

test "block frees and resizes the last thing taken in place and counts the rest as waste" {
    var memory: [256]u8 align(16) = undefined;
    var block: Block = undefined;

    testBlock(&block, &memory);

    const scratch = block.open(.scratch);
    const a = scratch.allocator();
    const first = try a.alloc(u8, 16);
    var second = try a.alloc(u8, 16);

    second = try a.realloc(second, 48);
    try testing.expectEqual(@as(usize, 64), scratch.held);
    second = try a.realloc(second, 8);

    try testing.expectEqual(@as(usize, 24), scratch.held);

    a.free(first);
    try testing.expectEqual(@as(usize, 16), scratch.wasted);
    a.free(second);
    try testing.expectEqual(@as(usize, 16), scratch.held);
    try testing.expectEqual(@as(usize, 0), scratch.parts[0].bytes);

    block.close(scratch);
    try testing.expectEqual(@as(usize, 16), block.get(.scratch).most_wasted);
}

test "a growing list copies itself and leaves its old copy as waste" {
    var memory: [1024]u8 align(16) = undefined;
    var block: Block = undefined;

    testBlock(&block, &memory);

    const level = block.open(.level);
    var list: std.ArrayList(u32) = .empty;

    for (0..10) |value| try list.append(level.allocator(), @intCast(value));

    const blocker = try level.allocator().create(u32);

    for (10..40) |value| try list.append(level.allocator(), @intCast(value));

    try testing.expect(level.wasted > 0);

    for (list.items, 0..) |value, index| try testing.expectEqual(@as(u32, @intCast(index)), value);

    level.allocator().destroy(blocker);
    block.close(level);
}

test "the top end grows its last thing by moving it down" {
    var memory: [256]u8 align(16) = undefined;
    var block: Block = undefined;

    testBlock(&block, &memory);

    const level = block.open(.level);
    const a = level.allocator();
    const small = try a.alloc(u8, 16);

    @memset(small, 0x42);

    const grown = a.remap(small, 64) orelse return error.TestUnexpectedResult;

    try testing.expectEqual(@intFromPtr(&memory) + 192, @intFromPtr(grown.ptr));

    for (grown[0..16]) |byte| try testing.expectEqual(@as(u8, 0x42), byte);

    try testing.expectEqual(@as(usize, 64), level.held);
    try testing.expectEqual(@as(usize, 0), level.wasted);

    a.free(grown);
    try testing.expectEqual(@as(usize, 0), level.held);
    block.close(level);
}

test "rewinding a step gives back what it took after the mark" {
    var memory: [256]u8 align(16) = undefined;
    var block: Block = undefined;

    testBlock(&block, &memory);

    const scratch = block.open(.scratch);
    const a = scratch.allocator();
    const kept = try a.alloc(u8, 16);
    const before = block.mark(scratch);

    _ = try scratch.allocatorFor("actor").alloc(u8, 64);
    try testing.expectEqual(@as(usize, 80), scratch.held);

    block.rewind(scratch, before);

    try testing.expectEqual(@as(usize, 16), scratch.held);
    try testing.expectEqual(@as(usize, 16), block.bottom);
    try testing.expectEqual(@as(usize, 0), scratch.parts[1].bytes);
    try testing.expectEqual(@as(usize, 16), kept.len);

    block.close(scratch);
}

test "a full block names the step, what it asked, held and what was free" {
    var memory: [128]u8 align(16) = undefined;
    var block: Block = undefined;

    testBlock(&block, &memory);

    const run = block.open(.run);
    const level = block.open(.level);

    _ = try run.allocator().alloc(u8, 40);
    _ = try level.allocator().alloc(u8, 70);

    try testing.expectError(error.OutOfMemory, level.allocator().alloc(u8, 30));
    try testing.expectError(error.OutOfMemory, run.allocator().alloc(u8, 2000));
    try testing.expectEqual(@as(usize, 2), block.failures);

    var text: [128]u8 = undefined;
    const failure = block.first_failure orelse return error.TestUnexpectedResult;

    try testing.expectEqualStrings(
        "level step full: asked 30 bytes, level holds 70 bytes, 18 bytes free between the ends",
        try std.fmt.bufPrint(&text, "{f}", .{failure}),
    );

    block.close(level);
    block.close(run);
}

test "labels count each part of a step and the waste stays with the step" {
    var memory: [512]u8 align(16) = undefined;
    var block: Block = undefined;

    testBlock(&block, &memory);

    const level = block.open(.level);
    const geometry = level.allocatorFor("geometry");
    const actors = level.allocatorFor("actors");

    _ = try geometry.alloc(u8, 100);
    const actor = try actors.alloc(u8, 30);

    _ = try geometry.alloc(u8, 20);

    actors.free(actor);

    try testing.expectEqual(@as(u8, 3), level.part_count);
    try testing.expectEqual(@as(usize, 120), level.parts[1].bytes);
    try testing.expectEqual(@as(usize, 0), level.parts[2].bytes);
    try testing.expectEqual(@as(usize, 30), level.parts[2].peak);
    try testing.expectEqual(@as(usize, 30), level.wasted);
    try testing.expectEqual(geometry.ptr, level.allocatorFor("geometry").ptr);

    block.close(level);
}

test "a step closed after a failed load gives everything back" {
    var memory: [256]u8 align(16) = undefined;
    var block: Block = undefined;

    testBlock(&block, &memory);

    const first = block.open(.level);
    const before = (try first.allocator().alloc(u8, 1)).ptr;

    try testing.expectError(error.OutOfMemory, loadTooMuch(first.allocator()));
    block.close(first);
    try testing.expectEqual(@as(usize, 0), block.held());

    const again = block.open(.level);

    try testing.expectEqual(before, (try again.allocator().alloc(u8, 1)).ptr);
    block.close(again);
}

/// A load that takes a few pieces and then fails partway, giving nothing back.
fn loadTooMuch(a: Allocator) error{OutOfMemory}!void {
    for (0..3) |_| _ = try a.alloc(u8, 50);
    _ = try a.alloc(u8, 500);
}

test "the growing setting passes the budget, names the step and hands pages back" {
    const page = std.heap.pageSize();
    const range = try pages.take(16 * page);
    defer pages.giveBack(range);

    var block: Block = undefined;

    block.init(range, .{ .budget = 4 * page, .setting = .growing });

    const run = block.open(.run);
    const level = block.open(.level);

    _ = try run.allocator().alloc(u8, page);
    _ = try level.allocator().alloc(u8, 6 * page);

    try testing.expectEqual(@as(usize, 0), block.get(.run).over_budget);
    try testing.expectEqual(3 * page, block.get(.level).over_budget);
    try testing.expectEqual(@as(usize, 0), block.failures);

    block.close(level);
    try testing.expectEqual(6 * page, block.returned_bytes);
    block.close(run);
}
