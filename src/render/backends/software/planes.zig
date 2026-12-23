//! Floors and ceilings: the scan conversion and the water distortion on
//! top of it.
//!
//! Only the two ends of a span are clipped; central rows keep the endpoints
//! they came in with, because the callers have already bounded them. Water
//! texels come from the distorted copy when the preceding pass asked for
//! it.

const std = @import("std");

const level = @import("../../../assets/level.zig");
const texture = @import("../../../assets/texture.zig");
const bits = @import("../../../util/bits.zig");
const scene = @import("../../scene.zig");
const camera = @import("camera.zig");
const math = @import("math.zig");
const kernels = @import("plane_raster.zig");
const raster = @import("raster.zig");
const walls = @import("walls.zig");
const StepRecorder = @import("StepRecorder.zig");

pub const Side = enum { ceiling, floor };

pub const Span = struct { left: i32, right: i32 };

pub const ClipWindow = struct {
    left: i32,
    right: i32,
    top: i32,
    bottom: i32,
    inner_top: i32,
    inner_bottom: i32,
    top_clip: []const i16,
    bottom_clip: []const i16,

    pub fn clip(self: ClipWindow, span: *Span, y: i32) !void {
        var left = span.left;
        var right = span.right;
        if (self.right < left or right < self.left) {
            span.left = right +% 1;
            return;
        }

        if (left < self.left) left = self.left;

        if (self.right < right) right = self.right;

        const check_top = y < self.inner_top;
        const check_bottom = self.inner_bottom < y;
        if (!check_top and !check_bottom) return;

        while (left <= right and try self.outside(left, y, check_top, check_bottom)) left += 1;

        span.left = left;
        if (right < left) return;

        while (left <= right and try self.outside(right, y, check_top, check_bottom)) right -= 1;

        span.right = right;
    }

    fn outside(self: ClipWindow, x: i32, y: i32, top: bool, bottom: bool) !bool {
        if (x < 0 or x >= self.top_clip.len or x >= self.bottom_clip.len) return error.InvalidPlaneClip;
        const index: usize = @intCast(x);

        return (top and y < self.top_clip[index]) or (bottom and self.bottom_clip[index] < y);
    }
};

pub const Context = struct {
    pixels: []u8,
    view: *const camera.View,
    angles: *const camera.Angles,
    textures: []const texture.Texture,
    window: ClipWindow,
    edges: []const walls.Edge,
    top_y: []const i32,
    bottom_y: []const i32,
    top_limit: i32,
    bottom_limit: i32,
    lighting: walls.Lighting,
    arithmetic: raster.SpanArithmetic,
    /// Where each open floor or ceiling row run started, one per view row.
    row_starts: []i32,
    /// Set only by the tool that records the drawing order for docs/render.
    steps: ?*StepRecorder = null,
};

const FlatMapping = struct {
    u_constant: f32,
    v_constant: f32,
    u_step: f32,
    v_step: f32,
    u_offset: f32,
    v_offset: f32,

    fn init(
        view: *const camera.View,
        angles: *const camera.Angles,
        height_delta: f32,
        offset: level.Vec2,
        angle: i16,
    ) FlatMapping {
        const combined = angles.sinCos(0 -% (view.yaw +% angle));
        const rotation = angles.sinCos(angle);
        const x = math.sub(view.x, offset.x);
        const z = math.sub(offset.z, view.z);
        const scaled_height = math.mul(height_delta, view.focal);

        return .{
            .u_constant = math.mul(math.mul(combined.cos, scaled_height), 8.0),
            .v_constant = math.mul(math.mul(combined.sin, scaled_height), 8.0),
            .u_step = math.mul(math.mul(height_delta, combined.sin), -8.0),
            .v_step = math.mul(math.mul(height_delta, combined.cos), -8.0),
            .u_offset = math.mul(
                math.add(math.mul(z, rotation.cos), math.mul(x, rotation.sin)),
                8.0,
            ),
            .v_offset = math.mul(
                math.sub(math.mul(rotation.cos, x), math.mul(rotation.sin, z)),
                8.0,
            ),
        };
    }

    fn coordinates(self: FlatMapping, x: f32, reciprocal: f32) raster.SpanCoordinates {
        return .{
            .u = math.fixed(
                math.sub(
                    math.mul(math.sub(self.u_constant, math.mul(x, self.u_step)), reciprocal),
                    self.u_offset,
                ),
            ),
            .v = math.fixed(
                math.sub(
                    math.mul(math.add(math.mul(self.v_step, x), self.v_constant), reciprocal),
                    self.v_offset,
                ),
            ),
            .du = math.fixed(math.mul(self.u_step, reciprocal)),
            .dv = math.fixed(-math.mul(self.v_step, reciprocal)),
        };
    }
};

