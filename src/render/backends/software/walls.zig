//! Wall columns: draws one room's walls a screen column at a time and leaves
//! behind what the rest of the frame needs: the floor and ceiling outlines,
//! the windows into the rooms behind openings, and each column's depth.
//!
//! Every kind of wall goes through one routine. A wall is up to four lines
//! on screen: this room's ceiling and floor, and, for an opening, the
//! neighbour's ceiling and floor. A solid wall is textured between the first
//! two; an opening may have a strip above it and one below it. The rules are
//! in docs/render.md, "Wall columns".

const std = @import("std");

const level = @import("../../../assets/level.zig");
const texture = @import("../../../assets/texture.zig");
const fixtures = @import("../../../testing/fixtures.zig");
const StepRecorder = @import("StepRecorder.zig");
const camera = @import("camera.zig");
const math = @import("math.zig");
const projection = @import("projection.zig");
const raster = @import("raster.zig");

/// Wall outlines (floor and ceiling edges) kept per frame.
pub const max_edges = 1384;
/// Windows into neighbouring rooms kept per frame, and per room.
pub const max_frame_windows = 1128;
pub const max_room_windows = 60;
/// Depth strips kept per screen column.
pub const strips_per_column = 30;

/// Below this change in height from one end to the other, a wall part's
/// texture height is taken as the same all along it (about 0.0001).
const even_height: f32 = @bitCast(@as(u32, 0x38d1b716));
/// One texel row in 16.16 fixed point.
const fixed_unit: f32 = 1.0 / 65536.0;

/// One straight line across a wall's columns, in screen rows: one of the
/// wall's outlines. `first` and `last` are its rows at the wall's full
/// (uncut) left and right columns; `start` is its row at the first visible
/// column, and it moves by `step` per column.
pub const Line = struct {
    first: f32,
    last: f32,
    step: f32,
    start: f32,

    /// The line of a height that is `h1` at the wall's first end and `h2`
    /// at its second.
    fn across(view: *const camera.View, wall: projection.ProjectedWall, h1: f32, h2: f32) Line {
        const first = rowOf(view, h1, wall.z1);
        const last = rowOf(view, h2, wall.z2);
        const step = if (wall.left == wall.right)
            0
        else
            math.mul(math.sub(last, first), math.div(1, float(wall.right - wall.left)));

        return .{ .first = first, .last = last, .step = step, .start = startAt(wall, first, step) };
    }

    /// A line that stays on one row, such as the view's edge where a sky
    /// carries on into the next room.
    fn flat(row: f32) Line {
        return .{ .first = row, .last = row, .step = 0, .start = row };
    }

    /// The same line, moved `rows` down.
    fn moved(self: Line, rows: f32) Line {
        var line = self;

        line.start = math.add(line.start, rows);

        return line;
    }

    /// Whether the line is below `row` at both of the wall's full ends.
    fn belowAtEnds(self: Line, row: i32) bool {
        return row < math.integer(self.first) and row < math.integer(self.last);
    }

    fn aboveAtEnds(self: Line, row: i32) bool {
        return math.integer(self.first) < row and math.integer(self.last) < row;
    }

    fn rowOf(view: *const camera.View, height: f32, distance: f32) f32 {
        return math.sub(
            view.horizon_f,
            math.mul(math.sub(height, view.y), math.div(view.focal, distance)),
        );
    }

    fn startAt(wall: projection.ProjectedWall, first: f32, step: f32) f32 {
        const skipped = float(wall.visible_left - wall.left);

        return if (skipped == 0) first else math.add(math.mul(skipped, step), first);
    }
};

/// A floor or ceiling outline left by one wall, and the window an opening
/// leaves into the room behind it. The plane fill reads it, and the frame
/// keeps a fixed number of them, so the layout stays fixed.
pub const Edge = extern struct {
    visited: u32 = 0,
    top_first: f32,
    top_last: f32,
    top_step: f32,
    top_min: i32,
    top_max: i32,
    bottom_first: f32,
    bottom_last: f32,
    bottom_step: f32,
    bottom_max: i32,
    bottom_min: i32,
    count: i32,
    left: i32,
    right: i32,
    /// Only `lower_opening` is ever set: the window belongs to the lower of
    /// two openings.
    parts: @import("../../scene.zig").WallParts,

    /// The outline between `top` and `bottom` over `count` columns from
    /// `left`, starting at each line's `start`.
    pub fn between(top: Line, bottom: Line, left: i32, count: i32, lower_opening: bool) Edge {
        const top_last = lastRow(top, count);
        const bottom_last = lastRow(bottom, count);
        const top_rows = [2]i32{ math.integer(top.start), math.integer(top_last) };
        const bottom_rows = [2]i32{ math.integer(bottom.start), math.integer(bottom_last) };

        return .{
            .top_first = top.start,
            .top_last = top_last,
            .top_step = top.step,
            .top_min = @min(top_rows[0], top_rows[1]),
            .top_max = @max(top_rows[0], top_rows[1]),
            .bottom_first = bottom.start,
            .bottom_last = bottom_last,
            .bottom_step = bottom.step,
            .bottom_max = @max(bottom_rows[0], bottom_rows[1]),
            .bottom_min = @min(bottom_rows[0], bottom_rows[1]),
            .count = count,
            .left = left,
            .right = left +% count -% 1,
            .parts = .{ .lower_opening = lower_opening },
        };
    }

    fn lastRow(line: Line, count: i32) f32 {
        if (line.step == 0) return line.start;

        return math.add(math.mul(float(count - 1), line.step), line.start);
    }
};

/// Which of a wall's two passes is being drawn: most walls have one, a wall
/// with an opening above another has two.
pub const Pass = enum {
    single,
    /// The upper of two openings: it doesn't set where the floor starts.
    upper_opening,
    /// The lower of two openings: it doesn't set where the ceiling ends.
    lower_opening,

    fn setsCeiling(self: Pass) bool {
        return self != .lower_opening;
    }

    fn setsFloor(self: Pass) bool {
        return self != .upper_opening;
    }
};

/// The floor and ceiling outlines of one room, with the lowest ceiling row
/// and highest floor row they reach.
pub const EdgeList = struct {
    entries: [max_edges]Edge = undefined,
    count: usize = 0,
    view_top: i32,
    view_bottom: i32,
    top_limit: i32,
    bottom_limit: i32,

    /// When the list is full the outline is dropped; the wall is drawn anyway.
    pub fn add(self: *EdgeList, top: Line, bottom: Line, left: i32, count: i32, pass: Pass) void {
        if (self.count == self.entries.len) {
            std.log.debug("wall outline list is full; outline dropped", .{});
            return;
        }

        if (count < 1) return;

        const edge = Edge.between(top, bottom, left, count, false);

        self.entries[self.count] = edge;
        self.count += 1;

        if (pass.setsCeiling()) self.top_limit = @max(self.top_limit, edge.top_max -% 1);

        if (pass.setsFloor()) {
            self.bottom_limit = @min(self.bottom_limit, edge.bottom_min +% 1);
            self.bottom_limit = @max(self.bottom_limit, self.view_top);
        }

        // The lower of two openings skips this clamp.
        if (pass != .lower_opening) self.top_limit = @min(self.top_limit, self.view_bottom);
    }
};

