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
    try testing.expectEqual(.sent, try host_chat.send(&host.startup.router, "joiner: just you", games.now));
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
