//! Mixing PCM for the output device. Volume and pan arrive already resolved
//! by audio/engine.zig; this module only presents samples.
//!
//! Volume and pan are in hundredths of a decibel, and pan attenuates one
//! channel and combines with volume. That is the behaviour of the sound API
//! the game was written against, not a curve invented here.

const std = @import("std");

/// One sound played straight from its samples: 8-bit unsigned or 16-bit
/// signed, mono or stereo, at any rate. The rate change interpolates
/// linearly between neighbouring frames.
pub const Sound = struct {
    pcm: []const u8 = &.{},
    channels: u16 = 1,
    bytes_per_sample: u16 = 2,
    frames: u64 = 0,
    /// Read position in source frames, with 32 bits of fraction.
    position: u64 = 0,
    /// How far `position` moves for each output frame.
    step: u64 = 0,
    loop: bool = false,
    playing: bool = false,
    complete: bool = false,
    gain: [2]f32 = .{ 1, 1 },

    pub fn init(pcm: []const u8, channels: u16, bits_per_sample: u16) Sound {
        std.debug.assert(channels == 1 or channels == 2);
        std.debug.assert(bits_per_sample == 8 or bits_per_sample == 16);

        const bytes = bits_per_sample / 8;

        return .{
            .pcm = pcm,
            .channels = channels,
            .bytes_per_sample = bytes,
            .frames = pcm.len / (channels * bytes),
        };
    }

    pub fn setRate(self: *Sound, source_hz: u32, output_hz: u32) void {
        std.debug.assert(output_hz > 0);
        self.step = (@as(u64, source_hz) << 32) / output_hz;
    }

    pub fn mix(self: *Sound, output: []f32) void {
        if (!self.playing or self.complete or self.frames == 0) return;

        const end = self.frames << 32;
        var i: usize = 0;

        while (i + 1 < output.len) : (i += 2) {
            if (self.position >= end) {
                if (self.loop) self.position %= end else {
                    self.complete = true;
                    return;
                }
            }

            const index = self.position >> 32;
            const following = if (index + 1 < self.frames) index + 1 else if (self.loop) 0 else index;
            const fraction = @as(f32, @floatFromInt(self.position & 0xffff_ffff)) / 0x1_0000_0000;
            const from = self.frame(index);
            const to = self.frame(following);

            output[i] += (from[0] + (to[0] - from[0]) * fraction) * self.gain[0];
            output[i + 1] += (from[1] + (to[1] - from[1]) * fraction) * self.gain[1];
            self.position += self.step;
        }

        if (!self.loop and self.position >= end) self.complete = true;
    }

    fn frame(self: *const Sound, index: u64) [2]f32 {
        const offset: usize = @intCast(index * self.channels * self.bytes_per_sample);
        const left = self.sample(offset);

        return .{
            left,
            if (self.channels == 2) self.sample(offset + self.bytes_per_sample) else left,
        };
    }

    fn sample(self: *const Sound, offset: usize) f32 {
        return if (self.bytes_per_sample == 1)
            (@as(f32, @floatFromInt(self.pcm[offset])) - 128) / 128
        else
            @as(f32, @floatFromInt(
                std.mem.readInt(i16, self.pcm[offset..][0..2], .little),
            )) / 32768;
    }
};

/// Samples on their way to the device: the game writes, the device callback
/// reads. Both sides hold the device lock while they touch it.
pub const Ring = struct {
    samples: []f32,
    start: usize = 0,
    len: usize = 0,
    /// Samples the device has taken out since the ring was made.
    consumed: u64 = 0,
    playing: bool = false,
    gain: [2]f32 = .{ 1, 1 },

    pub fn free(self: *const Ring) usize {
        return self.samples.len - self.len;
    }

    pub fn clear(self: *Ring) void {
        self.start = 0;
        self.len = 0;
    }

    pub fn write(self: *Ring, values: []const f32) void {
        std.debug.assert(values.len <= self.free());

        for (values) |value| {
            self.samples[(self.start + self.len) % self.samples.len] = value;
            self.len += 1;
        }
    }

    /// An empty ring is silence: the samples simply arrive late.
    pub fn mix(self: *Ring, output: []f32) void {
        if (!self.playing) return;

        var i: usize = 0;

        while (i + 1 < output.len and self.len >= 2) : (i += 2) {
            output[i] += self.samples[self.start] * self.gain[0];
            output[i + 1] += self.samples[(self.start + 1) % self.samples.len] * self.gain[1];
            self.start = (self.start + 2) % self.samples.len;
            self.len -= 2;
            self.consumed += 2;
        }
    }
};

