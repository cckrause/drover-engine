//! The engine monitor: frames per second, where a frame's time goes and how
//! full the memory is, drawn in the top right corner over a level.
//!
//! The numbers are averages over half a second, so they stay readable. The
//! pixels under the box are kept and put back after the frame is shown,
//! because the game does not redraw every part of the screen every frame.

const std = @import("std");

const Font = @import("../assets/font.zig").Font;

/// How full each memory area is, in bytes.
pub const Memory = struct {
    /// Both ends of the one block together.
    held: usize,
    budget: usize,
    most_held: usize,
    /// The running level's part of the block.
    level: usize,
    /// Game files kept in memory: textures, sounds, level data.
    files: usize,
    files_budget: usize,
    /// What SDL, ENet and file reading use.
    small_heap: usize,
    small_heap_budget: usize,
};

pub const Monitor = struct {
    enabled: bool = false,
    window_start: u64 = 0,
    last_shown: u64 = 0,
    frames: u32 = 0,
    step_time: u64 = 0,
    draw_time: u64 = 0,
    show_time: u64 = 0,
    slowest: u64 = 0,
    shown: Shown = .{},
    /// The screen area under the box while it is drawn.
    saved: Area = .{},
    saved_pixels: [max_width * max_height]u8 = undefined,

    const window = 500 * std.time.ns_per_ms;
    const max_width = 320;
    const max_height = 120;
    const margin = 4;
    const text_color = 15;
    const box_color = 0;

    const Shown = struct {
        fps: f64 = 0,
        step_ms: f64 = 0,
        draw_ms: f64 = 0,
        show_ms: f64 = 0,
        slowest_ms: f64 = 0,
    };

    const Area = struct { x: usize = 0, y: usize = 0, width: usize = 0, height: usize = 0 };

    pub fn toggle(self: *Monitor) void {
        self.* = .{ .enabled = !self.enabled };
    }

    /// Counts one frame that went on screen at `now`, whose game step,
    /// drawing and showing in the window took `step_time`, `draw_time` and
    /// `show_time`. All times in nanoseconds.
    pub fn frame(self: *Monitor, now: u64, step_time: u64, draw_time: u64, show_time: u64) void {
        if (!self.enabled) return;

        defer self.last_shown = now;

        if (self.last_shown == 0) {
            self.window_start = now;
            return;
        }

        self.frames += 1;
        self.step_time += step_time;
        self.draw_time += draw_time;
        self.show_time += show_time;
        self.slowest = @max(self.slowest, now -| self.last_shown);

        const elapsed = now -| self.window_start;
        if (elapsed < window) return;

        const frames: f64 = @floatFromInt(self.frames);

        self.shown = .{
            .fps = frames * std.time.ns_per_s / @as(f64, @floatFromInt(elapsed)),
            .step_ms = milliseconds(self.step_time) / frames,
            .draw_ms = milliseconds(self.draw_time) / frames,
            .show_ms = milliseconds(self.show_time) / frames,
            .slowest_ms = milliseconds(self.slowest),
        };

        self.window_start = now;
        self.frames = 0;
        self.step_time = 0;
        self.draw_time = 0;
        self.show_time = 0;
        self.slowest = 0;
    }

    /// Draws the box over `pixels` and keeps what was under it for
    /// `restore`.
    pub fn draw(
        self: *Monitor,
        pixels: []u8,
        stride: usize,
        height: usize,
        font: Font,
        memory: Memory,
    ) !void {
        if (!self.enabled) return;

        try checkSurface(pixels.len, stride, height);

        const s = self.shown;
        var buffers: [6][64]u8 = undefined;
        const lines = [_][]const u8{
            try std.fmt.bufPrint(
                &buffers[0],
                "{d:.0} FPS, slowest {d:.1} ms",
                .{ s.fps, s.slowest_ms },
            ),
            try std.fmt.bufPrint(
                &buffers[1],
                "step {d:.2}, draw {d:.2}, show {d:.2} ms",
                .{ s.step_ms, s.draw_ms, s.show_ms },
            ),
            try std.fmt.bufPrint(
                &buffers[2],
                "memory {d:.1} of {d:.1} MiB",
                .{ mib(memory.held), mib(memory.budget) },
            ),
            try std.fmt.bufPrint(
                &buffers[3],
                "most {d:.1} MiB, level {d:.1} MiB",
                .{ mib(memory.most_held), mib(memory.level) },
            ),
            try std.fmt.bufPrint(
                &buffers[4],
                "files {d:.1} of {d:.1} MiB",
                .{ mib(memory.files), mib(memory.files_budget) },
            ),
            try std.fmt.bufPrint(
                &buffers[5],
                "small heap {d:.1} of {d:.1} MiB",
                .{ mib(memory.small_heap), mib(memory.small_heap_budget) },
            ),
        };

        var widest: i32 = 0;

        for (lines) |line| widest = @max(widest, try font.width(line));

        const line_height: usize = @intCast(@max(font.height, 1));
        const width = @min(@as(usize, @intCast(widest)) + 2 * margin, max_width, stride);
        const box_height = @min(lines.len * line_height + 2 * margin, max_height, height);

        self.saved = .{ .x = stride - width, .y = 0, .width = width, .height = box_height };
        self.copy(pixels, stride, .save);

        for (0..box_height) |row| @memset(
            pixels[row * stride + self.saved.x ..][0..width],
            box_color,
        );

        var translation: [256]u8 = undefined;

        for (&translation, 0..) |*value, i| value.* = @intCast(i);

        translation[255] = text_color;

        const clip: Font.Clip = .{
            .x = @intCast(self.saved.x),
            .y = 0,
            .width = @intCast(width),
            .height = @intCast(box_height),
        };

        var baseline: i32 = margin + font.baseline;

        for (lines) |line| {
            try font.drawClipped(
                pixels,
                stride,
                clip,
                line,
                clip.x + margin,
                baseline,
                .left,
                &translation,
            );

            baseline += @intCast(line_height);
        }
    }

    /// Puts back the pixels the box covered.
    pub fn restore(self: *Monitor, pixels: []u8, stride: usize) void {
        if (self.saved.width == 0) return;

        self.copy(pixels, stride, .restore);
        self.saved = .{};
    }

    fn copy(self: *Monitor, pixels: []u8, stride: usize, direction: enum { save, restore }) void {
        const area = self.saved;

        for (0..area.height) |row| {
            const screen = pixels[(area.y + row) * stride + area.x ..][0..area.width];
            const kept = self.saved_pixels[row * area.width ..][0..area.width];

            switch (direction) {
                .save => @memcpy(kept, screen),
                .restore => @memcpy(screen, kept),
            }
        }
    }
};

