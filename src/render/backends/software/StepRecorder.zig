//! Records the order a frame is drawn in, one step per finished wall column
//! or floor and ceiling row, for the step-by-step pictures of docs/render.
//!
//! The renderer calls it after each column or row. The recorder compares that
//! line of the frame with its own copy and keeps the pixels that changed, so
//! nothing in the pixel routines has to know about it. A pixel drawn in the
//! color it already had leaves no trace; drawing the frame a second time on a
//! different background catches those. Every call opens a step unless it
//! repeats the last one's column or row, kind and visit, even when nothing
//! changed, so two drawings of the same frame number their steps alike.
//!
//! Storage comes from the caller and never grows. When it runs out the
//! recorder stops recording and sets `overflow`; the frame itself draws on.

const std = @import("std");

const StepRecorder = @This();

pixels: []const u8,
copy: []u8,
width: usize,
steps: []Step,
step_count: usize = 0,
stores: []Store,
store_count: usize = 0,
/// The room of each visit, in visit order.
visits: []u32,
visit_count: usize = 0,
/// The visits still being drawn, innermost last.
open: []u32,
open_count: usize = 0,
overflow: bool = false,

pub const Kind = enum(u8) {
    wall_solid,
    wall_upper,
    wall_lower,
    wall_both,
    wall_middle,
    ceiling_flat,
    floor_flat,
    ceiling_slope,
    floor_slope,
    ceiling_sky,
    floor_sky,
};

pub const Axis = enum(u8) { column, row };

pub const Step = struct {
    kind: Kind,
    axis: Axis,
    index: u16,
    visit: u32,
};

pub const Store = struct {
    step: u32,
    pixel: u32,
    color: u8,
};

pub const Storage = struct {
    copy: []u8,
    steps: []Step,
    stores: []Store,
    visits: []u32,
    open: []u32,
};

/// `pixels` is the frame being drawn; its current content is taken as the
/// starting picture. All storage stays the caller's.
pub fn init(pixels: []const u8, width: usize, buffers: Storage) StepRecorder {
    std.debug.assert(width > 0 and pixels.len % width == 0);
    std.debug.assert(buffers.copy.len == pixels.len);

    @memcpy(buffers.copy, pixels);

    return .{
        .pixels = pixels,
        .copy = buffers.copy,
        .width = width,
        .steps = buffers.steps,
        .stores = buffers.stores,
        .visits = buffers.visits,
        .open = buffers.open,
    };
}

/// The storage this recorder was made with, to start it again on a new frame.
pub fn storage(self: *const StepRecorder) Storage {
    return .{
        .copy = self.copy,
        .steps = self.steps,
        .stores = self.stores,
        .visits = self.visits,
        .open = self.open,
    };
}

pub fn enterRoom(self: *StepRecorder, room: usize) void {
    if (self.visit_count == self.visits.len or self.open_count == self.open.len) {
        self.overflow = true;
        return;
    }

    self.visits[self.visit_count] = @intCast(room);
    self.open[self.open_count] = @intCast(self.visit_count);
    self.visit_count += 1;
    self.open_count += 1;
}

pub fn leaveRoom(self: *StepRecorder) void {
    if (self.open_count == 0) {
        self.overflow = true;
        return;
    }

    self.open_count -= 1;
}

/// Called after column `x` of a wall or sky has been drawn.
pub fn column(self: *StepRecorder, kind: Kind, x: usize) void {
    std.debug.assert(x < self.width);

    self.line(kind, .column, x, x, self.width, self.pixels.len / self.width);
}

/// Called after a floor or ceiling run on row `y` has been drawn.
pub fn row(self: *StepRecorder, kind: Kind, y: i32) void {
    std.debug.assert(y >= 0);

    const index: usize = @intCast(y);
    std.debug.assert(index < self.pixels.len / self.width);

    self.line(kind, .row, index, index * self.width, 1, self.width);
}

