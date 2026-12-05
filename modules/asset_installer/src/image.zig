//! Reads files and CD audio tracks straight out of a disc image, without
//! unpacking it. Works on plain `.iso` images, raw `.bin`/`.mdf` images and
//! the track lists in `.mds` and `.cue` files. Needs no memory of its own:
//! every read takes its sector buffer from the caller.
const std = @import("std");
const builtin = @import("builtin");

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
        std.debug.assert(track.sectors > 0);
        std.debug.assert(self.len == 0 or self.list[self.len - 1].offset < track.offset);

        if (self.len == max_tracks) return error.TooManyTracks;

        self.list[self.len] = track;
        self.len += 1;
    }
};

/// A file inside the image: its first sector and its size in bytes.
pub const Extent = struct { sector: u32, size: u32 };

/// An image file read by position: a file on disk, or in the browser a file
/// the page keeps in its private storage.
pub const FileSource = if (builtin.os.tag == .emscripten) BrowserFile else DiskFile;

/// Where the page keeps the image files it was given; their paths start
/// with this.
pub const browser_root = "/opfs/";

const DiskFile = struct {
    io: std.Io,
    file: std.Io.File,
    len: u64,

    pub fn open(io: std.Io, dir: std.Io.Dir, path: []const u8) !DiskFile {
        const file = try dir.openFile(io, path, .{});
        errdefer file.close(io);

        return .{ .io = io, .file = file, .len = try file.length(io) };
    }

    pub fn close(self: *const DiskFile) void {
        self.file.close(self.io);
    }

    fn readAt(self: *const DiskFile, offset: u64, dest: []u8) !usize {
        return self.file.readPositionalAll(self.io, dest, offset);
    }
};

/// A file in the page's storage. The page reads it for the engine, which
/// waits for the answer without stopping the browser.
const BrowserFile = struct {
    id: u32,
    len: u64,

    /// The file's id, or -1 when it is missing and -2 when the page cannot
    /// read it; its size goes to `len`.
    extern fn drover_image_open(path: [*]const u8, path_len: usize, len: *u64) i32;
    /// The bytes read into `dest`, or -1 when the page cannot read them.
    extern fn drover_image_read(id: u32, offset: u64, dest: [*]u8, dest_len: usize) i32;
    extern fn drover_image_close(id: u32) void;

    pub fn open(_: std.Io, _: std.Io.Dir, path: []const u8) !BrowserFile {
        if (!std.mem.startsWith(u8, path, browser_root)) return error.FileNotFound;

        var len: u64 = 0;
        const id = drover_image_open(path.ptr, path.len, &len);

        if (id == -1) return error.FileNotFound;
        if (id < 0) return error.ImageUnreadable;

        return .{ .id = @intCast(id), .len = len };
    }

    pub fn close(self: *const BrowserFile) void {
        drover_image_close(self.id);
    }

    fn readAt(self: *const BrowserFile, offset: u64, dest: []u8) !usize {
        std.debug.assert(dest.len <= std.math.maxInt(i32));

        const count = drover_image_read(self.id, offset, dest.ptr, dest.len);
        if (count < 0) return error.ImageUnreadable;

        std.debug.assert(count <= dest.len);
        return @intCast(count);
    }
};

/// Where the image's bytes come from: a file, or bytes already in memory
/// (used by tests).
pub const Source = union(enum) {
    file: FileSource,
    memory: []const u8,

    pub fn size(self: *const Source) u64 {
        return switch (self.*) {
            .file => |f| f.len,
            .memory => |bytes| bytes.len,
        };
    }

    /// Fills all of `dest` from `offset`, or fails.
    pub fn readAt(self: *const Source, offset: u64, dest: []u8) !void {
        switch (self.*) {
            .file => |f| if (try f.readAt(offset, dest) != dest.len) return error.TruncatedImage,
            .memory => |bytes| {
                if (offset > bytes.len or dest.len > bytes.len - offset) return error.TruncatedImage;

                @memcpy(dest, bytes[@intCast(offset)..][0..dest.len]);
            },
        }
    }
};