/// Finds a floor's or ceiling's row runs in one pass across the window's
/// columns. Each column covers the rows from the window's edge up to a
/// limit; a row's run opens at the first column that reaches it and closes
/// at the last one before the plane pulls back past it.
///
/// Where a wall's outline crosses a row, the outline's slope decides more
/// than the column values do. Where the plane grows to the right (an
/// opening outline), a row once reached stays reached to the outline's end,
/// the window's last column always counts as reached, a run breaks where the
/// outline starts, and columns before it count as not reached. Where the
/// plane shrinks (a closing outline), a row once missed stays missed to the
/// outline's end, the window's last column never counts, and columns before
/// it count as reached.
const Runs = struct {
    ctx: Context,
    side: Side,
    step_kind: StepRecorder.Kind,
    first_row: i32,
    last_row: i32,

    const Outline = enum { opening, closing, level };

    fn init(ctx: Context, side: Side, sloped: bool) Runs {
        return .{
            .ctx = ctx,
            .side = side,
            .step_kind = switch (side) {
                .ceiling => if (sloped) .ceiling_slope else .ceiling_flat,
                .floor => if (sloped) .floor_slope else .floor_flat,
            },
            .first_row = if (side == .ceiling) ctx.window.top else ctx.bottom_limit,
            .last_row = if (side == .ceiling) ctx.top_limit else ctx.window.bottom,
        };
    }

    /// Hands every run, cut back at its ends to the window, to `drawer.span`.
    fn draw(self: Runs, drawer: anytype) !void {
        if (self.last_row < self.first_row) return;

        const count: usize = @intCast(@as(i64, self.last_row) - self.first_row + 1);
        if (count > self.ctx.row_starts.len) return error.PlaneRowsExceedWorkspace;

        const starts = self.ctx.row_starts[0..count];
        const edges = self.ctx.edges;
        var open: usize = 0;
        var index: usize = 0;
        // The furthest (opening) or nearest (closing) value of the current
        // outline's columns so far.
        var running: i64 = 0;
        var x = self.ctx.window.left;

        while (x <= self.ctx.window.right) : (x += 1) {
            while (index < edges.len and edges[index].right < x) index += 1;

            var covered: usize = 0;

            if (index < edges.len) {
                const edge = edges[index];
                const shape = self.outline(edge);
                var value: i64 = undefined;

                if (x < edge.left) {
                    value = if (shape == .closing) self.reached() else self.missed();
                } else {
                    value = try self.column(x);

                    if (x == edge.left) {
                        running = value;
                        if (shape == .opening) try self.breakRuns(drawer, edge, starts[0..open], x);
                    } else running = switch (shape) {
                        .opening => self.further(running, value),
                        .closing => self.nearer(running, value),
                        .level => value,
                    };

                    value = if (x == self.ctx.window.right) switch (shape) {
                        .opening => self.reached(),
                        .closing => self.missed(),
                        .level => running,
                    } else running;
                }

                covered = self.depth(self.limit(edge, value), count);
            }

            if (covered < open) {
                for (covered..open) |depth_index| try self.close(
                    drawer,
                    depth_index,
                    starts[depth_index],
                    x - 1,
                );
            } else for (open..covered) |depth_index| {
                starts[depth_index] = x;
            }

            open = covered;
        }

        for (0..open) |depth_index| try self.close(
            drawer,
            depth_index,
            starts[depth_index],
            self.ctx.window.right,
        );
    }

    /// Whether the plane grows or shrinks to the right behind `edge`, from
    /// the sign bits of the outline's step.
    fn outline(self: Runs, edge: walls.Edge) Outline {
        const step = if (self.side == .ceiling) edge.top_step else -edge.bottom_step;
        if (math.signedBits(step) >= 1) return .opening;
        if (math.unsignedBits(step) >= 0x80000001) return .closing;

        return .level;
    }

    /// Ends the open runs of the rows `edge` crosses just before its first
    /// column; they start again there if the plane still covers them.
    fn breakRuns(self: Runs, drawer: anytype, edge: walls.Edge, starts: []i32, x: i32) !void {
        const first: i64, const last: i64 = if (self.side == .ceiling)
            .{ @as(i64, edge.top_min) - self.first_row, @as(i64, edge.top_max) - 1 - self.first_row }
        else
            .{ @as(i64, self.last_row) - edge.bottom_max, @as(i64, self.last_row) - edge.bottom_min - 1 };

        var depth_index = @max(first, 0);

        while (depth_index <= last and depth_index < starts.len) : (depth_index += 1) {
            const at: usize = @intCast(depth_index);
            try self.close(drawer, at, starts[at], x - 1);
            starts[at] = x;
        }
    }

    fn column(self: Runs, x: i32) !i64 {
        const values = if (self.side == .ceiling) self.ctx.top_y else self.ctx.bottom_y;
        if (x < 0 or x >= values.len) return error.InvalidPlaneEdgeColumn;

        return values[@intCast(x)];
    }

    /// A column value past every row the plane can have, and one short of
    /// all of them.
    fn reached(self: Runs) i64 {
        return if (self.side == .ceiling) std.math.maxInt(i32) + 1 else std.math.minInt(i32) - 1;
    }

    fn missed(self: Runs) i64 {
        return if (self.side == .ceiling) std.math.minInt(i32) - 1 else std.math.maxInt(i32) + 1;
    }

    fn further(self: Runs, a: i64, b: i64) i64 {
        return if (self.side == .ceiling) @max(a, b) else @min(a, b);
    }

    fn nearer(self: Runs, a: i64, b: i64) i64 {
        return if (self.side == .ceiling) @min(a, b) else @max(a, b);
    }

    /// The row the plane reaches behind `edge` for a column value: the last
    /// ceiling row, or the first floor row. Rows the outline clears at both
    /// ends always belong to the plane, rows it covers at both ends never
    /// do, and in between the value decides.
    fn limit(self: Runs, edge: walls.Edge, value: i64) i64 {
        return switch (self.side) {
            .ceiling => @max(@as(i64, edge.top_min) - 1, @min(@as(i64, edge.top_max) - 1, value)),
            .floor => @min(
                @as(i64, edge.bottom_max) + 1,
                @max(@as(i64, edge.bottom_min) + 1, value),
            ),
        };
    }

    /// How many of the plane's rows a column covers, counted from the
    /// window's edge: down from the top for a ceiling, up from the bottom
    /// for a floor.
    fn depth(self: Runs, row_limit: i64, count: usize) usize {
        const covered = if (self.side == .ceiling)
            row_limit - self.first_row + 1
        else
            @as(i64, self.last_row) - row_limit + 1;

        return @intCast(std.math.clamp(covered, 0, @as(i64, @intCast(count))));
    }

    fn close(self: Runs, drawer: anytype, depth_index: usize, left: i32, right: i32) !void {
        const offset: i32 = @intCast(depth_index);
        const row = if (self.side == .ceiling) self.first_row + offset else self.last_row - offset;
        if (right < left) return;

        var span = Span{ .left = left, .right = right };

        try self.ctx.window.clip(&span, row);
        if (span.right < span.left) return;

        try drawer.span(row, span);

        if (self.ctx.steps) |steps| steps.row(self.step_kind, row);
    }
};

