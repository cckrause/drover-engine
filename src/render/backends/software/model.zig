//! Drawing 3D models: placing, face order, clipping, lighting and filling.
//! The rules and their odd habits are in docs/render.md, "3D models".
//!
//! Unlike a sprite, a model's sphere can cross the near plane while its
//! centre is behind it, so the clip tests are per corner. The order of the
//! arithmetic is kept on purpose: with truncating math another order moves
//! corners by a pixel.

const std = @import("std");

const asset = @import("../../../assets/model.zig");
const texture = @import("../../../assets/texture.zig");
const bits = @import("../../../util/bits.zig");
const camera = @import("camera.zig");
const m = @import("math.zig");
const planes = @import("planes.zig");
const walls = @import("walls.zig");
const Vec3 = @import("../../../assets/level.zig").Vec3;
const Lighting = walls.Lighting;

pub const Pose = struct { position: Vec3, yaw: i16, pitch: i16 = 0, roll: i16 = 0 };

pub const Context = struct {
    view: *const camera.View,
    angles: *const camera.Angles,
    pixels: []u8,
    window: planes.ClipWindow,
    depth: []const i16,
    lighting: walls.Lighting,
};

/// The four kinds of face: one color or textured, lit once per face or
/// shaded per corner.
pub const FaceKind = packed struct(u2) {
    shaded_per_corner: bool = false,
    textured: bool = false,

    pub fn of(mode: u32) !FaceKind {
        if (mode > 3) return error.UnsupportedModelShading;

        return @bitCast(@as(u2, @intCast(mode)));
    }

    fn plain(self: FaceKind) bool {
        return !self.shaded_per_corner and !self.textured;
    }
};

pub const Vertex = struct { position: Vec3, uv: asset.Vec2 = .{ .x = 0, .y = 0 }, shade: f32 = 0 };

pub const Projected = struct {
    x: i32,
    y: i32,
    z: f32,
    uv: asset.Vec2 = .{ .x = 0, .y = 0 },
    shade: f32 = 0,
};

const max_corners = 500;
const max_faces = 400;
const max_face_corners = 32;

// Placing

pub fn eligible(view: *const camera.View, point: Vec3, radius: f32, left: i32, right: i32) bool {
    const far = m.add(point.z, radius);
    if (far < 1 or m.add(radius, point.x) < -far or far < m.sub(point.x, radius)) return false;

    if (m.sub(point.z, radius) > 0) {
        const lo = view.center_x +% m.integer(
            m.add(m.mul(m.div(view.focal, point.z), m.sub(point.x, radius)), 0.5),
        );

        const hi = view.center_x +% m.integer(
            m.add(m.mul(m.div(m.add(radius, point.x), point.z), view.focal), 0.5),
        );

        if (right < lo or hi < left or view.right < lo or hi < view.left) return false;
    }

    return true;
}

pub fn rotation(angles: *const camera.Angles, pose: Pose) [9]f32 {
    const p = angles.sinCos(pose.pitch);
    const y = angles.sinCos(pose.yaw);
    const r = angles.sinCos(pose.roll);
    const a = m.mul(r.sin, p.sin);
    const b = m.mul(r.cos, p.sin);

    return .{
        m.add(m.mul(y.sin, a), m.mul(r.cos, y.cos)),
        m.add(m.mul(-r.sin, y.cos), m.mul(y.sin, b)),
        m.mul(p.cos, y.sin),
        m.mul(p.cos, r.sin),
        m.mul(r.cos, p.cos),
        -p.sin,
        m.add(m.mul(y.cos, a), m.mul(-r.cos, y.sin)),
        m.add(m.mul(r.sin, y.sin), m.mul(y.cos, b)),
        m.mul(y.cos, p.cos),
    };
}

