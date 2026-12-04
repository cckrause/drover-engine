//! Reads files and CD audio tracks straight out of a disc image, without
//! unpacking it. Works on plain `.iso` images, raw `.bin`/`.mdf` images and
//! the track lists in `.mds` and `.cue` files. Needs no memory of its own:
//! every read takes its sector buffer from the caller.
const std = @import("std");

pub const sector_size = 2048;
pub const raw_sector_size = 2352;
pub const max_tracks = 99;
/// Largest `.mds` and `.cue` file accepted.
pub const max_mds_size = 1024 * 1024;
pub const max_cue_size = 64 * 1024;

const max_path_parts = 16;
const max_directory_size = 8 * 1024 * 1024;
const raw_sync = [12]u8{ 0, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 0 };
const volume_magic = "\x01CD001\x01";

/// A track's place in the image file. Audio tracks are raw 44.1 kHz stereo
/// 16-bit samples, 2352 bytes a sector.
pub const Track = struct { number: u8, offset: u64, sectors: u32 };

pub const Tracks = struct {
    list: [max_tracks]Track = undefined,
    len: u8 = 0,

    pub fn items(self: *const Tracks) []const Track {
        return self.list[0..self.len];
    }

    pub fn find(self: *const Tracks, number: u8) ?Track {
        for (self.items()) |track| if (track.number == number) return track;

        return null;
    }

    fn add(self: *Tracks, track: Track) !void {
        if (self.len == max_tracks) return error.TooManyTracks;

        self.list[self.len] = track;
        self.len += 1;
    }
};

/// A file inside the image: its first sector and its size in bytes.
pub const Extent = struct { sector: u32, size: u32 };

/// An image file read by position.
pub const FileSource = struct {
    io: std.Io,
    file: std.Io.File,
    len: u64,

    pub fn open(io: std.Io, dir: std.Io.Dir, path: []const u8) !FileSource {
        const file = try dir.openFile(io, path, .{});
        errdefer file.close(io);

        return .{ .io = io, .file = file, .len = try file.length(io) };
    }

    pub fn close(self: *const FileSource) void {
        self.file.close(self.io);
    }

    pub fn size(self: *const FileSource) u64 {
        return self.len;
    }

    pub fn readAt(self: *const FileSource, offset: u64, dest: []u8) !void {
        if (try self.file.readPositionalAll(self.io, dest, offset) != dest.len) return error.TruncatedImage;
    }
};

/// An image already in memory; used by tests.
pub const MemorySource = struct {
    bytes: []const u8,

    pub fn size(self: *const MemorySource) u64 {
        return self.bytes.len;
    }

    pub fn readAt(self: *const MemorySource, offset: u64, dest: []u8) !void {
        if (offset > self.bytes.len or dest.len > self.bytes.len - offset) return error.TruncatedImage;

        @memcpy(dest, self.bytes[@intCast(offset)..][0..dest.len]);
    }
};

pub const Image = Reader(FileSource);

