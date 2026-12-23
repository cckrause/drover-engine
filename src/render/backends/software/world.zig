//! The software renderer's frame: the room walk. Starting in the camera's
//! room, each room draws its walls, then its floor and ceiling into what the
//! walls left open, then visits the rooms behind its openings, each through
//! the window its opening left. A room seen through several openings is
//! drawn once per opening. The rules are in docs/render.md, "Room walk".

const std = @import("std");

const level_module = @import("../../../assets/level.zig");
const texture = @import("../../../assets/texture.zig");
const objects_module = @import("../../objects.zig");
const scene_module = @import("../../scene.zig");
const camera = @import("camera.zig");
const m = @import("math.zig");
const planes = @import("planes.zig");
const projection = @import("projection.zig");
const raster = @import("raster.zig");
const ripple = @import("ripple.zig");
const visibility = @import("visibility.zig");
const walls = @import("walls.zig");
const StepRecorder = @import("StepRecorder.zig");
const fixtures = @import("../../../testing/fixtures.zig");

/// The widest view a frame can draw; the game view is 640 pixels wide.
pub const max_view_width = 640;
/// The tallest view a frame can draw; the game view is 480 pixels tall.
pub const max_view_height = 480;
/// Walls projected per frame; the walls kept after sorting share the same limit.
const max_frame_walls = 1384;
/// How many rooms deep the walk goes through openings.
const max_depth = 140;

/// The largest shipped levels: Ranch has 679 sectors, Town 6171 walls and a
/// Hideout sector 127 vertices. Larger levels are refused when they load.
pub const max_level_sectors = 679;
pub const max_level_walls = 6171;
pub const max_sector_vertices = 127;

/// Everything a frame draws with, reserved once when the program starts and
/// reset by each frame, so drawing allocates nothing. Any session can use it,
/// one frame at a time.
pub const Workspace = struct {
    in_use: bool = false,
    edges: walls.EdgeList = undefined,
    depth_strips: [max_view_width * walls.strips_per_column]walls.DepthStrip = undefined,
    depth_counts: [max_view_width]u8 = undefined,
    depth_furthest: [max_view_width]i16 = undefined,
    top_y: [max_view_width]i32 = undefined,
    bottom_y: [max_view_width]i32 = undefined,
    row_starts: [max_view_height]i32 = undefined,
    /// One distance per column for each depth of the walk (column depth mode).
    column_depths: [max_depth][max_view_width]i16 = undefined,
    view_top: [max_view_width]i16 = undefined,
    view_bottom: [max_view_width]i16 = undefined,
    /// The clip lines a room hands to the rooms behind its openings, one set
    /// per depth: only one room per depth is being drawn at a time. The
    /// second pair is for the lower of two openings.
    portal_clips: [max_depth][4][max_view_width]i16 = undefined,
    projected: [max_frame_walls]visibility.Wall = undefined,
    sorted: [max_frame_walls]visibility.Wall = undefined,
    turned: [max_sector_vertices]projection.Vec2 = undefined,
    busy_flags: [max_level_walls]bool = undefined,
    busy: [max_level_sectors][]bool = undefined,
    projected_rooms: [max_level_sectors]?[]visibility.Wall = undefined,
    holds_models: [max_level_sectors]bool = undefined,
    finished: [max_level_sectors]bool = undefined,
    visited: [max_level_sectors]bool = undefined,
    /// Which sectors' actors the object pass has already placed in the view.
    object_sectors: [max_level_sectors]bool = undefined,

    /// The caller owns the result and frees it with `destroy`.
    pub fn create(allocator: std.mem.Allocator) !*Workspace {
        const self = try allocator.create(Workspace);
        self.* = .{};

        return self;
    }

    pub fn destroy(self: *Workspace, allocator: std.mem.Allocator) void {
        std.debug.assert(!self.in_use);
        allocator.destroy(self);
    }

    /// Refuses a level bigger than the storage was made for.
    pub fn checkLevel(level: *const level_module.Level) !void {
        if (level.sectors.len > max_level_sectors) return error.LevelTooLargeForRenderWorkspace;

        var wall_count: usize = 0;

        for (level.sectors) |sector| {
            if (sector.vertices.len > max_sector_vertices) return error.LevelTooLargeForRenderWorkspace;
            wall_count += sector.walls.len;
        }

        if (wall_count > max_level_walls) return error.LevelTooLargeForRenderWorkspace;
    }
};