pub fn draw(
    ctx: Context,
    sector: *const level.Sector,
    side: Side,
    slope: ?scene.Slope,
    override_texels: ?[]const u8,
) !void {
    const sky = if (side == .ceiling) sector.flags.sky_ceiling else sector.flags.sky_floor;
    const sloped = if (side == .ceiling) sector.flags.sloped_ceiling else sector.flags.sloped_floor;
    if (sky) return drawSky(ctx, sector, side);
    if (sloped) return drawSlope(
        ctx,
        sector,
        side,
        slope orelse return error.MissingSlopePlane,
        override_texels,
    );

    return drawFlat(ctx, sector, side, override_texels);
}

fn getTexture(ctx: Context, index: i32) !*const texture.Texture {
    if (index < 0 or index >= ctx.textures.len) return error.InvalidPlaneTexture;

    return &ctx.textures[@intCast(index)];
}

fn destination(ctx: Context, span: Span, y: i32) ![]u8 {
    if (y < 0 or y >= ctx.view.height or span.left < 0 or span.right >= ctx.view.width or span.right < span.left)
        return error.PlaneRasterBounds;

    const offset: usize = @intCast(y * ctx.view.width + span.left);
    const count: usize = @intCast(span.right - span.left + 1);
    if (offset > ctx.pixels.len or count > ctx.pixels.len - offset) return error.PlaneRasterBounds;

    return ctx.pixels[offset..][0..count];
}