/// `Source` needs `size()` and `readAt(offset, dest)`, which fills all of `dest`.
pub fn Reader(comptime Source: type) type {
    return struct {
        source: Source,
        raw: bool,
        data: Track,
        volume_sectors: u32,
        root: Extent,
        label_bytes: [32]u8,
        label_len: u8,
        audio: Tracks,

        const Self = @This();

        /// `tracks` comes from `parseMds` or `parseCue`; without it, the
        /// image is read as one data track and has no music. `scratch` must
        /// hold at least one raw sector and is only used during the call.
        pub fn open(source: Source, tracks: ?Tracks, scratch: []u8) !Self {
            std.debug.assert(scratch.len >= raw_sector_size);

            var self: Self = undefined;

            self.source = source;
            self.audio = .{};

            if (tracks) |list| {
                const first = list.items()[0];
                std.debug.assert(first.number == 1 and first.offset == 0);

                self.raw = true;
                self.data = first;

                for (list.items()[1..]) |track| try self.audio.add(track);
            } else {
                self.raw = !try isCooked(&source, scratch);
                const stride: u64 = if (self.raw) raw_sector_size else sector_size;
                self.data = .{
                    .number = 1,
                    .offset = 0,
                    .sectors = @intCast(@min(source.size() / stride, std.math.maxInt(u32))),
                };
            }

            self.volume_sectors = self.data.sectors;
            try self.readVolume(scratch);

            return self;
        }

        pub fn label(self: *const Self) []const u8 {
            return self.label_bytes[0..self.label_len];
        }

        fn readVolume(self: *Self, scratch: []u8) !void {
            if (self.data.sectors < 17) return error.TruncatedImage;

            const pvd = try self.sector(16, scratch);
            if (!std.mem.eql(u8, pvd[0..7], volume_magic)) return error.NotIso9660;
            if (read16(pvd, 128) != sector_size or read16(pvd, 120) != 1 or read16(pvd, 124) != 1) return error.UnsupportedIsoVolume;

            const sectors = read32(pvd, 80);
            if (sectors < 17 or sectors > self.data.sectors or pvd[156] < 34 or pvd[181] & 2 == 0) return error.TruncatedImage;

            self.volume_sectors = sectors;
            const name = std.mem.trimEnd(u8, pvd[40..72], " ");
            @memcpy(self.label_bytes[0..name.len], name);

            self.label_len = @intCast(name.len);
            self.root = .{ .sector = read32(pvd, 158), .size = read32(pvd, 166) };

            try self.checkExtent(self.root);
            if (self.root.size > max_directory_size) return error.UnsupportedIsoRecord;
        }

        fn checkExtent(self: *const Self, extent: Extent) !void {
            const count = (@as(u64, extent.size) + sector_size - 1) / sector_size;
            if (extent.sector >= self.volume_sectors or count > self.volume_sectors - extent.sector) return error.IsoExtentOutsideVolume;
        }

        /// The 2048 data bytes of one volume sector, inside `scratch`.
        fn sector(self: *const Self, index: u32, scratch: []u8) ![]const u8 {
            std.debug.assert(index < self.data.sectors);

            if (!self.raw) {
                try self.source.readAt(
                    self.data.offset + @as(u64, index) * sector_size,
                    scratch[0..sector_size],
                );

                return scratch[0..sector_size];
            }

            const raw = scratch[0..raw_sector_size];

            try self.source.readAt(self.data.offset + @as(u64, index) * raw_sector_size, raw);
            try checkRawHeader(raw);

            return raw[16..][0..sector_size];
        }

        /// Finds a file by its path inside the image, such as
        /// `OUTLAWS/OUTLAWS.LAB`. Upper and lower case are the same.
        pub fn find(self: *const Self, path: []const u8, scratch: []u8) !Extent {
            std.debug.assert(scratch.len >= raw_sector_size);

            var parts = std.mem.splitScalar(u8, path, '/');
            var current = self.root;
            var depth: usize = 0;

            while (parts.next()) |part| : (depth += 1) {
                if (part.len == 0 or depth == max_path_parts) return error.MissingImageFile;

                const entry = try self.lookup(current, part, scratch);
                const last = parts.peek() == null;
                if (entry.directory == last) return if (last) error.NotAFile else error.MissingImageFile;

                current = entry.extent;
            }

            return current;
        }

        const Entry = struct { extent: Extent, directory: bool };

        fn lookup(self: *const Self, directory: Extent, name: []const u8, scratch: []u8) !Entry {
            const count = (directory.size + sector_size - 1) / sector_size;

            for (0..count) |i| {
                const data = try self.sector(directory.sector + @as(u32, @intCast(i)), scratch);
                const length = @min(sector_size, directory.size - i * sector_size);
                if (try findInSector(data[0..length], name)) |entry| {
                    try self.checkExtent(entry.extent);
                    if (entry.directory and entry.extent.size > max_directory_size) return error.UnsupportedIsoRecord;

                    return entry;
                }
            }

            return error.MissingImageFile;
        }

        fn findInSector(data: []const u8, name: []const u8) !?Entry {
            var at: usize = 0;

            while (at < data.len) {
                const n: usize = data[at];

                if (n == 0) break;

                if (n < 34 or n > data.len - at) return error.TruncatedIsoRecord;

                const r = data[at..][0..n];
                at += n;

                const name_len: usize = r[32];
                if (name_len == 0 or 33 + name_len > n or r[1] != 0 or r[26] != 0 or r[27] != 0 or r[25] & 0x80 != 0 or read16(r, 28) != 1) return error.UnsupportedIsoRecord;

                if (name_len == 1 and (r[33] == 0 or r[33] == 1)) continue;

                if (std.ascii.eqlIgnoreCase(recordName(r[33..][0..name_len]), name)) return .{
                    .extent = .{ .sector = read32(r, 2), .size = read32(r, 10) },
                    .directory = r[25] & 2 != 0,
                };
            }

            return null;
        }

        /// Reads `dest.len` bytes of a file, starting `offset` bytes in.
        /// A larger `scratch` reads more raw sectors at once.
        pub fn read(
            self: *const Self,
            extent: Extent,
            offset: u64,
            dest: []u8,
            scratch: []u8,
        ) !void {
            std.debug.assert(scratch.len >= raw_sector_size);

            if (offset > extent.size or dest.len > extent.size - offset) return error.ReadOutsideImageFile;

            try self.checkExtent(extent);

            const start = @as(u64, extent.sector) * sector_size + offset;
            if (!self.raw) return self.source.readAt(self.data.offset + start, dest);

            const batch = scratch.len / raw_sector_size;
            var done: usize = 0;

            while (done < dest.len) {
                const at = start + done;
                const first: u32 = @intCast(at / sector_size);
                const skip: usize = @intCast(at % sector_size);
                const wanted = (skip + dest.len - done + sector_size - 1) / sector_size;
                const count = @min(batch, wanted);
                const raw = scratch[0 .. count * raw_sector_size];

                try self.source.readAt(self.data.offset + @as(u64, first) * raw_sector_size, raw);

                for (0..count) |i| {
                    const one = raw[i * raw_sector_size ..][0..raw_sector_size];
                    try checkRawHeader(one);

                    const from = if (i == 0) skip else 0;
                    const n = @min(sector_size - from, dest.len - done);

                    @memcpy(dest[done..][0..n], one[16 + from ..][0..n]);
                    done += n;
                }
            }
        }

        /// Reads raw samples of an audio track, starting `offset` bytes in.
        pub fn readAudio(self: *const Self, track: Track, offset: u64, dest: []u8) !void {
            const size = @as(u64, track.sectors) * raw_sector_size;
            if (offset > size or dest.len > size - offset) return error.ReadOutsideAudioTrack;

            try self.source.readAt(track.offset + offset, dest);
        }
    };
}