pub fn multiply(a: [9]f32, b: [9]f32) [9]f32 {
    return .{
        m.add(m.add(m.mul(b[6], a[6]), m.mul(b[3], a[3])), m.mul(b[0], a[0])),
        m.add(m.add(m.mul(b[3], a[4]), m.mul(b[6], a[7])), m.mul(b[0], a[1])),
        m.add(m.add(m.mul(a[5], b[3]), m.mul(b[6], a[8])), m.mul(b[0], a[2])),
        m.add(m.add(m.mul(b[1], a[0]), m.mul(a[3], b[4])), m.mul(a[6], b[7])),
        m.add(m.add(m.mul(b[4], a[4]), m.mul(b[7], a[7])), m.mul(b[1], a[1])),
        m.add(m.add(m.mul(a[5], b[4]), m.mul(b[1], a[2])), m.mul(b[7], a[8])),
        m.add(m.add(m.mul(b[2], a[0]), m.mul(b[5], a[3])), m.mul(a[6], b[8])),
        m.add(m.add(m.mul(b[5], a[4]), m.mul(a[1], b[2])), m.mul(a[7], b[8])),
        m.add(m.add(m.mul(b[8], a[8]), m.mul(b[2], a[2])), m.mul(b[5], a[5])),
    };
}

pub fn transform(v: Vec3, matrix: [9]f32, offset: Vec3) Vec3 {
    return .{
        .x = m.add(
            m.add(m.add(m.mul(v.y, matrix[3]), m.mul(v.z, matrix[6])), m.mul(matrix[0], v.x)),
            offset.x,
        ),
        .y = m.add(
            m.add(m.add(m.mul(matrix[1], v.x), m.mul(v.y, matrix[4])), m.mul(v.z, matrix[7])),
            offset.y,
        ),
        .z = m.add(
            m.add(m.add(m.mul(matrix[2], v.x), m.mul(v.z, matrix[8])), m.mul(v.y, matrix[5])),
            offset.z,
        ),
    };
}

/// The camera's turn as a matrix.
fn cameraTurn(view: *const camera.View) [9]f32 {
    return .{ view.cos_yaw, 0, view.negative_sin_yaw, 0, 1, 0, view.sin_yaw, 0, view.cos_yaw };
}

/// The model's position seen from the camera.
fn placeInView(view: *const camera.View, turn: [9]f32, position: Vec3) Vec3 {
    const local = Vec3{
        .x = m.sub(position.x, view.x),
        .y = -m.sub(position.y, view.y),
        .z = m.sub(position.z, view.z),
    };

    return .{
        .x = m.add(
            m.add(m.mul(turn[0], local.x), m.mul(turn[6], local.z)),
            m.mul(turn[3], local.y),
        ),
        .y = m.add(
            m.add(m.mul(turn[4], local.y), m.mul(turn[7], local.z)),
            m.mul(turn[1], local.x),
        ),
        .z = m.add(
            m.add(m.mul(turn[2], local.x), m.mul(turn[5], local.y)),
            m.mul(turn[8], local.z),
        ),
    };
}

pub fn draw(ctx: Context, model: *const asset.Model, pose: Pose) !void {
    if (model.vertices.len > max_corners or model.polygons.len > max_faces) return error.ModelLimitsExceeded;
    if (bits.word(model.flags) == bits.word(asset.ModelFlags{ .vertex_colors = true }))
        return error.UnsupportedModelVertexMode;

    const view = ctx.view;
    const turn = cameraTurn(view);
    const offset = placeInView(view, turn, pose.position);
    const matrix = multiply(turn, rotation(ctx.angles, pose));
    var points: [max_corners]Vec3 = undefined;

    for (model.vertices, points[0..model.vertices.len]) |vertex, *point| point.* = transform(
        vertex,
        matrix,
        offset,
    );

    // Faces that point at the eye, with their normals and distances.
    var normals: [max_faces]Vec3 = undefined;
    var distances: [max_faces]f32 = undefined;
    var order: [max_faces]usize = undefined;
    var count: usize = 0;

    for (model.polygons, model.face_normals, 0..) |face, normal_end, i| {
        const second = points[face.indices[1]];

        normals[i] = subtract(transform(normal_end, matrix, offset), second);

        if (dot(normals[i], .{ .x = -second.x, .y = -second.y, .z = -second.z }) < 0) continue;

        var sum: f32 = 0;

        for (face.indices[0..face.count]) |index| sum = m.add(points[index].z, sum);

        distances[i] = m.div(sum, @floatFromInt(face.count));
        order[count] = i;
        count += 1;
    }

    sortFarToNear(order[0..count], &distances);

    const directions = lightDirections(view);
    var shades: [max_corners]f32 = undefined;

    if (model.flags.smooth) {
        if (model.vertex_normals.len != model.vertices.len) return error.MissingModelVertexNormals;

        for (model.vertex_normals, 0..) |normal_end, i| shades[i] = try cornerShade(
            ctx.lighting,
            points[i],
            transform(normal_end, matrix, offset),
            directions,
        );
    }

    for (order[0..count]) |index| {
        const face = model.polygons[index];
        const kind = try FaceKind.of(face.mode);
        var corners: [4]Vertex = undefined;

        for (face.indices[0..face.count], corners[0..face.count], face.uv[0..face.count]) |point, *corner, uv| {
            corner.* = .{
                .position = points[point],
                .uv = uv,
                .shade = if (kind.shaded_per_corner) shades[point] else 0,
            };
        }

        var clipped: [max_face_corners]Vertex = undefined;
        const n = try clip(view, corners[0..face.count], &clipped);

        if (n < 3) continue;

        var projected: [max_face_corners]Projected = undefined;

        for (clipped[0..n], projected[0..n]) |corner, *out| out.* = project(view, corner);

        const table = if (kind.shaded_per_corner) null else try faceLight(
            ctx.lighting,
            normals[index],
            distances[index],
            kind.textured,
            directions,
        );

        try raster(
            ctx,
            projected[0..n],
            kind,
            @truncate(face.color),
            if (face.texture) |t| &model.textures[t] else null,
            table,
        );
    }
}

