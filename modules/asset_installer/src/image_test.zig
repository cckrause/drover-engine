const std = @import("std");

const image = @import("image.zig");
const media = @import("media.zig");

const Memory = image.Image;
const testing = std.testing;

/// 24 volume sectors: README.TXT in the root, OUTLAWS/OUTLAWS.LAB (5000
/// bytes over sectors 21-23) in a folder.
const volume_sectors = 24;
const lab_size = 5000;

fn pattern(i: usize) u8 {
    return @intCast((i * 7 + 3) % 251);
}

fn record(dest: []u8, at: usize, name: []const u8, sector: u32, size: u32, directory: bool) usize {
    const len = (33 + name.len + 1) & ~@as(usize, 1);
    const r = dest[at..][0..len];

    @memset(r, 0);
    r[0] = @intCast(len);

    std.mem.writeInt(u32, r[2..6], sector, .little);
    std.mem.writeInt(u32, r[10..14], size, .little);

    r[25] = if (directory) 2 else 0;
    std.mem.writeInt(u16, r[28..30], 1, .little);
    r[32] = @intCast(name.len);

    @memcpy(r[33..][0..name.len], name);

    return at + len;
}

fn buildVolume(v: *[volume_sectors * 2048]u8) void {
    @memset(v, 0);

    const pvd = v[16 * 2048 ..][0..2048];

    @memcpy(pvd[0..7], "\x01CD001\x01");
    @memset(pvd[40..72], ' ');
    @memcpy(pvd[40..49], "OUTLAWS_1");

    std.mem.writeInt(u32, pvd[80..84], volume_sectors, .little);
    std.mem.writeInt(u16, pvd[120..122], 1, .little);
    std.mem.writeInt(u16, pvd[124..126], 1, .little);
    std.mem.writeInt(u16, pvd[128..130], 2048, .little);

    _ = record(pvd, 156, "\x00", 18, 2048, true);
    @memcpy(v[17 * 2048 ..][0..7], "\xffCD001\x01");

    const root = v[18 * 2048 ..][0..2048];
    var at = record(root, 0, "\x00", 18, 2048, true);

    at = record(root, at, "\x01", 18, 2048, true);
    at = record(root, at, "OUTLAWS", 19, 2048, true);
    _ = record(root, at, "README.TXT;1", 20, 5, false);

    const folder = v[19 * 2048 ..][0..2048];

    at = record(folder, 0, "\x00", 19, 2048, true);
    at = record(folder, at, "\x01", 18, 2048, true);
    _ = record(folder, at, "OUTLAWS.LAB;1", 21, lab_size, false);

    @memcpy(v[20 * 2048 ..][0..5], "hello");

    for (v[21 * 2048 ..][0..lab_size], 0..) |*b, i| b.* = pattern(i);
}

/// Wraps each 2048-byte sector as a raw Mode 1 sector.
fn makeRaw(cooked: []const u8, raw: []u8) void {
    std.debug.assert(raw.len >= cooked.len / 2048 * 2352);

    for (0..cooked.len / 2048) |s| {
        const r = raw[s * 2352 ..][0..2352];

        @memset(r, 0);
        @memcpy(r[0..12], &[12]u8{ 0, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 0 });

        r[15] = 1;
        @memcpy(r[16..][0..2048], cooked[s * 2048 ..][0..2048]);
    }
}

fn checkLab(reader: *const Memory, scratch: []u8) !void {
    const lab = try reader.find("outlaws/Outlaws.lab", scratch);
    try testing.expectEqual(@as(u32, lab_size), lab.size);

    var whole: [lab_size]u8 = undefined;
    try reader.read(lab, 0, &whole, scratch);

    for (whole, 0..) |b, i| try testing.expectEqual(pattern(i), b);

    var part: [2500]u8 = undefined;
    try reader.read(lab, 2000, &part, scratch);

    for (part, 0..) |b, i| try testing.expectEqual(pattern(2000 + i), b);

    try testing.expectError(
        error.ReadOutsideImageFile,
        reader.read(lab, lab_size - 10, part[0..11], scratch),
    );
}

