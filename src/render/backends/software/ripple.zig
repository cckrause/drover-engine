//! The ripple distortion for water surfaces: a 64x64 texture resampled by a
//! moving offset.
//!
//! Source and destination both use the renderer's rotated texture layout.
//! Written from the rules in docs/render.md, *Ripple*, odd habits included.

const std = @import("std");

const camera = @import("camera.zig");
const m = @import("math.zig");

/// Makes this frame's water texture: every column moves up or down and every
/// row moves sideways by a whole number of texels, -4 to 4, following one
/// sine wave that runs once across the texture and moves with time.
pub fn warp64(
    angles: *const camera.Angles,
    source: []const u8,
    output: *[4096]u8,
    ticks: u32,
) !void {
    if (source.len < 4096) return error.UnsupportedRippleTexture;

    const time = m.towardZero(@floatFromInt(ticks));
    // Too big for a 32-bit whole number gives -2^31, whose low 16 bits are 0.
    const phase: u16 = @truncate(@as(u32, @bitCast(m.integer(m.mul(time, 4)))));

    var row_shift: [64]i32 = undefined;
    var column_shift: [64]i32 = undefined;

    for (0..64) |i| {
        const angle: u16 = @as(u16, @intCast(i)) * 256 +% phase;
        const wave = angles.sinCos(@bitCast(angle));

        row_shift[i] = @intFromFloat(wave.sin * 4);
        column_shift[i] = @intFromFloat(wave.cos * 4);
    }

    // Columns are stored one after another, each column's rows bottom to top.
    for (0..64) |column| for (0..64) |row| {
        const from_column: usize = @intCast((@as(i32, @intCast(column)) + column_shift[row]) & 63);
        const from_row: usize = @intCast((@as(i32, @intCast(row)) + row_shift[column]) & 63);

        output[column * 64 + row] = source[from_column * 64 + from_row];
    };
}

test "ripple pixels match the reference across timer phase and integer overflow" {
    const allocator = std.testing.allocator;
    const bytes = std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "testdata/ripple-reference.json",
        allocator,
        .limited(1024 * 1024),
    ) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };

    defer allocator.free(bytes);
    const Case = struct {
        ticks: u32,
        sha256: []const u8,
    };

    const parsed = try std.json.parseFromSlice(
        struct { executable_sha256: []const u8, cases: []Case },
        allocator,
        bytes,
        .{},
    );

    defer parsed.deinit();

    try std.testing.expectEqualStrings(
        "d2946541c007d5cf72f13c5b049e5a822768c064b6a1ebdb791881b187d44a4f",
        parsed.value.executable_sha256,
    );

    const angles = camera.Angles.init();
    var source: [4096]u8 = undefined;

    for (&source, 0..) |*value, i| value.* = @intCast((i % 64) * 3 + i / 64);

    for (parsed.value.cases) |case| {
        var output: [4096]u8 = undefined;
        try warp64(&angles, &source, &output, case.ticks);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(&output, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);

        if (!std.mem.eql(
            u8,
            case.sha256,
            &hex,
        )) std.debug.print(
            "\nripple ticks{}: got{s} expected{s}\n",
            .{ case.ticks, hex, case.sha256 },
        );

        try std.testing.expectEqualStrings(case.sha256, &hex);
    }
}