/// Far to near. Faces at the same distance keep their stored order.
fn sortFarToNear(faces: []usize, distances: []const f32) void {
    std.sort.insertion(usize, faces, distances, fartherFirst);
}

fn fartherFirst(distances: []const f32, a: usize, b: usize) bool {
    return distances[a] > distances[b];
}

fn subtract(a: Vec3, b: Vec3) Vec3 {
    return .{ .x = m.sub(a.x, b.x), .y = m.sub(a.y, b.y), .z = m.sub(a.z, b.z) };
}

fn dot(a: Vec3, b: Vec3) f32 {
    return m.add(m.add(m.mul(b.x, a.x), m.mul(b.y, a.y)), m.mul(b.z, a.z));
}

fn lerp(a: f32, b: f32, fraction: f32) f32 {
    return m.add(m.mul(m.sub(b, a), fraction), a);
}

// Clipping

/// One of the five cuts every face goes through, in this order: distance 1,
/// the view's left and right edges, the model top and bottom limits. The
/// side cuts lie at `coordinate = limit × distance`.
const Cut = struct {
    axis: enum { near, x, y },
    limit: f32 = 1,
    keep_greater: bool,

    fn all(view: *const camera.View) [5]Cut {
        return .{
            .{ .axis = .near, .keep_greater = true },
            .{ .axis = .x, .limit = -1, .keep_greater = true },
            .{ .axis = .x, .limit = 1, .keep_greater = false },
            .{ .axis = .y, .limit = view.model_clip_top, .keep_greater = true },
            .{ .axis = .y, .limit = view.model_clip_bottom, .keep_greater = false },
        };
    }

    fn coordinate(self: Cut, p: Vec3) f32 {
        return switch (self.axis) {
            .near => p.z,
            .x => p.x,
            .y => p.y,
        };
    }

    fn line(self: Cut, p: Vec3) f32 {
        return if (self.axis == .near) 1 else m.mul(p.z, self.limit);
    }

    fn keeps(self: Cut, p: Vec3) bool {
        const value = self.coordinate(p);
        const bound = self.line(p);

        return if (self.keep_greater) value >= bound else value <= bound;
    }

    fn touches(self: Cut, p: Vec3) bool {
        return self.coordinate(p) == self.line(p);
    }

    /// Cuts the face `corners` into `out` and returns the new corner count.
    fn apply(self: Cut, corners: []const Vertex, out: *[max_face_corners]Vertex) !usize {
        var count: usize = 0;
        var previous = corners[corners.len - 1];

        for (corners) |next| {
            const previous_kept = self.keeps(previous.position);
            const next_kept = self.keeps(next.position);

            if (previous_kept) {
                if (count == out.len) return error.ModelPolygonTooLarge;
                out[count] = previous;
                count += 1;
            }

            // A corner lying right on the line makes no new corner.
            if (previous_kept != next_kept and !self.touches(previous.position) and !self.touches(
                next.position,
            )) {
                if (count == out.len) return error.ModelPolygonTooLarge;
                out[count] = self.crossing(previous, next);
                count += 1;
            }

            previous = next;
        }

        return count;
    }

    /// The new corner where the edge from `a` to `b` crosses the cut.
    fn crossing(self: Cut, a: Vertex, b: Vertex) Vertex {
        const p = a.position;
        const q = b.position;
        var corner: Vertex = undefined;
        var fraction: f32 = undefined;

        if (self.axis == .near) {
            fraction = m.div(m.sub(1, p.z), m.sub(q.z, p.z));
            corner.position = .{
                .x = lerp(p.x, q.x, fraction),
                .y = lerp(p.y, q.y, fraction),
                .z = 1,
            };
        } else {
            // The crossing's distance first, then the fraction along
            // whichever changes more: the distance or the coordinate.
            const from = self.coordinate(p);
            const change = m.sub(self.coordinate(q), from);
            const distance_change = m.sub(q.z, p.z);
            const numerator = m.sub(m.mul(q.z, from), m.mul(p.z, self.coordinate(q)));
            const denominator = m.sub(m.mul(distance_change, self.limit), change);
            const distance = if (denominator != 0) m.div(numerator, denominator) else numerator;
            const at = m.mul(self.limit, distance);

            fraction = if (@abs(distance_change) <= @abs(change))
                m.div(m.sub(at, from), change)
            else
                m.div(m.sub(distance, p.z), distance_change);

            corner.position = if (self.axis == .x)
                .{ .x = at, .y = lerp(p.y, q.y, fraction), .z = distance }
            else
                .{ .x = lerp(p.x, q.x, fraction), .y = at, .z = distance };
        }

        corner.uv = .{ .x = lerp(a.uv.x, b.uv.x, fraction), .y = lerp(a.uv.y, b.uv.y, fraction) };
        corner.shade = lerp(a.shade, b.shade, fraction);

        return corner;
    }
};

