//! Column and span drawing. The four column kinds (plain, masked, overlay,
//! mixed) are written from the rules in docs/render.md, *Column and span
//! routines*, odd habits included; the flat spans are still the original's
//! steps.
//!
//! Texture coordinates start at the bottom pixel and callers pass the top
//! address and the count.

const std = @import("std");

pub const Column = struct {
    top: usize,
    stride: usize,
    count: usize,
    texels: []const u8,
    mask: u32,
    v: i32,
    dv: i32,
    fixed_height: bool = false,
};

pub const SpanCoordinates = struct {
    u: i32,
    v: i32,
    du: i32,
    dv: i32,
};

pub const SpanArithmetic = enum { scalar, mmx };

/// A wall column: texture rows wrap at the texture height.
pub fn column(pixels: []u8, c: Column, translation: ?[]const u8) !void {
    try checkColumn(pixels, c);
    try checkWrappedTexture(c);

    const table = translation orelse return wrappedLoop(pixels, c, .plain, &.{});

    // The column for textures exactly 64, 128, 256 or 512 tall looks up the
    // light with the wrapped texture row's bit 8 still set, so the upper half
    // of a 512-tall texture reads the next light row.
    const upper_half_darker = c.fixed_height and c.mask == 511;

    if (!upper_half_darker and table.len >= 256) return wrappedLoop(pixels, c, .lit, table);
    if (upper_half_darker and table.len >= 512) return wrappedLoop(pixels, c, .lit_upper_half, table);

    // A light table too short for what this column reads: stop at the
    // first pixel that reads past it.
    var v = c.v;

    for (0..c.count) |n| {
        const row = wrappedRow(c, v);
        const light_row = if (upper_half_darker) row >> 8 else 0;

        pixels[pixelIndex(c, n)] = try light(table, light_row, c.texels[row]);
        v +%= c.dv;
    }
}

const WrappedLight = enum { plain, lit, lit_upper_half };

/// Draws a column whose light table is known to be long enough.
fn wrappedLoop(pixels: []u8, c: Column, comptime mode: WrappedLight, table: []const u8) void {
    var index = c.top + c.count * c.stride;
    var v = c.v;

    for (0..c.count) |_| {
        index -= c.stride;

        const row = wrappedRow(c, v);
        const color = c.texels[row];

        pixels[index] = switch (mode) {
            .plain => color,
            .lit => table[color],
            .lit_upper_half => table[(row & 0x100) | color],
        };

        v +%= c.dv;
    }
}

/// A see-through wall column: like `column`, but color 0 isn't drawn.
pub fn maskedColumn(pixels: []u8, c: Column, translation: ?*const [256]u8) !void {
    try checkColumn(pixels, c);
    try checkWrappedTexture(c);

    var index = c.top + c.count * c.stride;
    var v = c.v;

    for (0..c.count) |_| {
        index -= c.stride;

        const color = c.texels[wrappedRow(c, v)];

        if (color != 0) pixels[index] = if (translation) |table| table[color] else color;

        v +%= c.dv;
    }
}

/// A see-through texture laid over a wall: nothing is drawn while the
/// texture position is below 0, and from there it runs up without wrapping.
/// Lit, the light keeps the texture row above 255 (later light rows), and at
/// widths other than 320 and 640 it is a masked column instead.
pub fn overlayColumn(pixels: []u8, c: Column, translation: ?[]const u8) !void {
    if (translation) |table| if (c.stride != 320 and c.stride != 640) {
        if (table.len < 256) return error.ColorMapBounds;

        return maskedColumn(pixels, c, table[0..256]);
    };

    try checkColumn(pixels, c);
    try checkWrappedTexture(c);

    // Starting below the texture and never climbing into it is bad data.
    if (c.count > 0 and c.v < 0 and c.dv <= 0) return error.InvalidOverlayStep;

    var v = c.v;
    var n: usize = 0;

    while (n < c.count and v < 0) : (n += 1) v +%= c.dv;

    if (n < c.count and overlayFits(c, v, c.count - n, translation)) {
        var index = c.top + (c.count - n) * c.stride;

        for (n..c.count) |_| {
            index -= c.stride;

            const row: usize = @intCast(v >> 16);
            const color = c.texels[row];

            if (color != 0) pixels[index] = if (translation) |table|
                table[(row & ~@as(usize, 0xff)) | color]
            else
                color;

            v +%= c.dv;
        }

        return;
    }

    while (n < c.count) : (n += 1) {
        const row = v >> 16;

        if (row < 0 or row >= c.texels.len) return error.OverlayTextureBounds;

        const color = c.texels[@intCast(row)];

        if (color != 0) pixels[pixelIndex(c, n)] = if (translation) |table|
            try light(table, @intCast(row >> 8), color)
        else
            color;

        v +%= c.dv;
    }
}