fn drawFlat(
    ctx: Context,
    sector: *const level.Sector,
    side: Side,
    override_texels: ?[]const u8,
) !void {
    const plane = if (side == .ceiling) sector.ceiling else sector.floor;

    if (side == .ceiling) {
        if (!(ctx.view.y <= plane.height)) return;
    } else if (!(plane.height <= ctx.view.y)) return;

    const tex = try getTexture(ctx, plane.texture);
    const height_delta = -math.sub(plane.height, ctx.view.y);
    const height_focal = math.mul(height_delta, ctx.view.focal);
    const mapping = FlatMapping.init(ctx.view, ctx.angles, height_delta, plane.offset, plane.angle);
    const overlay = if (side == .ceiling) sector.ceiling_overlay else sector.floor_overlay;
    const overlay_texture = if (overlay.texture >= 0) try getTexture(
        ctx,
        overlay.texture,
    ) else null;

    const overlay_mapping = FlatMapping.init(
        ctx.view,
        ctx.angles,
        height_delta,
        overlay.offset,
        overlay.angle,
    );

    const runs = Runs.init(ctx, side, false);

    // Every row in the range needs a distance, even one no run reaches.
    if (runs.first_row <= runs.last_row) {
        _ = try rowReciprocal(ctx.view, runs.first_row);
        _ = try rowReciprocal(ctx.view, runs.last_row);
    }

    const Drawer = struct {
        ctx: Context,
        texels: []const u8,
        mapping: FlatMapping,
        overlay_texture: ?*const texture.Texture,
        overlay_mapping: FlatMapping,
        height_focal: f32,
        full_bright: bool,

        fn span(self: @This(), y: i32, run: Span) !void {
            const reciprocal = try rowReciprocal(self.ctx.view, y);
            const pixels = try destination(self.ctx, run, y);
            const x: f32 = @floatFromInt(run.right - self.ctx.view.center_x);
            const translation = if (self.full_bright)
                null
            else
                try self.ctx.lighting.planeTable(math.fixed(math.mul(reciprocal, self.height_focal)));

            try raster.span64(
                pixels,
                self.texels,
                self.mapping.coordinates(x, reciprocal),
                self.ctx.arithmetic,
                translation,
            );

            if (self.overlay_texture) |overlay_tex|
                try kernels.overlay(
                    pixels,
                    overlay_tex.pixels,
                    overlay_tex.width,
                    self.overlay_mapping.coordinates(x, reciprocal),
                    translation,
                );
        }
    };

    try runs.draw(Drawer{
        .ctx = ctx,
        .texels = override_texels orelse tex.pixels,
        .mapping = mapping,
        .overlay_texture = overlay_texture,
        .overlay_mapping = overlay_mapping,
        .height_focal = height_focal,
        .full_bright = side == .floor and sector.flags.full_bright_floor,
    });
}