pub const Image = struct {
    source: Source,
    raw: bool,
    data: Track,
    volume_sectors: u32,
    root: Extent,
    label_bytes: [32]u8,
    label_len: u8,
    audio: Tracks,

    const Entry = struct { extent: Extent, directory: bool };

    /// `tracks` comes from `parseMds` or `parseCue`; without it, the image
    /// is read as one data track and has no music. `scratch` must hold at
    /// least one raw sector and is only used during the call.
    pub fn open(source: Source, tracks: ?Tracks, scratch: []u8) !Image {
        std.debug.assert(scratch.len >= raw_sector_size);

        var self: Image = undefined;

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
            const sectors = @min(source.size() / stride, std.math.maxInt(u32));
            self.data = .{ .number = 1, .offset = 0, .sectors = @intCast(sectors) };
        }

        self.volume_sectors = self.data.sectors;
        try self.readVolume(scratch);

        std.debug.assert(self.volume_sectors <= self.data.sectors);
        return self;
    }

    pub fn label(self: *const Image) []const u8 {
        return self.label_bytes[0..self.label_len];
    }

    fn readVolume(self: *Image, scratch: []u8) !void {
        if (self.data.sectors < 17) return error.TruncatedImage;

        const pvd = try self.sector(16, scratch);
        if (!std.mem.eql(u8, pvd[0..7], volume_magic)) return error.NotIso9660;

        const block_size = read16(pvd, 128);
        const set_size = read16(pvd, 120);
        const set_number = read16(pvd, 124);
        if (block_size != sector_size or set_size != 1 or set_number != 1) return error.UnsupportedIsoVolume;

        const sectors = read32(pvd, 80);
        const root_is_folder = pvd[156] >= 34 and pvd[181] & 2 != 0;
        if (sectors < 17 or sectors > self.data.sectors or !root_is_folder) return error.TruncatedImage;

        const name = std.mem.trimEnd(u8, pvd[40..72], " ");
        @memcpy(self.label_bytes[0..name.len], name);
        self.label_len = @intCast(name.len);
        self.volume_sectors = sectors;
        self.root = .{ .sector = read32(pvd, 158), .size = read32(pvd, 166) };

        try self.checkExtent(self.root);
        if (self.root.size > max_directory_size) return error.UnsupportedIsoRecord;
    }

    fn checkExtent(self: *const Image, extent: Extent) !void {
        std.debug.assert(self.volume_sectors <= self.data.sectors);

        const count = (@as(u64, extent.size) + sector_size - 1) / sector_size;
        if (extent.sector >= self.volume_sectors or count > self.volume_sectors - extent.sector) return error.IsoExtentOutsideVolume;
    }

    /// The 2048 data bytes of one volume sector, inside `scratch`.
    fn sector(self: *const Image, index: u32, scratch: []u8) ![]const u8 {
        std.debug.assert(index < self.data.sectors);
        std.debug.assert(scratch.len >= raw_sector_size);

        if (!self.raw) {
            const cooked = scratch[0..sector_size];
            try self.source.readAt(self.data.offset + @as(u64, index) * sector_size, cooked);

            return cooked;
        }

        const raw = scratch[0..raw_sector_size];
        try self.source.readAt(self.data.offset + @as(u64, index) * raw_sector_size, raw);
        try checkRawHeader(raw);

        return raw[16..][0..sector_size];
    }

    /// Finds a file by its path inside the image, such as
    /// `OUTLAWS/OUTLAWS.LAB`. Upper and lower case are the same.
    pub fn find(self: *const Image, path: []const u8, scratch: []u8) !Extent {
        const entry = try self.walk(path, scratch);
        if (entry.directory) return error.NotAFile;

        return entry.extent;
    }

    /// The contents of the folder at `path`, such as `OUTLAWS`.
    pub fn folder(self: *const Image, path: []const u8, scratch: []u8) !Listing {
        const entry = try self.walk(path, scratch);
        if (!entry.directory) return error.NotAFolder;

        return .{ .image = self, .directory = entry.extent };
    }

    fn walk(self: *const Image, path: []const u8, scratch: []u8) !Entry {
        std.debug.assert(scratch.len >= raw_sector_size);

        var parts = std.mem.splitScalar(u8, path, '/');
        var current: Entry = .{ .extent = self.root, .directory = true };
        var depth: usize = 0;

        while (parts.next()) |part| : (depth += 1) {
            if (part.len == 0 or depth == max_path_parts) return error.MissingImageFile;
            if (!current.directory) return error.MissingImageFile;

            current = try self.lookup(current.extent, part, scratch);
        }

        std.debug.assert(depth > 0);
        return current;
    }

    fn lookup(self: *const Image, directory: Extent, name: []const u8, scratch: []u8) !Entry {
        std.debug.assert(directory.size <= max_directory_size);

        const count = (directory.size + sector_size - 1) / sector_size;

        for (0..count) |i| {
            const data = try self.sector(directory.sector + @as(u32, @intCast(i)), scratch);
            const length = @min(sector_size, directory.size - i * sector_size);
            const entry = try findInSector(data[0..length], name) orelse continue;

            try self.checkEntry(entry);
            return entry;
        }

        return error.MissingImageFile;
    }

    fn checkEntry(self: *const Image, entry: Entry) !void {
        try self.checkExtent(entry.extent);
        if (entry.directory and entry.extent.size > max_directory_size) return error.UnsupportedIsoRecord;
    }

    fn findInSector(data: []const u8, name: []const u8) !?Entry {
        std.debug.assert(data.len <= sector_size);

        var at: usize = 0;

        while (try recordAt(data, at)) |record| {
            at += record.len;

            if (!record.special and std.ascii.eqlIgnoreCase(record.name, name)) return record.entry;
        }

        return null;
    }

    /// Reads `dest.len` bytes of a file, starting `offset` bytes in.
    /// A larger `scratch` reads more raw sectors at once.
    pub fn read(self: *const Image, extent: Extent, offset: u64, dest: []u8, scratch: []u8) !void {
        std.debug.assert(scratch.len >= raw_sector_size);

        if (offset > extent.size or dest.len > extent.size - offset) return error.ReadOutsideImageFile;
        try self.checkExtent(extent);

        const start = @as(u64, extent.sector) * sector_size + offset;
        if (!self.raw) return self.source.readAt(self.data.offset + start, dest);

        var done: usize = 0;

        while (done < dest.len) {
            const before = done;
            done += try self.readRaw(start + done, dest[done..], scratch);

            std.debug.assert(done > before);
        }

        std.debug.assert(done == dest.len);
    }

    /// One batch of raw sectors, as many as fit in `scratch`; returns how
    /// many bytes of `dest` it filled.
    fn readRaw(self: *const Image, at: u64, dest: []u8, scratch: []u8) !usize {
        std.debug.assert(self.raw and dest.len > 0);

        const first: u32 = @intCast(at / sector_size);
        const skip: usize = @intCast(at % sector_size);
        const wanted = (skip + dest.len + sector_size - 1) / sector_size;
        const count = @min(scratch.len / raw_sector_size, wanted);
        const raw = scratch[0 .. count * raw_sector_size];
        var done: usize = 0;

        try self.source.readAt(self.data.offset + @as(u64, first) * raw_sector_size, raw);

        for (0..count) |i| {
            const one = raw[i * raw_sector_size ..][0..raw_sector_size];
            try checkRawHeader(one);

            const from = if (i == 0) skip else 0;
            const n = @min(sector_size - from, dest.len - done);
            @memcpy(dest[done..][0..n], one[16 + from ..][0..n]);
            done += n;
        }

        return done;
    }

    /// Reads raw samples of an audio track, starting `offset` bytes in.
    pub fn readAudio(self: *const Image, track: Track, offset: u64, dest: []u8) !void {
        std.debug.assert(track.number > 1 and track.sectors > 0);

        const size = @as(u64, track.sectors) * raw_sector_size;
        if (offset > size or dest.len > size - offset) return error.ReadOutsideAudioTrack;

        try self.source.readAt(track.offset + offset, dest);
    }
};