/// A translucent wall column: colors 1 to 16 are mixed with the pixel already
/// on screen through their row of the mixing table, color 0 isn't drawn and
/// the rest are drawn as they are. No light.
pub fn blendedColumn(pixels: []u8, c: Column, blend: []const u8) !void {
    try checkColumn(pixels, c);
    try checkWrappedTexture(c);

    var v = c.v;

    if (blend.len >= 17 * 256) {
        var index = c.top + c.count * c.stride;

        for (0..c.count) |_| {
            index -= c.stride;

            const color = c.texels[wrappedRow(c, v)];

            if (color >= 1 and color <= 16) {
                pixels[index] = blend[@as(usize, color) * 256 + pixels[index]];
            } else if (color != 0) {
                pixels[index] = color;
            }

            v +%= c.dv;
        }

        return;
    }

    for (0..c.count) |n| {
        const color = c.texels[wrappedRow(c, v)];
        const index = pixelIndex(c, n);

        if (color >= 1 and color <= 16) {
            // Color 16 picks row 16, one past the game's 16-row table.
            const mixed = @as(usize, color) * 256 + pixels[index];

            if (mixed >= blend.len) return error.BlendTableBounds;

            pixels[index] = blend[mixed];
        } else if (color != 0) {
            pixels[index] = color;
        }

        v +%= c.dv;
    }
}

/// The n-th pixel drawn: columns start at the bottom pixel and go up.
fn pixelIndex(c: Column, n: usize) usize {
    return c.top + (c.count - 1 - n) * c.stride;
}

fn wrappedRow(c: Column, v: i32) usize {
    return @as(u32, @bitCast(v >> 16)) & c.mask;
}

/// Whether the rest of an overlay column, from position `v` on, stays inside
/// the texture and its light table, so it can be drawn without checks.
fn overlayFits(c: Column, v: i32, left: usize, translation: ?[]const u8) bool {
    const last = @as(i64, v) + @as(i64, @intCast(left - 1)) * c.dv;

    if (last < 0 or last > std.math.maxInt(i32)) return false;

    const highest: usize = @intCast(@max(v, last) >> 16);

    if (highest >= c.texels.len) return false;
    if (translation) |table| if ((highest | 0xff) >= table.len) return false;

    return true;
}

fn light(table: []const u8, row: usize, color: u8) !u8 {
    const index = row * 256 + color;

    if (index >= table.len) return error.ColorMapBounds;

    return table[index];
}

fn checkColumn(pixels: []const u8, c: Column) !void {
    if (c.count == 0) return;
    if (c.top + (c.count - 1) * c.stride >= pixels.len) return error.RasterBounds;
}

fn checkWrappedTexture(c: Column) !void {
    if (c.texels.len <= c.mask) return error.InvalidTextureColumn;
}

/// A walk across a 64 × 64 texture with both coordinates kept apart, in
/// 16.16 fixed point (the MMX way).
pub const SeparateWalk = struct {
    u: u32,
    v: u32,
    du: u32,
    dv: u32,

    pub fn init(u: i32, v: i32, du: i32, dv: i32) SeparateWalk {
        return .{ .u = @bitCast(u), .v = @bitCast(v), .du = @bitCast(du), .dv = @bitCast(dv) };
    }

    pub fn texel(self: SeparateWalk) usize {
        return whole(self.u) + whole(self.v) * 64;
    }

    pub fn step(self: *SeparateWalk) void {
        self.u +%= self.du;
        self.v +%= self.dv;
    }

    fn whole(position: u32) usize {
        return (position >> 16) & 63;
    }
};

/// A walk across a 64 × 64 texture with both coordinates packed in one
/// 32-bit number (the scalar way): u in the upper half, v in the lower,
/// each 6 bits of whole texels and 10 of fraction. Stepping adds the packed
/// numbers, so a carry out of v spills into u.
pub const PackedWalk = struct {
    pair: u32,
    step_by: u32,

    pub fn init(u: i32, v: i32, du: i32, dv: i32) PackedWalk {
        return .{ .pair = pack(u, v), .step_by = pack(du, dv) };
    }

    fn pack(u: i32, v: i32) u32 {
        const upper = (@as(u32, @bitCast(u)) << 10) & 0xffff0000;
        const lower = (@as(u32, @bitCast(v)) >> 6) & 0xffff;

        return upper | lower;
    }

    pub fn texel(self: PackedWalk) usize {
        return (self.pair >> 26) + ((self.pair >> 10) & 63) * 64;
    }

    /// The flat span's first texel uses another bit layout, cut by the
    /// texture's size instead of 64 × 64: u's fraction bits land above v's
    /// whole texels. Only for textures of exactly 4,096 bytes is it the same.
    fn firstTexel(self: PackedWalk, size_mask: u32) usize {
        return (((self.pair >> 10) << 6) | (self.pair >> 26)) & size_mask;
    }

    pub fn step(self: *PackedWalk) void {
        self.pair +%= self.step_by;
    }
};

