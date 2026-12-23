//! Sloped floor runs and floor decals. The rules are in docs/render.md,
//! "Sloped floors" and "Floors and ceilings".

const std = @import("std");

const math = @import("math.zig");
const raster = @import("raster.zig");
const walls = @import("walls.zig");

/// Pixels per block of a sloped run: one divide per block.
const block = 16;

/// A sloped run's texture position at its first pixel, as fractions that
/// change with the screen column: u / denominator and v / denominator give
/// the texture position, `numerator / denominator` the depth ratio.
pub const Perspective = struct {
    numerator: f32,
    derivative: f32,
    u_offset: f32,
    v_offset: f32,
    u_axis: f32,
    v_axis: f32,
    denominator_step: f32,
    u: f32,
    v: f32,
    denominator: f32,
    /// 1 / denominator.
    inverse: f32,
};

/// Draws a sloped run left to right, in blocks of 16 pixels. At each
/// block's first pixel the texture position is worked out exactly and its
/// step from the slope there; inside the block it moves by that step. Full
/// blocks step packed, like scalar flat runs; the last 1 to 16 pixels step
/// both coordinates apart. `light_scale` turns the depth ratio into the
/// light's distance.
pub fn perspective(
    destination: []u8,
    texels: []const u8,
    start: Perspective,
    lighting: ?walls.Lighting,
    light_scale: f32,
) !void {
    if (texels.len < 4096) return error.UnsupportedSlopeTextureSize;

    var at = start;
    var done: usize = 0;

    while (done < destination.len) {
        const ratio = math.mul(at.numerator, at.inverse);
        const change = math.mul(at.derivative, math.mul(at.inverse, at.inverse));
        const translation = if (lighting) |light|
            try light.planeTable(math.fixed(math.mul(light_scale, ratio)))
        else
            null;
        const u = math.fixed(math.sub(math.mul(at.u, ratio), at.u_offset));
        const du = math.fixed(math.add(math.mul(at.u_axis, ratio), math.mul(math.add(at.u_axis, at.u), change)));
        const v = math.fixed(math.sub(math.mul(at.v, ratio), at.v_offset));
        const dv = math.fixed(math.add(math.mul(math.add(at.v_axis, at.v), change), math.mul(at.v_axis, ratio)));

        // On to the next block's first pixel.
        at.u = math.add(at.u, math.mul(at.u_axis, block));
        at.v = math.add(at.v, math.mul(at.v_axis, block));
        at.denominator = math.add(math.mul(at.denominator_step, block), at.denominator);

        const pixels = destination[done..];

        if (pixels.len > block) {
            at.inverse = math.div(1.0, at.denominator);

            var walk = raster.PackedWalk.init(u, v, du, dv);

            for (pixels[0..block]) |*pixel| {
                pixel.* = raster.shade(texels[walk.texel()], translation);
                walk.step();
            }

            done += block;
        } else {
            var walk = raster.SeparateWalk.init(u, v, du, dv);

            for (pixels) |*pixel| {
                pixel.* = raster.shade(texels[walk.texel()], translation);
                walk.step();
            }

            done = destination.len;
        }
    }
}

/// A floor or ceiling decal over a run, drawn right to left. Decals use a
/// 128-wide texture layout and show only where both coordinates are between
/// 0 and the decal's width (its height limit is its width too). Color 0
/// isn't drawn.
pub fn overlay(
    destination: []u8,
    texels: []const u8,
    width: usize,
    start: raster.SpanCoordinates,
    translation: ?*const [256]u8,
) !void {
    if (width > 32767) return error.UnsupportedPlaneOverlaySize;

    const limit: i32 = @as(i32, @intCast(width)) << 16;
    var u = start.u;
    var v = start.v;
    var i = destination.len;

    while (i > 0) {
        i -= 1;

        if (u >= 0 and u < limit and v >= 0 and v < limit) {
            const across: usize = @intCast((u >> 16) & 127);
            const down: usize = @intCast((v >> 16) & 127);
            const index = across + down * 128;

            if (index >= texels.len) return error.InvalidPlaneOverlayExtent;

            const color = texels[index];

            if (color != 0) destination[i] = raster.shade(color, translation);
        }

        u +%= start.du;
        v +%= start.dv;
    }
}

test "slope kernels preserve perspective correction, lighting and final-block arithmetic" {
    var texels: [4096]u8 = undefined;

    for (&texels, 0..) |*value, i| value.* = @intCast((i % 64) * 3 + i / 64);

    const initial = Perspective{
        .numerator = 17.3,
        .derivative = -0.346,
        .u_offset = 2.3,
        .v_offset = -4.7,
        .u_axis = 0.121,
        .v_axis = -0.093,
        .denominator_step = 0.02,
        .u = 12.3125,
        .v = -1.1875,
        .denominator = 2.5,
        .inverse = 0.4,
    };

    var pixels: [49]u8 = undefined;

    try perspective(&pixels, &texels, initial, null, 40);
    var expected: [49]u8 = undefined;
    _ = try std.fmt.hexToBytes(
        &expected,
        "7274747373727271737372727171707273727271717170707272717170706f6f6f6f7271717070706f6f6f6e7171707070",
    );

    try std.testing.expectEqualSlices(u8, &expected, &pixels);
    var colors: [8192]u8 = undefined;

    for (&colors, 0..) |*value, i| value.* = @truncate(i % 256 + i / 256);

    const light = walls.Lighting{
        .force_depth = 0,
        .depth_bias = 0,
        .depth_strength = 0,
        .ambient_bias = 0,
        .ambient = 18,
        .ambient_min = 0,
        .color_map = &colors,
        .depth_map = null,
    };

    try perspective(&pixels, &texels, initial, light, 40);
    _ = try std.fmt.hexToBytes(
        &expected,
        "91939392929191909292919190908f919291919090908f8f919190908f8f8e8e8e8e9190908f8f8f8e8e8e8d90908f8f8f",
    );

    try std.testing.expectEqualSlices(u8, &expected, &pixels);

    const boundary = Perspective{
        .numerator = 1,
        .derivative = 0,
        .u_offset = 0,
        .v_offset = 0,
        .u_axis = 63.0 / 65536.0,
        .v_axis = 65.0 / 65536.0,
        .denominator_step = 0,
        .u = @as(f32, 0x003fffc0) / 65536.0,
        .v = @as(f32, 0x003fffff) / 65536.0,
        .denominator = 1,
        .inverse = 1,
    };

    var short: [16]u8 = undefined;
    var long: [17]u8 = undefined;

    try perspective(&short, &texels, boundary, null, 1);
    try perspective(&long, &texels, boundary, null, 1);

    try std.testing.expectEqualSlices(
        u8,
        &.{ 252, 189, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        &short,
    );

    try std.testing.expectEqualSlices(
        u8,
        &.{ 252, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        &long,
    );
}

test "plane decals use 128 stride, clip signed coordinates and retain zero" {
    var texels: [128 * 128]u8 = @splat(0);

    texels[128 + 1] = 7;
    texels[128 + 2] = 9;

    var pixels: [5]u8 = @splat(99);
    try overlay(&pixels, &texels, 128, .{ .u = -65536, .v = 65536, .du = 65536, .dv = 0 }, null);
    try std.testing.expectEqualSlices(u8, &.{ 99, 9, 7, 99, 99 }, &pixels);
}
