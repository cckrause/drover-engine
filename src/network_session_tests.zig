//! Joining, talking and ending between a host and a joining game: refused
//! joins, the lobby, kicks, and the ways a game is over.

const std = @import("std");

const campaign = @import("campaign.zig");
const Chat = @import("network/chat.zig").Chat;
const message = @import("network/message.zig");
const mode_state = @import("network/mode_state.zig");
const two_games = @import("testing/two_games.zig");
const Side = two_games.Side;
const TwoGames = two_games.TwoGames;
const testing = std.testing;

const death_match = 6;

fn create() !*TwoGames {
    const games = try testing.allocator.create(TwoGames);
    games.* = .{};

    return games;
}

fn expectRefused(options: two_games.Options, escape: bool, text: []const u8) !void {
    const games = try create();
    defer testing.allocator.destroy(games);
    var keys: campaign.KeyQueue = .{};
    if (escape) keys.push(1);

    const shown = try games.openRefused(options, &keys);
    defer games.closeHost();

    try testing.expectEqualStrings(text, shown);
}

fn endText(side: *const Side) []const u8 {
    return if (side.startup.ending) |*ending| ending.text() else "(still playing)";
}

/// Runs the host alone for a while, for when the joiner is out.
fn hostFrames(games: *TwoGames, count: usize) !void {
    for (0..count) |_| {
        games.now += 10;
        games.host.driver().service(1);
        games.host.startup.router.now = games.now;
        try games.host.level.advance(&.{}, games.now -% games.host.level.animation_time);
    }
}

test "two games on local UDP: a wrong password is refused with the reason" {
    try expectRefused(.{ .mode = death_match, .password = "gold", .join_password = "silver" }, false, "INVALID PASSWORD!");
}

test "two games on local UDP: a full game is refused with the reason" {
    try expectRefused(.{ .mode = death_match, .player_limit = 1 }, false, "THE GAME IS FULL!");
}

test "two games on local UDP: Escape gives up joining without a notice" {
    try expectRefused(.{ .mode = death_match }, true, "");
}

test "two games on local UDP: the lobby carries chat, private lines and another character" {
    const games = try create();
    defer testing.allocator.destroy(games);
    try games.openLobby(.{ .mode = 5 });
    defer games.close();

    const host = &games.host;
    const join = &games.join;
    var host_chat: Chat = .{};
    var join_chat: Chat = .{};

    try testing.expectEqual(.sent, try join_chat.send(&join.startup.router, "Howdy", games.now));
    try games.frames(30);
    try testing.expect(host.shows("Joiner: Howdy") and join.shows("Joiner: Howdy"));

    // A private line reaches the one named and its writer.
    try testing.expectEqual(.sent, try host_chat.send(&host.startup.router, "join: just you", games.now));
    try games.frames(30);
    try testing.expect(join.shows("Player: just you") and host.shows("Player: just you"));

    // Nobody has that name, so everybody reads the line.
    try games.frames(100);
    try testing.expectEqual(.sent, try host_chat.send(&host.startup.router, "Note: all", games.now));
    try games.frames(30);
    try testing.expect(join.shows("Player: Note: all"));

    // Nobody is on a team yet, so a line for one stays with its writer.
    try games.frames(100);
    try testing.expectEqual(.sent, try host_chat.send(&host.startup.router, "#B secret", games.now));
    try games.frames(30);
    try testing.expect(host.shows("Player: secret") and !join.shows("Player: secret"));

    try join.level.changeCharacter(4, join.level.animation_time);
    try games.frames(60);

    const client = join.client();
    try testing.expectEqual(@as(u8, 'D'), host.startup.router.clients[client].player.?.code);
    try testing.expectEqual(@as(u8, 'D'), join.startup.router.clients[client].player.?.code);
    try testing.expect(join.level.stand_in);
    try testing.expectEqualStrings("(still playing)", endText(host));
    try testing.expectEqualStrings("(still playing)", endText(join));
}

test "two games on local UDP: the joiner reads that the host has quit" {
    const games = try create();
    defer testing.allocator.destroy(games);
    try games.open(.{ .mode = death_match });
    defer games.close();

    // Closing waits for the goodbye, so the joiner has to answer meanwhile.
    var answering: two_games.Answering = .{ .session = games.join.driver() };
    const thread = try std.Thread.spawn(.{}, two_games.Answering.run, .{&answering});
    const left = games.host.startup.leaveNetworkGame();
    answering.stop.store(true, .release);
    thread.join();
    try left;

    for (0..50) |_| {
        games.now += 10;
        games.join.driver().service(1);
        games.join.startup.router.now = games.now;
        try games.join.level.advance(&.{}, games.now -% games.join.level.animation_time);
    }

    try testing.expectEqualStrings("THE SERVER HAS QUIT!", endText(&games.join));
}

test "two games on local UDP: BOOT sends a player away and the host plays on" {
    const games = try create();
    defer testing.allocator.destroy(games);
    try games.open(.{ .mode = death_match });
    defer games.close();

    const client = games.join.client();
    var chat: Chat = .{};
    try testing.expectEqual(.sent, try chat.send(&games.host.startup.router, "BOOT:joiner", games.now));
    try games.frames(60);

    try testing.expectEqualStrings("You've been ejected!", endText(&games.join));

    try hostFrames(games, 200);
    try testing.expect(message.isNone(&games.host.startup.router.clients[client].address));
    try testing.expectEqual(@as(usize, 0), games.host.level.remote_players.items.len);
    try testing.expectEqualStrings("(still playing)", endText(&games.host));
}