/// A flat floor or ceiling run, drawn right to left from the texture
/// position at its right end.
pub fn span64(
    destination: []u8,
    texels: []const u8,
    coords: SpanCoordinates,
    arithmetic: SpanArithmetic,
    translation: ?*const [256]u8,
) !void {
    if (texels.len < 64 * 64) return error.UnsupportedSpanTextureSize;
    // Bits above the mask would come from a stale register in the original.
    if (texels.len > 1 << 28) return error.UnsupportedSpanTextureSize;
    if (destination.len == 0) return;

    const last = destination.len - 1;

    switch (arithmetic) {
        .mmx => {
            var walk = SeparateWalk.init(coords.u, coords.v, coords.du, coords.dv);
            var i = destination.len;

            while (i > 0) {
                i -= 1;
                destination[i] = shade(texels[walk.texel()], translation);
                walk.step();
            }
        },
        .scalar => {
            var walk = PackedWalk.init(coords.u, coords.v, coords.du, coords.dv);

            destination[last] = shade(texels[walk.firstTexel(@intCast(texels.len - 1))], translation);
            walk.step();

            var i = last;

            while (i > 0) {
                i -= 1;
                destination[i] = shade(texels[walk.texel()], translation);
                walk.step();
            }
        },
    }
}

pub fn shade(color: u8, translation: ?*const [256]u8) u8 {
    return if (translation) |table| table[color] else color;
}

pub fn solidColumn(pixels: []u8, top: usize, stride: usize, count: usize, color: u8) !void {
    if (stride == 0) return error.InvalidRasterStride;
    if (count == 0) return;

    const distance = std.math.mul(usize, count - 1, stride) catch return error.RasterBounds;
    const last = std.math.add(usize, top, distance) catch return error.RasterBounds;
    if (last >= pixels.len) return error.RasterBounds;

    var remaining = count;

    while (remaining != 0) {
        remaining -= 1;
        pixels[top + remaining * stride] = color;
    }
}

test "columns run bottom to top, wrap fixed point and translate zero" {
    var pixels: [24]u8 = @splat(99);
    var translation: [256]u8 = undefined;

    for (&translation, 0..) |*value, i| value.* = @intCast(255 - i);

    const c = Column{
        .top = 1,
        .stride = 5,
        .count = 5,
        .texels = &.{ 0, 10, 20, 30 },
        .mask = 3,
        .v = -65536,
        .dv = 65536,
    };

    try column(&pixels, c, &translation);
    try std.testing.expectEqualSlices(
        u8,
        &.{
            99,
            225,
            99,
            99,
            99,
            99,
            235,
            99,
            99,
            99,
            99,
            245,
            99,
            99,
            99,
            99,
            255,
            99,
            99,
            99,
            99,
            225,
            99,
            99,
        },
        &pixels,
    );

    @memset(&pixels, 99);
    try maskedColumn(&pixels, c, &translation);

    try std.testing.expectEqual(@as(u8, 99), pixels[16]);
    try std.testing.expectEqual(@as(u8, 225), pixels[1]);
    try std.testing.expectError(
        error.RasterBounds,
        column(
            &pixels,
            .{ .top = 4, .stride = 5, .count = 5, .texels = c.texels, .mask = 3, .v = 0, .dv = 0 },
            null,
        ),
    );
}

test "scalar packed plane stepping retains cross-coordinate carry" {
    var texels: [4096]u8 = undefined;

    for (&texels, 0..) |*value, i| value.* = @intCast((i % 64) * 3 + (i / 64));

    var mmx: [9]u8 = undefined;
    var scalar: [9]u8 = undefined;
    const coords = SpanCoordinates{ .u = 0x003fffc0, .v = 0x003fffff, .du = 63, .dv = 65 };

    try span64(&mmx, &texels, coords, .mmx, null);
    try span64(&scalar, &texels, coords, .scalar, null);

    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 0, 189, 252 }, &mmx);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 252 }, &scalar);
}

