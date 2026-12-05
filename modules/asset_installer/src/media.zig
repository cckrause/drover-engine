//! Host media preflight; independent of the game's LAB and movie decoders.
const std = @import("std");
const A = std.mem.Allocator;

pub fn read16(p: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, p[at..][0..2], .little);
}

pub fn read32(p: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, p[at..][0..4], .little);
}

pub fn hash(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});

    return std.fmt.bytesToHex(digest, .lower);
}

pub fn validateLab(p: []const u8) !void {
    if (p.len < 16 or p.len > 128 * 1024 * 1024 or !std.mem.eql(
        u8,
        p[0..4],
        "LABN",
    ) or read32(p, 4) > 0x10000) return error.UnsupportedLab;

    const count: usize = read32(p, 8);
    const size: usize = read32(p, 12);
    if (count == 0 or count > (p.len - 16) / 16) return error.MalformedLab;

    const start = 16 + count * 16;
    if (size == 0 or size > p.len - start or size > 32 * 1024 * 1024 or p[start + size - 1] != 0) return error.MalformedLab;

    for (0..count) |i| {
        const r = p[16 + i * 16 ..][0..16];
        const offset = read32(r, 4);
        if (read32(
            r,
            0,
        ) >= size or offset > p.len or read32(r, 8) > p.len - offset) return error.MalformedLab;
    }
}

/// The bytes at a movie's start that `validateMovieStart` reads.
pub const movie_head_size = 20;

pub fn validateMovie(p: []const u8) !void {
    if (p.len < movie_head_size) return error.MalformedMovie;

    return validateMovieStart(p[0..movie_head_size], p.len);
}

/// Checks a movie of `len` bytes from its first bytes alone.
pub fn validateMovieStart(head: *const [movie_head_size]u8, len: u64) !void {
    if (len < 790 or len > 512 * 1024 * 1024 or !std.mem.eql(
        u8,
        head[0..4],
        "ANIM",
    ) or std.mem.readInt(
        u32,
        head[4..8],
        .big,
    ) != len - 8 or !std.mem.eql(u8, head[8..12], "AHDR")) return error.MalformedMovie;

    const version = read16(head, 16);
    const frames = read16(head, 18);
    const size = std.mem.readInt(u32, head[12..16], .big);
    if ((version != 1 and version != 2) or frames == 0 or frames > 32767 or size < (if (version == 1) @as(u32, 774) else 776) or size > len - 16) return error.UnsupportedMovie;
}

pub const demo_url = "https://archive.org/download/outdemo_v2/outdemo_v2.exe";
pub const demo_size = 14186356;
pub const demo_hash = "501f37aa475b6c27c87ce04e30b5207f91b81603cb376aaa9ffde1647a40e7b3";

/// The publisher's verified ZIP self-extractor. Read only the requested assets;
/// never run its executable or extract an archive-supplied filesystem path.
pub fn demoAsset(a: A, exe: []const u8, wanted: []const u8) ![]u8 {
    if (exe.len != demo_size or !std.mem.eql(
        u8,
        &hash(exe),
        demo_hash,
    )) return error.DemoIntegrityCheckFailed;

    const end = exe.len - 22;
    if (!std.mem.eql(
        u8,
        exe[end..][0..4],
        "PK\x05\x06",
    ) or read16(exe, end + 4) != 0 or read16(exe, end + 6) != 0) return error.UnsupportedDemoZip;

    var at: usize = read32(exe, end + 16);

    for (0..read16(exe, end + 10)) |_| {
        if (at > exe.len or exe.len - at < 46 or !std.mem.eql(
            u8,
            exe[at..][0..4],
            "PK\x01\x02",
        )) return error.MalformedDemoZip;

        const c = exe[at..];
        const name_len = read16(c, 28);
        const total = @as(usize, 46) + name_len + read16(c, 30) + read16(c, 32);
        if (total > c.len) return error.MalformedDemoZip;

        at += total;

        if (!std.ascii.eqlIgnoreCase(c[46..][0..name_len], wanted)) continue;

        const size = read32(c, 24);
        const compressed = read32(c, 20);
        const local: usize = read32(c, 42);
        if (size == 0 or size > 64 * 1024 * 1024 or local > exe.len or exe.len - local < 30 or read16(c, 8) & 1 != 0 or read16(c, 10) != 8) return error.UnsupportedDemoZip;

        const h = exe[local..];
        if (!std.mem.eql(u8, h[0..4], "PK\x03\x04")) return error.MalformedDemoZip;

        const start = local + 30 + read16(h, 26) + read16(h, 28);
        if (start > exe.len or compressed > exe.len - start) return error.MalformedDemoZip;

        var input = std.Io.Reader.fixed(exe[start..][0..compressed]);
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var decoder = std.compress.flate.Decompress.init(&input, .raw, &window);
        const data = try decoder.reader.allocRemaining(a, .limited(@as(usize, size) + 1));
        errdefer a.free(data);
        if (data.len != size or std.hash.Crc32.hash(
            data,
        ) != read32(c, 16)) return error.DemoIntegrityCheckFailed;

        return data;
    }

    return error.MissingDemoAsset;
}

test "reject malformed LAB and unauthenticated demo before extraction" {
    try std.testing.expectError(error.UnsupportedLab, validateLab("LABN"));
    try std.testing.expectError(
        error.DemoIntegrityCheckFailed,
        demoAsset(std.testing.allocator, "MZ", "OUTLAWS.LAB"),
    );
}