test "a plain ISO image finds and reads files by path" {
    var v: [volume_sectors * 2048]u8 = undefined;
    buildVolume(&v);

    var scratch: [2352]u8 = undefined;
    const reader = try Memory.open(.{ .memory = &v }, null, &scratch);

    try testing.expect(!reader.raw);
    try testing.expectEqualStrings("OUTLAWS_1", reader.label());
    try testing.expectEqual(@as(usize, 0), reader.audio.len);
    try checkLab(&reader, &scratch);

    const readme = try reader.find("README.TXT", &scratch);
    var text: [5]u8 = undefined;

    try reader.read(readme, 0, &text, &scratch);
    try testing.expectEqualStrings("hello", &text);

    try testing.expectError(error.NotAFile, reader.find("OUTLAWS", &scratch));
    try testing.expectError(error.MissingImageFile, reader.find("NOPE.LAB", &scratch));
    try testing.expectError(error.MissingImageFile, reader.find("README.TXT/X", &scratch));
    try testing.expectError(error.MissingImageFile, reader.find("OUTLAWS//OUTLAWS.LAB", &scratch));
}

test "a folder in the image lists its files and folders" {
    var v: [volume_sectors * 2048]u8 = undefined;
    buildVolume(&v);

    var scratch: [2352]u8 = undefined;
    const reader = try Memory.open(.{ .memory = &v }, null, &scratch);
    var name: [image.Listing.max_name_len]u8 = undefined;
    var listing = try reader.folder("outlaws", &scratch);
    const only = (try listing.next(&scratch, &name)).?;

    try testing.expectEqualStrings("OUTLAWS.LAB", only.name);
    try testing.expect(!only.directory);
    try testing.expectEqual(@as(?image.Listing.Item, null), try listing.next(&scratch, &name));
    try testing.expectError(error.NotAFolder, reader.folder("README.TXT", &scratch));
    try testing.expectError(error.MissingImageFile, reader.folder("NOPE", &scratch));
}

test "a raw image reads across sectors with one or several sectors of scratch" {
    var v: [volume_sectors * 2048]u8 = undefined;
    buildVolume(&v);
    var raw: [volume_sectors * 2352]u8 = undefined;
    makeRaw(&v, &raw);

    var one: [2352]u8 = undefined;
    const reader = try Memory.open(.{ .memory = &raw }, null, &one);

    try testing.expect(reader.raw);
    try checkLab(&reader, &one);

    var three: [3 * 2352 + 100]u8 = undefined;
    try checkLab(&reader, &three);
}

test "damaged images are refused" {
    var v: [volume_sectors * 2048]u8 = undefined;
    var raw: [volume_sectors * 2352]u8 = undefined;
    var scratch: [2352]u8 = undefined;

    try testing.expectError(
        error.UseIso9660OrRawMode1,
        Memory.open(.{ .memory = v[0 .. 16 * 2048] }, null, &scratch),
    );

    // A broken sector header inside the file.
    buildVolume(&v);
    makeRaw(&v, &raw);

    raw[22 * 2352 + 15] = 2;

    var reader = try Memory.open(.{ .memory = &raw }, null, &scratch);
    const lab = try reader.find("OUTLAWS/OUTLAWS.LAB", &scratch);
    var data: [lab_size]u8 = undefined;

    try testing.expectError(error.UnsupportedRawSector, reader.read(lab, 0, &data, &scratch));

    // A folder inside a folder that points past the volume.
    buildVolume(&v);

    _ = record(v[19 * 2048 ..][0..2048], 68, "INNER", 9999, 2048, true);
    reader = try Memory.open(.{ .memory = &v }, null, &scratch);

    try testing.expectError(error.IsoExtentOutsideVolume, reader.find("OUTLAWS/INNER/X", &scratch));

    // A record too short to be one.
    buildVolume(&v);

    v[18 * 2048 + 68] = 20;
    reader = try Memory.open(.{ .memory = &v }, null, &scratch);

    try testing.expectError(error.TruncatedIsoRecord, reader.find("README.TXT", &scratch));

    // A volume larger than the image.
    buildVolume(&v);
    std.mem.writeInt(u32, v[16 * 2048 + 80 ..][0..4], volume_sectors + 1, .little);
    try testing.expectError(error.TruncatedImage, Memory.open(.{ .memory = &v }, null, &scratch));
}

