//! Flag, Tag, chicken and team games between a host and a joining game.

const std = @import("std");

const mode_state = @import("network/mode_state.zig");
const two_games = @import("testing/two_games.zig");
const Side = two_games.Side;
const Thing = mode_state.Thing;
const TwoGames = two_games.TwoGames;
const testing = std.testing;

fn start(options: two_games.Options) !*TwoGames {
    const games = try testing.allocator.create(TwoGames);
    errdefer testing.allocator.destroy(games);

    games.* = .{};
    try games.open(options);

    return games;
}

fn stop(games: *TwoGames) void {
    games.close();
    testing.allocator.destroy(games);
}

fn standOn(games: *TwoGames, side: *Side, thing: Thing) void {
    const placed = games.host.startup.server.modes.get(thing);

    side.place(
        .{ .x = placed.position[0], .y = placed.position[1], .z = placed.position[2] },
        placed.sector,
    );
}

/// Both machines hold the same state, and the same things lie around.
fn expectSame(games: *TwoGames, mode: u32) !void {
    const host = &games.host.level.database.modes;
    const join = &games.join.level.database.modes;

    try testing.expectEqual(host.red_flag, join.red_flag);
    try testing.expectEqual(host.blue_flag, join.blue_flag);
    try testing.expectEqual(host.chicken, join.chicken);
    try testing.expectEqual(host.it, join.it);

    for (mode_state.things(mode)) |thing| {
        const number = host.get(thing).number;
        try testing.expectEqual(number, join.get(thing).number);
        if (number == 0) continue;

        for ([_]*Side{ &games.host, &games.join }) |side| {
            const object = side.level.database.find(number) orelse return error.MissingThing;
            const actor = side.level.actor_slots[object.actor].?;
            try testing.expectEqualStrings(thing.groundItem(), actor.network_item);
        }
    }
}

fn expectNoRefusals(games: *TwoGames) !void {
    try testing.expectEqual(@as(u32, 0), games.host.startup.router.rejected);
    try testing.expectEqual(@as(?@TypeOf(games.join.startup.router.lost.?), null), games.join.startup.router.lost);
}

test "two games on local UDP: a flag is taken, brought home, dropped and returned" {
    const games = try start(.{ .mode = mode_state.capture_the_flag });
    defer stop(games);

    const host = &games.host;
    const join = &games.join;
    const state = &host.startup.server.modes;

    for (mode_state.things(1)) |thing| try testing.expect(state.get(thing).number != 0);
    try expectSame(games, 1);

    // The host's red player takes the blue flag.
    standOn(games, host, .blue_flag);
    try games.frames(20);

    try testing.expectEqual(@as(u8, 1), state.blue_flag);
    try testing.expectEqual(@as(u32, 0), state.get(.blue_flag).number);
    try testing.expect(host.level.inventory.find("ibflag") != 0);
    try testing.expect(host.shows("You got the blue team's flag!"));
    try expectSame(games, 1);

    // It reaches its own base: a point, and the flag is back.
    standOn(games, host, .red_base);
    try games.frames(20);

    try testing.expectEqual(@as(u8, 0), state.blue_flag);
    try testing.expect(state.get(.blue_flag).number != 0);
    try testing.expectEqual(@as(usize, 0), host.level.inventory.find("ibflag"));

    for ([_]*Side{ host, join }) |side| {
        try testing.expectEqual(@as(i16, 1), side.startup.router.team_points[1]);
        try testing.expect(side.shows("The red team captured the flag!!"));
    }

    try expectSame(games, 1);

    // The joiner's blue player takes the red flag and dies with it.
    host.place(host.level.player.position, host.level.player.sector);
    standOn(games, join, .red_flag);
    standOn(games, host, .blue_base);
    try games.frames(60);

    try testing.expectEqual(@as(u8, 3), state.red_flag);
    try testing.expect(join.level.inventory.find("irflag") != 0);

    const died_at = join.level.player.position;
    join.level.inventory.health = 0;
    join.level.player.flags.dead = true;
    try games.frames(60);

    try testing.expectEqual(@as(u8, 0), state.red_flag);
    const dropped = state.get(.red_flag);
    try testing.expect(dropped.number != 0);
    try testing.expect(@abs(dropped.position[0] - died_at.x) < 10 and @abs(dropped.position[2] - died_at.z) < 10);

    try expectNoRefusals(games);
}

test "two games on local UDP: touching passes Tag on, but not twice within five seconds" {
    const games = try start(.{ .mode = mode_state.tag });
    defer stop(games);

    const host = &games.host;
    const join = &games.join;
    const state = &host.startup.server.modes;

    const first = state.it;
    try testing.expect(first == 1 or first == 3);
    try expectSame(games, 2);

    // Two places that do not touch, until the pause is over.
    try games.frames(520);
    host.place(join.level.player.position, join.level.player.sector);
    try games.frames(40);

    const second = state.it;
    try testing.expectEqual(4 - first, second);
    try expectSame(games, 2);

    try games.frames(200);
    try testing.expectEqual(second, state.it);

    try games.frames(320);
    try testing.expectEqual(first, state.it);
    try testing.expect(games.host.startup.router.scores[1].seconds + games.host.startup.router.scores[3].seconds > 0);

    try expectNoRefusals(games);
}

test "two games on local UDP: the chicken is picked up and falls when its carrier leaves" {
    const games = try start(.{ .mode = mode_state.chicken });
    defer stop(games);

    const host = &games.host;
    const join = &games.join;
    const state = &host.startup.server.modes;

    if (state.chicken == 0) {
        try expectSame(games, 3);
        standOn(games, join, .chicken);
        try games.frames(60);
    }

    try testing.expect(state.chicken != 0);
    try expectSame(games, 3);

    const holder = if (state.chicken == 1) host else join;
    try testing.expect(holder.level.inventory.find("iball") != 0);

    if (holder == join) {
        join.startup.router.close();

        for (0..200) |_| {
            games.now += 10;
            host.driver().service(1);
            host.startup.router.now = games.now;
            try host.level.advance(&.{}, games.now -% host.level.animation_time);
            if (state.chicken == 0) break;
        }

        try testing.expectEqual(@as(u8, 0), state.chicken);
        try testing.expect(state.get(.chicken).number != 0);
        try testing.expectEqual(@as(usize, 0), host.level.remote_players.items.len);
    }
}

test "two games on local UDP: when \"it\" leaves, Tag picks somebody who is still there" {
    const games = try start(.{ .mode = mode_state.tag });
    defer stop(games);

    const host = &games.host;
    const state = &host.startup.server.modes;
    const client = games.join.client();

    state.it = client;
    try games.frames(20);
    games.join.startup.router.close();

    for (0..200) |_| {
        games.now += 10;
        host.driver().service(1);
        host.startup.router.now = games.now;
        try host.level.advance(&.{}, games.now -% host.level.animation_time);
        if (state.it != client) break;
    }

    try testing.expectEqual(@as(u8, 1), state.it);
    try testing.expect(host.startup.router.clients[client].player == null);
}