pub const Lighting = struct {
    force_depth: i32,
    depth_bias: i32,
    depth_strength: i32,
    ambient_bias: i32,
    ambient: i32,
    ambient_min: i32,
    color_map: ?[]const u8,
    depth_map: ?*const [128]u8,

    /// The light table for a wall `distance` away, or null for full bright.
    /// A distance too big for fixed point turns negative: with depth fading
    /// that is an error, without it the column comes out full bright.
    pub fn wallTable(self: Lighting, distance: f32, wall_light: i32) !?*const [256]u8 {
        return self.table(math.fixed(if (distance <= 0) 0 else distance), wall_light);
    }

    /// The light table for a floor or ceiling point `depth` away (16.16
    /// fixed point); below zero counts as zero.
    pub fn planeTable(self: Lighting, depth: i32) !?*const [256]u8 {
        return self.table(@max(depth, 0), 0);
    }

    /// The light table for a point `distance` away (16.16 fixed point), with
    /// `extra` light (a wall's own), or null for full bright. See
    /// docs/render.md, "Light level".
    fn table(self: Lighting, distance: i32, extra: i32) !?*const [256]u8 {
        const color_map = self.color_map orelse return null;
        if (color_map.len < 32 * 256) return error.InvalidColorMap;

        var light = self.ambient_bias +% self.ambient;
        if (light > 30) return null;

        const faded = if (self.depthFading()) try self.depthLight(distance) else 0;

        // Never below zero here, even without depth fading.
        light = @max(light, faded, 0);
        light -%= distanceLoss(distance);
        light = @max(light, self.ambient_min) +% extra;
        if (light > 30) return null;

        return self.row(light);
    }

    pub fn depthFading(self: Lighting) bool {
        return self.force_depth != 0 or (self.depth_map != null and self.depth_strength != 0);
    }

    /// The depth map's entry for a point `distance` away (16.16 fixed
    /// point): one entry per quarter unit, the last one from 31.75 on.
    pub fn depthMapValue(self: Lighting, distance: i32) !i32 {
        const depth_map = self.depth_map orelse return error.MissingDepthMap;
        if (distance < 0) return error.InvalidLightDistance;

        return depth_map[@intCast(@min(distance >> 14, 127))];
    }

    /// The light the depth map gives a point `distance` away.
    pub fn depthLight(self: Lighting, distance: i32) !i32 {
        return self.depth_strength -% try self.depthMapValue(distance) -% self.depth_bias +% 31;
    }

    /// The light lost over `distance` (16.16 fixed point): distance / 16 +
    /// distance / 32, each cut.
    pub fn distanceLoss(distance: i32) i32 {
        return (distance >> 20) +% (distance >> 21);
    }

    /// The color map row for `light` (at most 31; below 0 counts as 0).
    /// Only call with a color map of at least 32 rows.
    pub fn row(self: Lighting, light: i32) *const [256]u8 {
        const index: usize = @intCast(31 - @max(light, 0));

        return self.color_map.?[index * 256 ..][0..256];
    }

    /// The color map from `table` on: the column routines read past one row
    /// for 512-tall textures (see docs/render.md, "Column and span routines").
    fn tableTail(self: Lighting, chosen: ?*const [256]u8) ?[]const u8 {
        const selected = chosen orelse return null;
        const map = self.color_map.?;

        return map[@intFromPtr(selected) - @intFromPtr(map.ptr) ..];
    }
};

/// Part of a screen column covered by a wall at some distance, for the
/// sprite pass.
pub const DepthStrip = struct { distance: i16, sector: usize, top: i16, bottom: i16 };

pub const DepthBuffer = struct {
    strips: []DepthStrip,
    counts: []u8,
    furthest: []i16,
    maximum: i16 = 0,

    pub fn init(allocator: std.mem.Allocator, width: usize) !DepthBuffer {
        const strips = try allocator.alloc(DepthStrip, width * strips_per_column);
        errdefer allocator.free(strips);
        const counts = try allocator.alloc(u8, width);
        errdefer allocator.free(counts);
        const furthest = try allocator.alloc(i16, width);

        @memset(counts, 0);
        @memset(furthest, 0);

        return .{ .strips = strips, .counts = counts, .furthest = furthest };
    }

    pub fn deinit(self: DepthBuffer, allocator: std.mem.Allocator) void {
        allocator.free(self.strips);
        allocator.free(self.counts);
        allocator.free(self.furthest);
    }

    pub fn clear(self: *DepthBuffer) void {
        @memset(self.counts, 0);
        self.maximum = 0;
    }
};

/// A window into the room behind an opening.
pub const Portal = struct { edge: Edge, projected: projection.ProjectedWall, lower_opening: bool };

pub const WindowList = struct {
    entries: [max_room_windows]Portal = undefined,
    count: usize = 0,
    /// Windows made so far in the frame, shared by all rooms.
    total_count: *usize,

    /// Empties the list in place. Only the count and the total are set: a
    /// struct literal writes all 60 entries too, which costs about 4% of a
    /// frame when it runs for every drawn room.
    pub fn reset(self: *WindowList, total_count: *usize) void {
        // A new field must be set here too.
        comptime std.debug.assert(@typeInfo(WindowList).@"struct".field_names.len == 3);

        self.count = 0;
        self.total_count = total_count;
    }

    /// Past either limit the window is dropped, and the room behind it isn't drawn.
    fn add(
        self: *WindowList,
        wall: projection.ProjectedWall,
        top: Line,
        bottom: Line,
        pass: Pass,
    ) void {
        if (self.total_count.* >= max_frame_windows) {
            std.log.debug("window list of the frame is full; window dropped", .{});
            return;
        }

        if (self.count == self.entries.len) {
            std.log.debug("window list of the room is full; window dropped", .{});
            return;
        }

        const lower = pass == .lower_opening;
        const count = wall.visible_right - wall.visible_left + 1;

        self.entries[self.count] = .{
            .edge = Edge.between(top, bottom, wall.visible_left, count, lower),
            .projected = wall,
            .lower_opening = lower,
        };

        self.total_count.* += 1;
        self.count += 1;
    }
};