pub fn clip(
    view: *const camera.View,
    corners: []const Vertex,
    output: *[max_face_corners]Vertex,
) !usize {
    if (corners.len > max_face_corners) return error.ModelPolygonTooLarge;

    var buffers: [2][max_face_corners]Vertex = undefined;
    var count = corners.len;

    @memcpy(buffers[0][0..count], corners);

    const cuts = Cut.all(view);

    for (cuts, 0..) |cut, i| {
        if (count < 3) return 0;

        count = try cut.apply(buffers[i % 2][0..count], &buffers[(i + 1) % 2]);
    }

    @memcpy(output[0..count], buffers[cuts.len % 2][0..count]);

    return count;
}

pub fn project(view: *const camera.View, vertex: Vertex) Projected {
    const scale = m.div(view.focal, vertex.position.z);

    return .{
        .x = view.center_x +% m.integer(m.add(m.mul(scale, vertex.position.x), 0.5)),
        .y = view.horizon +% m.integer(m.add(m.mul(vertex.position.y, scale), 0.5)),
        .z = vertex.position.z,
        .uv = vertex.uv,
        .shade = vertex.shade,
    };
}

// Filling

/// One side of a face's outline, walked one column at a time from the
/// leftmost corner to the rightmost: the top side forward through the
/// corners, the bottom side backward. Each piece runs from one corner to the
/// next and covers the columns between them.
const Outline = struct {
    top: bool,
    kind: FaceKind,
    /// The corner the current piece runs to.
    end: usize = 0,
    columns_left: i32 = 0,
    y: f32 = 0,
    row: i32 = 0,
    y_step: f32 = 0,
    distance: f32 = 0,
    distance_step: f32 = 0,
    u: f32 = 0,
    v: f32 = 0,
    u_step: f32 = 0,
    v_step: f32 = 0,
    shade: f32 = 0,
    shade_step: f32 = 0,

    /// Starts the next piece from corner `from` that covers at least one
    /// column, or returns false at the rightmost corner. A piece ending on
    /// the window's last column also covers that column.
    fn begin(
        self: *Outline,
        corners: []const Projected,
        from: usize,
        rightmost: usize,
        last_column: i32,
    ) bool {
        var start = from;
        var end: usize = undefined;

        while (true) {
            if (start == rightmost) return false;

            end = if (self.top) (start + 1) % corners.len else (start + corners.len - 1) % corners.len;
            self.columns_left = corners[end].x - corners[start].x;

            if (corners[end].x == last_column) self.columns_left += 1;

            if (self.columns_left > 0) break;

            start = end;
        }

        const a = corners[start];
        const b = corners[end];
        const length: f32 = @floatFromInt(self.columns_left);
        const inverse = m.div(1, length);

        self.end = end;
        self.row = a.y;
        self.y = @floatFromInt(a.y);
        self.y_step = spread(@floatFromInt(b.y - a.y), length, inverse, self.kind.plain());
        self.distance = a.z;
        self.distance_step = spread(
            m.sub(b.z, a.z),
            length,
            inverse,
            self.kind.plain() or !self.top,
        );

        self.u = a.uv.x;
        self.v = a.uv.y;
        self.u_step = m.mul(m.sub(b.uv.x, self.u), inverse);
        self.v_step = m.mul(m.sub(b.uv.y, self.v), inverse);
        self.shade = clampShade(a.shade);
        self.shade_step = m.mul(m.sub(b.shade, self.shade), inverse);

        return true;
    }

    /// Moves the row, texture position and shade on by one column. The
    /// distance moves separately (see `raster`).
    fn step(self: *Outline) void {
        self.y = m.add(self.y_step, self.y);
        self.row = m.integer(m.add(self.y, 0.5));

        if (self.kind.textured) {
            self.u = m.add(self.u_step, self.u);
            self.v = m.add(self.v_step, self.v);
        }

        if (self.kind.shaded_per_corner) self.shade = clampShade(
            m.add(self.shade_step, self.shade),
        );
    }
};

