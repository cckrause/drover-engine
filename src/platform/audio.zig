//! The sound output device: mixes the engine's voices straight from their
//! loaded samples and streams the music track, and gives the result to SDL.
//!
//! Only the main thread touches game state. Music and effects are separate
//! streams because the effects device keeps playing while the in-level popup
//! holds the music.

const std = @import("std");

const asset = @import("../audio/asset.zig");
const sound = @import("../audio/engine.zig");
const audio_runtime = @import("../audio/runtime.zig");
const Runtime = audio_runtime.Runtime;
const fixtures = @import("../testing/fixtures.zig");
const mix = @import("audio_mix.zig");
const c = @import("sdl.zig").c;
const movie_sound = @import("../video/audio.zig");
const streaming = @import("../video/audio_stream.zig");

/// About a second of music at up to 48 kHz. The game tops it up every frame,
/// so only a longer stall of the game loop leaves a gap.
const music_ring_samples = 48000 * 2;

/// One read from the track file: whole stereo 16-bit frames.
const music_read_bytes = 16 * 1024;

pub const Device = struct {
    allocator: std.mem.Allocator,
    id: c.SDL_AudioDeviceID = 0,
    frequency: c_int = 44100,
    voices: [sound.voice_count]Voice = @splat(.{}),
    music: mix.Ring,
    music_storage: [music_ring_samples]f32 = undefined,
    music_stream: ?*c.SDL_AudioStream = null,
    /// How far into the track the file has been read, and whether it all has.
    music_read: u64 = 0,
    music_flushed: bool = false,
    music_generation: u64 = 0,
    music_bytes: [music_read_bytes]u8 = undefined,
    music_converted: [music_read_bytes]f32 = undefined,
    /// The runtime that may call `stopVoices`, so it can be told when the
    /// device goes.
    runtime: ?*Runtime = null,
    /// The sound of the movie that is playing, mixed in with the rest.
    movie: ?*streaming.Stream = null,
    /// How far between two movie samples the output is, in 1/65536ths.
    movie_phase: u32 = 0,

    const Voice = struct {
        generation: u64 = 0,
        id: u32 = 0,
        frequency: u32 = 0,
        sound: mix.Sound = .{},
    };

    pub fn open(allocator: std.mem.Allocator) !*Device {
        if (c.SDL_InitSubSystem(c.SDL_INIT_AUDIO) != 0) return failure();

        errdefer c.SDL_QuitSubSystem(c.SDL_INIT_AUDIO);
        const self = try allocator.create(Device);
        errdefer allocator.destroy(self);

        self.* = .{ .allocator = allocator, .music = .{ .samples = &.{} } };
        self.music.samples = &self.music_storage;

        var desired = std.mem.zeroes(c.SDL_AudioSpec);

        desired.freq = 44100;
        desired.format = c.AUDIO_F32SYS;
        desired.channels = 2;
        desired.samples = 1024;
        desired.callback = callback;
        desired.userdata = self;

        var obtained: c.SDL_AudioSpec = undefined;

        self.id = c.SDL_OpenAudioDevice(null, 0, &desired, &obtained, 0);
        if (self.id == 0) return failure();

        self.frequency = obtained.freq;

        c.SDL_PauseAudioDevice(self.id, 0);

        return self;
    }

    pub fn deinit(self: *Device) void {
        c.SDL_CloseAudioDevice(self.id);

        if (self.runtime) |runtime| runtime.mixer = null;

        if (self.music_stream) |stream| c.SDL_FreeAudioStream(stream);

        c.SDL_QuitSubSystem(c.SDL_INIT_AUDIO);
        self.allocator.destroy(self);
    }

    /// Hands the engine's voices to the callback and tops up the music. The
    /// locked parts only publish; file reads and conversion happen outside.
    pub fn sync(self: *Device, runtime: *Runtime) !void {
        self.runtime = runtime;
        runtime.mixer = .{ .context = self, .stopAll = stopVoices };

        const music_changed = self.music_generation != runtime.music_generation;

        if (music_changed) try self.startMusic(runtime);

        {
            c.SDL_LockAudioDevice(self.id);
            defer c.SDL_UnlockAudioDevice(self.id);

            for (&self.voices, &runtime.engine.voices) |*host, *voice| {
                if (voice.active and voice.generation == host.generation and host.sound.complete)
                    runtime.engine.complete(voice.id);

                if (!voice.active) {
                    host.* = .{};
                    continue;
                }

                const hz = voice.controls.frequency_hz;

                if (host.generation != voice.generation) {
                    const wave = runtime.waves.items[voice.asset];

                    host.* = .{
                        .id = voice.id,
                        .generation = voice.generation,
                        .sound = mix.Sound.init(wave.pcm, wave.channels, wave.bits_per_sample),
                    };
                }

                if (host.frequency != hz) {
                    host.sound.setRate(hz, @intCast(self.frequency));
                    host.frequency = hz;
                }

                host.sound.playing = voice.playing;
                host.sound.loop = voice.params.flags.loop;
                host.sound.gain = mix.gains(voice.controls.volume_db, voice.controls.pan_db);
            }

            self.music.playing = runtime.music_track != null and !runtime.musicPaused();
        }

        if (music_changed) runtime.musicStarted(c.SDL_GetTicks());

        try self.fillMusic(runtime);
    }

    /// Lets go of every voice, before the samples they read can go.
    fn stopVoices(context: *anyopaque) void {
        const self: *Device = @ptrCast(@alignCast(context));

        c.SDL_LockAudioDevice(self.id);
        defer c.SDL_UnlockAudioDevice(self.id);

        for (&self.voices) |*host| host.* = .{};
    }

    fn startMusic(self: *Device, runtime: *const Runtime) !void {
        const replaced = self.music_stream;

        self.music_stream = null;
        self.music_read = 0;
        self.music_flushed = false;
        self.music_generation = runtime.music_generation;

        {
            c.SDL_LockAudioDevice(self.id);
            defer c.SDL_UnlockAudioDevice(self.id);

            self.music.clear();

            self.music.gain = @splat(0x3838 / @as(f32, 65535));
        }

        if (replaced) |stream| c.SDL_FreeAudioStream(stream);

        if (runtime.music_track == null) return;

        self.music_stream = c.SDL_NewAudioStream(
            c.AUDIO_S16LSB,
            2,
            44100,
            c.AUDIO_F32SYS,
            2,
            self.frequency,
        ) orelse return failure();
    }

    /// Reads the track on from where it stopped until the ring is full or
    /// the track has ended.
    fn fillMusic(self: *Device, runtime: *const Runtime) !void {
        const stream = self.music_stream orelse return;
        const track = runtime.music_track.?;

        while (true) {
            const space = blk: {
                c.SDL_LockAudioDevice(self.id);
                defer c.SDL_UnlockAudioDevice(self.id);

                break :blk self.music.free();
            };

            const wanted = @min(space, self.music_converted.len) & ~@as(usize, 1);
            if (wanted == 0) return;

            const available = c.SDL_AudioStreamAvailable(stream);
            if (available < 0) return failure();

            if (@as(usize, @intCast(available)) < wanted * @sizeOf(f32) and !self.music_flushed) {
                const count = try track.read(self.music_read, &self.music_bytes);

                if (count == 0) {
                    if (c.SDL_AudioStreamFlush(stream) != 0) return failure();
                    self.music_flushed = true;
                } else {
                    if (c.SDL_AudioStreamPut(stream, &self.music_bytes, @intCast(count)) != 0)
                        return failure();

                    self.music_read += count;
                }

                continue;
            }

            const bytes: c_int = @intCast(
                @min(@as(usize, @intCast(available)), wanted * @sizeOf(f32)),
            );

            if (bytes == 0) return;

            const got = c.SDL_AudioStreamGet(stream, &self.music_converted, bytes);
            if (got < 0) return failure();
            if (got == 0 or @mod(got, 8) != 0) return error.InvalidConvertedAudio;

            c.SDL_LockAudioDevice(self.id);
            defer c.SDL_UnlockAudioDevice(self.id);

            self.music.write(self.music_converted[0..@intCast(@divExact(got, 4))]);
        }
    }

    fn callback(userdata: ?*anyopaque, stream: [*c]u8, length: c_int) callconv(.c) void {
        const self: *Device = @ptrCast(@alignCast(userdata.?));
        const bytes = stream[0..@intCast(length)];

        @memset(bytes, 0);
        const output = std.mem.bytesAsSlice(f32, @as([]align(@alignOf(f32)) u8, @alignCast(bytes)));

        for (&self.voices) |*voice| voice.sound.mix(output);

        self.music.mix(output);
        if (self.movie) |source| self.mixMovie(source, output);
        mix.finish(output);
    }

    /// Adds the movie's 22050 Hz stereo sound to `output`, stepping through
    /// it at the device's rate. The movie's play cursor advances with the
    /// samples used. `output` holds whole stereo frames.
    pub fn mixMovie(self: *Device, stream: *streaming.Stream, output: []f32) void {
        std.debug.assert(self.frequency > 0);
        std.debug.assert(output.len % 2 == 0);

        if (!stream.playing) return;

        const step: u32 = @intCast(
            (@as(u64, movie_sound.sample_rate) << 16) / @as(u64, @intCast(self.frequency)),
        );
        var frame: usize = 0;

        while (frame + 2 <= output.len) : (frame += 2) {
            const here = stream.play_cursor;
            const next = (here + 4) % streaming.device_bytes;
            const weight = @as(f32, @floatFromInt(self.movie_phase)) / 65536;

            inline for (0..2) |side| {
                const a = movieSample(stream, here + @as(u32, side) * 2);
                const b = movieSample(stream, next + @as(u32, side) * 2);

                output[frame + side] += (a + (b - a) * weight) / 32768;
            }

            self.movie_phase += step;
            const used = self.movie_phase >> 16;

            std.debug.assert(used <= 1);
            self.movie_phase &= 0xffff;
            stream.play_cursor = @intCast((here + used * 4) % streaming.device_bytes);
        }
    }

    fn movieSample(stream: *const streaming.Stream, position: u32) f32 {
        const bytes = stream.device[position..][0..2];

        return @floatFromInt(std.mem.readInt(i16, bytes, .little));
    }
};

