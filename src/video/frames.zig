//! Reading a movie file and drawing its frames into the screen, without a
//! window: what playback and headless runs share.

const std = @import("std");

const san = @import("san.zig");
const presentation = @import("smush_present.zig");
const Workspace = @import("workspace.zig").Workspace;
const Scratch = @import("../memory/Scratch.zig");

/// The movie file, read a chunk at a time as the movie asks for it.
pub const MovieFile = struct {
    file: std.Io.File,
    io: std.Io,

    pub fn open(io: std.Io, path: []const u8) !MovieFile {
        return .{ .file = try std.Io.Dir.cwd().openFile(io, path, .{}), .io = io };
    }

    pub fn close(self: MovieFile) void {
        self.file.close(self.io);
    }

    pub fn input(self: *MovieFile) !san.Input {
        return .{
            .reader = .{ .context = self, .len = try self.file.length(self.io), .read = read },
        };
    }

    fn read(context: *anyopaque, offset: u64, buffer: []u8) anyerror!void {
        const self: *MovieFile = @ptrCast(@alignCast(context));
        if (try self.file.readPositionalAll(self.io, buffer, offset) != buffer.len) return error.TruncatedSan;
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
    io: std.Io,
    path: []const u8,
    count: usize,
    pixels: []u8,
) ![256]u32 {
    const work = scratch.borrow();
    defer work.end();
    const workspace = try Workspace.create(work.memory());
    var file = try MovieFile.open(io, path);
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