/// What one room's walls draw into.
pub const Context = struct {
    view: *const camera.View,
    pixels: []u8,
    clip_top: []const i16,
    clip_bottom: []const i16,
    /// Per column, the last ceiling row and the first floor row the room's
    /// floor and ceiling may fill.
    top_y: []i32,
    bottom_y: []i32,
    window_top: i32,
    window_bottom: i32,
    edges: *EdgeList,
    lighting: Lighting,
    textures: []const texture.Texture,
    depth: *DepthBuffer,
    dynamic_depth: []i16,
    /// Column depth mode: one distance per column instead of depth strips.
    dynamic: bool,
    /// Set only by the tool that records the drawing order for docs/render.
    steps: ?*StepRecorder = null,

    pub inline fn recordDepth(self: *Context, x: usize, distance: f32, sector: usize) void {
        const stored: i16 = @truncate(math.fixed(distance) >> 12);

        if (self.dynamic) {
            self.dynamic_depth[x] = stored;
            return;
        }

        if (self.clip_top[x] > self.clip_bottom[x]) return;

        const count = self.depth.counts[x];

        if (count == strips_per_column) {
            std.log.debug("column {d} has no room for another depth strip", .{x});
            return;
        }

        self.depth.strips[x * strips_per_column + count] = .{
            .distance = stored,
            .sector = sector,
            .top = @intCast(@max(self.clip_top[x], self.view.top)),
            .bottom = @intCast(@min(self.clip_bottom[x], self.view.bottom)),
        };

        if (count == 0 or self.depth.furthest[x] < stored) self.depth.furthest[x] = stored;

        self.depth.maximum = @max(self.depth.maximum, stored);
        self.depth.counts[x] = count + 1;
    }

    fn textureAt(self: Context, index: i32) !*const texture.Texture {
        if (index < 0 or index >= self.textures.len) return error.InvalidWallTexture;

        const tex = &self.textures[@intCast(index)];
        if (tex.width == 0 or tex.height == 0) return error.InvalidWallTexture;

        return tex;
    }

    fn setCeilingLimits(self: *Context, wall: projection.ProjectedWall, row: i32) void {
        @memset(self.top_y[columns(wall).start..columns(wall).end], row);
    }

    fn setFloorLimits(self: *Context, wall: projection.ProjectedWall, row: i32) void {
        @memset(self.bottom_y[columns(wall).start..columns(wall).end], row);
    }

    fn recordDepths(self: *Context, sector: usize, wall: projection.ProjectedWall) void {
        const rays = wall.rays();

        for (columns(wall).start..columns(wall).end) |x| self.recordDepth(x, rays.hit(self.view, x).distance, sector);
    }
};

/// A floor and a ceiling height at a wall's two (cut) ends.
pub const Heights = struct { ceiling: [2]f32, floor: [2]f32 };

pub const Shape = enum {
    solid,
    /// An opening with no wall above or below it.
    open,
    /// An opening with a strip of wall above it.
    upper,
    /// An opening with a strip of wall below it.
    lower,
    /// An opening with a strip above and one below.
    both,
};

/// One wall pass to draw.
pub const Job = struct {
    sector: usize,
    wall: level.Wall,
    seen: projection.ProjectedWall,
    shape: Shape,
    pass: Pass = .single,
    room: Heights,
    /// The room's stored floor height: texture rows are anchored to it where
    /// the surface under a part is sloped.
    floor_height: f32,
    floor_sloped: bool,
    /// For openings: the room behind it.
    neighbor: Heights = undefined,
    neighbor_ceiling_sloped: bool = false,
    room_flags: level.SectorFlags = .{},
    neighbor_flags: level.SectorFlags = .{},
};

/// Draws one wall pass: its textured parts, its floor and ceiling limits per
/// column, its outline, the window behind it, and its depths.
pub fn draw(ctx: *Context, windows: *WindowList, job: Job) !void {
    const view = ctx.view;
    const seen = job.seen;
    if (seen.visible_left < 0 or seen.visible_right >= view.width or seen.visible_right < seen.visible_left)
        return error.InvalidWallProjection;

    const count = seen.visible_right - seen.visible_left + 1;
    const opening = job.shape != .solid;
    const ceiling_sky = opening and (job.shape == .open or job.shape == .lower) and
        job.room_flags.sky_ceiling and job.neighbor_flags.sky_ceiling_adjoin;

    const floor_sky = opening and (job.shape == .open or job.shape == .upper) and
        job.room_flags.sky_floor and job.neighbor_flags.sky_floor_adjoin;

    const ceiling = if (ceiling_sky)
        Line.flat(float(view.top))
    else
        Line.across(view, seen, job.room.ceiling[0], job.room.ceiling[1]);

    // A wall entirely below or above the window leaves only its limits,
    // a flat outline at the window's edge and its depths.
    if (ceiling.belowAtEnds(ctx.window_bottom)) {
        if (job.pass.setsCeiling()) ctx.setCeilingLimits(seen, ctx.window_bottom);

        ctx.edges.add(
            .flat(float(ctx.window_bottom + 1)),
            .flat(float(ctx.window_bottom + 1)),
            seen.visible_left,
            count,
            job.pass,
        );

        ctx.recordDepths(job.sector, seen);
        return;
    }

    const floor = if (floor_sky)
        Line.flat(float(view.bottom))
    else
        Line.across(view, seen, job.room.floor[0], job.room.floor[1]);

    if (floor.aboveAtEnds(ctx.window_top)) {
        if (job.pass.setsFloor()) ctx.setFloorLimits(seen, ctx.window_top);

        if (job.shape == .open and job.pass == .upper_opening and job.room_flags.sky_ceiling)
            ctx.setCeilingLimits(seen, ctx.window_top - 1);

        ctx.edges.add(
            .flat(float(ctx.window_top - 1)),
            .flat(float(ctx.window_top - 1)),
            seen.visible_left,
            count,
            job.pass,
        );

        ctx.recordDepths(job.sector, seen);
        return;
    }

    ctx.edges.add(ceiling, floor, seen.visible_left, count, job.pass);

    switch (job.shape) {
        .solid => {
            try drawPart(ctx, job, .{
                .ceiling = if (job.pass.setsCeiling()) .{ .own = true } else null,
                .floor = if (job.pass.setsFloor()) .{ .own = true } else null,
                .surface = job.wall.mid,
                .kind = .wall_solid,
                .top = ceiling,
                .bottom = floor,
                .upper = job.room.ceiling,
                .lower = job.room.floor,
                .anchored = job.floor_sloped,
                .from_eye = true,
            });
        },
        .open => {
            if (job.neighbor.floor[0] < job.neighbor.ceiling[0]) windows.add(
                seen,
                ceiling,
                floor,
                job.pass,
            );

            setLimitsAndDepths(
                ctx,
                job,
                if (job.pass.setsCeiling()) ceiling else null,
                if (job.pass.setsFloor()) floor else null,
            );
        },
        .upper, .lower, .both => try drawStrips(ctx, windows, job, ceiling, floor),
    }
}