/// One directory record: what it points at, its name, and its length.
const Record = struct {
    entry: Image.Entry,
    name: []const u8,
    len: usize,
    /// The folder's own record or its parent's, which have no name.
    special: bool,
};

/// The directory record at `at` in one sector's data, or null where the
/// sector's records end.
fn recordAt(data: []const u8, at: usize) !?Record {
    std.debug.assert(data.len <= sector_size);

    if (at >= data.len) return null;

    const n: usize = data[at];
    if (n == 0) return null;
    if (n < 34 or n > data.len - at) return error.TruncatedIsoRecord;

    const r = data[at..][0..n];
    const name_len: usize = r[32];
    const plain = r[1] == 0 and r[26] == 0 and r[27] == 0 and r[25] & 0x80 == 0 and read16(r, 28) == 1;
    if (name_len == 0 or 33 + name_len > n or !plain) return error.UnsupportedIsoRecord;

    const raw_name = r[33..][0..name_len];
    // Every record moves the walk on by at least its fixed part.
    std.debug.assert(n >= 34 and at + n <= data.len);

    return .{
        .entry = .{ .extent = .{ .sector = read32(r, 2), .size = read32(r, 10) }, .directory = r[25] & 2 != 0 },
        .name = recordName(raw_name),
        .len = n,
        .special = name_len == 1 and (raw_name[0] == 0 or raw_name[0] == 1),
    };
}

