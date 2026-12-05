//! Where the game's own files come from: a folder, or the original disc
//! images the installer recorded, read in place.
//!
//! Paths look the same either way. Under `image_root` the first folder names
//! the disc and the rest is the path inside its image:
//! `disc-image:/OUTLAWS_CD2/OUTLAWS/OUTLAWS.LAB` is disc 2's system archive,
//! and `disc-image:/OUTLAWS_CD1/AUDIO/TRACK02.WAV` is disc 1's second CD
//! track. So paths built from them with `..`, as the disc and music paths
//! are, lead to the right place. Every other path is a file in a folder.
//!
//! Whoever opens the images closes them; copies of a `GameFiles`, such as
//! the resource store's, share its open images and must not outlive it.

const std = @import("std");

const installer = @import("asset_installer");

const title = @import("../game/title.zig");

const image = installer.image;
const GameFiles = @This();

pub const image_root = "disc-image:";

/// Room for the raw sectors one image read goes through; a bigger buffer
/// reads more at once.
pub const min_read_buffer = image.raw_sector_size;

const max_discs = title.current.discs.len;
const max_parts = 16;

io: std.Io,
/// The open images, by disc; none when the game runs from a folder.
discs: [max_discs]?image.Image = @splat(null),
/// The demo has one archive that holds what the full game keeps in several:
/// every archive name opens the system archive next to it.
one_archive: bool = false,

pub fn init(io: std.Io) GameFiles {
    return .{ .io = io };
}

/// Opens the installed discs' images for the run. The installer checked
/// them when they were added and again at startup.
pub fn openImages(self: *GameFiles, discs: []const installer.Disc) !void {
    std.debug.assert(discs.len == max_discs);
    std.debug.assert(!self.hasImages());

    errdefer self.close();

    for (discs, &self.discs) |disc, *slot| {
        var sector: [image.raw_sector_size]u8 = undefined;
        const source = try image.FileSource.open(self.io, std.Io.Dir.cwd(), disc.image);
        errdefer source.close();

        slot.* = try image.Image.open(.{ .file = source }, disc.tracks, &sector);
    }
}

pub fn close(self: *GameFiles) void {
    for (&self.discs) |*slot| {
        if (slot.*) |disc| disc.source.file.close();

        slot.* = null;
    }
}

pub fn hasImages(self: *const GameFiles) bool {
    for (self.discs) |disc| if (disc != null) return true;

    return false;
}

/// The first disc's system archive inside the images.
pub fn imageDataPath(buffer: []u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{s}/{s}/{s}/{s}", .{
        image_root,
        title.current.discs[0],
        title.current.disc_data_directory,
        title.current.system_archive,
    }) catch error.NameTooLong;
}

pub fn isImagePath(path: []const u8) bool {
    return std.mem.startsWith(u8, path, image_root ++ "/");
}

pub fn open(self: *const GameFiles, path: []const u8) !File {
    if (!isImagePath(path)) {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const folder_path = if (self.one_archive) try systemArchiveFor(&buffer, path) else path;

        return .{
            .files = self,
            .place = .{ .folder = try std.Io.Dir.cwd().openFile(self.io, folder_path, .{}) },
        };
    }

    var parts: [max_parts][]const u8 = undefined;
    const found = try self.findDisc(path, &parts);
    const disc = &self.discs[found.number].?;
    const inside = parts[1..found.count];

    if (inside.len == 2 and std.ascii.eqlIgnoreCase(inside[0], "AUDIO")) {
        if (trackNumber(inside[1])) |number| {
            // A plain image, or one added without its track list, has no music.
            if (disc.audio.len == 0) return error.DiscImageHasNoMusic;

            const track = disc.audio.find(number) orelse return error.MissingMusicTrack;
            return .{
                .files = self,
                .place = .{ .track = .{ .disc = found.number, .track = track } },
            };
        }
    }

    var joined: [std.fs.max_path_bytes]u8 = undefined;
    var sector: [image.raw_sector_size]u8 = undefined;
    const extent = try disc.find(try joinParts(&joined, inside), &sector);

    return .{ .files = self, .place = .{ .file = .{ .disc = found.number, .extent = extent } } };
}