/// One over a screen row's distance from the horizon, from the view's table.
fn rowReciprocal(view: *const camera.View, y: i32) !f32 {
    const index = @as(i64, y) - view.horizon + view.center_y + @as(i64, view.height) * 16;
    if (index < 0 or index >= view.row_reciprocal.len) return error.InvalidPlaneProjection;

    return view.row_reciprocal[@intCast(index)];
}

fn drawSlope(
    ctx: Context,
    sector: *const level.Sector,
    side: Side,
    slope: scene.Slope,
    override_texels: ?[]const u8,
) !void {
    const view = ctx.view;
    const distance = math.add(
        math.sub(
            math.add(math.mul(slope.coeff_z, view.z), math.mul(slope.coeff_x, view.x)),
            slope.constant,
        ),
        view.y,
    );

    if (side == .ceiling) {
        if (!(distance <= 0)) return;
    } else if (!(0 <= distance)) return;

    const plane = if (side == .ceiling) sector.ceiling else sector.floor;
    const tex = try getTexture(ctx, plane.texture);
    const mapping = SlopeMapping.init(view, slope, plane.offset);
    const lighting: ?walls.Lighting = if (ctx.lighting.color_map == null or (side == .floor and sector.flags.full_bright_floor)) null else ctx.lighting;
    const Drawer = struct {
        ctx: Context,
        texels: []const u8,
        lighting: ?walls.Lighting,
        mapping: SlopeMapping,

        fn span(self: @This(), y: i32, run: Span) !void {
            try kernels.perspective(
                try destination(self.ctx, run, y),
                self.texels,
                self.mapping.at(self.ctx.view, run.left, y),
                self.lighting,
                math.mul(self.ctx.view.focal, 0.125),
            );
        }
    };

    try Runs.init(ctx, side, true).draw(Drawer{
        .ctx = ctx,
        .texels = override_texels orelse tex.pixels,
        .lighting = lighting,
        .mapping = mapping,
    });
}