/// The files and folders of one folder in the image, one at a time.
pub const Listing = struct {
    image: *const Image,
    directory: Extent,
    sector_index: u32 = 0,
    at: usize = 0,

    pub const max_name_len = 255;
    pub const Item = struct { name: []const u8, directory: bool };

    /// The next item, its name copied into `name`. `scratch` must hold one
    /// raw sector.
    pub fn next(self: *Listing, scratch: []u8, name: *[max_name_len]u8) !?Item {
        std.debug.assert(scratch.len >= raw_sector_size);

        const count: u32 = @intCast((self.directory.size + sector_size - 1) / sector_size);

        while (self.sector_index < count) {
            const data = try self.image.sector(self.directory.sector + self.sector_index, scratch);
            const length = @min(sector_size, self.directory.size - self.sector_index * sector_size);

            while (try recordAt(data[0..length], self.at)) |record| {
                self.at += record.len;
                if (record.special) continue;

                try self.image.checkEntry(record.entry);
                @memcpy(name[0..record.name.len], record.name);

                return .{ .name = name[0..record.name.len], .directory = record.entry.directory };
            }

            self.sector_index += 1;
            self.at = 0;
        }

        std.debug.assert(self.sector_index == count and self.at == 0);
        return null;
    }
};

fn isCooked(source: *const Source, scratch: []u8) !bool {
    std.debug.assert(scratch.len >= volume_magic.len);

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
    if (bytes.len > max_mds_size) return error.MdsTooLarge;
    if (bytes.len < 88 or !std.mem.eql(u8, bytes[0..16], "MEDIA DESCRIPTOR")) return error.UnsupportedMds;

    const version_1_3 = bytes[16] == 1 and bytes[17] == 3;
    const cd_with_one_session = read16(bytes, 18) == 0 and read16(bytes, 20) == 1;
    if (!version_1_3 or !cd_with_one_session) return error.UnsupportedMds;

    const m = Bytes{ .p = bytes };
    const session = try m.u32At(80);
    const end: i64 = @as(i32, @bitCast(try m.u32At(session + 4)));
    const last = try m.u16At(session + 14);
    const blocks = try m.u8At(session + 10);
    const first_session = try m.u16At(session + 8) == 1 and try m.u16At(session + 12) == 1 and try m.u8At(session + 11) == 3;
    if (!first_session or blocks != last + 3 or last < 2 or last > max_tracks) return error.UnsupportedMds;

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

    std.debug.assert(tracks.len >= 2 and tracks.list[0].offset == 0);
    return tracks;
}

