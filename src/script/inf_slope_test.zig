//! Tilting floors and ceilings: how a slope elevator turns its slopes.
//!
//! Checked against a generated reference fixture; skips when it is not
//! installed (see testing/fixtures.zig).

const std = @import("std");

const level_module = @import("../assets/level.zig");
const camera = @import("../render/backends/software/camera.zig");
const scene_module = @import("../render/scene.zig");
const fixtures = @import("../testing/fixtures.zig");
const bits = @import("../util/bits.zig");
const inf = @import("inf.zig");
const geometry = @import("inf_geometry.zig");

const SectorState = struct {
    sector: usize,
    floor: ?[]const i64,
    ceiling: ?[]const i64,
    runtime: u32,
};

const Fixture = struct {
    executable_sha256: []const u8,
    results_sha256: []const u8,
    cases: []const struct {
        name: []const u8,
        kind: u32,
        primary: usize,
        slaves: []const usize,
        start_bits: u32,
        samples: []const struct {
            delta_bits: u32,
            value_bits: u32,
            state: []const SectorState,
        },
    },
};

fn expectSlope(expected: ?[]const i64, actual: ?scene_module.Slope) !void {
    const want = expected orelse return std.testing.expect(actual == null);
    const s = actual orelse return error.TestExpectedSlope;

    try std.testing.expectEqual(want[0], s.angle);

    const words = [_]f32{
        s.min_y,         s.max_y,         s.coeff_x,       s.coeff_z,
        s.hinge_first.x, s.hinge_first.y, s.hinge_first.z, s.origin.x,
        s.origin.y,      s.origin.z,      s.constant,      s.u_axis.x,
        s.u_axis.y,      s.u_axis.z,      s.v_axis.x,      s.v_axis.y,
        s.v_axis.z,      s.u_offset,      s.v_offset,
    };

    for (want[1..], words) |w, got| try std.testing.expectEqual(
        @as(u32, @intCast(w)),
        @as(u32, @bitCast(got)),
    );
}

test "Shadow Gulch slope elevators turn their slopes like the reference" {
    const a = std.testing.allocator;
    const bytes = try fixtures.read(a, "testdata/slope-lift-reference.json");
    defer a.free(bytes);

    const fixture = try std.json.parseFromSlice(
        Fixture,
        a,
        bytes,
        .{ .ignore_unknown_fields = true },
    );

    defer fixture.deinit();

    try std.testing.expectEqualStrings(
        "d2946541c007d5cf72f13c5b049e5a822768c064b6a1ebdb791881b187d44a4f",
        fixture.value.executable_sha256,
    );

    try std.testing.expectEqualStrings(
        "d328b6f82645d6f94490a7fc6f0d2bac8a444d57c7dc65c8952b0c60d655a1ac",
        fixture.value.results_sha256,
    );

    try std.testing.expectEqual(@as(usize, 3), fixture.value.cases.len);

    const archive = try fixtures.archive("inputs/OUTLAWS_CD2/OUTLAWS/OLGEO.LAB");
    const angles = camera.Angles.init();

    for (fixture.value.cases) |case| {
        var level = try level_module.Level.parse(a, try archive.find("SHGULCH.LVB", 0));
        defer level.deinit();
        var scene = try scene_module.Scene.init(a, &level, &angles);
        defer scene.deinit();

        scene.sectors[case.primary].runtime_flags = .{};

        for (case.slaves) |slave| scene.sectors[slave].runtime_flags = .{};

        var world = geometry.World{
            .level = &level,
            .scene = &scene,
            .angles = &angles,
            .actors = &.{},
            .collision_diameter = 0,
        };

        var runtime = inf.Runtime{
            .arena = std.heap.ArenaAllocator.init(a),
            .elevators = undefined,
            .triggers = &.{},
            .classes = &.{},
        };

        try runtime.reserveLists();
        defer runtime.deinit();

        runtime.elevators = try runtime.arena.?.allocator().dupe(inf.Elevator, &.{.{
            .sector = case.primary,
            .kind = @fromBackingInt(@intCast(case.kind)),
            .speed = 0,
            .value = @bitCast(case.start_bits),
            .runtime_flags = .{ .moving = true, .enabled = true },
        }});

        for (case.slaves) |slave| try runtime.elevators[0].slaves.append(
            runtime.arena.?.allocator(),
            .{ .sector = slave },
        );

        var random: u32 = 0;

        for (case.samples, 0..) |sample, index| {
            // With no target stop, a step moves by the speed times the
            // seconds, so a one-second step moves by exactly the delta.
            runtime.elevators[0].speed = @bitCast(sample.delta_bits);

            try runtime.advance(
                &level,
                @intCast(index + 1),
                1,
                .{ .world = &world, .random = &random },
            );

            errdefer std.debug.print("slope case {s}, sample {d}\n", .{ case.name, index });

            try std.testing.expectEqual(
                sample.value_bits,
                @as(u32, @bitCast(runtime.elevators[0].value)),
            );

            for (sample.state) |expected| {
                const state = scene.sectors[expected.sector];

                try expectSlope(expected.floor, state.floor_slope);
                try expectSlope(expected.ceiling, state.ceiling_slope);

                try std.testing.expectEqual(expected.runtime, bits.word(state.runtime_flags));
            }
        }
    }
}

