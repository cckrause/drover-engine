//! Every shipped level's objects, and what they can leave behind, fit the
//! level part of the actor slots, and the biggest level sets it.
//!
//! Needs the installed game data; skips without it.

const std = @import("std");

const item = @import("../assets/item.zig");
const lab = @import("../assets/lab.zig");
const level = @import("../assets/level.zig");
const cmm = @import("../script/cmm.zig");
const max_players = @import("../network/driver.zig").max_players;
const actor_slots = @import("actor_slots.zig");

const discs = [_][]const u8{ "inputs/OUTLAWS_CD1/OUTLAWS", "inputs/OUTLAWS_CD2/OUTLAWS" };

test "memory budget: every shipped level fits the level part of the actor slots" {
    var most: usize = 0;

    for (discs) |disc| most = @max(most, try discMost(std.testing.allocator, disc));

    try std.testing.expectEqual(actor_slots.level_actors, most);
}

fn discMost(a: std.mem.Allocator, disc: []const u8) !usize {
    const names = [_][]const u8{ "OLGEO.LAB", "OLOBJ.LAB", "OUTLAWS.LAB" };
    var files: [names.len][]u8 = undefined;
    var loaded: usize = 0;
    defer for (files[0..loaded]) |file| a.free(file);

    for (names, &files) |name, *file| {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ disc, name });

        file.* = std.Io.Dir.cwd().readFileAlloc(
            std.testing.io,
            path,
            a,
            .limited(256 * 1024 * 1024),
        ) catch |err| switch (err) {
            error.FileNotFound => return error.SkipZigTest,
            else => return err,
        };

        loaded += 1;
    }

    const geometry = try lab.Archive.init(files[0]);
    const items = [_]lab.Archive{ try lab.Archive.init(files[1]), try lab.Archive.init(files[2]) };
    var most: usize = 0;
    var entries = geometry.iterator();

    while (try entries.next()) |entry| {
        if (!std.ascii.endsWithIgnoreCase(entry.name, ".OBT")) continue;

        var count = try levelActors(a, entry.bytes, items);

        if (try networkLevel(disc, entry.name)) count += max_players - 1;

        most = @max(most, count);
    }

    try std.testing.expect(most > 0);

    return most;
}

fn levelActors(a: std.mem.Allocator, bytes: []const u8, items: [2]lab.Archive) !usize {
    var objects = try level.Objects.parse(a, bytes);
    defer objects.deinit();

    var count = objects.entries.len;

    for (objects.entries) |object| {
        var name_buffer: lab.NameBuffer = undefined;
        const name = try lab.printName(&name_buffer, "{s}.ITM", .{std.fs.path.stem(object.name)});
        const definition_bytes = try findItem(items, name) orelse continue;
        var definition = try item.Item.parse(a, definition_bytes);
        defer definition.deinit();

        count += try leftBehind(&definition);
    }

    return count;
}

/// One dropped item for anything that gets enemy state and so can die,
/// and a generator's live children. Sound generators make no actors.
fn leftBehind(definition: *const item.Item) !usize {
    if (definition.function.len == 0) return 0;

    switch (try cmm.resolve(definition.function)) {
        .enemy, .slim, .chicken, .civilian, .sanchez, .farmer, .bob, .dynamite, .marshal => return 1,
        .generator => {},
        else => return 0,
    }

    const kind = try definition.stringValue("TYPE") orelse "ITEM";
    const sounds = [_][]const u8{ "POINT_SOUND", "AMB_SOUND", "AMB_SOUND_INDOOR" };

    for (sounds) |sound| if (std.ascii.eqlIgnoreCase(kind, sound)) return 0;

    // Generated enemies keep coming back and each one drops an item, so
    // nothing in the data limits them.
    if (std.ascii.eqlIgnoreCase(kind, "ENEMY")) return error.UnlimitedEnemyGenerator;

    return @intCast(@max(definition.intValue("MAX_GENERATEES") orelse 1, 0));
}

fn findItem(items: [2]lab.Archive, name: []const u8) !?[]const u8 {
    for (items) |archive| {
        return archive.find(name, 0) catch |err| switch (err) {
            error.ResourceNotFound => continue,
            else => return err,
        };
    }

    return null;
}

/// Network levels ship a .RCM next to the game; other players join there.
fn networkLevel(disc: []const u8, objects_name: []const u8) !bool {
    var stem_buffer: lab.NameBuffer = undefined;
    const stem = try lab.upperName(&stem_buffer, std.fs.path.stem(objects_name));
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}.RCM", .{ disc, stem });

    std.Io.Dir.cwd().access(std.testing.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };

    return true;
}