/// The whole file at `path`, refused when longer than `limit`; the caller
/// frees it.
pub fn readAlloc(
    self: *const GameFiles,
    a: std.mem.Allocator,
    path: []const u8,
    limit: usize,
) ![]u8 {
    var file = try self.open(path);
    defer file.close();
    const len = try file.length();
    if (len > limit) return error.FileTooBig;

    const bytes = try a.alloc(u8, @intCast(len));
    errdefer a.free(bytes);
    var sectors: [2 * image.raw_sector_size]u8 = undefined;
    if (try file.read(0, bytes, &sectors) != bytes.len) return error.TruncatedFile;

    return bytes;
}

/// The files and folders in the folder at `path`.
pub fn openFolder(self: *const GameFiles, path: []const u8) !Folder {
    if (!isImagePath(path)) {
        const dir = try std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true });
        return .{
            .io = self.io,
            .place = .{ .folder = .{ .dir = dir, .iterator = dir.iterate() } },
        };
    }

    var parts: [max_parts][]const u8 = undefined;
    const found = try self.findDisc(path, &parts);
    var joined: [std.fs.max_path_bytes]u8 = undefined;
    var sector: [image.raw_sector_size]u8 = undefined;
    const inside = try joinParts(&joined, parts[1..found.count]);
    const listing = try self.discs[found.number].?.folder(inside, &sector);

    return .{ .io = self.io, .place = .{ .image = listing } };
}

/// `path` with the system archive in place of any other archive of the title.
fn systemArchiveFor(buffer: []u8, path: []const u8) ![]const u8 {
    const name = std.fs.path.basename(path);
    const archives = title.current.level_archives;
    const level = [_][]const u8{ archives.geometry, archives.textures, archives.objects, archives.weapons };
    var other = false;

    for (level) |archive| other = other or std.ascii.eqlIgnoreCase(name, archive);
    for (title.current.sound_archives) |archive| other = other or std.ascii.eqlIgnoreCase(name, archive);

    if (!other) return path;

    const directory = std.fs.path.dirname(path) orelse ".";

    return std.fmt.bufPrint(buffer, "{s}/{s}", .{ directory, title.current.system_archive }) catch
        error.NameTooLong;
}

/// Which open disc an image path names, with the path's parts in `parts`.
fn findDisc(
    self: *const GameFiles,
    path: []const u8,
    parts: *[max_parts][]const u8,
) !struct { number: usize, count: usize } {
    std.debug.assert(isImagePath(path));

    const count = try splitParts(path[image_root.len + 1 ..], parts);
    if (count < 2) return error.MissingImageFile;

    for (title.current.discs, 0..) |name, number| {
        if (!std.ascii.eqlIgnoreCase(parts[0], name)) continue;
        if (self.discs[number] == null) return error.DiscImageNotOpen;

        std.debug.assert(number < max_discs and count <= parts.len);
        return .{ .number = number, .count = count };
    }

    return error.UnknownDisc;
}

/// The parts of `path` with `.` dropped and `..` taking away the part
/// before it.
fn splitParts(path: []const u8, parts: *[max_parts][]const u8) !usize {
    var count: usize = 0;
    var words = std.mem.tokenizeScalar(u8, path, '/');

    while (words.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;

        if (std.mem.eql(u8, part, "..")) {
            if (count == 0) return error.PathLeavesDiscImages;

            count -= 1;
            continue;
        }

        if (count == parts.len) return error.NameTooLong;

        parts[count] = part;
        count += 1;
    }

    std.debug.assert(count <= parts.len);
    return count;
}

fn joinParts(buffer: []u8, parts: []const []const u8) ![]const u8 {
    std.debug.assert(parts.len > 0);

    var writer = std.Io.Writer.fixed(buffer);

    for (parts, 0..) |part, i| {
        if (i != 0) writer.writeByte('/') catch return error.NameTooLong;
        writer.writeAll(part) catch return error.NameTooLong;
    }

    return writer.buffered();
}

/// The number in `TRACKnn.WAV`, or null for any other name.
fn trackNumber(name: []const u8) ?u8 {
    if (name.len != 11 or !std.ascii.startsWithIgnoreCase(name, "TRACK")) return null;
    if (!std.ascii.eqlIgnoreCase(name[7..], ".WAV")) return null;

    return std.fmt.parseInt(u8, name[5..7], 10) catch null;
}

