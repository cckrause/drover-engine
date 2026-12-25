//! Wall projection: turns a room's corners to the camera and works out
//! which screen columns each wall covers, cut at the view's left and right
//! edges. The rules are in docs/render.md, "Wall projection".

const std = @import("std");

const camera = @import("camera.zig");
const m = @import("math.zig");
pub const Vec2 = camera.Vec2;

/// A wall as the camera sees it, after cutting at the view's edges. The
/// ends are in camera space (x right, z forward).
pub const ProjectedWall = struct {
    wall_index: usize,
    /// The wall's columns before the window cuts it, both included.
    left: i32,
    right: i32,
    z1: f32,
    z2: f32,
    /// Texture units cut off the wall's first end.
    u1: f32,
    x1: f32,
    x2: f32,
    /// The columns still drawn after the window and the walls in front.
    visible_left: i32,
    visible_right: i32,
    /// 0 when the wall runs more sideways than forward, 1 otherwise.
    axis: i32,
    /// The wall's direction: change of the other coordinate per unit along
    /// the main one.
    slope: f32,
    /// Texture units per unit along the main coordinate.
    u_scale: f32,
    /// The cut ends in the level's coordinates, for sloped floors and ceilings.
    world_x1: f32,
    world_z1: f32,
    world_x2: f32,
    world_z2: f32,

    pub const Hit = struct { distance: f32, u: f32 };

    /// Where the wall's line crosses the camera's main axis (z = 0 for a
    /// wall running sideways, x = 0 otherwise), for `Rays`.
    pub fn rays(self: ProjectedWall) Rays {
        const crossing = if (self.axis == 0)
            m.add(m.mul(-self.slope, self.x1), self.z1)
        else
            m.add(m.mul(-self.slope, self.z1), self.x1);

        return .{ .wall = self, .crossing = crossing };
    }

    pub fn hit(self: ProjectedWall, view: *const camera.View, x: usize) Hit {
        return self.rays().hit(view, x);
    }
};

/// Where the ray through each screen column meets one wall.
pub const Rays = struct {
    wall: ProjectedWall,
    crossing: f32,

    /// The hit's distance and its texture position from the wall's (cut)
    /// first end, for screen column `x`.
    pub inline fn hit(self: Rays, view: *const camera.View, x: usize) ProjectedWall.Hit {
        const wall = self.wall;

        if (wall.axis == 0) {
            const along = m.sub(m.div(self.crossing, m.sub(view.reciprocal_x[x], wall.slope)), wall.x1);

            return .{ .distance = m.add(m.mul(along, wall.slope), wall.z1), .u = m.mul(wall.u_scale, along) };
        }

        const distance = m.div(self.crossing, m.sub(view.ray_x[x], wall.slope));

        return .{ .distance = distance, .u = m.mul(m.sub(distance, wall.z1), wall.u_scale) };
    }
};

/// Turns the room's corners into camera space.
pub fn transform(view: *const camera.View, vertices: anytype, output: []Vec2) !void {
    if (vertices.len == 0 or vertices.len != output.len) return error.InvalidSectorVertices;

    for (vertices, output) |corner, *turned| {
        turned.* = .{
            .x = m.add(m.add(m.mul(corner.x, view.cos_yaw), m.mul(corner.z, view.sin_yaw)), view.translation_x),
            .z = m.add(m.add(m.mul(corner.x, view.negative_sin_yaw), m.mul(corner.z, view.cos_yaw)), view.translation_z),
        };
    }
}

const Side = enum { left, right };

/// One end of a wall while it is being cut: its camera-space point and
/// `edge`, its x scaled so that the view's edges are the lines edge = z
/// (right) and edge = -z (left).
const End = struct {
    x: f32,
    z: f32,
    edge: f32,

    fn of(view: *const camera.View, point: Vec2) End {
        return .{ .x = point.x, .z = point.z, .edge = m.mul(point.x, view.cot_half_fov) };
    }

    fn beyond(self: End, side: Side) bool {
        return switch (side) {
            .left => self.edge < -self.z,
            .right => self.z < self.edge,
        };
    }
};