const cue_text =
    "FILE \"Game.bin\" BINARY\r\n" ++
    "  TRACK 01 MODE1/2352\r\n" ++
    "    INDEX 01 00:00:00\r\n" ++
    "  TRACK 02 AUDIO\r\n" ++
    "    INDEX 01 00:00:24\r\n" ++
    "  TRACK 03 AUDIO\r\n" ++
    "    INDEX 01 00:00:27\r\n";

test "a cue sheet gives the data track and the music tracks" {
    var v: [volume_sectors * 2048]u8 = undefined;
    buildVolume(&v);
    var bin: [29 * 2352]u8 = undefined;
    makeRaw(&v, &bin);

    for (bin[27 * 2352 ..], 0..) |*b, i| b.* = @truncate(i);

    const tracks = try image.parseCue(cue_text, "GAME.BIN", bin.len);

    try testing.expectEqual(@as(u8, 3), tracks.len);
    try testing.expectEqual(
        image.Track{ .number = 2, .offset = 24 * 2352, .sectors = 3 },
        tracks.find(2).?,
    );

    var scratch: [2352]u8 = undefined;
    const reader = try Memory.open(.{ .memory = &bin }, tracks, &scratch);

    try testing.expectEqual(@as(u32, 24), reader.data.sectors);
    try checkLab(&reader, &scratch);

    const music = reader.audio.find(3).?;
    var samples: [16]u8 = undefined;

    try reader.readAudio(music, 100, &samples);

    for (samples, 0..) |b, i| try testing.expectEqual(@as(u8, @truncate(100 + i)), b);

    try testing.expectError(
        error.ReadOutsideAudioTrack,
        reader.readAudio(music, 2 * 2352 - 8, &samples),
    );

    try testing.expectEqual(@as(?image.Track, null), reader.audio.find(1));
}

test "cue sheets other than the plainest form are refused" {
    const size = 29 * 2352;
    const unquoted = "FILE game.bin BINARY\nTRACK 01 MODE1/2352\nINDEX 01 00:00:00\n";

    _ = try image.parseCue(unquoted, "game.bin", size);

    const refused = [_]struct { []const u8, anyerror }{
        .{ "REM made by a tool\n" ++ cue_text, error.UnsupportedCue },
        .{
            "FILE \"Other.bin\" BINARY\nTRACK 01 MODE1/2352\nINDEX 01 00:00:00\n",
            error.CueNamesAnotherFile,
        },
        .{
            "FILE \"Game.bin\" WAVE\nTRACK 01 MODE1/2352\nINDEX 01 00:00:00\n",
            error.UnsupportedCue,
        },
        .{
            "FILE \"Game.bin\" BINARY\nTRACK 01 MODE1/2048\nINDEX 01 00:00:00\n",
            error.UnsupportedCue,
        },
        .{
            "FILE \"Game.bin\" BINARY\nTRACK 01 MODE1/2352\nINDEX 00 00:00:00\n",
            error.UnsupportedCue,
        },
        .{
            "FILE \"Game.bin\" BINARY\nTRACK 01 MODE1/2352\nINDEX 01 00:00:01\n",
            error.UnsupportedCue,
        },
        .{
            "FILE \"Game.bin\" BINARY\nTRACK 01 MODE1/2352\nINDEX 01 00:00:00\nTRACK 03 AUDIO\nINDEX 01 00:00:24\n",
            error.UnsupportedCue,
        },
        .{
            "FILE \"Game.bin\" BINARY\nTRACK 01 MODE1/2352\nINDEX 01 00:00:00\nTRACK 02 AUDIO\nINDEX 01 00:00:75\n",
            error.UnsupportedCue,
        },
        .{
            "FILE \"Game.bin\" BINARY\nTRACK 01 MODE1/2352\nINDEX 01 00:00:00\nTRACK 02 AUDIO\nINDEX 01 00:00:30\n",
            error.CueTracksOutOfOrder,
        },
        .{
            "FILE \"Game.bin\" BINARY\nTRACK 01 MODE1/2352\nINDEX 01 00:00:00\nFILE \"Game.bin\" BINARY\n",
            error.UnsupportedCue,
        },
        .{ "FILE \"Game.bin\" BINARY\nTRACK 01 MODE1/2352\n", error.UnsupportedCue },
        .{ "FILE \"Game.bin\" BINARY\n", error.UnsupportedCue },
    };

    for (refused) |case| try testing.expectError(
        case[1],
        image.parseCue(case[0], "Game.bin", size),
    );

    try testing.expectError(
        error.CueImageSizeNotWholeSectors,
        image.parseCue(cue_text, "Game.bin", size + 1),
    );
}