/// The strips above and below an opening, and the window between them.
fn drawStrips(ctx: *Context, windows: *WindowList, job: Job, ceiling: Line, floor: Line) !void {
    const seen = job.seen;
    const next_ceiling = Line.across(
        ctx.view,
        seen,
        job.neighbor.ceiling[0],
        job.neighbor.ceiling[1],
    );

    const next_floor = Line.across(ctx.view, seen, job.neighbor.floor[0], job.neighbor.floor[1]);
    const has_upper = job.shape != .lower;
    const has_lower = job.shape != .upper;
    // These two use the visible start, not the full end like the test above.
    const upper_hidden = has_upper and math.integer(next_ceiling.start) < ctx.window_top and
        math.integer(next_ceiling.last) < ctx.window_top;

    const lower_hidden = has_lower and ctx.window_bottom < math.integer(next_floor.start) and
        ctx.window_bottom < math.integer(next_floor.last);

    const opening_top = if (has_upper) next_ceiling.moved(1) else ceiling;
    const opening_bottom = if (has_lower) next_floor.moved(-1) else floor;
    const reaches_down = !has_upper or
        (math.integer(next_ceiling.start) < ctx.window_bottom or math.integer(next_ceiling.last) < ctx.window_bottom);

    const reaches_up = !has_lower or
        (ctx.window_top < math.integer(next_floor.start) or ctx.window_top < math.integer(
            next_floor.last,
        ));

    const gap_top = if (has_upper) job.neighbor.ceiling[0] else job.room.ceiling[0];
    const gap_bottom = if (has_lower) job.neighbor.floor[0] else job.room.floor[0];

    if (reaches_down and reaches_up and gap_bottom < gap_top) windows.add(
        seen,
        opening_top,
        opening_bottom,
        job.pass,
    );

    // Floor and ceiling limits, set while the strips are drawn. A hidden
    // strip leaves its limit at the window's edge; a hidden upper strip on
    // its own also clips the floor to the window.
    const sets_ceiling = job.pass.setsCeiling();
    const sets_floor = job.pass.setsFloor();

    if (sets_ceiling and upper_hidden) ctx.setCeilingLimits(seen, ctx.window_top - 1);
    if (sets_floor and lower_hidden) ctx.setFloorLimits(seen, ctx.window_bottom + 1);

    const kind: StepRecorder.Kind = switch (job.shape) {
        .upper => .wall_upper,
        .lower => .wall_lower,
        else => .wall_both,
    };

    if (has_upper and !upper_hidden) try drawPart(ctx, job, .{
        .ceiling = if (sets_ceiling) .{ .own = true } else null,
        .floor = if (sets_floor and !has_lower) .of(floor) else null,
        .surface = job.wall.top,
        .kind = kind,
        .top = ceiling,
        .bottom = next_ceiling,
        .upper = job.room.ceiling,
        .lower = job.neighbor.ceiling,
        .anchored = job.neighbor_ceiling_sloped,
        // Under the upper opening, the wall between the two starts a row lower.
        .first_row = @intFromBool(job.pass == .lower_opening),
        .overlay = job.shape != .both,
        .cut_start_first = true,
    });

    if (has_lower and !lower_hidden) try drawPart(ctx, job, .{
        .ceiling = if (sets_ceiling and !has_upper) .of(ceiling) else null,
        .floor = if (sets_floor) .{ .own = true } else null,
        .surface = job.wall.bottom,
        .kind = kind,
        .top = next_floor,
        .bottom = floor,
        .upper = job.neighbor.floor,
        .lower = job.room.floor,
        .anchored = job.floor_sloped,
    });

    // A wall with one strip still has one depth per column when the strip
    // is hidden; with two strips, each drawn strip leaves one.
    if (job.shape == .upper and upper_hidden) {
        var row = floor.start;
        const rays = seen.rays();

        for (columns(seen).start..columns(seen).end) |x| {
            if (sets_floor) ctx.bottom_y[x] = @min(math.integer(row), ctx.clip_bottom[x]) +% 1;
            ctx.recordDepth(x, rays.hit(ctx.view, x).distance, job.sector);
            row = math.add(row, floor.step);
        }
    } else if (job.shape == .lower and lower_hidden) {
        setLimitsAndDepths(ctx, job, if (sets_ceiling) ceiling else null, null);
    }
}

/// Sets the limits from the given lines and records each column's depth,
/// for a wall pass that draws no texture.
fn setLimitsAndDepths(ctx: *Context, job: Job, ceiling: ?Line, floor: ?Line) void {
    const rays = job.seen.rays();
    var top = if (ceiling) |line| line.start else 0;
    var bottom = if (floor) |line| line.start else 0;

    for (columns(job.seen).start..columns(job.seen).end) |x| {
        if (ceiling) |line| {
            ctx.top_y[x] = math.integer(top) -% 1;
            top = math.add(top, line.step);
        }

        if (floor) |line| {
            ctx.bottom_y[x] = math.integer(bottom) +% 1;
            bottom = math.add(bottom, line.step);
        }

        ctx.recordDepth(x, rays.hit(ctx.view, x).distance, job.sector);
    }
}

/// One textured part of a wall, between two lines.
const Part = struct {
    surface: level.TextureRef,
    kind: StepRecorder.Kind,
    top: Line,
    bottom: Line,
    /// The heights of the part's top and bottom at the wall's two ends.
    upper: [2]f32,
    lower: [2]f32,
    /// The surface along the bottom is sloped: texture rows are measured
    /// from the room's stored floor height.
    anchored: bool,
    first_row: i32 = 0,
    overlay: bool = true,
    /// The texture position adds the cut start before the texture offset.
    cut_start_first: bool = false,
    /// Solid walls: heights are measured from the eye, and the texture
    /// offset is added before the anchor.
    from_eye: bool = false,
    /// The lines this part's loop sets the room's ceiling and floor limits
    /// from, if any.
    ceiling: ?Limit = null,
    floor: ?Limit = null,
};

/// A line the floor or ceiling limit is set from while a part is drawn:
/// the part's own top (ceiling) or bottom (floor) line, or another one.
const Limit = struct {
    own: bool,
    start: f32 = 0,
    step: f32 = 0,

    fn of(line: Line) Limit {
        return .{ .own = false, .start = line.start, .step = line.step };
    }
};