pub fn gains(volume_db: i32, pan_db: i32) [2]f32 {
    return .{ gain(volume_db - @max(0, pan_db)), gain(volume_db + @min(0, pan_db)) };
}

pub fn finish(output: []f32) void {
    for (output) |*value| value.* = std.math.clamp(value.*, -1, 1);
}

fn gain(db: i32) f32 {
    if (db <= -10000) return 0;

    return std.math.pow(f32, 10, @as(f32, @floatFromInt(db)) / 2000);
}

test "sounds play from their samples at any rate, loop and complete" {
    const pcm = [_]u8{ 0, 0x40, 0, 0xc0, 0, 0, 0, 0x40 };
    var sound = Sound.init(&pcm, 1, 16);
    var output: [12]f32 = @splat(0);

    sound.playing = true;
    sound.loop = true;

    sound.setRate(2, 1);
    sound.mix(&output);

    try std.testing.expectEqualSlices(
        f32,
        &.{ 0.5, 0.5, 0, 0, 0.5, 0.5, 0, 0, 0.5, 0.5, 0, 0 },
        &output,
    );

    sound.playing = false;
    @memset(&output, 0);
    sound.mix(&output);
    try std.testing.expectEqual(@as(u64, 4) << 32, sound.position);

    sound.playing = true;
    sound.loop = false;
    sound.position = 3 << 32;

    sound.setRate(1, 2);
    sound.mix(&output);

    try std.testing.expectEqualSlices(
        f32,
        &.{ 0.5, 0.5, 0.5, 0.5, 0, 0, 0, 0, 0, 0, 0, 0 },
        &output,
    );

    try std.testing.expect(sound.complete);
}

test "eight-bit stereo sounds interpolate each channel" {
    const pcm = [_]u8{ 128, 0, 192, 128 };
    var sound = Sound.init(&pcm, 2, 8);
    var output: [4]f32 = @splat(0);

    sound.playing = true;

    sound.setRate(1, 2);
    sound.mix(&output);

    try std.testing.expectEqualSlices(f32, &.{ 0, -1, 0.25, -0.5 }, &output);
    try std.testing.expect(!sound.complete);
}

test "the music ring hands out what was written and stays silent when empty" {
    var storage: [6]f32 = undefined;
    var ring: Ring = .{ .samples = &storage, .playing = true };
    var output: [4]f32 = @splat(0);

    ring.write(&.{ 0.25, -0.25, 0.5, -0.5 });
    ring.mix(output[0..2]);
    ring.write(&.{ 1, -1, 0.75, -0.75 });

    try std.testing.expectEqual(@as(usize, 0), ring.free());
    @memset(&output, 0);
    ring.mix(&output);

    try std.testing.expectEqualSlices(f32, &.{ 0.5, -0.5, 1, -1 }, &output);
    try std.testing.expectEqual(@as(u64, 6), ring.consumed);

    ring.playing = false;
    @memset(&output, 0);
    ring.mix(&output);
    try std.testing.expectEqual(@as(usize, 2), ring.len);

    ring.playing = true;

    ring.mix(&output);
    ring.mix(&output);

    try std.testing.expectEqualSlices(f32, &.{ 0.75, -0.75, 0, 0 }, &output);
    try std.testing.expectEqual(@as(usize, 0), ring.len);
}

test "host gains combine decibel pan and volume and clip after summation" {
    try std.testing.expectEqualSlices(f32, &.{ 1, 1 }, &gains(0, 0));
    try std.testing.expectEqualSlices(f32, &.{ 0, 1 }, &gains(0, 10000));

    const attenuated = gains(-2000, -2000);

    try std.testing.expectApproxEqAbs(@as(f32, 0.1), attenuated[0], 0.000001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.01), attenuated[1], 0.000001);

    var values = [_]f32{ 2, -2, 0.5, -0.5 };
    finish(&values);
    try std.testing.expectEqualSlices(f32, &.{ 1, -1, 0.5, -0.5 }, &values);
}
