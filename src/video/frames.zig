//! Reading a movie file and drawing its frames into the screen, without a
//! window: what playback and headless runs share.

const std = @import("std");

const GameFiles = @import("../platform/GameFiles.zig");
const san = @import("san.zig");
const presentation = @import("smush_present.zig");
const Workspace = @import("workspace.zig").Workspace;
const Scratch = @import("../memory/Scratch.zig");

/// The movie file, read a chunk at a time as the movie asks for it.
pub const MovieFile = struct {
    file: GameFiles.File,
    /// The raw sectors of a read from a disc image pass through here.
    sectors: [8 * GameFiles.min_read_buffer]u8 = undefined,

    pub fn open(files: *const GameFiles, path: []const u8) !MovieFile {
        return .{ .file = try files.open(path) };
    }

    pub fn close(self: *const MovieFile) void {
        self.file.close();
    }

    /// Reads through `self`, which must stay where it is while the movie plays.
    pub fn input(self: *MovieFile) !san.Input {
        return .{
            .reader = .{ .context = self, .len = try self.file.length(), .read = read },
        };
    }

    fn read(context: *anyopaque, offset: u64, buffer: []u8) anyerror!void {
        const self: *MovieFile = @ptrCast(@alignCast(context));
        if (try self.file.read(offset, buffer, &self.sectors) != buffer.len) return error.TruncatedSan;
    }
};

pub fn copy(frame: san.Frame, pixels: []u8) !void {
    try presentation.blit(.{
        .pixels = frame.pixels,
        .width = frame.width,
        .height = frame.height,
        .x = frame.x,
        .y = frame.y,
    }, .{
        .pixels = pixels,
        .stride = 640,
        .height = 480,
        .clip = .{ .width = 640, .height = 480 },
    }, .{ .fit = true });
}

/// Draws the first `count` frames of the movie at `path` into `pixels`,
/// with its storage borrowed from the scratch step.
pub fn renderFrames(
    scratch: *Scratch,
    files: *const GameFiles,
    path: []const u8,
    count: usize,
    pixels: []u8,
) ![256]u32 {
    const work = scratch.borrow();
    defer work.end();
    const workspace = try Workspace.create(work.memory());
    var file = try MovieFile.open(files, path);
    defer file.close();
    var movie = try san.Movie.init(workspace, try file.input());

    @memset(pixels, 0);
    var palette: [256]u32 = @splat(0);

    for (0..count) |_| {
        const frame = (try movie.next()) orelse return error.MovieFrameOutOfRange;
        if (frame.palette_change == 2) @memset(pixels, 0);
        palette = presentation.screenPalette(frame.palette);
        try copy(frame, pixels);
    }

    return palette;
}