test "scalar span masks its first texel by the texture size" {
    // A 4224-byte texture, as on Hideout's yard floor: mask 4223 keeps a
    // fraction bit and one row bit, so only the rightmost pixel moves.
    var texels: [4224]u8 = undefined;

    for (&texels, 0..) |*value, i| value.* = @intCast(i % 251);

    var pixels: [2]u8 = undefined;
    const coords = SpanCoordinates{ .u = 0x00010040, .v = 0x00030000, .du = 0, .dv = 0 };

    try span64(&pixels, &texels, coords, .scalar, null);

    // Left pixel: texel 1 + 3 * 64 = 193. Rightmost: 1 + 64 + 4096 = 4161.
    try std.testing.expectEqualSlices(u8, &.{ 193, 4161 % 251 }, &pixels);
}

test "span edge cases: no pixels, one pixel and a too-small texture" {
    var texels: [4224]u8 = undefined;

    for (&texels, 0..) |*value, i| value.* = @intCast(i % 251);

    const coords = SpanCoordinates{ .u = 0x00010040, .v = 0x00030000, .du = 0, .dv = 0 };

    for ([_]SpanArithmetic{ .scalar, .mmx }) |arithmetic| {
        // Nothing to draw is not an error.
        var empty: [0]u8 = .{};

        try span64(&empty, &texels, coords, arithmetic, null);

        // A one-pixel span is all first texel: only the scalar one masks it
        // by the texture size.
        var one = [1]u8{0xee};

        try span64(&one, &texels, coords, arithmetic, null);
        try std.testing.expectEqual(
            @as(u8, if (arithmetic == .scalar) 4161 % 251 else 193),
            one[0],
        );

        // One byte short of 64x64 is refused before anything is drawn.
        var kept = [3]u8{ 1, 2, 3 };

        try std.testing.expectError(
            error.UnsupportedSpanTextureSize,
            span64(&kept, texels[0 .. 64 * 64 - 1], coords, arithmetic, null),
        );

        try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, &kept);
    }
}

test "column kernels match isolated reference at all three strides" {
    const allocator = std.testing.allocator;
    const bytes = std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "testdata/raster-reference.json",
        allocator,
        .limited(1024 * 1024),
    ) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };

    defer allocator.free(bytes);
    const Case = struct {
        kind: []const u8,
        stride: usize,
        mask: u32,
        lit: bool,
        v: i32,
        dv: i32,
        address: []const u8,
        pixels: []const u8,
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

    var texels: [1024]u8 = undefined;

    for (&texels, 0..) |*value, i| value.* = @truncate(i * 37 + (i / 256) * 11);

    var table: [1024]u8 = undefined;

    for (&table, 0..) |*value, i| value.* = @truncate((i % 256) * 3 + (i / 256) * 17);

    var blend: [17 * 256]u8 = undefined;

    for (&blend, 0..) |*value, i| value.* = @truncate((i / 256) * 7 + (i % 256) * 3);

    var failures: usize = 0;

    for (parsed.value.cases) |case| {
        const pixels = try allocator.alloc(u8, case.stride * 20);
        defer allocator.free(pixels);

        @memset(pixels, 197);
        const c = Column{
            .top = case.stride + 3,
            .stride = case.stride,
            .count = 17,
            .texels = &texels,
            .mask = case.mask,
            .v = case.v,
            .dv = case.dv,
            .fixed_height = std.mem.eql(u8, case.kind, "column"),
        };

        if (std.mem.eql(
            u8,
            case.kind,
            "overlay",
        )) try overlayColumn(
            pixels,
            c,
            if (case.lit) &table else null,
        ) else if (std.mem.eql(
            u8,
            case.kind,
            "masked",
        )) try maskedColumn(
            pixels,
            c,
            if (case.lit) table[0..256] else null,
        ) else if (std.mem.eql(
            u8,
            case.kind,
            "blend",
        )) try blendedColumn(
            pixels,
            c,
            &blend,
        ) else try column(pixels, c, if (case.lit) &table else null);

        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(pixels, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);

        if (!std.mem.eql(u8, case.pixels, &hex)) {
            std.debug.print(
                "\n{s} stride={} mask={} lit={} v={} dv={} at{s}: got{s} expected{s}\n",
                .{
                    case.kind,
                    case.stride,
                    case.mask,
                    case.lit,
                    case.v,
                    case.dv,
                    case.address,
                    hex,
                    case.pixels,
                },
            );

            failures += 1;
        }
    }

    try std.testing.expectEqual(@as(usize, 0), failures);
}