/// `change` spread over `length` columns: divided, or times one over the
/// length.
fn spread(change: f32, length: f32, inverse: f32, divide: bool) f32 {
    return if (divide) m.div(change, length) else m.mul(change, inverse);
}

fn clampShade(shade: f32) f32 {
    return @max(@min(shade, 31), 0);
}

pub fn raster(
    ctx: Context,
    corners: []const Projected,
    kind: FaceKind,
    color: u8,
    tex: ?*const texture.Texture,
    table: ?*const [256]u8,
) !void {
    if (corners.len < 3) return;

    var leftmost: usize = 0;
    var rightmost: usize = 0;
    var highest = corners[0].y;
    var lowest = highest;

    for (corners, 0..) |corner, i| {
        if (corner.x < corners[leftmost].x) leftmost = i;
        if (corner.x > corners[rightmost].x) rightmost = i;
        highest = @min(highest, corner.y);
        lowest = @max(lowest, corner.y);
    }

    const w = ctx.window;
    if (corners[leftmost].x >= corners[rightmost].x or highest > w.bottom or lowest < w.top) return;

    var top = Outline{ .top = true, .kind = kind };
    var bottom = Outline{ .top = false, .kind = kind };
    if (!top.begin(corners, leftmost, rightmost, w.right) or !bottom.begin(
        corners,
        leftmost,
        rightmost,
        w.right,
    ))
        return;

    var x = corners[leftmost].x;

    while (true) {
        if (x >= w.left and x <= w.right) try fillColumn(
            ctx,
            x,
            &top,
            &bottom,
            kind,
            color,
            tex,
            table,
        );

        // Both distances move only on columns where the top doesn't start a
        // new piece.
        top.columns_left -= 1;

        if (top.columns_left < 1) {
            if (!top.begin(corners, top.end, rightmost, w.right)) return;
        } else {
            top.step();
            top.distance = m.add(top.distance_step, top.distance);
            bottom.distance = m.add(bottom.distance_step, bottom.distance);
        }

        bottom.columns_left -= 1;

        if (bottom.columns_left < 1) {
            if (!bottom.begin(corners, bottom.end, rightmost, w.right)) return;
        } else bottom.step();

        x += 1;
        if (x > w.right) return;
    }
}

