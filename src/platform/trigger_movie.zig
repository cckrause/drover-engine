//! A movie played from inside a script trigger, rather than by the story.
//!
//! The caller stays inside its trigger callback and the story does not
//! advance. Effects are stopped while the separate music stream keeps
//! playing. The call returns before any clock is read again, and the session
//! adds the elapsed interval itself - do not sample it twice.

const std = @import("std");

const audio_runtime = @import("../audio/runtime.zig");
const audio_platform = @import("audio.zig");
const mission = @import("mission.zig");
const movie = @import("movie.zig");
const sdl = @import("sdl.zig");
const GameFiles = @import("GameFiles.zig");
const Scratch = @import("../memory/Scratch.zig");

pub const Host = struct {
    /// The movie plays in the scratch step, on the other end from the level.
    scratch: *Scratch,
    files: *const GameFiles,
    initial_data_path: []const u8,
    disc: u8,
    window: sdl.Window,
    pixels: []u8,
    palette: *[256]u32,
    input: *sdl.PlayerInput,
    audio: *audio_runtime.Runtime,
    device: *audio_platform.Device,
    frames: *usize,
    limit: ?usize,

    pub fn play(context: *anyopaque, name: []const u8, flags: u32) anyerror!u32 {
        const self: *Host = @ptrCast(@alignCast(context));
        if (flags != 1) return error.UnsupportedTriggeredMovieFlags;

        const started = sdl.c.SDL_GetTicks();

        self.input.suspendMenu();
        self.audio.stopAll();
        try self.device.sync(self.audio);

        const work = self.scratch.borrow();
        defer work.end();
        const memory = work.memory();
        const path = try mission.moviePath(
            memory,
            self.initial_data_path,
            .{ .kind = .movie, .disc = self.disc, .name = name },
        );

        const result = try movie.playWithInput(
            self.scratch,
            self.files,
            path,
            self.window,
            self.pixels,
            self.palette,
            self.frames,
            self.limit,
            self.input,
            self.device,
        );

        switch (result) {
            .quit => return error.QuitFromMovie,
            .frame_limit => return error.MovieFrameLimit,
            .completed, .cancelled => {},
        }

        const elapsed = sdl.c.SDL_GetTicks() -% started;
        self.input.last_sample +%= elapsed;
        try self.input.resumeMenu();

        return elapsed;
    }
};
