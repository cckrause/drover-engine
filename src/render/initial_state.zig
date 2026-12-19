//! The state the player and its actor start a level with: the defaults,
//! then whatever the character's item definition overrides.
//!
//! Eye height is derived from the actor's height and head height, and the
//! three offsets are added in a fixed order - changing the order changes the
//! first frame's camera. Object angles are quantised once at load and sent
//! on in degrees.

const std = @import("std");

const item_asset = @import("../assets/item.zig");
const level_asset = @import("../assets/level.zig");
const scene_module = @import("scene.zig");
const inf = @import("../script/inf.zig");
const camera = @import("backends/software/camera.zig");
const fixtures = @import("../testing/fixtures.zig");

pub const PlayerEye = struct {
    height: f32,
    head_height: f32,
    eye_offset: f32,

    pub fn fromItem(item: *const item_asset.Item) PlayerEye {
        const height = item.floatValue("HEIGHT") orelse 6.0;
        const head_height = item.floatValue("HEAD_HEIGHT") orelse 0.5;

        return .{
            .height = height,
            .head_height = head_height,
            .eye_offset = height - head_height,
        };
    }

    pub fn position(self: PlayerEye, spawn: level_asset.Vec3) level_asset.Vec3 {
        return .{
            .x = spawn.x,
            .y = @floatCast(@as(f64, self.eye_offset) + spawn.y),
            .z = spawn.z,
        };
    }

    pub fn actorAngles(spawn: level_asset.Spawn) ![3]i16 {
        return .{
            try level_asset.angleFromDegrees(spawn.rotation.x),
            try level_asset.angleFromDegrees(spawn.rotation.y),
            try level_asset.angleFromDegrees(spawn.rotation.z),
        };
    }
};

pub const InfStartup = struct {
    runtime: inf.Runtime,

    pub fn apply(
        allocator: std.mem.Allocator,
        level: *level_asset.Level,
        bytes: []const u8,
    ) !InfStartup {
        return .{
            .runtime = try inf.Runtime.load(allocator, level, bytes),
        };
    }

    /// Loads the INF against `scene`, the scene the level is then drawn
    /// with, so what the starting stops do to it stays: a tilting lift's
    /// first angle, for one. `apply` works on a scene of its own, which a
    /// scene built afterwards from the level does not see.
    pub fn applyWithScene(
        allocator: std.mem.Allocator,
        level: *level_asset.Level,
        bytes: []const u8,
        scene: *scene_module.Scene,
        angles: *const camera.Angles,
    ) !InfStartup {
        var random: u32 = 0x742389ac;
        const runtime = try inf.Runtime.loadWithScene(allocator, level, bytes, &random, scene, angles);

        runtime.applyScene(level, scene);

        return .{ .runtime = runtime };
    }

    pub fn applyScene(
        self: *const InfStartup,
        level: *const level_asset.Level,
        scene: *scene_module.Scene,
    ) void {
        self.runtime.applyScene(level, scene);
    }

    pub fn deinit(self: *InfStartup) void {
        self.runtime.deinit();
        self.* = undefined;
    }
};

test "Hideout INF initial stops modify geometry before rendering" {
    const a = std.testing.allocator;

    const archive = try fixtures.archive("inputs/OUTLAWS_CD1/OUTLAWS/OLGEO.LAB");
    var level = try level_asset.Level.parse(a, try archive.find("hideout.lvb", 0x4c565446));
    defer level.deinit();
    var startup = try InfStartup.apply(a, &level, try archive.find("hideout.inf", 0));
    defer startup.deinit();

    try std.testing.expectEqual(@as(f32, -3), level.sectors[7].ceiling.height);
    try std.testing.expectEqual(@as(f32, 0.125), level.sectors[20].ceiling.height);
    try std.testing.expectEqual(@as(f32, -38.6), level.sectors[80].ceiling.height);
    try std.testing.expectEqual(@as(i32, 20), level.sectors[334].ambient);
    try std.testing.expectEqual(@as(i32, 20), level.sectors[356].ambient);

    var hash = std.crypto.hash.sha2.Sha256.init(.{});

    for (level.sectors) |sector| {
        var bytes: [12]u8 = undefined;

        std.mem.writeInt(u32, bytes[0..4], @bitCast(sector.ceiling.height), .little);
        std.mem.writeInt(u32, bytes[4..8], @bitCast(sector.floor.height), .little);
        std.mem.writeInt(i32, bytes[8..12], sector.ambient, .little);
        hash.update(&bytes);
    }

    var digest: [32]u8 = undefined;
    hash.final(&digest);
    try std.testing.expectEqualStrings(
        "c3b3e0cdc4fa5483b6d354243df149d2565e3afe98ecba792006daf13d3459c3",
        &std.fmt.bytesToHex(digest, .lower),
    );
}

test "a tilting floor's first stop stays in the scene the level is drawn with" {
    const a = std.testing.allocator;
    const archive = try fixtures.archive("inputs/OUTLAWS_CD2/OUTLAWS/OLGEO.LAB");
    var level = try level_asset.Level.parse(a, try archive.find("SHGULCH.LVB", 0));
    defer level.deinit();
    const angles = camera.Angles.init();
    var scene = try scene_module.Scene.init(a, &level, &angles);
    defer scene.deinit();

    const sloped = for (level.sectors, 0..) |sector, index| {
        if (sector.floor.slope != null and sector.name.len != 0) break index;
    } else return error.TestExpectedSlopedSector;

    const text = try std.fmt.allocPrint(
        a,
        "INF 1.0\nITEMS 1\nITEM: SECTOR NAME: {s}\nSEQ\nCLASS: ELEVATOR SLOPE_FLOOR\n" ++
            "STOP: 45 HOLD\nSTOP: 0 HOLD\nSEQEND\n",
        .{level.sectors[sloped].name},
    );

    defer a.free(text);

    var startup = try InfStartup.applyWithScene(a, &level, text, &scene, &angles);
    defer startup.deinit();

    // A quarter of a half turn: 45 degrees in the 16384-step circle.
    try std.testing.expectEqual(@as(i16, 2048), scene.sectors[sloped].floor_slope.?.angle);
}