/// One open game file, read by position.
pub const File = struct {
    files: *const GameFiles,
    place: Place,

    pub const Place = union(enum) {
        folder: std.Io.File,
        file: struct { disc: usize, extent: image.Extent },
        /// A CD track: raw 44.1 kHz stereo 16-bit samples with no header.
        track: struct { disc: usize, track: image.Track },
    };

    pub fn close(self: File) void {
        if (self.place == .folder) self.place.folder.close(self.files.io);
    }

    pub fn length(self: File) !u64 {
        return switch (self.place) {
            .folder => |file| file.length(self.files.io),
            .file => |inside| inside.extent.size,
            .track => |cd| @as(u64, cd.track.sectors) * image.raw_sector_size,
        };
    }

    pub fn isRawAudio(self: File) bool {
        return self.place == .track;
    }

    /// Reads from `offset` until `dest` is full or the file ends, and
    /// returns how much it read. The raw sectors of a file inside an image
    /// go through `sectors`, which then holds at least `min_read_buffer`
    /// bytes; other reads leave it alone. Reads from different threads may
    /// share a file as long as they pass different buffers.
    pub fn read(self: File, offset: u64, dest: []u8, sectors: []u8) !usize {
        std.debug.assert(self.place != .file or sectors.len >= min_read_buffer);

        switch (self.place) {
            .folder => |file| return file.readPositionalAll(self.files.io, dest, offset),
            .file => |inside| {
                const count = readable(inside.extent.size, offset, dest.len);
                if (count > 0) try self.files.discs[inside.disc].?.read(inside.extent, offset, dest[0..count], sectors);

                return count;
            },
            .track => |cd| {
                const count = readable(@as(u64, cd.track.sectors) * image.raw_sector_size, offset, dest.len);
                if (count > 0) try self.files.discs[cd.disc].?.readAudio(cd.track, offset, dest[0..count]);

                return count;
            },
        }
    }

    /// How much of `wanted` bytes from `offset` lies inside `len` bytes.
    fn readable(len: u64, offset: u64, wanted: usize) usize {
        if (offset >= len) return 0;

        const count: usize = @intCast(@min(wanted, len - offset));
        std.debug.assert(count <= wanted and offset + count <= len);

        return count;
    }
};

/// The items of one folder, one at a time.
pub const Folder = struct {
    io: std.Io,
    place: union(enum) {
        folder: struct { dir: std.Io.Dir, iterator: std.Io.Dir.Iterator },
        image: image.Listing,
    },

    pub const Item = struct { name: []const u8, is_file: bool };
    pub const max_name_len = image.Listing.max_name_len;

    pub fn close(self: *Folder) void {
        if (self.place == .folder) self.place.folder.dir.close(self.io);
    }

    /// The next item. Its name lives in `name` or in the folder, until the
    /// next call.
    pub fn next(self: *Folder, name: *[max_name_len]u8) !?Item {
        switch (self.place) {
            .folder => |*folder| {
                const entry = (try folder.iterator.next(self.io)) orelse return null;

                return .{ .name = entry.name, .is_file = entry.kind == .file };
            },
            .image => |*listing| {
                var sector: [image.raw_sector_size]u8 = undefined;
                const item = (try listing.next(&sector, name)) orelse return null;

                return .{ .name = item.name, .is_file = !item.directory };
            },
        }
    }
};

test "image paths follow .. and name the disc and its music" {
    var parts: [max_parts][]const u8 = undefined;
    const count = try splitParts(
        "OUTLAWS_CD1/OUTLAWS/../../OUTLAWS_CD2/./AUDIO/TRACK02.WAV",
        &parts,
    );

    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqualStrings("OUTLAWS_CD2", parts[0]);
    try std.testing.expectEqualStrings("TRACK02.WAV", parts[2]);
    try std.testing.expectError(
        error.PathLeavesDiscImages,
        splitParts("OUTLAWS_CD1/../..", &parts),
    );

    try std.testing.expectEqual(@as(?u8, 2), trackNumber("track02.wav"));
    try std.testing.expectEqual(@as(?u8, null), trackNumber("TRACK2.WAV"));
    try std.testing.expectEqual(@as(?u8, null), trackNumber("TRACKxx.WAV"));

    var buffer: [64]u8 = undefined;
    const data = try imageDataPath(&buffer);

    try std.testing.expectEqualStrings("disc-image:/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB", data);
    try std.testing.expect(isImagePath(data));

    // The second disc is found the way a folder install finds it.
    const second = try title.current.discPath(std.testing.allocator, data, 2);
    defer std.testing.allocator.free(second);

    try std.testing.expectEqualStrings("disc-image:/OUTLAWS_CD2/OUTLAWS/OUTLAWS.LAB", second);
}