/// An MDS file laid out like the real Outlaws ones, for tracks of the given
/// sector counts. Track 1 is data.
fn buildMds(dest: []u8, sectors: []const u32) []u8 {
    const blocks = sectors.len + 3;
    const table = 112;
    const extra = table + blocks * 80;
    const footer = extra + sectors.len * 8;
    const name = footer + 16;
    const out = dest[0 .. name + 6];
    var total: u32 = 0;

    for (sectors) |s| total += s;

    @memset(out, 0);
    @memcpy(out[0..16], "MEDIA DESCRIPTOR");

    out[16] = 1;
    out[17] = 3;

    std.mem.writeInt(u16, out[20..22], 1, .little);
    std.mem.writeInt(u32, out[80..84], 88, .little);
    std.mem.writeInt(i32, out[88..92], -150, .little);
    std.mem.writeInt(u32, out[92..96], total, .little);
    std.mem.writeInt(u16, out[96..98], 1, .little);

    out[98] = @intCast(blocks);
    out[99] = 3;

    std.mem.writeInt(u16, out[100..102], 1, .little);
    std.mem.writeInt(u16, out[102..104], @intCast(sectors.len), .little);
    std.mem.writeInt(u32, out[108..112], table, .little);

    for ([_]u8{ 0xa0, 0xa1, 0xa2 }, 0..) |point, i| out[table + i * 80 + 4] = point;

    writeMsf(out[table + 2 * 80 + 9 ..][0..3], total);

    var lba: u32 = 0;

    for (sectors, 0..) |count, i| {
        const b = out[table + (i + 3) * 80 ..][0..80];

        b[0] = if (i == 0) 0xaa else 0xa9;
        b[2] = if (i == 0) 0x14 else 0x10;
        b[4] = @intCast(i + 1);

        writeMsf(b[9..12], lba);
        std.mem.writeInt(u32, b[12..16], @intCast(extra + i * 8), .little);
        std.mem.writeInt(u16, b[16..18], 2352, .little);
        std.mem.writeInt(u32, b[36..40], lba, .little);
        std.mem.writeInt(u64, b[40..48], @as(u64, lba) * 2352, .little);
        std.mem.writeInt(u32, b[48..52], 1, .little);
        std.mem.writeInt(u32, b[52..56], @intCast(footer), .little);
        std.mem.writeInt(u32, out[extra + i * 8 + 4 ..][0..4], count, .little);

        lba += count;
    }

    std.mem.writeInt(u32, out[footer..][0..4], @intCast(name), .little);

    @memcpy(out[name..][0..6], "*.mdf\x00");

    return out;
}

fn writeMsf(dest: *[3]u8, lba: u32) void {
    const at = lba + 150;
    dest.* = .{ @intCast(at / 75 / 60), @intCast(at / 75 % 60), @intCast(at % 75) };
}