/// Where a room is seen from: the columns and rows of the window it is drawn
/// into, the wall it is seen through, and how far away that wall starts.
const Visit = struct {
    room: usize,
    window: planes.ClipWindow,
    entrance: ?visibility.Wall,
    minimum_z: f32,
    depth: usize,
    /// Column depth mode, handed on from the room this one is seen from.
    column_depth: bool,
    column_depths: []i16,
};

pub const Frame = struct {
    workspace: *Workspace,
    view: *const camera.View,
    angles: *const camera.Angles,
    level: *const level_module.Level,
    scene: *const scene_module.Scene,
    textures: []const texture.Texture,
    pixels: []u8,
    lighting: walls.Lighting,
    arithmetic: raster.SpanArithmetic,
    blend_table: ?[]const u8 = null,
    objects: ?*objects_module.Objects = null,
    /// Set only by the tool that records the drawing order for docs/render.
    steps: ?*StepRecorder = null,
    ticks: u32,
    depth: walls.DepthBuffer,
    /// The window count starts at 1, so one window fewer fits than the limit.
    total_windows: usize = 1,
    total_projected: usize = 0,
    total_filtered: usize = 0,
    sector_visits: usize = 0,
    /// The rooms this frame drew.
    visited: []bool,

    /// Takes `workspace` until `deinit`; a second frame on the same workspace
    /// is refused while this one is open.
    pub fn init(
        workspace: *Workspace,
        view: *const camera.View,
        angles: *const camera.Angles,
        level: *const level_module.Level,
        scene: *const scene_module.Scene,
        textures: []const texture.Texture,
        pixels: []u8,
        lighting: walls.Lighting,
        arithmetic: raster.SpanArithmetic,
        ticks: u32,
    ) !Frame {
        const width: usize = @intCast(view.width);

        if (pixels.len != width * @as(usize, @intCast(view.height))) return error.InvalidFramebuffer;
        if (view.width > max_view_width) return error.ViewTooWideForRenderWorkspace;
        if (view.height > max_view_height) return error.ViewTooTallForRenderWorkspace;
        if (workspace.in_use) return error.RenderWorkspaceInUse;

        try Workspace.checkLevel(level);

        const rooms = level.sectors.len;
        var next: usize = 0;

        for (workspace.busy[0..rooms], level.sectors) |*flags, sector| {
            flags.* = workspace.busy_flags[next..][0..sector.walls.len];
            next += sector.walls.len;
        }

        @memset(workspace.busy_flags[0..next], false);
        @memset(workspace.projected_rooms[0..rooms], null);
        @memset(workspace.holds_models[0..rooms], false);
        @memset(workspace.finished[0..rooms], false);
        @memset(workspace.visited[0..rooms], false);
        @memset(workspace.depth_counts[0..width], 0);
        @memset(workspace.depth_furthest[0..width], 0);
        for (&workspace.column_depths) |*row| @memset(row[0..width], 0);

        workspace.edges = .{
            .view_top = view.top,
            .view_bottom = view.bottom,
            .top_limit = view.top - 1,
            .bottom_limit = view.bottom + 1,
        };
        workspace.in_use = true;

        return .{
            .workspace = workspace,
            .view = view,
            .angles = angles,
            .level = level,
            .scene = scene,
            .textures = textures,
            .pixels = pixels,
            .lighting = lighting,
            .arithmetic = arithmetic,
            .ticks = ticks,
            .visited = workspace.visited[0..rooms],
            .depth = .{
                .strips = workspace.depth_strips[0 .. width * walls.strips_per_column],
                .counts = workspace.depth_counts[0..width],
                .furthest = workspace.depth_furthest[0..width],
            },
        };
    }

    /// Hands the workspace back; `visited` is not valid afterwards.
    pub fn deinit(self: *Frame) void {
        std.debug.assert(self.workspace.in_use);
        self.workspace.in_use = false;
        self.* = undefined;
    }

    /// Draws the frame from the camera's room, then the sprites left for last.
    pub fn draw(self: *Frame, sector: usize) !void {
        if (sector >= self.level.sectors.len) return error.InvalidCameraSector;

        const width = self.columnCount();
        const top = self.workspace.view_top[0..width];
        const bottom = self.workspace.view_bottom[0..width];

        @memset(top, @intCast(self.view.top));
        @memset(bottom, @intCast(self.view.bottom));

        try self.visit(.{
            .room = sector,
            .window = .{
                .left = self.view.left,
                .right = self.view.right,
                .top = self.view.top,
                .bottom = self.view.bottom,
                .inner_top = self.view.top,
                .inner_bottom = self.view.bottom,
                .top_clip = top,
                .bottom_clip = bottom,
            },
            .entrance = null,
            .minimum_z = 0,
            .depth = 1,
            .column_depth = false,
            .column_depths = self.workspace.column_depths[0][0..width],
        });

        if (self.objects) |objects| try objects.drawFinal(&self.depth);
    }

    fn columnCount(self: *const Frame) usize {
        return @intCast(self.view.width);
    }

    /// The room's walls as the camera sees them, worked out on the room's
    /// first visit of the frame and kept for the next ones.
    fn projectRoom(self: *Frame, room: usize) ![]visibility.Wall {
        if (self.workspace.projected_rooms[room]) |kept| return kept;

        const sector = self.level.sectors[room];
        const turned = self.workspace.turned[0..sector.vertices.len];

        try projection.transform(self.view, sector.vertices, turned);

        const free = self.workspace.projected[self.total_projected..];
        var count: usize = 0;

        for (sector.walls, self.scene.sectors[room].walls, 0..) |wall, state, index| {
            const seen = try projection.project(self.view, turned[wall.v1], turned[wall.v2], state.length, index) orelse continue;

            // Counted even past the limit, so the error below fires exactly
            // when the frame runs out.
            if (count < free.len) free[count] = .{ .projected = seen, .first = turned[wall.v1], .second = turned[wall.v2] };
            count += 1;
        }

        self.total_projected += count;
        if (self.total_projected > max_frame_walls) return error.MaximumProjectedWalls;

        self.workspace.projected_rooms[room] = free[0..count];

        return free[0..count];
    }

    fn visit(self: *Frame, here: Visit) anyerror!void {
        const room = here.room;
        const scene_room = self.scene.sectors[room];

        self.sector_visits += 1;
        self.visited[room] = true;

        if (self.steps) |steps| steps.enterRoom(room);
        defer if (self.steps) |steps| steps.leaveRoom();

        try scene_room.validateSlopes();

        // A room's models are found the first time it is projected, with
        // the room under its water surface unless it is under water itself.
        if (self.workspace.projected_rooms[room] == null) if (self.objects) |objects| {
            const sector = self.level.sectors[room];

            self.workspace.holds_models[room] = objects.collectSector(room);
            if (sector.vadjoin >= 0 and !scene_room.flags.underwater) _ = objects.collectSector(@intCast(sector.vadjoin));
        };

        const column_depth = here.column_depth or self.workspace.holds_models[room];
        const projected = try self.projectRoom(room);
        const busy = self.workspace.busy[room];

        for (projected) |*wall| wall.active = busy[wall.projected.wall_index];

        const sorted = try self.sortWalls(projected, here, scene_room.runtime_flags.convex);
        const first_edge = self.workspace.edges.count;
        const edges = &self.workspace.edges;

        edges.view_top = here.window.top;
        edges.view_bottom = here.window.bottom;
        edges.top_limit = here.window.top - 1;
        edges.bottom_limit = here.window.bottom + 1;

        const lighting = self.roomLighting(room);
        const width = self.columnCount();
        var ctx = walls.Context{
            .view = self.view,
            .pixels = self.pixels,
            .clip_top = here.window.top_clip,
            .clip_bottom = here.window.bottom_clip,
            .top_y = self.workspace.top_y[0..width],
            .bottom_y = self.workspace.bottom_y[0..width],
            .window_top = here.window.top,
            .window_bottom = here.window.bottom,
            .edges = edges,
            .lighting = lighting,
            .textures = self.textures,
            .depth = &self.depth,
            .dynamic_depth = here.column_depths,
            .dynamic = column_depth,
            .steps = self.steps,
        };

        var windows: walls.WindowList = undefined;

        windows.reset(&self.total_windows);

        var double_openings = false;

        for (sorted) |seen| {
            const index = seen.projected.wall_index;
            const state = &scene_room.walls[index];

            if (state.render_flags.double_adjoin) {
                double_openings = true;
                try self.drawDoubleOpening(&ctx, &windows, room, seen.projected, first_edge);
                state.runtime_flags.changed = true;
            } else try walls.draw(&ctx, &windows, try self.wallJob(room, seen.projected, .single));

            state.runtime_flags.seen = true;
        }

        try self.drawPlanes(room, here.window, lighting, first_edge);

        if (windows.count != 0 and here.depth < max_depth)
            try self.visitWindows(&ctx, windows.entries[0..windows.count], here, projected, column_depth, double_openings);

        if (column_depth) if (self.objects) |objects| try objects.drawDynamic(room, here.window, here.column_depths, lighting);

        self.workspace.finished[room] = true;
    }

    fn sortWalls(self: *Frame, projected: []const visibility.Wall, here: Visit, convex: bool) ![]visibility.Wall {
        // Rooms further in keep their sorted walls after this room's.
        const free = self.workspace.sorted[self.total_filtered..];
        const bounds = visibility.Window{ .left = here.window.left, .right = here.window.right, .minimum_z = here.minimum_z };
        const count = if (convex)
            visibility.convex(projected, free, bounds, here.entrance)
        else
            visibility.filter(projected, free, bounds, here.entrance);

        if (!convex) std.mem.sortUnstable(visibility.Wall, free[0..count], {}, leftFirst);

        self.total_filtered += count;

        return free[0..count];
    }

    /// The room's light, rounded, and its minimum.
    fn roomLighting(self: *const Frame, room: usize) walls.Lighting {
        var lighting = self.lighting;
        const ambient = m.integer(m.add(@floatFromInt(self.level.sectors[room].ambient), 0.5));

        lighting.ambient = ambient;
        lighting.ambient_min = (ambient >> 1) +% (ambient >> 2) +% (ambient >> 3);

        return lighting;
    }

    /// A wall with two neighbours, one above the other, drawn in two passes
    /// whose outlines are joined into one.
    fn drawDoubleOpening(
        self: *Frame,
        ctx: *walls.Context,
        windows: *walls.WindowList,
        room: usize,
        seen: projection.ProjectedWall,
        first_edge: usize,
    ) !void {
        try walls.draw(ctx, windows, try self.wallJob(room, seen, .upper_opening));
        try walls.draw(ctx, windows, try self.wallJob(room, seen, .lower_opening));

        const edges = &self.workspace.edges;
        if (edges.count < first_edge + 2) return error.InvalidDoubleAdjoinEdges;

        const lower = edges.entries[edges.count - 1];
        const upper = &edges.entries[edges.count - 2];

        upper.bottom_first = lower.bottom_first;
        upper.bottom_last = lower.bottom_last;
        upper.bottom_step = lower.bottom_step;
        upper.bottom_max = lower.bottom_max;
        upper.bottom_min = lower.bottom_min;
        edges.count -= 1;
    }

    /// What to draw for one pass of a wall.
    fn wallJob(self: *const Frame, room: usize, seen: projection.ProjectedWall, pass: walls.Pass) !walls.Job {
        const sector = self.level.sectors[room];
        const state = self.scene.sectors[room].walls[seen.wall_index];
        var wall = sector.walls[seen.wall_index];

        wall.flags = state.flags;

        var job = walls.Job{
            .sector = room,
            .wall = wall,
            .seen = seen,
            .shape = .solid,
            .pass = pass,
            .room = try self.heights(room, seen),
            .floor_height = sector.floor.height,
            .floor_sloped = self.scene.sectors[room].flags.sloped_floor,
            .room_flags = self.scene.sectors[room].flags,
        };

        if (wall.adjoin < 0) return job;

        const upper_room: usize = @intCast(wall.adjoin);
        const neighbor: usize = if (pass == .lower_opening) @intCast(wall.dadjoin) else upper_room;
        // Which strips the neighbours leave, as worked out at load; where the
        // sky carries on into the (upper) neighbour, that strip isn't drawn.
        const parts = state.render_flags;
        const carries_on = self.scene.sectors[upper_room].flags;
        const upper = switch (pass) {
            .single, .upper_opening => parts.top,
            .lower_opening => true,
        } and !carries_on.sky_ceiling_adjoin;
        const lower = pass != .upper_opening and parts.bottom and !carries_on.sky_floor_adjoin;

        job.shape = if (upper and lower) .both else if (upper) .upper else if (lower) .lower else .open;
        job.neighbor = try self.heights(neighbor, seen);
        job.neighbor_flags = self.scene.sectors[neighbor].flags;
        job.neighbor_ceiling_sloped = self.scene.sectors[if (job.shape == .both) upper_room else neighbor].flags.sloped_ceiling;

        switch (pass) {
            .single => {},
            // Draws down to the upper neighbour's floor.
            .upper_opening => job.room.floor = (try self.heights(upper_room, seen)).floor,
            // Draws from the upper neighbour's floor, with the mid texture
            // between the two openings.
            .lower_opening => {
                job.room.ceiling = (try self.heights(upper_room, seen)).floor;
                job.wall.top = wall.mid;
            },
        }

        return job;
    }

    /// A room's floor and ceiling heights at the wall's two ends.
    fn heights(self: *const Frame, room: usize, seen: projection.ProjectedWall) !walls.Heights {
        return .{
            .ceiling = .{ try self.heightAt(room, .ceiling, seen, 0), try self.heightAt(room, .ceiling, seen, 1) },
            .floor = .{ try self.heightAt(room, .floor, seen, 0), try self.heightAt(room, .floor, seen, 1) },
        };
    }

    fn heightAt(self: *const Frame, room: usize, side: planes.Side, seen: projection.ProjectedWall, end: u1) !f32 {
        const state = self.scene.sectors[room];
        const sector = self.level.sectors[room];

        if (!state.flags.sloped(side == .ceiling)) return if (side == .ceiling) sector.ceiling.height else sector.floor.height;

        const slope = (if (side == .ceiling) state.ceiling_slope else state.floor_slope) orelse return error.MissingSceneSlope;
        const x = if (end == 0) seen.world_x1 else seen.world_x2;
        const z = if (end == 0) seen.world_z1 else seen.world_z2;

        return m.sub(m.sub(slope.constant, m.mul(slope.coeff_z, z)), m.mul(slope.coeff_x, x));
    }

    /// The ceiling, then the floor, into what the room's walls left open.
    /// On water the surface texture ripples.
    fn drawPlanes(self: *Frame, room: usize, window: planes.ClipWindow, lighting: walls.Lighting, first_edge: usize) !void {
        const scene_room = self.scene.sectors[room];
        var sector = self.level.sectors[room];

        sector.flags = scene_room.flags;

        const edges = &self.workspace.edges;
        const width = self.columnCount();
        const ctx = planes.Context{
            .pixels = self.pixels,
            .view = self.view,
            .angles = self.angles,
            .textures = self.textures,
            .window = window,
            .edges = edges.entries[first_edge..edges.count],
            .top_y = self.workspace.top_y[0..width],
            .bottom_y = self.workspace.bottom_y[0..width],
            .top_limit = edges.top_limit,
            .bottom_limit = edges.bottom_limit,
            .lighting = lighting,
            .arithmetic = self.arithmetic,
            .row_starts = self.workspace.row_starts[0..@intCast(self.view.height)],
            .steps = self.steps,
        };

        var rippled: [4096]u8 = undefined;
        const water_above = sector.vadjoin >= 0;
        const ripples: ?planes.Side = if (sector.flags.underwater and water_above)
            .ceiling
        else if (water_above or sector.flags.rippling_floor)
            .floor
        else
            null;

        if (ripples) |side| {
            const surface = if (side == .ceiling) sector.ceiling.texture else sector.floor.texture;

            try ripple.warp64(self.angles, try self.texels(surface), &rippled, self.ticks);
        }

        try planes.draw(ctx, &sector, .ceiling, scene_room.ceiling_slope, if (ripples == .ceiling) &rippled else null);
        try planes.draw(ctx, &sector, .floor, scene_room.floor_slope, if (ripples == .floor) &rippled else null);
    }

    fn texels(self: *const Frame, index: i32) ![]const u8 {
        if (index < 0 or index >= self.textures.len) return error.InvalidPlaneTexture;

        return self.textures[@intCast(index)].pixels;
    }

    /// Narrows the clip lines to every window first, then visits the room
    /// behind each, in the order they were found, and draws mid textures
    /// over the openings on the way back.
    fn visitWindows(
        self: *Frame,
        ctx: *walls.Context,
        windows: []const walls.Portal,
        here: Visit,
        projected: []const visibility.Wall,
        column_depth: bool,
        double_openings: bool,
    ) !void {
        const room = here.room;
        const sector = self.level.sectors[room];
        const scene_room = self.scene.sectors[room];
        const width = self.columnCount();
        const clips = &self.workspace.portal_clips[here.depth];
        const top = copyClip(&clips[0], here.window.top_clip);
        const bottom = copyClip(&clips[1], here.window.bottom_clip);
        // Lower openings of double openings get their own copy.
        const lower_top = if (double_openings) copyClip(&clips[2], here.window.top_clip) else top;
        const lower_bottom = if (double_openings) copyClip(&clips[3], here.window.bottom_clip) else bottom;

        for (windows) |window| narrow(
            window.edge,
            here.window,
            if (window.lower_opening) lower_top else top,
            if (window.lower_opening) lower_bottom else bottom,
        );

        for (windows) |window| {
            const seen = window.projected;
            const wall = sector.walls[seen.wall_index];
            const state = scene_room.walls[seen.wall_index];
            const next = if (window.lower_opening) wall.dadjoin else wall.adjoin;
            if (next < 0) return error.InvalidPortalSector;

            const neighbor: usize = @intCast(next);
            const edge = window.edge;
            const mid = state.flags.mid_texture_on_adjoin;
            const hands_on = column_depth or mid;
            const depths = self.workspace.column_depths[here.depth][0..width];

            if (hands_on) @memcpy(depths, here.column_depths);

            self.workspace.busy[room][seen.wall_index] = true;
            defer self.workspace.busy[room][seen.wall_index] = false;

            try self.visit(.{
                .room = neighbor,
                .window = .{
                    .left = edge.left,
                    .right = edge.right,
                    .top = @max(here.window.top, edge.top_min),
                    .bottom = @min(here.window.bottom, edge.bottom_max),
                    .inner_top = @max(here.window.inner_top, edge.top_max),
                    .inner_bottom = @min(here.window.inner_bottom, edge.bottom_min),
                    .top_clip = if (window.lower_opening) lower_top else top,
                    .bottom_clip = if (window.lower_opening) lower_bottom else bottom,
                },
                .entrance = findWall(projected, seen.wall_index),
                .minimum_z = @min(seen.z1, seen.z2),
                .depth = here.depth + 1,
                .column_depth = hands_on,
                .column_depths = depths,
            });

            // The neighbour's column distances come back over the opening,
            // unless it keeps them or this room was already finished once.
            if ((hands_on or self.workspace.holds_models[neighbor]) and
                !self.scene.sectors[neighbor].runtime_flags.keeps_depth and !self.workspace.finished[room])
            {
                const start: usize = @intCast(edge.left);
                const end: usize = @intCast(edge.right + 1);

                @memcpy(here.column_depths[start..end], depths[start..end]);
            }

            if (mid) {
                var drawn = wall;

                drawn.flags = state.flags;
                try walls.drawMid(ctx, drawn, seen, edge, state.mid_height, self.blend_table);
            }
        }
    }
};