fn isCooked(source: anytype, scratch: []u8) !bool {
    if (source.size() >= 17 * sector_size) {
        try source.readAt(16 * sector_size, scratch[0..7]);
        if (std.mem.eql(u8, scratch[0..7], volume_magic)) return true;
    }

    if (source.size() < 17 * raw_sector_size) return error.UseIso9660OrRawMode1;

    try source.readAt(16 * raw_sector_size + 16, scratch[0..7]);
    if (!std.mem.eql(u8, scratch[0..7], volume_magic)) return error.UseIso9660OrRawMode1;

    return false;
}

fn checkRawHeader(raw: []const u8) !void {
    if (!std.mem.eql(u8, raw[0..12], &raw_sync) or raw[15] != 1) return error.UnsupportedRawSector;
}

/// A directory record's name without its `;1` version or a trailing dot.
fn recordName(raw: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, raw, ';') orelse return raw;
    const name = raw[0..end];

    return if (name.len > 1 and name[name.len - 1] == '.') name[0 .. name.len - 1] else name;
}

fn read16(p: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, p[at..][0..2], .little);
}

fn read32(p: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, p[at..][0..4], .little);
}

/// The tracks of a single-session MDS 1.3 file whose data sits in one `.mdf`.
/// The first track is raw Mode 1 data; the others are audio.
pub fn parseMds(bytes: []const u8, image_size: u64) !Tracks {
    const m = Bytes{ .p = bytes };
    if (bytes.len > max_mds_size) return error.MdsTooLarge;
    if (bytes.len < 88 or !std.mem.eql(u8, bytes[0..16], "MEDIA DESCRIPTOR") or bytes[16] != 1 or bytes[17] != 3 or read16(bytes, 18) != 0 or read16(bytes, 20) != 1) return error.UnsupportedMds;

    const session = try m.u32At(80);
    const end: i64 = @as(i32, @bitCast(try m.u32At(session + 4)));
    const last = try m.u16At(session + 14);
    const blocks = try m.u8At(session + 10);
    if (try m.u16At(session + 8) != 1 or try m.u16At(session + 12) != 1 or try m.u8At(session + 11) != 3 or blocks != last + 3 or last < 2 or last > max_tracks) return error.UnsupportedMds;

    const table = try m.u32At(session + 20);
    var tracks: Tracks = .{};
    var previous_end: u64 = 0;
    var previous_lba_end: i64 = 0;
    var leadout: ?i64 = null;

    for (0..blocks) |index| {
        const at = try m.span(table + index * 80, 80);
        const point = bytes[at + 4];
        const toc_lba = (@as(i64, bytes[at + 9]) * 60 + bytes[at + 10]) * 75 + bytes[at + 11] - 150;

        if (point == 0xa2) leadout = toc_lba;

        if (point >= 0xa0) continue;

        const number: u8 = tracks.len + 1;
        const track = try mdsTrack(m, at, number, toc_lba);
        if (track.offset != previous_end) return error.InconsistentMds;

        const size = @as(u64, track.sectors) * raw_sector_size;
        if (track.offset > image_size or size > image_size - track.offset) return error.InconsistentMds;

        previous_end = track.offset + size;
        previous_lba_end = @as(i64, read32(bytes, at + 36)) + track.sectors;

        try tracks.add(track);
    }

    if (tracks.len != last or leadout != end or previous_lba_end != end or previous_end != image_size) return error.InconsistentMds;

    return tracks;
}