fn mdsTrack(m: Bytes, at: usize, number: u8, toc_lba: i64) !Track {
    std.debug.assert(number >= 1 and number <= max_tracks);

    const p = m.p;
    const data = number == 1;
    const extra = try m.u32At(at + 12);
    const footer = try m.u32At(at + 52);
    const sectors = try m.u32At(extra + 4);
    const name = try m.span(try m.u32At(footer), 6);

    const kind_matches = p[at] == @as(u8, if (data) 0xaa else 0xa9) and p[at + 2] == @as(u8, if (data) 0x14 else 0x10);
    const plain_track = p[at + 1] == 0 and p[at + 3] == 0 and read16(p, at + 16) == raw_sector_size and read32(p, at + 48) == 1;
    const one_mdf = try m.u32At(footer + 4) == 0 and std.mem.eql(u8, p[name..][0..6], "*.mdf\x00");
    if (p[at + 4] != number or !kind_matches or !plain_track or !one_mdf) return error.UnsupportedMds;

    const minute_second_frame = p[at + 10] < 60 and p[at + 11] < 75;
    if (sectors == 0 or !minute_second_frame or toc_lba != read32(p, at + 36)) return error.InconsistentMds;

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
    const total = image_size / raw_sector_size;
    if (text.len > max_cue_size) return error.CueTooLarge;
    if (image_size % raw_sector_size != 0 or total > std.math.maxInt(u32)) return error.CueImageSizeNotWholeSectors;

    var starts: [max_tracks]u32 = undefined;
    var count: u8 = 0;
    var file_seen = false;
    var lines = std.mem.splitScalar(u8, text, '\n');

    while (lines.next()) |line_text| {
        const line = std.mem.trim(u8, line_text, " \t\r");
        if (line.len == 0) continue;

        if (!file_seen) {
            const name = try cueFileName(line);
            if (!std.ascii.eqlIgnoreCase(name, image_name)) return error.CueNamesAnotherFile;

            file_seen = true;
            continue;
        }

        if (count == max_tracks) return error.TooManyTracks;
        try cueTrackLine(line, count + 1);

        const index_line = lines.next() orelse return error.UnsupportedCue;
        starts[count] = try cueIndexLine(std.mem.trim(u8, index_line, " \t\r"));
        count += 1;
    }

    if (count == 0 or starts[0] != 0) return error.UnsupportedCue;

    return cueTracks(starts[0..count], @intCast(total));
}

fn cueTracks(starts: []const u32, total: u32) !Tracks {
    std.debug.assert(starts.len > 0 and starts[0] == 0);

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
    const start: usize = @intFromBool(quoted);
    const end = if (quoted)
        std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return error.UnsupportedCue
    else
        std.mem.indexOfAny(u8, rest, " \t") orelse return error.UnsupportedCue;

    const name = rest[start..end];
    const kind = std.mem.trim(u8, rest[end + start ..], " \t");
    if (name.len == 0 or !std.mem.eql(u8, kind, "BINARY")) return error.UnsupportedCue;

    return name;
}

fn cueTrackLine(line: []const u8, number: u8) !void {
    var words = std.mem.tokenizeAny(u8, line, " \t");
    if (!std.mem.eql(u8, words.next() orelse "", "TRACK")) return error.UnsupportedCue;

    const digits = words.next() orelse return error.UnsupportedCue;
    const parsed = std.fmt.parseInt(u8, digits, 10) catch return error.UnsupportedCue;
    if (digits.len != 2 or parsed != number) return error.UnsupportedCue;

    const kind = words.next() orelse return error.UnsupportedCue;
    if (!std.mem.eql(u8, kind, if (number == 1) "MODE1/2352" else "AUDIO") or words.next() != null) return error.UnsupportedCue;
}

fn cueIndexLine(line: []const u8) !u32 {
    var words = std.mem.tokenizeAny(u8, line, " \t");
    const keyword = words.next() orelse "";
    const index = words.next() orelse "";
    if (!std.mem.eql(u8, keyword, "INDEX") or !std.mem.eql(u8, index, "01")) return error.UnsupportedCue;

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