fn line(
    self: *StepRecorder,
    kind: Kind,
    axis: Axis,
    index: usize,
    first: usize,
    stride: usize,
    count: usize,
) void {
    if (self.overflow) return;
    if (self.open_count == 0) {
        self.overflow = true;
        return;
    }

    const step_index = self.stepFor(.{
        .kind = kind,
        .axis = axis,
        .index = @intCast(index),
        .visit = self.open[self.open_count - 1],
    }) orelse return;

    for (0..count) |i| {
        const pixel = first + i * stride;
        const color = self.pixels[pixel];

        if (color == self.copy[pixel]) continue;
        if (self.store_count == self.stores.len) {
            self.overflow = true;
            return;
        }

        self.copy[pixel] = color;
        self.stores[self.store_count] = .{ .step = step_index, .pixel = @intCast(pixel), .color = color };
        self.store_count += 1;
    }
}

/// The step to add stores to: the last one when it is the same column or row
/// of the same kind in the same visit, else a new one.
fn stepFor(self: *StepRecorder, step: Step) ?u32 {
    if (self.step_count > 0 and std.meta.eql(self.steps[self.step_count - 1], step))
        return @intCast(self.step_count - 1);

    if (self.step_count == self.steps.len) {
        self.overflow = true;
        return null;
    }

    self.steps[self.step_count] = step;
    self.step_count += 1;

    return @intCast(self.step_count - 1);
}

test "keeps changed pixels per column and row, merging repeats" {
    var pixels: [12]u8 = @splat(0);
    var copy: [12]u8 = undefined;
    var steps: [4]Step = undefined;
    var stores: [12]Store = undefined;
    var visits: [2]u32 = undefined;
    var open: [2]u32 = undefined;
    var recorder = StepRecorder.init(&pixels, 4, .{
        .copy = &copy,
        .steps = &steps,
        .stores = &stores,
        .visits = &visits,
        .open = &open,
    });

    recorder.enterRoom(7);

    pixels[1] = 5;
    pixels[9] = 6;

    recorder.column(.wall_solid, 1);
    pixels[5] = 4;

    recorder.column(.wall_solid, 1);
    recorder.column(.wall_solid, 2);

    pixels[8] = 3;
    pixels[9] = 2;

    recorder.row(.floor_flat, 2);
    recorder.leaveRoom();

    try std.testing.expect(!recorder.overflow);
    try std.testing.expectEqual(@as(usize, 3), recorder.step_count);
    try std.testing.expectEqual(@as(usize, 5), recorder.store_count);
    try std.testing.expectEqual(
        Step{ .kind = .wall_solid, .axis = .column, .index = 2, .visit = 0 },
        steps[1],
    );
    try std.testing.expectEqual(
        Step{ .kind = .floor_flat, .axis = .row, .index = 2, .visit = 0 },
        steps[2],
    );
    try std.testing.expectEqual(Store{ .step = 2, .pixel = 8, .color = 3 }, stores[3]);

    try std.testing.expectEqual(Store{ .step = 0, .pixel = 5, .color = 4 }, stores[2]);
    try std.testing.expectEqual(@as(u32, 7), visits[0]);
}

test "running out of storage stops recording" {
    var pixels: [4]u8 = @splat(0);
    var copy: [4]u8 = undefined;
    var steps: [1]Step = undefined;
    var stores: [1]Store = undefined;
    var visits: [1]u32 = undefined;
    var open: [1]u32 = undefined;
    var recorder = StepRecorder.init(&pixels, 2, .{
        .copy = &copy,
        .steps = &steps,
        .stores = &stores,
        .visits = &visits,
        .open = &open,
    });

    recorder.enterRoom(0);

    pixels[0] = 1;
    pixels[2] = 1;

    recorder.column(.wall_solid, 0);

    try std.testing.expect(recorder.overflow);
    try std.testing.expectEqual(@as(usize, 1), recorder.store_count);
}