/// Fails unless `length` bytes hold `height` rows of `stride` pixels, with
/// both sizes above zero and small enough for the font's `i32` positions.
fn checkSurface(length: usize, stride: usize, height: usize) error{InvalidSurface}!void {
    const limit: usize = std.math.maxInt(i32);

    if (stride == 0 or height == 0) return error.InvalidSurface;
    if (stride > limit or height > limit) return error.InvalidSurface;

    const needed = std.math.mul(usize, stride, height) catch return error.InvalidSurface;

    if (length < needed) return error.InvalidSurface;
}

fn milliseconds(nanoseconds: u64) f64 {
    return @as(f64, @floatFromInt(nanoseconds)) / std.time.ns_per_ms;
}

fn mib(bytes: usize) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1024 * 1024);
}

test "monitor averages frames over half a second" {
    var monitor: Monitor = .{};
    monitor.toggle();

    const ms = std.time.ns_per_ms;
    var now: u64 = 1000 * ms;

    monitor.frame(now, 0, 0, 0);

    for (0..25) |_| {
        now += 20 * ms;
        monitor.frame(now, 2 * ms, 5 * ms, 3 * ms);
    }

    try std.testing.expectApproxEqAbs(@as(f64, 50), monitor.shown.fps, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 2), monitor.shown.step_ms, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 5), monitor.shown.draw_ms, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 3), monitor.shown.show_ms, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 20), monitor.shown.slowest_ms, 0.001);
}

test "monitor puts back what its box covered" {
    const fixtures = @import("../testing/fixtures.zig");
    const archive = try fixtures.archive("inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB");
    const font = try Font.init(try archive.find("INFO.LAF", 0x4e464e54));

    var pixels: [640 * 480]u8 = undefined;

    for (&pixels, 0..) |*pixel, i| pixel.* = @truncate(i *% 7);

    const before = pixels;

    var monitor: Monitor = .{};

    monitor.toggle();

    try monitor.draw(&pixels, 640, 480, font, std.mem.zeroes(Memory));

    try std.testing.expect(!std.mem.eql(u8, &before, &pixels));
    try std.testing.expectEqual(@as(usize, 0), monitor.saved.y);
    try std.testing.expectEqual(@as(usize, 640), monitor.saved.x + monitor.saved.width);

    monitor.restore(&pixels, 640);
    try std.testing.expectEqualSlices(u8, &before, &pixels);
}

test "monitor refuses a screen it cannot draw on and leaves it alone" {
    // Never read: every case fails its size check before any text is laid out.
    const font = Font{
        .height = 8,
        .baseline = 6,
        .first_character = 0,
        .last_character = 0,
        .character_map = &.{},
        .glyph_records = &.{},
        .bitmap = &.{},
    };

    const max = std.math.maxInt(usize);
    var pixels: [64]u8 = @splat(7);
    const cases = [_]struct { length: usize, stride: usize, height: usize }{
        .{ .length = 64, .stride = max, .height = 2 },
        .{ .length = 64, .stride = 2, .height = max },
        .{ .length = 64, .stride = 0, .height = 8 },
        .{ .length = 64, .stride = 8, .height = 0 },
        .{ .length = 63, .stride = 8, .height = 8 },
        .{ .length = 64, .stride = @as(usize, std.math.maxInt(i32)) + 1, .height = 1 },
    };

    for (cases) |case| {
        var monitor: Monitor = .{ .enabled = true };

        try std.testing.expectError(
            error.InvalidSurface,
            monitor.draw(pixels[0..case.length], case.stride, case.height, font, std.mem.zeroes(Memory)),
        );

        try std.testing.expectEqual(@as(usize, 0), monitor.saved.width);
    }

    for (pixels) |pixel| try std.testing.expectEqual(@as(u8, 7), pixel);
}