fn failure() error{SdlAudioFailure} {
    std.log.err("SDL audio: {s}", .{c.SDL_GetError()});

    return error.SdlAudioFailure;
}

test "effects reach SDL PCM and completed buffers release engine voices" {
    const a = std.testing.allocator;

    const archive = try fixtures.archive("inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB");
    const runtime = try Runtime.open(
        a,
        "inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB",
        archive,
    );

    defer runtime.deinit();

    c.SDL_SetMainReady();
    if (c.SDL_setenv("SDL_AUDIODRIVER", "dummy", 1) != 0) return failure();

    const device = try Device.open(a);
    defer device.deinit();

    c.SDL_PauseAudioDevice(device.id, 1);
    const id = (try runtime.play(.{ .basename = "RIFLOUT" }, null, 1)).?;
    try device.sync(runtime);

    var output: [2048]f32 = undefined;
    var nonzero = false;
    var chunks: usize = 0;

    while (runtime.engine.find(id) != null) : (chunks += 1) {
        if (chunks > 1000) return error.AudioDidNotComplete;
        Device.callback(device, @ptrCast(&output), @sizeOf(@TypeOf(output)));

        for (output) |sample| {
            try std.testing.expect(std.math.isFinite(sample) and @abs(sample) <= 1);
            nonzero = nonzero or sample != 0;
        }

        try device.sync(runtime);
    }

    try std.testing.expect(nonzero);
    try std.testing.expect(chunks > 1);

    const loop = (try runtime.play(
        .{ .basename = "DOOR3", .source = 7, .mode = .loop, .flags = .{ .loop = true } },
        null,
        2,
    )).?;

    try device.sync(runtime);

    for (0..100) |_| Device.callback(device, @ptrCast(&output), @sizeOf(@TypeOf(output)));

    try device.sync(runtime);
    try std.testing.expect(runtime.engine.find(loop) != null);
    _ = try runtime.play(.{ .basename = "DOOR3", .source = 7, .mode = .stop }, null, 3);

    try device.sync(runtime);
    Device.callback(device, @ptrCast(&output), @sizeOf(@TypeOf(output)));

    for (output) |sample| try std.testing.expectEqual(@as(f32, 0), sample);

    const geometry = try fixtures.archive("inputs/OUTLAWS_CD1/OUTLAWS/OLGEO.LAB");
    var level = try @import(
        "../assets/level.zig",
    ).Level.parse(a, try geometry.find("HIDEOUT.LVB", 0));

    defer level.deinit();

    var level_memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer level_memory.deinit();

    try runtime.beginLevel(level_memory.allocator(), &level, geometry, 100);
    try std.testing.expectEqual(@as(?u32, 200982), runtime.music_deadline);
    try device.sync(runtime);

    const music_deadline = runtime.music_deadline.?;
    const track = runtime.music_track.?;

    // The track reaches the device sample for sample, read a piece at a time.
    try std.testing.expectEqual(@as(c_int, 44100), device.frequency);

    var expected: [output.len * 2]u8 = undefined;
    var offset: u64 = 0;
    var heard = false;

    while (!heard) {
        if (offset >= track.len) return error.SilentMusicTrack;

        Device.callback(device, @ptrCast(&output), @sizeOf(@TypeOf(output)));
        const count = try track.read(offset, &expected);

        for (0..count / 4) |frame| {
            const left = std.mem.readInt(i16, expected[frame * 4 ..][0..2], .little);
            const want = (@as(f32, @floatFromInt(left)) / 32768) * (0x3838 / @as(f32, 65535));

            try std.testing.expectApproxEqAbs(want, output[frame * 2], 0.000001);
            heard = heard or left != 0;
        }

        offset += count;
        try device.sync(runtime);
    }

    const music_cursor = device.music.consumed;
    const effect = (try runtime.play(
        .{ .basename = "DOOR3", .source = 8, .mode = .loop, .flags = .{ .loop = true } },
        null,
        4,
    )).?;

    runtime.pauseMusic(music_deadline -% 5000);
    try device.sync(runtime);

    const voice_slot: usize = for (device.voices, 0..) |voice, index| {
        if (voice.id == effect) break index;
    } else return error.MissingTestVoice;

    const effect_cursor = device.voices[voice_slot].sound.position;

    Device.callback(device, @ptrCast(&output), @sizeOf(@TypeOf(output)));

    try std.testing.expectEqual(music_cursor, device.music.consumed);
    try std.testing.expect(device.voices[voice_slot].sound.position != effect_cursor);

    try runtime.advanceMusic(music_deadline +% 10000);
    try std.testing.expectEqual(@as(u64, 1), runtime.music_generation);
    runtime.resumeMusic(music_deadline +% 10000);
    const resumed_deadline = music_deadline +% 16000;
    try std.testing.expectEqual(@as(?u32, resumed_deadline), runtime.music_deadline);

    try device.sync(runtime);
    Device.callback(device, @ptrCast(&output), @sizeOf(@TypeOf(output)));

    try std.testing.expect(device.music.consumed > music_cursor);
    try runtime.advanceMusic(resumed_deadline);
    try std.testing.expectEqual(@as(u64, 1), runtime.music_generation);
    try runtime.advanceMusic(resumed_deadline +% 1);

    try std.testing.expectEqual(@as(u64, 2), runtime.music_generation);
    try std.testing.expectEqual(@as(usize, 1), runtime.player.?.cue);

    runtime.endLevel();
    try device.sync(runtime);

    try std.testing.expectEqual(@as(usize, 0), device.music.len);
    try std.testing.expect(!device.music.playing);
    try std.testing.expect(runtime.engine.find(effect) == null);
    try std.testing.expect(
        runtime.visibility == null and runtime.script == null and runtime.player == null,
    );

    var next_level_memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer next_level_memory.deinit();

    try runtime.beginLevel(next_level_memory.allocator(), &level, geometry, 100);
    try std.testing.expectEqual(@as(?u32, 200982), runtime.music_deadline);
}