test "two games on local UDP: broken messages cost the sender the game, not the host" {
    const games = try create();
    defer testing.allocator.destroy(games);
    try games.open(.{ .mode = death_match });
    defer games.close();

    // Points no player may claim.
    const router = &games.join.startup.router;
    var bytes = message.fragDelta(router.own_client, .{
        .client = router.own_client,
        .points = 50,
        .team = 0xffffffff,
    });
    _ = try router.post(0x800, .{ .code = 0x408, .must_arrive = true }, &bytes);
    try games.frames(60);

    try testing.expectEqual(@as(i16, 0), games.host.startup.router.scores[games.join.client()].points);
    try testing.expectEqualStrings("You've been ejected!", endText(&games.join));
    try testing.expectEqualStrings("(still playing)", endText(&games.host));
}

/// Sends one message from the joiner. The host must throw it out and play on.
fn expectThrownOut(games: *TwoGames, destination: u32, code: u15, target: u32) !void {
    const router = &games.join.startup.router;
    var bytes = message.request(code, router.own_client);

    message.set(&bytes, message.sender_offset, (router.own_client & 0xff) << 11);
    message.set(&bytes, message.reply_offset, target);
    _ = try router.post(destination, .{ .code = code, .must_arrive = true }, &bytes);
    try games.frames(60);

    try testing.expectEqualStrings("You've been ejected!", endText(&games.join));
    try testing.expectEqualStrings("(still playing)", endText(&games.host));
}

const host_movement = message.addressWord(message.Queue.dead_reckoning, 1);

test "two games on local UDP: a movement message that is too short costs the sender the game" {
    const games = try create();
    defer testing.allocator.destroy(games);
    try games.open(.{ .mode = death_match });
    defer games.close();

    try expectThrownOut(games, host_movement, 0x418, games.join.level.player_number);
}

test "two games on local UDP: a joiner cannot change the host's level" {
    const games = try create();
    defer testing.allocator.destroy(games);
    try games.open(.{ .mode = death_match });
    defer games.close();

    // A floor change in the right form, from the wrong player.
    const router = &games.join.startup.router;
    const before = games.host.level.level.sectors[0].floor.height;
    var bytes: [0x12 + 7]u8 = @splat(0);

    bytes[0..message.header_size].* = message.request(0x419, router.own_client);
    message.set(&bytes, message.sender_offset, message.addressWord(message.Queue.dead_reckoning, games.join.client()));
    bytes[0x10] = 1;
    bytes[0x12] = 4;
    std.mem.writeInt(u32, bytes[0x15..0x19], @bitCast(before + 5), .little);
    _ = try router.post(host_movement, .{ .code = 0x419, .must_arrive = true }, &bytes);
    try games.frames(60);

    try testing.expectEqual(before, games.host.level.level.sectors[0].floor.height);
    try testing.expectEqualStrings("You've been ejected!", endText(&games.join));
    try testing.expectEqualStrings("(still playing)", endText(&games.host));
}

test "two games on local UDP: a joiner cannot delete the host's player" {
    const games = try create();
    defer testing.allocator.destroy(games);
    try games.open(.{ .mode = death_match });
    defer games.close();

    try expectThrownOut(games, 0x800, 0x3ff, games.host.level.player_number);
    try testing.expect(games.host.level.network_player_bound);
}

test "two games on local UDP: the next player does not pay for the one who was thrown out" {
    const games = try create();
    defer testing.allocator.destroy(games);
    try games.open(.{ .mode = death_match });
    defer games.close();

    const router = &games.join.startup.router;
    const client = games.join.client();

    // More broken messages still wait at the host when it lets the player go.
    for (0..20) |_| {
        if (games.join.startup.ending != null) break;

        var bytes = message.fragDelta(client, .{ .client = client, .points = 50, .team = 0xffffffff });
        _ = try router.post(0x800, .{ .code = 0x408, .must_arrive = true }, &bytes);
        try games.frame();
    }

    try hostFrames(games, 60);

    const host = &games.host.startup.router;
    try testing.expect(message.isNone(&host.clients[client].address));
    try testing.expect(host.clients[client].leaving == null);

    var address: message.Address = @splat(0);
    address[0] = 77;

    try testing.expectEqual(@as(?u32, client), try host.join(&address, "Next"));
    try testing.expect(host.clients[client].leaving == null and !host.clients[client].told_to_leave);
}

test "two games on local UDP: another player's broken message does not stop a join" {
    const games = try create();
    defer testing.allocator.destroy(games);
    games.broken_neighbour = true;
    try games.openLobby(.{ .mode = death_match });
    defer games.close();

    try testing.expectEqual(games.refused_before + 1, games.join.startup.router.rejected);
    try testing.expectEqualStrings("(still playing)", endText(&games.join));
}

test "two games on local UDP: the kill limit ends the game on both machines" {
    const games = try create();
    defer testing.allocator.destroy(games);
    try games.open(.{ .mode = death_match, .kill_limit = 1 });
    defer games.close();

    games.host.startup.router.scores[1].points = 1;

    // The host sends the scores, and looks at them, every few seconds.
    for (0..100) |_| {
        try games.frames(10);
        if (games.join.startup.ending != null) break;
    }

    try testing.expectEqualStrings("THE GAME IS OVER!", endText(&games.host));
    try testing.expectEqualStrings("THE GAME IS OVER!", endText(&games.join));
    try testing.expect(games.join.startup.database.board[0].used);
}

test "two games on local UDP: a joiner with another version of the level is turned away" {
    const games = try create();
    defer testing.allocator.destroy(games);
    games.changed_level = true;

    try testing.expectError(error.LevelDiffersFromHost, games.openLobby(.{ .mode = mode_state.capture_the_flag }));
}