/// Fills column `x` from the bottom outline up to the top outline, clipped
/// to the window, when it lies nearer than the column's wall.
fn fillColumn(
    ctx: Context,
    x: i32,
    top: *Outline,
    bottom: *Outline,
    kind: FaceKind,
    color: u8,
    tex: ?*const texture.Texture,
    table: ?*const [256]u8,
) !void {
    const w = ctx.window;
    const column: usize = @intCast(x);
    const distance = m.mul(m.mul(m.add(top.distance, bottom.distance), 0.25), 2);
    const wall = m.mul(@floatFromInt(@as(i32, ctx.depth[column]) << 12), 0x1p-16);

    if (!(distance < wall) or top.row > w.bottom or bottom.row < w.top) return;

    const first = @max(top.row, w.top_clip[column]);
    const last = @min(bottom.row, w.bottom_clip[column]);
    if (first > last) return;

    const rows: f32 = @floatFromInt(bottom.row - top.row + 1);
    const inverse = m.div(1, rows);
    const skipped: f32 = @floatFromInt(bottom.row - last);
    var u: i32 = 0;
    var v: i32 = 0;
    var u_step: i32 = 0;
    var v_step: i32 = 0;

    if (kind.textured) {
        const t = tex orelse return error.MissingModelTexture;

        // The outlines themselves are clamped, so later columns go on from
        // the clamped positions.
        top.u = clampToTexture(top.u, t.width);
        bottom.u = clampToTexture(bottom.u, t.width);
        top.v = clampToTexture(top.v, t.height);
        bottom.v = clampToTexture(bottom.v, t.height);
        u_step = m.fixed(m.mul(m.sub(top.u, bottom.u), inverse));
        v_step = m.fixed(m.mul(m.sub(top.v, bottom.v), inverse));
        u = startAfter(u_step, skipped, bottom.u);
        v = startAfter(v_step, skipped, bottom.v);
    }

    var shade: i32 = 0;
    var shade_step: i32 = 0;

    if (kind.shaded_per_corner) {
        shade_step = m.fixed(spread(m.sub(top.shade, bottom.shade), rows, inverse, !kind.textured));
        shade = startAfter(shade_step, skipped, bottom.shade);
    }

    // Checkerboard: every other pixel takes a shade half a step lower.
    var half_lower = (x ^ last) & 1 == 0;
    var y = last;

    while (y >= first) : (y -= 1) {
        var pixel = color;

        if (kind.textured) {
            const t = tex.?;
            const offset = (u >> 16) * (@as(i32, 1) << t.height_shift) + (v >> 16);
            if (offset < 0 or offset >= t.pixels.len) return error.InvalidModelTexel;

            pixel = t.pixels[@intCast(offset)];
            u +%= u_step;
            v +%= v_step;
        }

        if (kind.shaded_per_corner) {
            const color_map = ctx.lighting.color_map orelse return error.MissingColorMap;
            const lowered = shade -% 0x8000;
            const chosen = if (half_lower and lowered >= 0) lowered else shade;
            const offset = (chosen >> 16) * 256 + pixel;
            if (offset < 0 or offset >= color_map.len) return error.InvalidModelShade;

            pixel = color_map[@intCast(offset)];
            shade +%= shade_step;
            half_lower = !half_lower;
        } else if (table) |map| pixel = map[pixel];

        ctx.pixels[@as(usize, @intCast(y * ctx.view.width + x))] = pixel;
    }
}

/// A fixed-point start `skipped` steps on from `bottom`.
fn startAfter(step: i32, skipped: f32, bottom: f32) i32 {
    return m.fixed(m.add(m.mul(m.mul(@floatFromInt(step), 0x1p-16), skipped), bottom));
}

/// Below zero (but not -0) becomes 0, size or more becomes size - 1.
fn clampToTexture(value: f32, size: usize) f32 {
    if (m.unsignedBits(value) > 0x80000000) return 0;
    if (value >= @as(f32, @floatFromInt(size))) return @floatFromInt(size - 1);

    return value;
}

// Lighting

/// The light directions: the world's three axes (z, y, x) turned with the
/// camera, each listed twice. Worked out in full precision, rounded to
/// nearest at each step: the axis is turned and moved by the camera's
/// offset, then moved back and flipped.
fn lightDirections(view: *const camera.View) [6]Vec3 {
    const axes = [_]Vec3{
        .{ .x = 0, .y = 0, .z = 1 },
        .{ .x = 0, .y = 1, .z = 0 },
        .{ .x = 1, .y = 0, .z = 0 },
    };

    var result: [6]Vec3 = undefined;

    for (axes, 0..) |axis, i| {
        const direction = lightDirection(view, axis);

        result[i] = direction;
        result[i + axes.len] = direction;
    }

    return result;
}