/// A sloped plane's texture axes and depth turned to the camera. A screen
/// point's texture position is (u / d, v / d) and its depth ratio
/// numerator / d, where u, v and d change linearly across the screen.
const SlopeMapping = struct {
    u_axis: f32,
    u_forward: f32,
    u_rise: f32,
    u_offset: f32,
    v_axis: f32,
    v_forward: f32,
    v_rise: f32,
    v_offset: f32,
    denominator_step: f32,
    denominator_forward: f32,
    numerator: f32,
    derivative: f32,

    fn init(view: *const camera.View, slope: scene.Slope, offset: level.Vec2) SlopeMapping {
        const sine = view.sin_yaw;
        const cosine = view.cos_yaw;
        const u_axis = math.add(math.mul(sine, slope.u_axis.z), math.mul(cosine, slope.u_axis.x));
        const u_forward = math.sub(math.mul(cosine, slope.u_axis.z), math.mul(sine, slope.u_axis.x));
        const v_axis = math.add(math.mul(sine, slope.v_axis.z), math.mul(cosine, slope.v_axis.x));
        const v_forward = math.sub(math.mul(cosine, slope.v_axis.z), math.mul(sine, slope.v_axis.x));
        const denominator_step = math.add(math.mul(sine, slope.coeff_z), math.mul(cosine, slope.coeff_x));
        const denominator_forward = math.sub(math.mul(slope.coeff_z, cosine), math.mul(sine, slope.coeff_x));
        // The plane's origin in camera space.
        const world_z = math.sub(slope.origin.z, view.z);
        const world_x = math.sub(slope.origin.x, view.x);
        const local_x = math.add(math.mul(sine, world_z), math.mul(cosine, world_x));
        const local_y = math.sub(slope.origin.y, view.y);
        const local_z = math.sub(math.mul(world_z, cosine), math.mul(sine, world_x));
        // Sums keep their grouping: with truncating arithmetic another
        // grouping can change the last bit.
        const u_offset = math.mul(math.add(math.add(
            math.add(math.mul(local_z, u_forward), math.mul(u_axis, local_x)),
            math.mul(slope.u_axis.y, local_y),
        ), offset.x), 8.0);
        const v_offset = math.mul(math.add(math.add(
            math.add(math.mul(v_forward, local_z), math.mul(v_axis, local_x)),
            math.mul(slope.v_axis.y, local_y),
        ), offset.z), 8.0);
        const numerator = math.mul(math.add(
            math.add(math.mul(local_x, denominator_step), math.mul(denominator_forward, local_z)),
            local_y,
        ), 8.0);

        return .{
            .u_axis = u_axis,
            .u_forward = u_forward,
            .u_rise = slope.u_axis.y,
            .u_offset = u_offset,
            .v_axis = v_axis,
            .v_forward = v_forward,
            .v_rise = slope.v_axis.y,
            .v_offset = v_offset,
            .denominator_step = denominator_step,
            .denominator_forward = denominator_forward,
            .numerator = numerator,
            .derivative = -math.mul(numerator, denominator_step),
        };
    }

    /// The perspective state at screen column `left` of row `y`.
    fn at(self: SlopeMapping, view: *const camera.View, left: i32, y: i32) kernels.Perspective {
        const x: f32 = @floatFromInt(left - view.center_x);
        const row: f32 = @floatFromInt(view.horizon - y);
        const denominator = math.add(
            math.add(math.mul(self.denominator_step, x), math.mul(view.focal, self.denominator_forward)),
            row,
        );

        return .{
            .numerator = self.numerator,
            .derivative = self.derivative,
            .u_offset = self.u_offset,
            .v_offset = self.v_offset,
            .u_axis = self.u_axis,
            .v_axis = self.v_axis,
            .denominator_step = self.denominator_step,
            .u = math.add(
                math.add(math.mul(self.u_axis, x), math.mul(view.focal, self.u_forward)),
                math.mul(self.u_rise, row),
            ),
            .v = math.add(
                math.add(math.mul(view.focal, self.v_forward), math.mul(row, self.v_rise)),
                math.mul(x, self.v_axis),
            ),
            .denominator = denominator,
            .inverse = math.div(1.0, denominator),
        };
    }
};

