//! Movie storage, made once at startup and lent to each movie: one frame of
//! the file, the decoder's images, one frame's sound and the sound on its
//! way to the output device. A movie's length doesn't change any of it.

const std = @import("std");

const limits = @import("../memory/limits.zig");
const audio = @import("audio.zig");
const audio_stream = @import("audio_stream.zig");
const codec = @import("smush_codec.zig");

pub const width = 640;
pub const height = 480;

pub const Workspace = struct {
    /// The largest frame in a shipped movie is 402,006 bytes (SAE_HIB.SAN).
    input: [limits.current.movie_input_bytes]u8,
    images: [codec.Decoder.storageBytes(width, height)]u8,
    pcm: [audio.ring_bytes]u8,
    sound: audio_stream.Stream,

    pub fn create(allocator: std.mem.Allocator) !*Workspace {
        return allocator.create(Workspace);
    }

    pub fn destroy(self: *Workspace, allocator: std.mem.Allocator) void {
        allocator.destroy(self);
    }
};