/// Projects the wall from `first` to `second` (camera space), or returns
/// null when it can't be seen. `wall_length` is in world units.
pub fn project(
    view: *const camera.View,
    first: Vec2,
    second: Vec2,
    wall_length: f32,
    wall_index: usize,
) !?ProjectedWall {
    var a = End.of(view, first);
    var b = End.of(view, second);

    // Behind the eye; -0 counts as in front.
    if (a.z < 0 and b.z < 0) return null;
    if (a.beyond(.left) and b.beyond(.left)) return null;
    if (a.beyond(.right) and b.beyond(.right)) return null;

    // Seen only from the side where the first corner is on the left.
    if (m.sub(m.mul(m.sub(b.x, a.x), a.z), m.mul(a.x, m.sub(b.z, a.z))) < 0) return null;

    var texture_start: f32 = 0;
    var texture_length = m.mul(wall_length, 8);
    var right_column: f32 = undefined;
    var left_column: f32 = undefined;

    if (b.beyond(.right)) {
        const cut = cutAt(.right, a, b);

        b = .{ .x = m.mul(cut.depth, view.tan_half_fov), .z = cut.depth, .edge = cut.depth };
        if (cut.fraction != 0) texture_length = m.add(m.mul(cut.fraction, texture_length), texture_length);
        right_column = m.add(m.mul(view.focal, view.tan_half_fov), view.center_x_f);
    } else right_column = columnOf(view, b);

    if (!std.math.isFinite(right_column)) return error.InvalidWallProjection;

    if (a.beyond(.left)) {
        const cut = cutAt(.left, a, b);

        a = .{ .x = -m.mul(cut.depth, view.tan_half_fov), .z = cut.depth, .edge = -cut.depth };

        if (cut.fraction != 0) {
            texture_start = m.mul(texture_length, cut.fraction);
            texture_length = m.sub(texture_length, texture_start);
        }

        left_column = m.sub(view.center_x_f, m.mul(view.focal, view.tan_half_fov));
    } else left_column = columnOf(view, a);

    if (!std.math.isFinite(left_column)) return error.InvalidWallProjection;

    // Rounding the left end and taking one off the rounded right end: two
    // walls meeting at a corner neither share a column nor leave a gap.
    const left = m.integer(m.add(left_column, 0.5));
    const right = m.integer(m.add(right_column, 0.5)) -% 1;
    if (right < left) return null;

    const dx = m.sub(b.x, a.x);
    const dz = m.sub(b.z, a.z);
    const sideways = @abs(dz) < @abs(dx);
    const main = if (sideways) dx else dz;
    if (main == 0) return error.DegenerateProjectedWall;

    const per_unit = m.div(1, main);
    const start = toWorld(view, a);
    const end = toWorld(view, b);

    return .{
        .wall_index = wall_index,
        .left = left,
        .right = right,
        .z1 = a.z,
        .z2 = b.z,
        .u1 = texture_start,
        .x1 = a.x,
        .x2 = b.x,
        .visible_left = left,
        .visible_right = right,
        .axis = @intFromBool(!sideways),
        .slope = m.mul(if (sideways) dz else dx, per_unit),
        .u_scale = m.mul(per_unit, texture_length),
        .world_x1 = start.x,
        .world_z1 = start.z,
        .world_x2 = end.x,
        .world_z2 = end.z,
    };
}

/// Where the wall from `a` to `b` meets the view's `side` edge: the depth
/// there, and the share of the wall between the cut and the end being cut
/// (the second end for the right side, counted negative, the first for the
/// left). The share is measured along whichever of
/// sideways and forward the wall runs more.
fn cutAt(side: Side, a: End, b: End) struct { depth: f32, fraction: f32 } {
    const dx = m.sub(b.x, a.x);
    const dz = m.sub(b.z, a.z);
    // Mirrored for the left side, so both sides meet the line edge = z.
    const sign: f32 = if (side == .right) 1 else -1;
    const a_edge = sign * a.edge;
    const b_edge = sign * b.edge;
    const edge_change = m.sub(b_edge, a_edge);
    var depth = m.sub(m.mul(a_edge, b.z), m.mul(b_edge, a.z));
    const divisor = m.sub(dz, edge_change);

    if (divisor != 0) depth = m.div(depth, divisor);

    const from_z = if (side == .right) b.z else a.z;
    const from_edge = if (side == .right) b_edge else a_edge;
    const fraction = if (@abs(dx) < @abs(dz))
        m.div(m.sub(depth, from_z), dz)
    else if (dx == 0)
        0
    else
        m.div(m.sub(depth, from_edge), edge_change);

    return .{ .depth = depth, .fraction = fraction };
}