fn drawSky(ctx: Context, sector: *const level.Sector, side: Side) !void {
    const view = ctx.view;
    const plane = if (side == .ceiling) sector.ceiling else sector.floor;
    const tex = try getTexture(ctx, plane.texture);
    const horizon_clip = sector.flags.sky_to_horizon;

    if (!horizon_clip) {
        if (side == .ceiling and ctx.window.top > ctx.top_limit) return;
        if (side == .floor and ctx.bottom_limit > ctx.window.bottom) return;
    }

    if (tex.width == 0 or tex.height == 0 or tex.height > 65536) return error.InvalidSkyTexture;

    const width_mask: u32 = @intCast(tex.width - 1);
    const height_mask: u32 = @intCast(tex.height - 1);
    const du = math.fixed(math.add(plane.offset.x, view.sky_yaw));
    const dv = math.fixed(view.sky_scale);
    var x = ctx.window.left;

    while (x <= ctx.window.right) : (x += 1) {
        if (x < 0 or x >= ctx.window.top_clip.len or x >= ctx.window.bottom_clip.len or x >= view.sky_angle.len or x >= ctx.top_y.len or x >= ctx.bottom_y.len)
            return error.InvalidSkyWindow;

        const index: usize = @intCast(x);
        const top: i32 = if (side == .ceiling) ctx.window.top_clip[index] else @max(
            if (horizon_clip) view.horizon else ctx.bottom_y[index],
            ctx.window.top_clip[index],
        );

        const bottom: i32 = if (side == .floor) ctx.window.bottom_clip[index] else @min(
            if (horizon_clip) view.horizon - 1 else ctx.top_y[index],
            ctx.window.bottom_clip[index],
        );

        if (bottom < top) continue;

        const delta: f32 = if (side == .ceiling and !horizon_clip) @floatFromInt(
            bottom - view.center_y,
        ) else math.mul(@as(f32, @floatFromInt((bottom -% view.center_y) *% 65536)), 0x1p-16);

        var vertical = math.add(math.mul(delta, view.sky_scale), @floatFromInt(view.center_y));

        if (horizon_clip) {
            vertical = math.add(math.add(vertical, plane.offset.z), view.sky_pitch);
        } else vertical = math.add(math.add(vertical, view.sky_pitch), plane.offset.z);

        const v = @as(i32, @bitCast(height_mask *% 65536)) -% math.fixed(vertical);
        const column_bits: u32 = @bitCast((view.sky_angle[index] +% du) >> 16);
        const column = (column_bits & width_mask) << tex.height_shift;
        if (column > tex.pixels.len or tex.height > tex.pixels.len - column) return error.InvalidSkyTextureColumn;
        if (top < 0 or bottom >= view.height) return error.SkyRasterBounds;

        try raster.column(ctx.pixels, .{
            .top = @intCast(top * view.width + x),
            .stride = @intCast(view.width),
            .count = @intCast(bottom - top + 1),
            .texels = tex.pixels[column..][0..tex.height],
            .mask = height_mask,
            .v = v,
            .dv = dv,
        }, null);

        if (ctx.steps) |steps| steps.column(if (side == .ceiling) .ceiling_sky else .floor_sky, index);
    }
}