/// How a part's texel height and texture anchor change along the wall, with
/// perspective: both are stepped per column as a fraction `numerator /
/// denominator` that follows the wall's depth.
/// A part's height in texels and its bottom's height over the room's
/// floor, at the wall's two ends.
const Size = struct {
    height: [2]f32,
    anchor: [2]f32,

    fn of(view: *const camera.View, part: Part, floor_height: f32) Size {
        var size: Size = undefined;

        for (0..2) |end| {
            if (part.from_eye) {
                // Solid walls measure both heights from the eye first.
                const upper = math.sub(part.upper[end], view.y);
                const lower = math.sub(part.lower[end], view.y);

                size.height[end] = math.sub(math.mul(upper, 8), math.mul(lower, 8));
                size.anchor[end] = math.add(math.sub(view.y, floor_height), lower);
            } else {
                size.height[end] = math.mul(math.sub(part.upper[end], part.lower[end]), 8);
                size.anchor[end] = math.sub(part.lower[end], floor_height);
            }
        }

        return size;
    }
};

const Ramp = struct {
    height: f32,
    change: f32,
    numerator: f32,
    denominator: f32,
    numerator_step: f32,
    denominator_step: f32,
    anchored: bool,
    anchor: f32,
    anchor_numerator: f32,
    anchor_denominator: f32,
    anchor_step: f32,

    fn init(
        view: *const camera.View,
        wall: projection.ProjectedWall,
        part: Part,
        floor_height: f32,
    ) Ramp {
        const size = Size.of(view, part, floor_height);
        const height = size.height[0];
        const change = math.sub(size.height[1], height);
        const anchor = size.anchor[0];
        const anchor_change = math.sub(size.anchor[1], anchor);
        const column = math.sub(float(wall.visible_left), view.center_x_f);
        const depth_change = math.sub(wall.z2, wall.z1);
        const along = math.sub(math.mul(wall.x1, view.focal), math.mul(wall.z1, column));
        const denominator = math.sub(
            math.mul(depth_change, column),
            math.mul(math.sub(wall.x2, wall.x1), view.focal),
        );

        return .{
            .height = height,
            .change = change,
            .numerator = math.mul(along, change),
            .denominator = denominator,
            .numerator_step = -math.mul(wall.z1, change),
            .denominator_step = depth_change,
            .anchored = part.anchored,
            .anchor = math.mul(anchor, 8),
            .anchor_numerator = math.mul(math.mul(along, anchor_change), 8),
            .anchor_denominator = denominator,
            .anchor_step = math.mul(math.mul(wall.z1, anchor_change), -8),
        };
    }

    /// The texel height and anchor at the next column.
    fn next(self: *Ramp) struct { height: f32, anchor: f32 } {
        var height = self.height;

        if (@abs(self.change) > even_height) {
            height = math.add(math.div(self.numerator, self.denominator), self.height);
            self.numerator = math.add(self.numerator_step, self.numerator);
            self.denominator = math.add(self.denominator_step, self.denominator);
        }

        var anchor: f32 = 0;

        if (self.anchored) {
            anchor = math.add(
                math.div(self.anchor_numerator, self.anchor_denominator),
                self.anchor,
            );

            self.anchor_numerator = math.add(self.anchor_step, self.anchor_numerator);
            self.anchor_denominator = math.add(self.denominator_step, self.anchor_denominator);
        }

        return .{ .height = height, .anchor = anchor };
    }
};

fn drawPart(ctx: *Context, job: Job, part: Part) !void {
    const view = ctx.view;
    const seen = job.seen;
    const tex = try ctx.textureAt(part.surface.texture);
    const overlay = if (part.overlay and job.wall.overlay.texture >= 0)
        try ctx.textureAt(job.wall.overlay.texture)
    else
        null;

    var ramp = Ramp.init(view, seen, part, job.floor_height);
    const rays = seen.rays();
    var top = part.top.start;
    var bottom = part.bottom.start;
    var ceiling = if (part.ceiling) |line| line.start else 0;
    var floor = if (part.floor) |line| line.start else 0;
    // Once a column with an overlay is drawn, later columns of a base
    // texture that isn't 64, 128, 256 or 512 tall wrap at the overlay's height.
    var wrap_height = tex.height;

    for (columns(seen).start..columns(seen).end) |x| {
        defer if (ctx.steps) |steps| steps.column(part.kind, x);

        const sample = ramp.next();
        const top_row = math.integer(top);
        const bottom_row = math.integer(bottom);

        if (part.ceiling) |line| {
            ctx.top_y[x] = (if (line.own) top_row else math.integer(ceiling)) -% 1;
            ceiling = math.add(ceiling, line.step);
        }

        if (part.floor) |line| {
            ctx.bottom_y[x] = (if (line.own) bottom_row else math.integer(floor)) +% 1;
            floor = math.add(floor, line.step);
        }

        const y1 = @max(top_row +% part.first_row, ctx.clip_top[x]);
        const y2 = @min(bottom_row, ctx.clip_bottom[x]);
        const hit = rays.hit(view, x);
        // Upper strips add the cut start before the offset, other parts after.
        const u = if (part.cut_start_first)
            math.add(math.add(hit.u, seen.u1), part.surface.offset.x)
        else
            math.add(math.add(hit.u, part.surface.offset.x), seen.u1);

        ctx.recordDepth(x, hit.distance, job.sector);

        if (y2 >= y1) {
            const dv = math.fixed(math.div(sample.height, math.add(math.sub(bottom, top), 1)));
            const scale = math.mul(float(dv), fixed_unit);
            const table = try ctx.lighting.wallTable(hit.distance, job.wall.light);
            const tail = ctx.lighting.tableTail(table);

            try raster.column(ctx.pixels, .{
                .top = pixelIndex(view, x, y1),
                .stride = @intCast(view.width),
                .count = @intCast(y2 - y1 + 1),
                .texels = try textureColumn(tex, u, job.wall.flags.flip_texture),
                .mask = @intCast((if (fixedHeight(tex.height)) tex.height else wrap_height) - 1),
                .v = math.fixed(if (part.from_eye) math.add(
                    math.add(math.mul(scale, math.sub(bottom, float(y2))), part.surface.offset.z),
                    sample.anchor,
                ) else math.add(
                    math.add(math.mul(scale, math.sub(bottom, float(y2))), sample.anchor),
                    part.surface.offset.z,
                )),
                .dv = dv,
                .fixed_height = fixedHeight(tex.height),
            }, tail);

            if (overlay) |sign| {
                wrap_height = sign.height;
                try drawOverlay(ctx, job.wall, sign, .{
                    .x = x,
                    .u = u,
                    .rows = .{ y1, y2 },
                    .bottom = bottom,
                    .dv = dv,
                    .anchor = sample.anchor,
                    .table = if (job.wall.flags.full_bright_overlay) null else tail,
                });
            }
        }

        top = math.add(top, part.top.step);
        bottom = math.add(bottom, part.bottom.step);
    }
}