fn columnOf(view: *const camera.View, point: End) f32 {
    return m.add(m.mul(m.div(view.focal, point.z), point.x), view.center_x_f);
}

fn toWorld(view: *const camera.View, point: End) Vec2 {
    return .{
        .x = m.add(m.sub(m.mul(point.x, view.cos_yaw), m.mul(point.z, view.sin_yaw)), view.x),
        .z = m.add(m.add(m.mul(point.x, view.sin_yaw), m.mul(point.z, view.cos_yaw)), view.z),
    };
}

test "wall projection clips a crossing wall to inclusive viewport edges" {
    const angles = camera.Angles.init();
    var view = try camera.View.init(std.testing.allocator, &angles, 640, 480);
    defer view.deinit(std.testing.allocator);
    const projected = (try project(
        &view,
        .{ .x = -20, .z = 10 },
        .{ .x = 20, .z = 10 },
        40,
        7,
    )).?;

    try std.testing.expectEqual(@as(i32, 0), projected.left);
    try std.testing.expectEqual(@as(i32, 639), projected.right);
    try std.testing.expectEqual(@as(i32, 0), projected.axis);
    try std.testing.expectEqual(
        @as(?ProjectedWall, null),
        try project(&view, .{ .x = 20, .z = 10 }, .{ .x = -20, .z = 10 }, 40, 7),
    );
}

test "projection records match the reference execution with render control word" {
    const angles = camera.Angles.init();
    var view = try camera.View.init(std.testing.allocator, &angles, 640, 480);
    defer view.deinit(std.testing.allocator);

    view.setPose(&angles, 322.36, 2.5, 271.88, 8035, 0);

    const inputs = [_]struct { first: Vec2, second: Vec2, length: f32 }{
        .{ .first = .{ .x = -20, .z = 10 }, .second = .{ .x = 20, .z = 10 }, .length = 40 },
        .{
            .first = .{ .x = -4.25, .z = 4.75 },
            .second = .{ .x = 20.125, .z = 30.5 },
            .length = 35.5,
        },
        .{ .first = .{ .x = -20, .z = -1 }, .second = .{ .x = 10, .z = 15 }, .length = 34 },
    };

    const expected = [_][16]u32{
        .{
            0,
            639,
            1092616191,
            1092616191,
            1117782017,
            3240099838,
            1092616190,
            0,
            639,
            0,
            0,
            1090519039,
            1134983367,
            1132675067,
            1134329195,
            1132635632,
        },
        .{
            34,
            530,
            1083703296,
            1106509824,
            0,
            3230138368,
            1101070336,
            34,
            530,
            1,
            1064457343,
            1093695308,
            1134784941,
            1132835449,
            1134038440,
            1131428203,
        },
        .{
            0,
            532,
            1086962998,
            1097859072,
            1123571980,
            3234446645,
            1092616192,
            0,
            532,
            0,
            1057523850,
            1091637521,
            1134855200,
            1132788659,
            1134339053,
            1132472089,
        },
    };

    for (inputs, expected) |input, want| {
        const p = (try project(&view, input.first, input.second, input.length, 0)).?;
        const actual = [_]u32{
            @bitCast(
                p.left,
            ),
            @bitCast(p.right),
            @bitCast(p.z1),
            @bitCast(p.z2),
            @bitCast(p.u1),
            @bitCast(p.x1),
            @bitCast(p.x2),
            @bitCast(
                p.visible_left,
            ),
            @bitCast(p.visible_right),
            @bitCast(p.axis),
            @bitCast(p.slope),
            @bitCast(p.u_scale),
            @bitCast(p.world_x1),
            @bitCast(p.world_z1),
            @bitCast(p.world_x2),
            @bitCast(p.world_z2),
        };

        try std.testing.expectEqualSlices(u32, &want, &actual);
    }
}