test "flat, sloped and sky planes match isolated reference frames" {
    const allocator = std.testing.allocator;
    const angles = camera.Angles.init();
    var view = try camera.View.init(allocator, &angles, 64, 48);
    defer view.deinit(allocator);

    view.setPose(&angles, 1.5, 2.5, -4, 1000, 0);
    var texels: [4096]u8 = undefined;

    for (&texels, 0..) |*value, i| value.* = @intCast((i % 64) * 3 + i / 64);

    const textures = [_]texture.Texture{
        .{
            .width = 64,
            .height = 64,
            .pixels = &texels,
            .height_shift = 6,
            .flags = .{ .width_power_of_two = true, .height_power_of_two = true },
        },
    };

    var sector: level.Sector = undefined;

    sector.ceiling = .{
        .height = 10,
        .texture = 0,
        .offset = .{ .x = -2.5, .z = -1.5 },
        .angle = -713,
    };

    sector.floor = .{
        .height = 0,
        .texture = 0,
        .offset = .{ .x = 1.25, .z = 3.75 },
        .angle = 312,
    };

    sector.floor_overlay = .{ .texture = -1, .offset = .{ .x = 0, .z = 0 }, .angle = 0 };
    sector.ceiling_overlay = sector.floor_overlay;

    var hinge: level.Wall = undefined;

    hinge.v1 = 0;
    hinge.v2 = 1;

    var hinges = [_]level.Wall{hinge};
    var vertices = [_]level.Vec2{ .{ .x = 0.5, .z = -3 }, .{ .x = 0.5, .z = 3 } };

    sector.vertices = &vertices;
    sector.walls = &hinges;
    sector.floor.slope = .{ .sector = 0, .wall = 0, .angle = 512 };
    sector.ceiling.slope = sector.floor.slope;

    var top: [64]i32 = undefined;
    var bottom: [64]i32 = undefined;
    var top_clip: [64]i16 = undefined;
    var bottom_clip: [64]i16 = undefined;

    for (0..64) |x| {
        top[x] = @intCast(16 + x / 8);
        bottom[x] = @intFromFloat(32.0 - @as(f32, @floatFromInt(x)) * 0.125);
        top_clip[x] = @intCast(x % 5);
        bottom_clip[x] = @intCast(47 - x % 5);
    }

    const edges = [_]walls.Edge{
        walls.Edge.between(
            .{ .first = 16, .last = 23.875, .step = 0.125, .start = 16 },
            .{ .first = 32, .last = 24.125, .step = -0.125, .start = 32 },
            0,
            64,
            false,
        ),
    };

    var pixels: [64 * 48]u8 = undefined;
    var row_starts: [48]i32 = undefined;
    const ctx = Context{
        .pixels = &pixels,
        .view = &view,
        .angles = &angles,
        .textures = &textures,
        .window = .{
            .left = 0,
            .right = 63,
            .top = 0,
            .bottom = 47,
            .inner_top = 4,
            .inner_bottom = 43,
            .top_clip = &top_clip,
            .bottom_clip = &bottom_clip,
        },
        .edges = &edges,
        .top_y = &top,
        .bottom_y = &bottom,
        .top_limit = 22,
        .bottom_limit = 25,
        .lighting = .{
            .force_depth = 0,
            .depth_bias = 0,
            .depth_strength = 0,
            .ambient_bias = 0,
            .ambient = 0,
            .ambient_min = 0,
            .color_map = null,
            .depth_map = null,
        },
        .arithmetic = .scalar,
        .row_starts = &row_starts,
    };

    const cases = .{
        .{
            Side.ceiling,
            @as(u32, 0),
            "2c7be00c5d7e4ea196b812dbf860358410a112d46074e22c2a2666310c29dcc8",
        },
        .{
            Side.floor,
            @as(u32, 0),
            "72f587565290aef0dd39349a2182fd5cc874c8333e05a9fec5c189387ea36ea2",
        },
        .{
            Side.ceiling,
            @as(u32, 1),
            "0150829c022efa6317dd0aa6a00aa93075cac48cefaa53f78c7bd8892a93d185",
        },
        .{
            Side.floor,
            @as(u32, 2),
            "e4b79568c57193712f0d371c4020728f172634fde9e3a5c0cba9394f42457601",
        },
        .{
            Side.ceiling,
            @as(u32, 17),
            "9da7a9838a127dd95a99adc08ed107f23e9ece7b3c494766ac925ac1d2b62be0",
        },
        .{
            Side.floor,
            @as(u32, 18),
            "233bc46f9eaa1d871b37c6448235742c6c411dfdeeb7533a76317ce46e1f52bf",
        },
        .{
            Side.floor,
            @as(u32, 0x40000000),
            "d2ce77efee70b973b705dcde44f3d4bc49b2e63a14b8eccee2d65ccc10f5d8bf",
        },
        .{
            Side.ceiling,
            @as(u32, 0x80000000),
            "45575a045050f62daf3a47e3fbcb3bf49d62bf2d5c453f3808894b95a89f7f45",
        },
    };

    inline for (cases) |case| {
        @memset(&pixels, 99);
        sector.flags = @import("../../../util/bits.zig").from(level.SectorFlags, case[1]);

        var sectors = [_]level.Sector{sector};
        var geometry: level.Level = undefined;

        geometry.sectors = &sectors;
        const slope: ?scene.Slope = if (case[1] & 0xc0000000 != 0)
            try scene.Slope.init(
                &geometry,
                0,
                if (case[0] == .ceiling) sector.ceiling else sector.floor,
                &angles,
            )
        else
            null;

        try draw(ctx, &sector, case[0], slope, null);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(&pixels, &digest, .{});
        var expected: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&expected, case[2]);
        try std.testing.expectEqualSlices(u8, &expected, &digest);
    }
}