test "an MDS file gives the data track and the music tracks" {
    var buffer: [1024]u8 = undefined;
    const mds = buildMds(&buffer, &.{ 24, 3, 2 });
    const size = 29 * 2352;

    const tracks = try image.parseMds(mds, size);

    try testing.expectEqual(@as(u8, 3), tracks.len);
    try testing.expectEqual(
        image.Track{ .number = 1, .offset = 0, .sectors = 24 },
        tracks.find(1).?,
    );

    try testing.expectEqual(
        image.Track{ .number = 3, .offset = 27 * 2352, .sectors = 2 },
        tracks.find(3).?,
    );

    try testing.expectError(error.InconsistentMds, image.parseMds(mds, size + 2352));
    try testing.expectError(error.MalformedMds, image.parseMds(mds[0 .. mds.len - 3], size));

    var broken = buffer;
    broken[17] = 4;
    try testing.expectError(error.UnsupportedMds, image.parseMds(broken[0..mds.len], size));

    broken = buffer;
    broken[mds.len - 4] = 'i';

    try testing.expectError(error.UnsupportedMds, image.parseMds(broken[0..mds.len], size));

    broken = buffer;

    std.mem.writeInt(u64, broken[112 + 4 * 80 + 40 ..][0..8], 25 * 2352, .little);
    try testing.expectError(error.InconsistentMds, image.parseMds(broken[0..mds.len], size));
}

fn readDescriptor(path: []const u8, dest: []u8) ![]u8 {
    return std.Io.Dir.cwd().readFile(testing.io, path, dest);
}

test "the real Outlaws discs open from their MDS files" {
    const names = [_][2][]const u8{
        .{ "bin/Outlaws_CD1/OUTLAWS_CD1.mds", "bin/Outlaws_CD1/OUTLAWS_CD1.mdf" },
        .{ "bin/Outlaws_CD2/OUTLAWS_CD2.mds", "bin/Outlaws_CD2/OUTLAWS_CD2.mdf" },
    };

    var buffer: [4096]u8 = undefined;
    var scratch: [64 * 2352]u8 = undefined;

    for (names, 1..) |pair, number| {
        const mds = readDescriptor(pair[0], &buffer) catch |err| switch (err) {
            error.FileNotFound => return error.SkipZigTest,
            else => return err,
        };

        const source = try image.FileSource.open(testing.io, std.Io.Dir.cwd(), pair[1]);
        defer source.close();

        const reader = try image.Image.open(
            .{ .file = source },
            try image.parseMds(mds, source.len),
            &scratch,
        );

        try testing.expectEqualStrings(
            if (number == 1) "OUTLAWS_1" else "OUTLAWS_2",
            reader.label(),
        );

        try testing.expect(reader.audio.len > 0);

        if (number != 1) continue;

        const lab = try reader.find("OUTLAWS/OUTLAWS.LAB", &scratch);
        const data = try testing.allocator.alloc(u8, lab.size);
        defer testing.allocator.free(data);

        try reader.read(lab, 0, data, &scratch);
        try testing.expectEqualStrings(
            "978b5d6ec53fc0b3d83f65cd32d3e5fbac2ed7dd6e45352f61bb67ce89c2dfc0",
            &media.hash(data),
        );
    }
}

test "a real one-track cue sheet reads, and its image one sector short is refused" {
    var buffer: [1024]u8 = undefined;
    const cue = readDescriptor("bin/Dark Forces.cue", &buffer) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    const source = try image.FileSource.open(testing.io, std.Io.Dir.cwd(), "bin/Dark Forces.bin");
    defer source.close();
    var scratch: [2352]u8 = undefined;

    const tracks = try image.parseCue(cue, "Dark Forces.bin", source.len);
    try testing.expectEqual(@as(u8, 1), tracks.len);
    try testing.expectEqual(@as(u32, 134125), tracks.find(1).?.sectors);

    // This rip's volume says 134126 sectors; the file ends one sooner.
    try testing.expectError(error.TruncatedImage, image.Image.open(.{ .file = source }, tracks, &scratch));
}