const OverlayColumn = struct {
    x: usize,
    /// The wall's texture position in this column.
    u: f32,
    /// The rows the wall part draws in this column.
    rows: [2]i32,
    /// The part's bottom line, unclipped.
    bottom: f32,
    dv: i32,
    anchor: f32,
    table: ?[]const u8,
};

/// A sign or decal over the wall: drawn where the texture position lies
/// between its offset and offset + width, both included. Its rows are
/// rounded, not cut like the wall's.
fn drawOverlay(
    ctx: *Context,
    wall: level.Wall,
    sign: *const texture.Texture,
    column: OverlayColumn,
) !void {
    const left = wall.overlay.offset.x;
    if (column.u < left or math.add(float(@intCast(sign.width)), left) < column.u) return;

    const scale = math.mul(float(column.dv), fixed_unit);
    const origin = math.add(math.div(wall.overlay.offset.z, scale), column.bottom);
    const top = @max(column.rows[0], math.integer(math.add(
        math.add(math.sub(origin, math.div(float(@intCast(sign.height)), scale)), 1),
        0.5,
    )));

    const bottom = @min(column.rows[1], math.integer(math.add(origin, 0.5)));
    if (bottom < top) return;

    const across = math.integer(math.sub(column.u, left));
    if (across < 0) return error.OverlayTextureBounds;

    const start = @as(usize, @intCast(across)) << sign.height_shift;
    if (start >= sign.pixels.len) return error.OverlayTextureBounds;

    const args = raster.Column{
        .top = pixelIndex(ctx.view, column.x, top),
        .stride = @intCast(ctx.view.width),
        .count = @intCast(bottom - top + 1),
        .texels = sign.pixels[start..],
        .mask = @intCast(sign.height - 1),
        .v = math.fixed(math.add(math.mul(math.sub(origin, float(bottom)), scale), column.anchor)),
        .dv = column.dv,
    };

    if (sign.isTransparent())
        try raster.overlayColumn(ctx.pixels, args, column.table)
    else
        try raster.column(ctx.pixels, args, column.table);
}

/// A see-through or solid texture in an opening, drawn after the room
/// behind it, between the window's lines.
pub fn drawMid(
    ctx: *Context,
    wall: level.Wall,
    seen: projection.ProjectedWall,
    window: Edge,
    mid_height: f32,
    blend: ?[]const u8,
) !void {
    const tex = try ctx.textureAt(wall.mid.texture);
    if (window.count <= 0) return;
    if (window.left < 0 or window.left + window.count > ctx.view.width) return error.InvalidWallProjection;

    var top = window.top_first;
    var bottom = window.bottom_first;
    const first: usize = @intCast(window.left);
    const rays = seen.rays();

    for (first..first + @as(usize, @intCast(window.count))) |x| {
        defer if (ctx.steps) |steps| steps.column(.wall_middle, x);

        const y1 = @max(math.integer(top), ctx.clip_top[x]);
        const y2 = @min(math.integer(bottom), ctx.clip_bottom[x]);

        if (y2 >= y1) {
            const hit = rays.hit(ctx.view, x);
            const u = math.add(math.add(hit.u, seen.u1), wall.mid.offset.x);
            const dv = math.fixed(math.div(mid_height, math.add(math.sub(bottom, top), 1)));
            const args = raster.Column{
                .top = pixelIndex(ctx.view, x, y1),
                .stride = @intCast(ctx.view.width),
                .count = @intCast(y2 - y1 + 1),
                .texels = try textureColumn(tex, u, wall.flags.flip_texture),
                .mask = @intCast(tex.height - 1),
                .v = math.fixed(math.add(
                    math.mul(math.mul(float(dv), fixed_unit), math.sub(bottom, float(y2))),
                    wall.mid.offset.z,
                )),
                .dv = dv,
                .fixed_height = fixedHeight(tex.height),
            };

            const table = try ctx.lighting.wallTable(hit.distance, wall.light);

            if (wall.flags.translucent and blend != null)
                try raster.blendedColumn(ctx.pixels, args, blend.?)
            else if (tex.isTransparent())
                try raster.maskedColumn(ctx.pixels, args, table)
            else
                try raster.column(ctx.pixels, args, ctx.lighting.tableTail(table));
        }

        top = math.add(window.top_step, top);
        bottom = math.add(window.bottom_step, bottom);
    }
}

/// The texels of the texture column at texture position `u`: wrapped to
/// the width, and mirrored for a flipped wall.
fn textureColumn(tex: *const texture.Texture, u: f32, flip: bool) ![]const u8 {
    const width: u32 = @intCast(tex.width);
    var index = @as(u32, @bitCast(math.fixed(u) >> 16)) & (width - 1);

    if (flip) index = width - index - 1;

    const start = @as(usize, index) << tex.height_shift;
    if (start >= tex.pixels.len) return error.WallTextureBounds;

    return tex.pixels[start..];
}

fn fixedHeight(height: usize) bool {
    return height == 64 or height == 128 or height == 256 or height == 512;
}

fn pixelIndex(view: *const camera.View, x: usize, y: i32) usize {
    return @as(usize, @intCast(y)) * @as(usize, @intCast(view.width)) + x;
}

fn columns(wall: projection.ProjectedWall) struct { start: usize, end: usize } {
    return .{ .start = @intCast(wall.visible_left), .end = @intCast(wall.visible_right + 1) };
}

fn float(value: i32) f32 {
    return @floatFromInt(value);
}

test "wall outline keeps its rows' range, and the room's limits follow it" {
    try std.testing.expectEqual(@as(usize, 60), @sizeOf(Edge));
    try std.testing.expectEqual(@as(usize, 0x30), @offsetOf(Edge, "left"));

    var edges = EdgeList{ .view_top = 0, .view_bottom = 479, .top_limit = -1, .bottom_limit = 480 };
    const top = Line{ .first = 10.9, .last = 10.9, .step = -0.5, .start = 10.9 };
    const bottom = Line{ .first = 30.9, .last = 30.9, .step = 0.25, .start = 30.9 };

    edges.add(top, bottom, 3, 5, .single);

    const edge = edges.entries[0];

    try std.testing.expectEqual(@as(i32, 8), edge.top_min);
    try std.testing.expectEqual(@as(i32, 10), edge.top_max);
    try std.testing.expectEqual(@as(i32, 31), edge.bottom_max);
    try std.testing.expectEqual(@as(i32, 30), edge.bottom_min);
    try std.testing.expectEqual(@as(i32, 7), edge.right);
    try std.testing.expectEqual(@as(i32, 9), edges.top_limit);
    try std.testing.expectEqual(@as(i32, 31), edges.bottom_limit);
}