fn mdsTrack(m: Bytes, at: usize, number: u8, toc_lba: i64) !Track {
    const p = m.p;
    const data = number == 1;
    const extra = try m.u32At(at + 12);
    const footer = try m.u32At(at + 52);
    const sectors = try m.u32At(extra + 4);
    const name = try m.span(try m.u32At(footer), 6);
    if (p[at + 4] != number or p[at] != @as(u8, if (data) 0xaa else 0xa9) or p[at + 1] != 0 or p[at + 2] != @as(u8, if (data) 0x14 else 0x10) or p[at + 3] != 0 or read16(p, at + 16) != raw_sector_size or read32(p, at + 48) != 1 or try m.u32At(footer + 4) != 0 or !std.mem.eql(u8, p[name..][0..6], "*.mdf\x00")) return error.UnsupportedMds;
    if (sectors == 0 or p[at + 10] >= 60 or p[at + 11] >= 75 or toc_lba != read32(
        p,
        at + 36,
    )) return error.InconsistentMds;

    return .{
        .number = number,
        .offset = std.mem.readInt(u64, p[at + 40 ..][0..8], .little),
        .sectors = sectors,
    };
}

/// Bounds-checked reads from an untrusted file.
const Bytes = struct {
    p: []const u8,

    fn span(self: Bytes, at: usize, len: usize) !usize {
        if (at > self.p.len or len > self.p.len - at) return error.MalformedMds;

        return at;
    }

    fn u8At(self: Bytes, at: usize) !u8 {
        return self.p[try self.span(at, 1)];
    }

    fn u16At(self: Bytes, at: usize) !u16 {
        return read16(self.p, try self.span(at, 2));
    }

    fn u32At(self: Bytes, at: usize) !u32 {
        return read32(self.p, try self.span(at, 4));
    }
};