fn leftFirst(_: void, a: visibility.Wall, b: visibility.Wall) bool {
    return a.projected.visible_left < b.projected.visible_left;
}

fn copyClip(storage: *[max_view_width]i16, clip: []const i16) []i16 {
    const copy = storage[0..clip.len];

    @memcpy(copy, clip);

    return copy;
}

fn findWall(projected: []const visibility.Wall, index: usize) visibility.Wall {
    for (projected) |wall| if (wall.projected.wall_index == index) return wall;
    unreachable;
}

/// Narrows the clip lines over a window's columns: the new top is the lower
/// of the parent's top and the window's top line, but never past the
/// parent's bottom + 1; the bottom the same way, mirrored.
fn narrow(edge: walls.Edge, parent: planes.ClipWindow, top: []i16, bottom: []i16) void {
    var top_row = edge.top_first;
    var bottom_row = edge.bottom_first;

    for (@as(usize, @intCast(edge.left))..@as(usize, @intCast(edge.right + 1))) |x| {
        const y1 = m.integer(top_row);
        const y2 = m.integer(bottom_row);

        if (y1 > parent.top_clip[x]) top[x] = @intCast(@min(y1, parent.bottom_clip[x] + 1));
        if (y2 < parent.bottom_clip[x]) bottom[x] = @intCast(@max(y2, parent.top_clip[x] - 1));

        top_row = m.add(top_row, edge.top_step);
        bottom_row = m.add(bottom_row, edge.bottom_step);
    }
}

