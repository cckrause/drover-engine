//! Wall sorting: which of a room's walls are seen, and in which columns.
//! The rules, including the habits that make the result depend on the order
//! of the walls, are in docs/render.md, "Wall sorting".

const std = @import("std");

const m = @import("math.zig");
const projection = @import("projection.zig");
const Vec2 = projection.Vec2;

pub const Wall = struct {
    projected: projection.ProjectedWall,
    /// The wall's corners in camera space, before cutting.
    first: Vec2,
    second: Vec2,
    /// The walk is looking through this wall right now.
    active: bool = false,
};

/// The columns a room is seen through, and the distance its walls must
/// reach past to count.
pub const Window = struct { left: i32, right: i32, minimum_z: f32 };

/// Split pieces kept while sorting one room.
const max_pieces = 40;
const slack: f32 = 0.001;

/// The walls of a room whose walls can't hide each other (one closed outline
/// turning one way), in stored order, starting where their left columns
/// begin to rise. Returns how many went to `output`.
pub fn convex(source: []const Wall, output: []Wall, window: Window, entrance: ?Wall) usize {
    if (source.len == 0 or output.len == 0) return 0;

    var start: usize = 0;
    const last = source.len - 1;

    if (source.len > 1 and left(source[last]) < left(source[0])) {
        start = last;
        while (start > 0 and left(source[start - 1]) <= left(source[start])) start -= 1;
    }

    var count: usize = 0;

    for (0..source.len) |i| {
        var wall = source[(start + i) % source.len];

        if (!passes(wall, window, entrance) or left(wall) > right(wall)) continue;

        clampTo(&wall, window);
        output[count] = wall;
        count += 1;
        if (count == output.len) break;
    }

    return count;
}

/// The walls seen in each column of the window. Walls are placed one at a
/// time in stored order; where a new wall shares columns with one already
/// placed, the one behind is cut back or split. Split pieces are placed
/// again at the end. Returns how many went to `output`, in placing order.
pub fn filter(source: []const Wall, output: []Wall, window: Window, entrance: ?Wall) usize {
    if (source.len == 0 or output.len == 0) return 0;

    var pieces: [max_pieces]Wall = undefined;
    var piece_count: usize = 0;
    var count: usize = 0;
    var next: usize = 0;

    while (next < source.len + piece_count) : (next += 1) {
        var new = if (next < source.len) source[next] else pieces[next - source.len];

        if (!passes(new, window, entrance)) continue;

        clampTo(&new, window);

        var dropped = false;
        var i: usize = 0;

        while (i < count and !dropped) {
            const old = &output[i];

            switch (overlap(new, old.*)) {
                .none => {},
                .new_pokes_right => {
                    if (oldInFrontAtEnds(old.*, new, .right)) new.projected.visible_left = right(old.*) + 1 else old.projected.visible_right = left(new) - 1;
                },
                .new_pokes_left => {
                    if (oldInFrontAtEnds(old.*, new, .left)) new.projected.visible_right = left(old.*) - 1 else old.projected.visible_left = right(new) + 1;
                },
                .old_covers_new => {
                    if (!newInFront(new, old.*)) {
                        dropped = true;
                    } else if (left(old.*) < left(new)) {
                        // The old wall shows on both sides: its right part is a new piece.
                        if (right(new) < right(old.*)) {
                            if (piece_count == max_pieces) dropped = true else {
                                pieces[piece_count] = old.*;
                                pieces[piece_count].projected.visible_left = right(new) + 1;
                                piece_count += 1;
                            }
                        }

                        // Cut even when the piece didn't fit, which leaves a gap.
                        old.projected.visible_right = left(new) - 1;
                    } else old.projected.visible_left = right(new) + 1;
                },
                .new_covers_old => {
                    if (newInFront(new, old.*)) {
                        count -= 1;
                        output[i] = output[count];
                        continue;
                    }

                    if (left(new) < left(old.*)) {
                        if (right(old.*) < right(new)) {
                            if (piece_count == max_pieces) dropped = true else {
                                pieces[piece_count] = new;
                                pieces[piece_count].projected.visible_left = right(old.*) + 1;
                                piece_count += 1;
                            }
                        }

                        new.projected.visible_right = left(old.*) - 1;
                    } else new.projected.visible_left = right(old.*) + 1;
                },
            }

            i += 1;
        }

        if (!dropped and left(new) <= right(new)) {
            output[count] = new;
            count += 1;
            if (count == output.len) break;
        }
    }

    return count;
}

/// How a new wall's columns lie against a placed one's.
const Overlap = enum { none, new_pokes_right, new_pokes_left, old_covers_new, new_covers_old };

fn overlap(new: Wall, old: Wall) Overlap {
    if (left(new) > right(old) or left(old) > right(new)) return .none;

    const old_inside = left(new) <= left(old) and right(old) <= right(new);
    const new_inside = left(old) <= left(new) and right(new) <= right(old);

    if (old_inside) return .new_covers_old;
    if (new_inside) return .old_covers_new;
    if (right(old) <= right(new)) return .new_pokes_right;

    return .new_pokes_left;
}

/// Whether the placed wall is in front where the new one pokes out past it
/// to one side. The ends compared are the placed wall's end on that side and
/// the new wall's other end.
fn oldInFrontAtEnds(old: Wall, new: Wall, side: enum { left, right }) bool {
    const old_end = if (side == .right) old.second else old.first;
    const new_end = if (side == .right) new.first else new.second;

    if (depthsOverlap(old, new)) return !eyeSide(old, new_end) or eyeSide(new, old_end);

    return old_end.z <= new_end.z;
}