fn lightDirection(view: *const camera.View, axis: Vec3) Vec3 {
    const sin: f64 = view.sin_yaw;
    const cos: f64 = view.cos_yaw;
    const turned = [3]f32{
        @floatCast(@as(f64, axis.z) * sin + @as(f64, axis.x) * cos + view.translation_x),
        @floatCast(@as(f64, axis.y) - view.y),
        @floatCast(@as(f64, axis.z) * cos - @as(f64, axis.x) * sin + view.translation_z),
    };

    const origin = [3]f32{ view.translation_x, -view.y, view.translation_z };
    var d: [3]f32 = undefined;
    var length: f32 = 0;

    for (turned, origin, &d) |end, start, *out| {
        out.* = @floatCast(-(@as(f64, end) - start));
        length = @floatCast(@as(f64, out.*) * out.* + length);
    }

    const root: f32 = @floatCast(@sqrt(@as(f64, length)));
    const inverse: f32 = if (root > 0) @floatCast(1.0 / @as(f64, root)) else 0;

    return .{
        .x = @floatCast(@as(f64, d[0]) * inverse),
        .y = @floatCast(@as(f64, d[1]) * inverse),
        .z = @floatCast(@as(f64, d[2]) * inverse),
    };
}

/// The light table for a face lit once, or null for full bright.
fn faceLight(
    lighting: Lighting,
    normal: Vec3,
    face_distance: f32,
    textured: bool,
    directions: [6]Vec3,
) !?*const [256]u8 {
    const color_map = lighting.color_map orelse return null;
    if (color_map.len < 32 * 256) return error.InvalidColorMap;

    const ambient = lighting.ambient +% (if (textured) lighting.ambient_bias else @as(i32, 0));
    if (ambient > 30) return null;

    // Too bright: textured faces are full bright, one-color faces take row 0.
    const too_bright: ?*const [256]u8 = if (textured) null else lighting.row(31);
    const distance = m.fixed(if (face_distance <= 0) 0 else face_distance);
    var sum: f32 = 0;

    for (directions) |direction| {
        const cosine = dot(normal, direction);
        if (cosine > 0) sum = m.add(m.mul(31, cosine), sum);
    }

    var light = m.integer(m.mul(ambientFraction(lighting), sum));
    if (light > 30) return too_bright;

    if (lighting.depthFading() or (!textured and lighting.depth_bias < 31)) {
        const depth_light = try lighting.depthLight(distance);
        if (depth_light > 0) light +%= depth_light;
    }

    light = @max(light, ambient);
    light -%= Lighting.distanceLoss(distance);
    light = @max(light, lighting.ambient_min);
    if (light > 30) return too_bright;

    return lighting.row(light);
}

/// A corner's shade, the color map row from 0 (brightest) to 31.
fn cornerShade(lighting: Lighting, point: Vec3, normal_end: Vec3, directions: [6]Vec3) !f32 {
    if (lighting.ambient >= 31) return 0;

    const normal = subtract(normal_end, point);
    var sum: i32 = 0;

    for (directions) |direction| {
        // The direction is moved to the corner and back again.
        const end = Vec3{
            .x = m.add(direction.x, point.x),
            .y = m.add(direction.y, point.y),
            .z = m.add(direction.z, point.z),
        };

        const cosine = dot(normal, subtract(end, point));

        if (cosine > 0) sum +%= m.integer(m.mul(31, cosine));
    }

    var light: f32 = @floatFromInt(m.integer(m.mul(ambientFraction(lighting), @floatFromInt(sum))));
    const distance: f32 = if (m.unsignedBits(point.z) > 0x80000000) 0 else point.z;

    if (lighting.force_depth != 0) {
        const lift = (31 -% try lighting.depthMapValue(m.fixed(
            distance,
        )) -% lighting.depth_bias) *% 65536;

        if (lift > 0) light = m.add(m.mul(@floatFromInt(lift), 0x1p-16), light);
    }

    light = @max(light, @as(f32, @floatFromInt(lighting.ambient)));
    light = m.sub(
        m.sub(light, m.mul(m.mul(distance, 0x1p-21), 2)),
        m.mul(m.mul(distance, 0x1p-22), 2),
    );

    light = @max(light, @as(f32, @floatFromInt(lighting.ambient_min)));
    light = @max(@min(light, 31), 0);

    return m.sub(31, light);
}

/// ambient / 32, as the room's light × 2048 in 16.16 fixed point.
fn ambientFraction(lighting: Lighting) f32 {
    return m.mul(@floatFromInt(lighting.ambient << 11), 0x1p-16);
}

test {
    _ = @import("model_test.zig");
}
