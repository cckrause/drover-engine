//! Playing a level asks the heap for no memory: once the level is open, the
//! frame allocator and the session's own allocator (which the router shares)
//! fail every request. The level step takes what the level first uses on
//! the way, such as a picture or a sector's sight lines, and then stops
//! growing.
//!
//! Needs the installed game data; skips without it.

const std = @import("std");

const lab = @import("../assets/lab.zig");
const campaign = @import("../campaign.zig");
const input = @import("../player/input.zig");
const Session = @import("session.zig").Session;
const fixtures = @import("../testing/fixtures.zig");
const GameFiles = @import("../platform/GameFiles.zig");

fn press(packet: *input.Packet, slot: input.Slot, frame: usize, period: usize, offset: usize) void {
    const phase = (frame + period - offset) % period;
    packet.entries[@backingInt(slot)] = if (phase == 0)
        .{ .value = 1, .flags = .{ .absolute = true, .pressed = true } }
    else if (phase == 1) .{ .flags = .{ .released = true } } else .{};
}

test "memory budget: Hideout plays twelve thousand frames of walking, shooting and using, and the level stops growing" {
    var watch = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = watch.allocator();
    const data_path = "inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB";

    const system = try fixtures.archive(data_path);
    var startup = try campaign.Startup.prepare(a, system, .good);
    defer startup.deinit(a);

    _ = try startup.levelForDiagnostics();

    const session = try Session.open(
        @import("test_memory.zig").block(),
        @import("test_memory.zig").scratch(),
        data_path,
        system,
        &startup,
    );

    defer session.deinit();

    watch.fail_index = watch.alloc_index;
    watch.resize_fail_index = watch.resize_index;
    defer {
        watch.fail_index = std.math.maxInt(usize);
        watch.resize_fail_index = std.math.maxInt(usize);
    }

    // By then the walk has seen every place and picture it uses.
    const settled_frame = 8000;
    var settled: usize = 0;
    const health = session.inventory.health;
    const actors = session.actors.len;
    var frame: usize = 0;

    while (frame < 12000) : (frame += 1) {
        var packet: input.Packet = .{};

        packet.entries[
            @backingInt(
                input.Slot.forward,
            )
        ] = .{ .value = if (frame % 700 < 500) 2560 else -2560, .flags = .{ .absolute = true } };

        packet.entries[
            @backingInt(
                input.Slot.turn,
            )
        ] = .{ .value = if (frame % 300 < 40) 3000 else 0 };

        packet.entries[@backingInt(input.Slot.speed)] = .{ .value = 100, .flags = .{ .unscaled = true } };

        press(&packet, .fire, frame, 20, 0);
        press(&packet, .use, frame, 90, 0);
        press(&packet, .nudge, frame, 90, 45);

        if (frame % 1500 == 750) packet.entries[
            @backingInt(
                input.Slot.weapon,
            )
        ] = .{ .value = @intCast(2 + (frame / 1500) % 5), .flags = .{ .absolute = true, .pressed = true } };

        session.advance(&packet, 16) catch |err| {
            std.debug.print("frame {d}\n", .{frame});
            return err;
        };

        if (frame == settled_frame) settled = session.arena.held;

        if (frame > settled_frame and session.arena.held != settled) {
            std.debug.print("frame {d} grew the level's storage\n", .{frame});
            return error.TestUnexpectedResult;
        }
    }

    // Enemies found and hurt the player, and new actors came and went.
    try std.testing.expect(session.inventory.health != health);
    try std.testing.expect(session.actors.len > actors);
}

test "memory budget: every campaign level opens and plays in the original's resource store, keeping no file for the level but its sound samples" {
    const files = GameFiles.init(std.testing.io);
    const peak = playEveryLevel(files, "inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB") catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };

    try std.testing.expect(peak > 0);
}