fn checkGeometryReference(initial_state: bool) !void {
    const allocator = std.testing.allocator;
    const geometry = try fixtures.archive("inputs/OUTLAWS_CD1/OUTLAWS/OLGEO.LAB");
    const texture_archive = try fixtures.archive("inputs/OUTLAWS_CD1/OUTLAWS/OLTEX.LAB");
    const system = try fixtures.archive("inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB");
    var level = try level_module.Level.parse(allocator, try geometry.find("hideout.lvb", 0));
    defer level.deinit();
    const initial_module = @import("../../initial_state.zig");
    var initial = if (initial_state) try initial_module.InfStartup.apply(
        allocator,
        &level,
        try geometry.find("hideout.inf", 0),
    ) else null;

    defer if (initial) |*state| state.deinit();
    const angles = camera.Angles.init();
    var scene = try scene_module.Scene.init(allocator, &level, &angles);
    defer scene.deinit();

    if (initial) |state| state.applyScene(&level, &scene);

    const textures = try allocator.alloc(texture.Texture, level.textures.len);
    defer allocator.free(textures);
    var loaded: usize = 0;
    defer for (textures[0..loaded]) |tex| tex.deinit(allocator);

    for (textures, level.textures) |*tex, name| {
        tex.* = try texture.loadInitial(allocator, texture_archive, name);
        loaded += 1;
    }

    const cmap = try system.parsed("HIDEOUT.PCX", 0, texture.decodeColorMap, .{allocator});
    defer allocator.free(cmap);
    const dmap = texture.defaultDepthMap();
    var view = try camera.View.init(allocator, &angles, 640, 480);
    defer view.deinit(allocator);

    view.setParallax(level.parallax.x, level.parallax.z);
    view.setPose(&angles, 322.36, 2.5, 271.88, if (initial_state) 8034 else 8035, 0);

    const pixels = try allocator.alloc(u8, 640 * 480);
    defer allocator.free(pixels);

    @memset(pixels, 0);

    const workspace = try Workspace.create(allocator);
    defer workspace.destroy(allocator);
    const lighting = walls.Lighting{
        .force_depth = 0,
        .depth_bias = 0,
        .depth_strength = 0,
        .ambient_bias = 0,
        .ambient = 0,
        .ambient_min = 0,
        .color_map = cmap,
        .depth_map = &dmap,
    };

    var frame = try Frame.init(
        workspace,
        &view,
        &angles,
        &level,
        &scene,
        textures,
        pixels,
        lighting,
        .scalar,
        0,
    );

    var frame_open = true;
    defer if (frame_open) frame.deinit();

    try frame.draw(410);

    try std.testing.expectEqual(@as(usize, 65), frame.sector_visits);
    try std.testing.expectEqual(@as(usize, if (initial_state) 101 else 100), frame.total_projected);
    try std.testing.expectEqual(@as(usize, if (initial_state) 97 else 96), frame.total_filtered);

    const frame_counts = [3]usize{
        frame.sector_visits,
        frame.total_projected,
        frame.total_filtered,
    };

    var hash: [32]u8 = undefined;

    std.crypto.hash.sha2.Sha256.hash(pixels, &hash, .{});
    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, if (initial_state)
        "3f9485f0f7296bca2d7dfa7c41f2dd11968e06afe44cc021d8b4d534136da0e1"
    else
        "43c6694773cf169c571eaf2a8a3b83b5e735634f40bd29a63cc22d2e73b1371b");

    try std.testing.expectEqualSlices(u8, &expected, &hash);
    frame.deinit();
    frame_open = false;

    // A second frame reuses the same storage and draws the same picture.
    @memset(pixels, 0);

    var again = try Frame.init(
        workspace,
        &view,
        &angles,
        &level,
        &scene,
        textures,
        pixels,
        lighting,
        .scalar,
        0,
    );

    defer again.deinit();

    try again.draw(410);
    try std.testing.expectEqual(
        frame_counts,
        [3]usize{ again.sector_visits, again.total_projected, again.total_filtered },
    );

    var hash_again: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(pixels, &hash_again, .{});
    try std.testing.expectEqualSlices(u8, &expected, &hash_again);
}