test "spinning walls and tilting lifts read stops like the original" {
    const a = std.testing.allocator;
    const archive = try fixtures.archive("inputs/OUTLAWS_CD2/OUTLAWS/OLGEO.LAB");
    var level = try level_module.Level.parse(a, try archive.find("SHGULCH.LVB", 0));
    defer level.deinit();
    const angles = camera.Angles.init();
    var scene = try scene_module.Scene.init(a, &level, &angles);
    defer scene.deinit();

    // A named sector with a tilting floor, and another named one whose floor
    // height a stop can name.
    const sloped = for (level.sectors, 0..) |sector, index| {
        if (sector.floor.slope != null and sector.name.len != 0) break index;
    } else return error.TestExpectedSlopedSector;

    const named = for (level.sectors, 0..) |sector, index| {
        if (index != sloped and sector.name.len != 0 and sector.floor.height != 0) break index;
    } else return error.TestExpectedNamedSector;

    const sloped_name = level.sectors[sloped].name;
    const named_name = level.sectors[named].name;
    const text = try std.fmt.allocPrint(
        a,
        "INF 1.0\nITEMS 2\n" ++
            "ITEM: SECTOR NAME: {s}\nSEQ\nCLASS: ELEVATOR SLOPE_FLOOR\n" ++
            "STOP: 90 HOLD\nSTOP: @45 HOLD\nSTOP: {s} HOLD\nSEQEND\n" ++
            "ITEM: SECTOR NAME: {s}\nSEQ\nCLASS: ELEVATOR MORPH_SPIN1\n" ++
            "STOP: -45 HOLD\nSTOP: @30 HOLD\nSTOP: {s} HOLD\nSEQEND\n",
        .{ sloped_name, named_name, named_name, named_name },
    );

    defer a.free(text);

    var random: u32 = 0;
    var runtime = try inf.Runtime.loadWithScene(a, &level, text, &random, &scene, &angles);
    defer runtime.deinit();

    const floor = level.sectors[named].floor.height;
    const expected = [_]struct { sector: usize, kind: inf.Kind, stops: [3]f32 }{
        .{
            .sector = sloped,
            .kind = .slope_floor,
            .stops = .{ @floatFromInt(try level_module.angleFromDegrees(90)), 0, floor },
        },
        .{
            .sector = named,
            .kind = .morph_spin,
            .stops = .{ @floatFromInt(try level_module.angleFromDegrees(-45)), 0, floor },
        },
    };

    for (expected) |want| {
        const elevator = for (runtime.elevators) |elevator| {
            if (elevator.sector == want.sector and elevator.kind == want.kind) break elevator;
        } else return error.TestExpectedElevator;

        try std.testing.expectEqual(@as(usize, 3), elevator.stops.items.len);

        for (elevator.stops.items, want.stops) |stop, value| {
            try std.testing.expectEqual(value, stop.value);
        }
    }
}