test "memory budget: every campaign level read from the disc images takes the same resource store as from a folder" {
    var images = GameFiles.init(std.testing.io);
    defer images.close();

    try fixtures.openDiscImages(&images, true);

    var buffer: [64]u8 = undefined;
    // Patches come from a folder either way.
    const from_images = playEveryLevel(images, try GameFiles.imageDataPath(&buffer)) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    const from_folder = playEveryLevel(GameFiles.init(std.testing.io), "inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB") catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };

    try std.testing.expectEqual(from_folder, from_images);
}

/// Opens and plays every campaign level from `data_path`; returns the most
/// the resource store held.
fn playEveryLevel(files: GameFiles, data_path: []const u8) !usize {
    const a = std.testing.allocator;
    const ResourceStore = @import("../platform/ResourceStore.zig");
    const limits = @import("../memory/limits.zig").current;
    const mission = @import("../platform/mission.zig");
    var run_memory = std.heap.ArenaAllocator.init(a);
    defer run_memory.deinit();
    const store = try ResourceStore.create(a, files, .{
        .cap_bytes = @intCast(limits.resource_bytes),
        .records = limits.resource_handles,
        .run_memory = run_memory.allocator(),
        .scratch = @import("test_memory.zig").scratch(),
    });

    defer store.destroy(a);

    try store.mount(.system_1, data_path);
    // The game starts with every patch by default.
    try @import("../platform/patches.zig").mount(store, .latest);

    const system = store.archive(.system_1);
    var mounts = mission.Mounts.init(data_path, system);
    const audio = try @import("../audio/runtime.zig").Runtime.open(a, data_path, system);
    defer audio.deinit();
    var levels: usize = 0;
    var index: usize = 0;

    while (true) : (index += 1) {
        var startup = try campaign.Startup.prepare(a, system, .good);
        defer startup.deinit(a);
        const entry = nthLevel(&startup, index) orelse break;

        try mission.select(&startup, entry.name);
        const event = try startup.levelForDiagnostics();

        // A copy of the game with only its first disc stops there.
        mounts.selectDisc(event.disc) catch |err| switch (err) {
            error.FileNotFound => break,
            else => return err,
        };

        try audio.remount(mounts.path(), mounts.system());
        try playLevel(&mounts, audio, &startup);
        levels += 1;
    }

    try std.testing.expect(levels > 0);
    try std.testing.expect(store.peak_bytes <= store.cap);
    return store.peak_bytes;
}

fn nthLevel(startup: *const campaign.Startup, wanted: usize) ?@import("../assets/rcp.zig").Entry {
    var seen: usize = 0;

    for (startup.recipe.story) |entry| if (entry.kind == .level) {
        if (seen == wanted) return entry;
        seen += 1;
    };

    return null;
}

fn playLevel(
    mounts: *@import("../platform/mission.zig").Mounts,
    audio: *@import("../audio/runtime.zig").Runtime,
    startup: *campaign.Startup,
) !void {
    const session = try Session.open(
        @import("test_memory.zig").block(),
        @import("test_memory.zig").scratch(),
        mounts.path(),
        mounts.system(),
        startup,
    );
    defer session.deinit();

    // Every file is read once and let go; the level keeps only what was
    // parsed from it.
    try expectNoFileKept(session);
    try session.bindAudio(audio);
    try audio.beginLevel(session.arena.allocator(), &session.level, session.geometry_archive, 0);
    defer audio.endLevel();

    var frame: usize = 0;

    while (frame < 600) : (frame += 1) {
        var packet: input.Packet = .{};

        packet.entries[@backingInt(input.Slot.forward)] = .{ .value = 2560, .flags = .{ .absolute = true } };
        packet.entries[@backingInt(input.Slot.turn)] = .{ .value = if (frame % 300 < 40) 3000 else 0 };
        press(&packet, .fire, frame, 20, 0);
        press(&packet, .use, frame, 90, 0);
        try session.advanceWithAudio(&packet, 16, audio);
    }

    try expectNoFileKept(session);
}