test "render workspace: one frame at a time, a level and a view that fit" {
    const a = std.testing.allocator;
    var level = std.mem.zeroInit(level_module.Level, .{ .arena = std.heap.ArenaAllocator.init(a) });
    const angles = camera.Angles.init();
    var scene = try scene_module.Scene.init(a, &level, &angles);
    defer scene.deinit();
    var view = try camera.View.init(a, &angles, 64, 48);
    defer view.deinit(a);
    var pixels: [64 * 48]u8 = undefined;
    const lighting = walls.Lighting{
        .force_depth = 0,
        .depth_bias = 0,
        .depth_strength = 0,
        .ambient_bias = 0,
        .ambient = 0,
        .ambient_min = 0,
        .color_map = null,
        .depth_map = null,
    };

    const workspace = try Workspace.create(a);
    defer workspace.destroy(a);

    var frame = try Frame.init(
        workspace,
        &view,
        &angles,
        &level,
        &scene,
        &.{},
        &pixels,
        lighting,
        .scalar,
        0,
    );

    try std.testing.expectError(
        error.RenderWorkspaceInUse,
        Frame.init(workspace, &view, &angles, &level, &scene, &.{}, &pixels, lighting, .scalar, 0),
    );

    frame.deinit();
    var reopened = try Frame.init(
        workspace,
        &view,
        &angles,
        &level,
        &scene,
        &.{},
        &pixels,
        lighting,
        .scalar,
        0,
    );

    reopened.deinit();

    var wide = try camera.View.init(a, &angles, max_view_width + 1, 2);
    defer wide.deinit(a);
    var wide_pixels: [(max_view_width + 1) * 2]u8 = undefined;

    try std.testing.expectError(
        error.ViewTooWideForRenderWorkspace,
        Frame.init(
            workspace,
            &wide,
            &angles,
            &level,
            &scene,
            &.{},
            &wide_pixels,
            lighting,
            .scalar,
            0,
        ),
    );

    // One vertex more than the biggest shipped sector has.
    var big_walls = [_]level_module.Wall{std.mem.zeroes(level_module.Wall)};
    var big_vertices: [max_sector_vertices + 1]level_module.Vec2 = @splat(.{ .x = 0, .z = 0 });
    var big_sectors = [_]level_module.Sector{std.mem.zeroes(level_module.Sector)};

    big_sectors[0].walls = &big_walls;
    big_sectors[0].vertices = &big_vertices;

    var big = std.mem.zeroInit(level_module.Level, .{ .arena = std.heap.ArenaAllocator.init(a) });
    big.sectors = &big_sectors;

    try std.testing.expectError(error.LevelTooLargeForRenderWorkspace, Workspace.checkLevel(&big));
    try std.testing.expectError(
        error.LevelTooLargeForRenderWorkspace,
        Frame.init(workspace, &view, &angles, &big, &scene, &.{}, &pixels, lighting, .scalar, 0),
    );

    try std.testing.expect(!workspace.in_use);
}

test "CD1 hideout geometry exercises the reference portal renderer" {
    try checkGeometryReference(false);
}

test "CD1 campaign-start geometry matches the reference" {
    try checkGeometryReference(true);
}