/// Whether the new wall is in front of a placed one it covers, or is covered by.
fn newInFront(new: Wall, old: Wall) bool {
    if (!depthsOverlap(old, new)) return old.first.z > new.first.z;
    if (new.first.z < old.first.z) return inFront(new, old);

    return !inFront(old, new);
}

/// `a` is in front of `b`: both of b's ends are behind a's line, or both of
/// a's ends are in front of b's line.
fn inFront(a: Wall, b: Wall) bool {
    return (!eyeSide(a, b.first) and !eyeSide(a, b.second)) or (eyeSide(b, a.first) and eyeSide(b, a.second));
}

fn depthsOverlap(a: Wall, b: Wall) bool {
    return @min(a.first.z, a.second.z) <= @max(b.first.z, b.second.z) and
        @min(b.first.z, b.second.z) <= @max(a.first.z, a.second.z);
}

/// Whether `point` is on the eye's side of the line through `wall`: both
/// are on one side, give or take the slack.
fn eyeSide(wall: Wall, point: Vec2) bool {
    const at_point = cross(wall.first, wall.second, point);
    const at_eye = cross(wall.first, wall.second, .{ .x = 0, .z = 0 });

    return (at_point > -slack and at_eye > -slack) or (at_point < slack and at_eye < slack);
}

fn cross(a: Vec2, b: Vec2, point: Vec2) f32 {
    return m.sub(m.mul(m.sub(point.x, a.x), m.sub(b.z, a.z)), m.mul(m.sub(point.z, a.z), m.sub(b.x, a.x)));
}

/// The checks every wall passes before sorting: not being looked through,
/// reaching past the minimum distance, sharing columns with the window,
/// and passing the entrance test.
fn passes(wall: Wall, window: Window, entrance: ?Wall) bool {
    return !wall.active and
        (window.minimum_z < wall.projected.z1 or window.minimum_z < wall.projected.z2) and
        left(wall) <= window.right and window.left <= right(wall) and
        throughEntrance(wall, entrance);
}

/// Drops a wall with both ends on the eye's side of the entrance's line, or
/// one whose line has both of the entrance's ends behind it.
fn throughEntrance(wall: Wall, entrance: ?Wall) bool {
    const door = entrance orelse return true;

    if (lineSide(door, wall.first) > -slack and lineSide(door, wall.second) > -slack) return false;

    return !(lineSide(wall, door.first) < slack and lineSide(wall, door.second) < slack);
}

fn lineSide(line: Wall, point: Vec2) f32 {
    const dx = m.sub(line.second.x, line.first.x);
    const dz = m.sub(line.second.z, line.first.z);
    const base = m.sub(m.mul(line.first.z, dx), m.mul(line.first.x, dz));

    return m.add(m.sub(m.mul(point.x, dz), m.mul(point.z, dx)), base);
}

fn clampTo(wall: *Wall, window: Window) void {
    wall.projected.visible_left = @max(left(wall.*), window.left);
    wall.projected.visible_right = @min(right(wall.*), window.right);
}

fn left(wall: Wall) i32 {
    return wall.projected.visible_left;
}

fn right(wall: Wall) i32 {
    return wall.projected.visible_right;
}

test "visibility interval and convex paths match the reference" {
    const allocator = std.testing.allocator;
    const bytes = std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "testdata/visibility-reference.json",
        allocator,
        .limited(8 * 1024 * 1024),
    ) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };

    defer allocator.free(bytes);
    const Sample = struct {
        first: [2]f32,
        second: [2]f32,
        projection: [16]u32,
        active: bool,
    };

    const Case = struct {
        seed: u32,
        convex: bool,
        source: []Sample,
        entrance: ?usize,
        left: i32,
        right: i32,
        minimum_z: f32,
        capacity: usize,
        expected: [][17]u32,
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

    for (parsed.value.cases) |case| {
        const source = try allocator.alloc(Wall, case.source.len);
        defer allocator.free(source);

        for (case.source, source, 0..) |sample, *wall, index| {
            const b = sample.projection;
            wall.* = .{
                .first = .{ .x = sample.first[0], .z = sample.first[1] },
                .second = .{ .x = sample.second[0], .z = sample.second[1] },
                .active = sample.active,
                .projected = .{
                    .wall_index = index,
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
                },
            };
        }

        const output = try allocator.alloc(Wall, case.capacity);
        defer allocator.free(output);
        const window = Window{
            .left = case.left,
            .right = case.right,
            .minimum_z = case.minimum_z,
        };

        const entrance = if (case.entrance) |i| source[i] else null;
        const count = if (case.convex) convex(
            source,
            output,
            window,
            entrance,
        ) else filter(source, output, window, entrance);

        if (count != case.expected.len) std.debug.print(
            "\nvisibility seed{} convex{} count{} expected{}\n",
            .{ case.seed, case.convex, count, case.expected.len },
        );

        try std.testing.expectEqual(case.expected.len, count);

        for (output[0..count], case.expected) |wall, expected| {
            const p = wall.projected;
            const actual = [_]u32{
                @intCast(p.wall_index),
                @bitCast(p.left),
                @bitCast(p.right),
                @bitCast(p.z1),
                @bitCast(p.z2),
                @bitCast(p.u1),
                @bitCast(p.x1),
                @bitCast(p.x2),
                @bitCast(p.visible_left),
                @bitCast(p.visible_right),
                @bitCast(p.axis),
                @bitCast(p.slope),
                @bitCast(p.u_scale),
                @bitCast(p.world_x1),
                @bitCast(p.world_z1),
                @bitCast(p.world_x2),
                @bitCast(p.world_z2),
            };

            if (!std.mem.eql(
                u32,
                &expected,
                &actual,
            )) std.debug.print("\nvisibility seed{} convex{}\n", .{ case.seed, case.convex });

            try std.testing.expectEqualSlices(u32, &expected, &actual);
        }
    }
}