test "wall passes match isolated reference routines" {
    const allocator = std.testing.allocator;
    const bytes = std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "testdata/walls-reference.json",
        allocator,
        .limited(1024 * 1024),
    ) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };

    defer allocator.free(bytes);
    const Case = struct {
        kind: []const u8,
        variant: []const u8,
        lit: bool,
        initial_depth_count: u8 = 0,
        repeats: usize = 1,
        initial_edge_count: usize = 0,
        initial_window_count: usize = 0,
        initial_total_windows: usize = 1,
        heights: [4]f32,
        floor_base: f32,
        render_flags: u32,
        slopes: [][]f32,
        projection: [16]u32,
        pixels: []const u8,
        top_y: []const u8,
        bottom_y: []const u8,
        edges: []const u8,
        edge_count: usize,
        window_count: usize,
        total_windows: ?usize = null,
        windows: []const u8,
        limits: [2]i32,
        depth_counts: []const u8,
        dynamic_depth: []const u8,
        strips: []const u8,
        furthest: ?[]const u8 = null,
        maximum: ?i16 = null,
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
    var view = try camera.View.init(allocator, &angles, 64, 48);
    defer view.deinit(allocator);
    var texels: [4096]u8 = undefined;

    for (&texels, 0..) |*value, i| value.* = @intCast((i % 64) * 3 + i / 64);

    var overlay_texels: [2048]u8 = undefined;

    for (&overlay_texels, 0..) |*value, i| value.* = @truncate(i * 13);

    var blend: [17 * 256]u8 = undefined;

    for (&blend, 0..) |*value, i| value.* = @truncate((i / 256) * 7 + (i % 256) * 3);

    const texture_archive = try fixtures.archive("inputs/OUTLAWS_CD1/OUTLAWS/OLTEX.LAB");
    const asset_wall = try texture.load(allocator, texture_archive, "GWBRWN2.PCX");
    defer asset_wall.deinit(allocator);
    const asset_fence = try texture.load(allocator, texture_archive, "GWFENCE1.PCX");
    defer asset_fence.deinit(allocator);

    const system_archive = try fixtures.archive("inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB");
    const asset_cmap = try texture.decodeColorMap(
        allocator,
        try system_archive.find("HIDEOUT.PCX", 0),
    );

    defer allocator.free(asset_cmap);
    var cmap: [8192]u8 = undefined;

    for (&cmap, 0..) |*value, i| value.* = @truncate((i % 256) + (i / 256) * 3);

    var failures: usize = 0;

    for (parsed.value.cases) |case| {
        const generic = std.mem.eql(u8, case.variant, "generic_overlay");
        const asset = std.mem.eql(u8, case.variant, "asset");
        const masked = std.mem.eql(u8, case.kind, "masked");
        const overlay = std.mem.indexOf(u8, case.variant, "overlay") != null;
        const transparent = std.mem.eql(
            u8,
            case.variant,
            "transparent",
        ) or std.mem.startsWith(u8, case.variant, "blend");

        const tall_overlay = std.mem.eql(u8, case.variant, "overlay_sloped");
        const textures = [_]texture.Texture{
            if (asset) (if (masked) asset_fence else asset_wall) else .{
                .width = 64,
                .height = if (generic) 32 else 64,
                .pixels = texels[0..if (generic) 2048 else 4096],
                .height_shift = if (generic) 5 else 6,
                .flags = .{
                    .width_power_of_two = true,
                    .height_power_of_two = true,
                    .transparent = transparent,
                },
            },
            .{
                .width = 16,
                .height = if (tall_overlay) 128 else 16,
                .pixels = overlay_texels[0..if (tall_overlay) 2048 else 256],
                .height_shift = if (tall_overlay) 7 else 4,
                .flags = .{
                    .width_power_of_two = true,
                    .height_power_of_two = true,
                    .transparent = true,
                },
            },
        };

        var pixels: [64 * 48]u8 = @splat(197);
        var top_y: [64]i32 = @splat(-12345);
        var bottom_y: [64]i32 = @splat(12345);
        const clip_top: [64]i16 = @splat(0);
        const clip_bottom: [64]i16 = @splat(47);
        var dynamic_depth: [64]i16 = @splat(0);
        var edges = EdgeList{
            .count = case.initial_edge_count,
            .view_top = 0,
            .view_bottom = 47,
            .top_limit = -1,
            .bottom_limit = 48,
        };

        @memset(edges.entries[0..edges.count], std.mem.zeroes(Edge));

        var total_windows = case.initial_total_windows;
        var windows = WindowList{
            .count = case.initial_window_count,
            .total_count = &total_windows,
        };

        @memset(windows.entries[0..windows.count], std.mem.zeroes(Portal));

        var depth = try DepthBuffer.init(allocator, 64);
        defer depth.deinit(allocator);

        if (case.initial_depth_count != 0) {
            @memset(depth.counts, case.initial_depth_count);
            @memset(depth.furthest, -123);

            depth.maximum = -123;

            for (0..64) |x| for (0..case.initial_depth_count) |i| {
                depth.strips[x * strips_per_column + i] = .{
                    .distance = -123,
                    .sector = 0,
                    .top = -7,
                    .bottom = 12,
                };
            };
        }

        var ctx = Context{
            .view = &view,
            .pixels = &pixels,
            .clip_top = &clip_top,
            .clip_bottom = &clip_bottom,
            .top_y = &top_y,
            .bottom_y = &bottom_y,
            .window_top = 0,
            .window_bottom = 47,
            .edges = &edges,
            .lighting = .{
                .force_depth = 0,
                .depth_bias = 0,
                .depth_strength = 0,
                .ambient_bias = 0,
                .ambient = 18,
                .ambient_min = 15,
                .color_map = if (case.lit) (if (asset) asset_cmap else &cmap) else null,
                .depth_map = null,
            },
            .textures = &textures,
            .depth = &depth,
            .dynamic_depth = &dynamic_depth,
            .dynamic = std.mem.eql(u8, case.variant, "dynamic"),
        };

        const b = case.projection;
        const p = projection.ProjectedWall{
            .wall_index = 0,
            .left = @bitCast(b[0]),
            .right = @bitCast(b[1]),
            .z1 = @bitCast(b[2]),
            .z2 = @bitCast(b[3]),
            .u1 = @bitCast(b[4]),
            .x1 = @bitCast(b[5]),
            .x2 = @bitCast(b[6]),
            .visible_left = @bitCast(b[7]),
            .visible_right = @bitCast(b[8]),
            .axis = @bitCast(b[9]),
            .slope = @bitCast(b[10]),
            .u_scale = @bitCast(b[11]),
            .world_x1 = @bitCast(b[12]),
            .world_z1 = @bitCast(b[13]),
            .world_x2 = @bitCast(b[14]),
            .world_z2 = @bitCast(b[15]),
        };

        var wall = std.mem.zeroes(level.Wall);

        wall.top = .{ .texture = 0, .offset = .{ .x = 1.25, .z = 4.5 } };
        wall.mid = .{ .texture = 0, .offset = .{ .x = 2.75, .z = 5.75 } };
        wall.bottom = .{ .texture = 0, .offset = .{ .x = 3.125, .z = 6.125 } };
        wall.overlay = .{ .texture = if (overlay) 1 else -1, .offset = .{ .x = 25, .z = -6.25 } };
        wall.light = -2;
        wall.flags = .{
            .flip_texture = std.mem.eql(u8, case.variant, "flipped"),
            .full_bright_overlay = std.mem.eql(u8, case.variant, "overlay_unlit"),
            .translucent = std.mem.startsWith(u8, case.variant, "blend"),
        };

        var h: [4][2]f32 = undefined;

        for (&h, 0..) |*pair, i| {
            pair.* = .{ case.heights[i], case.heights[i] };

            if (case.slopes.len != 0) {
                const slope = case.slopes[i];
                pair.* = .{
                    math.sub(
                        math.sub(slope[2], math.mul(slope[1], p.world_z1)),
                        math.mul(slope[0], p.world_x1),
                    ),
                    math.sub(
                        math.sub(slope[2], math.mul(slope[1], p.world_z2)),
                        math.mul(slope[0], p.world_x2),
                    ),
                };
            }
        }

        const flags: @import("../../scene.zig").WallParts = @bitCast(case.render_flags);
        const sky = std.mem.endsWith(u8, case.variant, "sky");
        var job = Job{
            .sector = 0,
            .wall = wall,
            .seen = p,
            .shape = if (std.mem.eql(u8, case.kind, "solid"))
                .solid
            else if (std.mem.eql(u8, case.kind, "open"))
                .open
            else if (!masked)
                std.meta.stringToEnum(Shape, case.kind).?
            else
                .solid,
            .pass = if (!flags.double_adjoin) .single else if (flags.lower_opening) .lower_opening else .upper_opening,
            .room = .{ .ceiling = h[0], .floor = h[1] },
            .floor_height = case.floor_base,
            .floor_sloped = case.slopes.len != 0,
            .neighbor = .{ .ceiling = h[2], .floor = h[3] },
            .neighbor_ceiling_sloped = case.slopes.len != 0,
            .room_flags = if (sky) .{ .sky_ceiling = true, .sky_floor = true } else .{},
            .neighbor_flags = if (sky) .{
                .sky_ceiling_adjoin = true,
                .sky_floor_adjoin = true,
            } else .{},
        };

        if (job.shape == .solid) job.pass = .single;

        for (0..case.repeats) |_| {
            if (masked) {
                const window = Edge.between(
                    .{ .first = -3.25, .last = 0, .step = 0.25, .start = -3.25 },
                    .{ .first = 49.75, .last = 0, .step = -0.125, .start = 49.75 },
                    p.visible_left,
                    p.visible_right - p.visible_left + 1,
                    false,
                );

                try drawMid(
                    &ctx,
                    wall,
                    p,
                    window,
                    120,
                    if (std.mem.eql(u8, case.variant, "blend")) &blend else null,
                );
            } else draw(&ctx, &windows, job) catch |err| {
                std.debug.print(
                    "\n{s} {s} lit={}: {}\n",
                    .{ case.kind, case.variant, case.lit, err },
                );

                return err;
            };
        }

        var window_data: [max_room_windows * 60]u8 = undefined;

        for (windows.entries[0..windows.count], 0..) |entry, i| @memcpy(
            window_data[i * 60 ..][0..60],
            std.mem.asBytes(&entry.edge),
        );

        var depth_data: [64 * strips_per_column * 12]u8 = @splat(0);

        for (depth.counts, 0..) |count, x| for (0..count) |i| {
            const entry = depth.strips[x * strips_per_column + i];
            const out = depth_data[(x * strips_per_column + i) * 12 ..][0..12];

            std.mem.writeInt(i16, out[0..2], entry.distance, .little);
            std.mem.writeInt(i16, out[8..10], entry.top, .little);
            std.mem.writeInt(i16, out[10..12], entry.bottom, .little);
        };

        const checks = .{
            .{ "pixels", case.pixels, &pixels },
            .{ "top_y", case.top_y, std.mem.sliceAsBytes(&top_y) },
            .{ "bottom_y", case.bottom_y, std.mem.sliceAsBytes(&bottom_y) },
            .{ "edges", case.edges, std.mem.sliceAsBytes(edges.entries[0..edges.count]) },
            .{ "windows", case.windows, window_data[0 .. windows.count * 60] },
            .{ "depth_counts", case.depth_counts, depth.counts },
            .{ "dynamic_depth", case.dynamic_depth, std.mem.sliceAsBytes(&dynamic_depth) },
            .{ "strips", case.strips, &depth_data },
        };

        inline for (checks) |check| {
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(check[2], &digest, .{});
            const hex = std.fmt.bytesToHex(digest, .lower);

            if (!std.mem.eql(u8, check[1], &hex)) {
                std.debug.print(
                    "\n{s} {s} lit={} {s}: got {s} expected {s}\n",
                    .{ case.kind, case.variant, case.lit, check[0], hex, check[1] },
                );

                failures += 1;
            }
        }

        if (edges.count != case.edge_count or windows.count != case.window_count or edges.top_limit != case.limits[0] or edges.bottom_limit != case.limits[1]) {
            std.debug.print(
                "\n{s} {s}: edge/window counts or limits differ\n",
                .{ case.kind, case.variant },
            );

            failures += 1;
        }

        if (case.furthest) |expected| {
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(std.mem.sliceAsBytes(depth.furthest), &digest, .{});
            try std.testing.expectEqualStrings(expected, &std.fmt.bytesToHex(digest, .lower));
        }

        if (case.maximum) |expected| try std.testing.expectEqual(expected, depth.maximum);

        if (case.total_windows) |expected| try std.testing.expectEqual(expected, total_windows);
    }

    try std.testing.expectEqual(@as(usize, 0), failures);
}