test "the demo's one archive stands for every archive" {
    var buffer: [64]u8 = undefined;

    try std.testing.expectEqualStrings("demo/OUTLAWS.LAB", try systemArchiveFor(&buffer, "demo/OLGEO.LAB"));
    try std.testing.expectEqualStrings("demo/OUTLAWS.LAB", try systemArchiveFor(&buffer, "demo/oltaunt.lab"));
    try std.testing.expectEqualStrings("demo/START.SAN", try systemArchiveFor(&buffer, "demo/START.SAN"));
}

test "a folder path opens a plain file and an image path needs an open image" {
    const files = GameFiles.init(std.testing.io);

    try std.testing.expectError(
        error.DiscImageNotOpen,
        files.open("disc-image:/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB"),
    );

    try std.testing.expectError(error.UnknownDisc, files.open("disc-image:/OUTLAWS_CD3/X"));

    var file = try files.open("build.zig");
    defer file.close();
    var sectors: [min_read_buffer]u8 = undefined;
    var head: [16]u8 = undefined;

    try std.testing.expectEqual(head.len, try file.read(0, &head, &sectors));
    try std.testing.expect(!file.isRawAudio());
}

test "the game's archives, music, drivers and maps come out of the disc images" {
    const a = std.testing.allocator;
    var files = GameFiles.init(std.testing.io);
    defer files.close();

    try @import("../testing/fixtures.zig").openDiscImages(&files, false);

    var buffer: [64]u8 = undefined;
    const data_path = try imageDataPath(&buffer);
    const lab = try files.readAlloc(a, data_path, 64 * 1024 * 1024);
    defer a.free(lab);

    try std.testing.expectEqualStrings("LABN", lab[0..4]);

    // Disc 2's archive, by the path the game builds for it.
    const second = try title.current.discPath(a, data_path, 2);
    defer a.free(second);
    var second_file = try files.open(second);
    second_file.close();

    // Disc 1's CD music is raw samples; disc 2 came without its track list.
    const MusicTrack = @import("../audio/runtime.zig").MusicTrack;
    const track = try MusicTrack.open(&files, "disc-image:/OUTLAWS_CD1/OUTLAWS/../AUDIO/TRACK02.WAV");
    defer track.close();

    try std.testing.expect(track.file.isRawAudio() and track.sectors() > 0);
    try std.testing.expectError(
        error.DiscImageHasNoMusic,
        MusicTrack.open(&files, "disc-image:/OUTLAWS_CD2/OUTLAWS/../AUDIO/TRACK02.WAV"),
    );

    const drivers = @import("drivers.zig");
    const list = try drivers.names(a, &files, "disc-image:/OUTLAWS_CD1/OUTLAWS", "LEC INPUT DRIVER");
    defer drivers.free(a, list);

    try std.testing.expectEqual(@as(usize, 3), list.len);

    var folder = try files.openFolder("disc-image:/OUTLAWS_CD1/OUTLAWS");
    defer folder.close();
    var name: [Folder.max_name_len]u8 = undefined;
    var maps: usize = 0;

    while (try folder.next(&name)) |item| {
        if (item.is_file and std.ascii.endsWithIgnoreCase(item.name, ".RCM")) maps += 1;
    }

    try std.testing.expectEqual(@as(usize, 6), maps);
}

test "a movie plays out of the disc image" {
    var files = GameFiles.init(std.testing.io);
    defer files.close();

    try @import("../testing/fixtures.zig").openDiscImages(&files, false);

    var pixels: [640 * 480]u8 = undefined;
    const palette = try @import("../video/frames.zig").renderFrames(
        @import("../render/test_memory.zig").scratch(),
        &files,
        "disc-image:/OUTLAWS_CD1/OUTLAWS/IN_SHB.SAN",
        30,
        &pixels,
    );

    try std.testing.expect(std.mem.indexOfNone(u32, &palette, &.{0}) != null);
}

test "an archive read from the image matches the unpacked one" {
    const a = std.testing.allocator;
    var files = GameFiles.init(std.testing.io);
    defer files.close();

    try @import("../testing/fixtures.zig").openDiscImages(&files, false);

    const unpacked = std.Io.Dir.cwd().readFileAlloc(std.testing.io, "inputs/OUTLAWS_CD2/OUTLAWS/OLGEO.LAB", a, .limited(64 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };

    defer a.free(unpacked);
    const from_image = try files.readAlloc(a, "disc-image:/OUTLAWS_CD2/OUTLAWS/OLGEO.LAB", 64 * 1024 * 1024);
    defer a.free(from_image);

    try std.testing.expectEqualSlices(u8, unpacked, from_image);
}