test "memory budget: Hideout hands blood's actor slots out again instead of taking new ones" {
    const a = std.testing.allocator;
    const data_path = "inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB";
    const system = try fixtures.archive(data_path);
    var startup = try campaign.Startup.prepare(a, system, .good);
    defer startup.deinit(a);

    _ = try startup.levelForDiagnostics();

    const session = try Session.open(@import("test_memory.zig").block(), @import("test_memory.zig").scratch(), data_path, system, &startup);
    defer session.deinit();

    const slots_before = session.actor_slots.ptr;
    var settled: ?usize = null;
    var round: usize = 0;

    // Each round's blood falls, lands and goes away before the next.
    while (round < 40) : (round += 1) {
        var drop: usize = 0;

        while (drop < 20) : (drop += 1) {
            var position = session.player.position;
            position.y -= 4;
            try session.spawnBlood(position);
        }

        var frame: usize = 0;

        while (frame < 300) : (frame += 1) {
            const packet: input.Packet = .{};
            try session.advance(&packet, 16);
        }

        if (round == 1) settled = session.actor_slots.len;
    }

    try std.testing.expect(session.made_actors.free_count >= 20);
    try std.testing.expectEqual(settled.?, session.actor_slots.len);
    try std.testing.expect(session.actor_slots.ptr == slots_before);
}

test "memory budget: leaving a level for a story movie and coming back keeps the same peak" {
    const a = std.testing.allocator;
    const Block = @import("../memory/Block.zig");
    const Scratch = @import("../memory/Scratch.zig");
    const data_path = "inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB";
    const movie_path = "inputs/OUTLAWS_CD1/OUTLAWS/IN_SHB.SAN";

    const system = try fixtures.archive(data_path);

    std.Io.Dir.cwd().access(std.testing.io, movie_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };

    // A block of its own, so the peak is this test's alone.
    const storage = try std.heap.page_allocator.alignedAlloc(
        u8,
        .fromByteUnits(std.heap.page_size_min),
        64 * 1024 * 1024,
    );

    defer std.heap.page_allocator.free(storage);
    var block: Block = undefined;

    block.init(storage, .{ .budget = storage.len, .setting = .fixed });

    var scratch = Scratch.init(&block);
    const game_step = block.open(.game);
    defer block.close(game_step);

    var startup = try campaign.Startup.prepare(game_step.allocator(), system, .good);
    defer startup.database.stopLinks();

    _ = try startup.levelForDiagnostics();

    const pixels = try a.alloc(u8, 640 * 480);
    defer a.free(pixels);

    var carry: ?Session.CampaignState = null;
    defer if (carry) |*state| state.deinit();

    var peaks: [3]usize = undefined;

    for (&peaks) |*peak| {
        const session = try (if (carry) |*state|
            Session.openWithCampaignState(&block, &scratch, data_path, system, &startup, 0, .{}, state)
        else
            Session.open(&block, &scratch, data_path, system, &startup));

        {
            defer session.deinit();

            for (0..120) |_| try session.advance(&.{}, 16);

            if (carry) |*state| state.deinit();
            carry = try session.campaignState(try startup.carrySlot(), a);
        }

        const files = @import("../platform/GameFiles.zig").init(std.testing.io);
        _ = try @import("../video/frames.zig").renderFrames(&scratch, &files, movie_path, 60, pixels);
        peak.* = block.peak;
    }

    try std.testing.expectEqual(peaks[0], peaks[1]);
    try std.testing.expectEqual(peaks[1], peaks[2]);
}

/// Files kept for the level are only sound samples, whose sound data play
/// uses as it is; every other file was let go once parsed.
fn expectNoFileKept(session: *const Session) !void {
    var buffer: [256]@import("../assets/lab.zig").Entry = undefined;
    const entries = try session.geometry_archive.store.levelEntries(&buffer);

    for (entries) |entry| {
        if (entry.resource_type != @import("../audio/asset.zig").resource_type) {
            std.debug.print("kept for the level: {s}\n", .{entry.name});
            return error.LevelKeptFile;
        }
    }
}