/// The tracks of a `.cue` file in its plainest form: one `FILE "name" BINARY`
/// naming `image_name`, `TRACK 01 MODE1/2352` first, then only `AUDIO`
/// tracks, each with one `INDEX 01`. Anything else is refused.
pub fn parseCue(text: []const u8, image_name: []const u8, image_size: u64) !Tracks {
    if (text.len > max_cue_size) return error.CueTooLarge;
    if (image_size % raw_sector_size != 0 or image_size / raw_sector_size > std.math.maxInt(
        u32,
    )) return error.CueImageSizeNotWholeSectors;

    var starts: [max_tracks]u32 = undefined;
    var count: u8 = 0;
    var file_seen = false;
    var lines = std.mem.splitScalar(u8, text, '\n');

    while (lines.next()) |line_text| {
        const line = std.mem.trim(u8, line_text, " \t\r");

        if (line.len == 0) continue;

        if (!file_seen) {
            if (!std.ascii.eqlIgnoreCase(
                try cueFileName(line),
                image_name,
            )) return error.CueNamesAnotherFile;

            file_seen = true;
            continue;
        }

        if (count == max_tracks) return error.TooManyTracks;

        try cueTrackLine(line, count + 1);

        starts[count] = try cueIndexLine(
            std.mem.trim(u8, lines.next() orelse return error.UnsupportedCue, " \t\r"),
        );

        count += 1;
    }

    if (count == 0 or starts[0] != 0) return error.UnsupportedCue;

    return cueTracks(starts[0..count], @intCast(image_size / raw_sector_size));
}

fn cueTracks(starts: []const u32, total: u32) !Tracks {
    var tracks: Tracks = .{};

    for (starts, 0..) |start, i| {
        const end = if (i + 1 < starts.len) starts[i + 1] else total;
        if (end <= start) return error.CueTracksOutOfOrder;

        try tracks.add(.{
            .number = @intCast(i + 1),
            .offset = @as(u64, start) * raw_sector_size,
            .sectors = end - start,
        });
    }

    return tracks;
}

fn cueFileName(line: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, line, "FILE ")) return error.UnsupportedCue;

    const rest = std.mem.trimStart(u8, line[5..], " \t");
    if (rest.len == 0) return error.UnsupportedCue;

    const quoted = rest[0] == '"';
    const name_end = if (quoted) 1 + (std.mem.indexOfScalarPos(
        u8,
        rest,
        1,
        '"',
    ) orelse return error.UnsupportedCue) else std.mem.indexOfAny(
        u8,
        rest,
        " \t",
    ) orelse return error.UnsupportedCue;

    const name = if (quoted) rest[1 .. name_end - 1] else rest[0..name_end];
    const after = if (quoted) name_end + 1 else name_end;
    if (name.len == 0 or after > rest.len or !std.mem.eql(
        u8,
        std.mem.trim(u8, rest[after..], " \t"),
        "BINARY",
    )) return error.UnsupportedCue;

    return name;
}

fn cueTrackLine(line: []const u8, number: u8) !void {
    var words = std.mem.tokenizeAny(u8, line, " \t");
    if (!std.mem.eql(u8, words.next() orelse "", "TRACK")) return error.UnsupportedCue;

    const digits = words.next() orelse return error.UnsupportedCue;
    if (digits.len != 2 or (std.fmt.parseInt(
        u8,
        digits,
        10,
    ) catch return error.UnsupportedCue) != number) return error.UnsupportedCue;

    const kind = words.next() orelse return error.UnsupportedCue;
    if (!std.mem.eql(u8, kind, if (number == 1) "MODE1/2352" else "AUDIO") or words.next() != null) return error.UnsupportedCue;
}

fn cueIndexLine(line: []const u8) !u32 {
    var words = std.mem.tokenizeAny(u8, line, " \t");
    if (!std.mem.eql(u8, words.next() orelse "", "INDEX") or !std.mem.eql(
        u8,
        words.next() orelse "",
        "01",
    )) return error.UnsupportedCue;

    const time = words.next() orelse return error.UnsupportedCue;
    if (time.len != 8 or time[2] != ':' or time[5] != ':' or words.next() != null) return error.UnsupportedCue;

    const minutes = std.fmt.parseInt(u32, time[0..2], 10) catch return error.UnsupportedCue;
    const seconds = std.fmt.parseInt(u32, time[3..5], 10) catch return error.UnsupportedCue;
    const frames = std.fmt.parseInt(u32, time[6..8], 10) catch return error.UnsupportedCue;
    if (seconds >= 60 or frames >= 75) return error.UnsupportedCue;

    return (minutes * 60 + seconds) * 75 + frames;
}

test {
    _ = @import("image_test.zig");
}
