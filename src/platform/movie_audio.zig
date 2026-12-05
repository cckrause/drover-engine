//! The host side of movie sound: hands the decoded stream to the game's one
//! sound device, which steps through the 22050 Hz stereo samples at its own
//! rate and mixes them with the effects and music.
//!
//! Buffer thresholds and the stream clock live in video/audio_stream.zig.
//! PCM is published once per decoded frame, before the display deadline is
//! checked, and the campaign keeps its effects device open across movies.

const std = @import("std");
const effects_audio = @import("audio.zig");
const c = @import("sdl.zig").c;
const streaming = @import("../video/audio_stream.zig");

pub const Device = struct {
    allocator: std.mem.Allocator,
    /// The game's sound device, which the movie's sound plays through.
    effects: *effects_audio.Device,
    /// Borrowed from the movie storage made at startup.
    stream: *streaming.Stream,

    pub fn open(
        allocator: std.mem.Allocator,
        stream: *streaming.Stream,
        effects: *effects_audio.Device,
    ) !*Device {
        const self = try allocator.create(Device);

        stream.* = .init(c.SDL_GetTicks());
        self.* = .{ .allocator = allocator, .effects = effects, .stream = stream };

        c.SDL_LockAudioDevice(effects.id);
        defer c.SDL_UnlockAudioDevice(effects.id);

        effects.movie_phase = 0;
        effects.movie = stream;

        return self;
    }

    pub fn deinit(self: *Device) void {
        c.SDL_LockAudioDevice(self.effects.id);
        self.effects.movie = null;
        c.SDL_UnlockAudioDevice(self.effects.id);
        self.allocator.destroy(self);
    }

    pub fn submit(
        self: *Device,
        pcm: []const u8,
        frame: u16,
        last_audio: u16,
        count: u16,
        rate: u16,
        now: u32,
    ) !void {
        c.SDL_LockAudioDevice(self.effects.id);
        defer c.SDL_UnlockAudioDevice(self.effects.id);
        try self.stream.append(pcm);
        self.stream.padTail(frame, last_audio, count, rate);
        self.stream.process(now);
    }

    pub fn time(self: *Device, now: u32) u32 {
        c.SDL_LockAudioDevice(self.effects.id);
        defer c.SDL_UnlockAudioDevice(self.effects.id);

        return self.stream.time(now);
    }

    pub fn setPaused(self: *Device, paused: bool, now: u32) void {
        c.SDL_LockAudioDevice(self.effects.id);
        defer c.SDL_UnlockAudioDevice(self.effects.id);
        if (paused) self.stream.pause() else self.stream.unpause(now);
    }
};

fn failure() error{SdlMovieAudioFailure} {
    std.log.err("SDL movie audio: {s}", .{c.SDL_GetError()});

    return error.SdlMovieAudioFailure;
}

test "SAN PCM reaches the effects device and pause preserves its cursor" {
    const allocator = std.testing.allocator;
    const data = std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "inputs/OUTLAWS_CD1/OUTLAWS/IN_SHB.SAN",
        allocator,
        .limited(128 * 1024 * 1024),
    ) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };

    defer allocator.free(data);
    const workspace = try @import("../video/workspace.zig").Workspace.create(allocator);
    defer workspace.destroy(allocator);
    var movie = try @import("../video/san.zig").Movie.init(workspace, .{ .bytes = data });

    c.SDL_SetMainReady();
    if (c.SDL_setenv("SDL_AUDIODRIVER", "dummy", 1) != 0) return failure();

    const effects = try effects_audio.Device.open(allocator);
    defer effects.deinit();

    // The device runs on its own thread, so hold it still while the test
    // drives the mixing.
    c.SDL_PauseAudioDevice(effects.id, 1);

    // A second movie reuses the device after the first let go of it.
    for (0..2) |_| {
        const device = try Device.open(allocator, &workspace.sound, effects);
        defer device.deinit();

        try std.testing.expect(effects.movie == &workspace.sound);
        try playUntilBuffered(device, &movie);
        try expectMixedAndPaused(device);
    }

    try std.testing.expect(effects.movie == null);
}

fn playUntilBuffered(device: *Device, movie: *@import("../video/san.zig").Movie) !void {
    while (!device.stream.playing) {
        const frame = (try movie.next()) orelse return error.MissingMovieAudio;

        try device.submit(
            frame.pcm,
            frame.number,
            movie.last_audio_frame,
            movie.frame_count,
            movie.rate,
            1000,
        );
    }
}

fn expectMixedAndPaused(device: *Device) !void {
    const effects = device.effects;

    // The cursor keeps pace with the sample rate and the sound is audible.
    var output: [2048]f32 = @splat(0);
    const start = device.stream.play_cursor;

    effects.mixMovie(device.stream, &output);

    const used = (device.stream.play_cursor + streaming.device_bytes - start) %
        streaming.device_bytes;
    const expected = @as(u64, output.len / 2) * 22050 / @as(u64, @intCast(effects.frequency));

    try std.testing.expect(used / 4 + 1 >= expected and used / 4 <= expected + 1);

    var nonzero = false;

    for (output) |value| nonzero = nonzero or value != 0;

    try std.testing.expect(nonzero);

    const before_pause = device.time(1000);

    try std.testing.expect(before_pause > 0);

    // Paused, nothing is added and the cursor stays.
    const cursor = device.stream.play_cursor;

    device.setPaused(true, 1000);
    output = @splat(0);
    effects.mixMovie(device.stream, &output);

    try std.testing.expectEqualSlices(f32, &@as([output.len]f32, @splat(0)), &output);
    try std.testing.expectEqual(cursor, device.stream.play_cursor);
    try std.testing.expectEqual(before_pause, device.time(9000));

    device.setPaused(false, 9000);
    try std.testing.expectEqual(cursor, device.stream.play_cursor);
}
