//! What a player types in the lobby: a line for everybody, for one team
//! ("#R hello"), or for one player ("Jessie: hello"). The host can also
//! send a player away with "BOOT:name".

const std = @import("std");

const database = @import("database.zig");
const message = @import("message.zig");
const router_module = @import("router.zig");
const Router = router_module.Router;

const boot = "BOOT:";
const team_mark = '#';

/// One line at most this often, so nobody floods the others.
const pause_ms = 1000;

pub const Result = enum {
    sent,
    /// Too soon after the last line; the text stays where it is.
    wait,
    /// No player has the name given to BOOT.
    unknown_player,
};

pub const Chat = struct {
    last: ?u32 = null,

    pub fn send(self: *Chat, router: *Router, text: []const u8, now: u32) !Result {
        if (text.len == 0) return .sent;

        if (router.own_client == 1 and std.ascii.startsWithIgnoreCase(text, boot)) {
            return if (sendAway(router, std.mem.trim(u8, text[boot.len..], " "))) .sent else .unknown_player;
        }

        if (self.last) |last| if (now -% last < pause_ms) return .wait;
        self.last = now;

        if (teamLine(text)) |line| {
            try toTeam(router, line.team, line.text);
        } else if (try toPlayers(router, text) == 0) {
            var buffer: [message.comment_capacity]u8 = undefined;
            const line = try written(&buffer, router, text);

            try database.comment(router, line, 0);
            try database.comment(router, line, own(router));
        }

        return .sent;
    }
};

const TeamLine = struct { team: u4, text: []const u8 };

fn teamLine(text: []const u8) ?TeamLine {
    if (text.len < 2 or text[0] != team_mark) return null;
    // "#ready" is a word, not a line for the red team.
    if (text.len > 2 and text[2] != ' ' and text[2] != ':') return null;

    const team: u4 = switch (std.ascii.toUpper(text[1])) {
        'R' => 1,
        'B' => 2,
        else => return null,
    };

    const rest = if (text.len > 2) text[3..] else "";

    return .{ .team = team, .text = std.mem.trimStart(u8, rest, " ") };
}

fn toTeam(router: *Router, team: u4, text: []const u8) !void {
    if (text.len == 0) return;

    var buffer: [message.comment_capacity]u8 = undefined;
    const line = try written(&buffer, router, text);

    for (router.clients[1..], 1..) |*client, number| {
        if (message.isNone(&client.address)) continue;

        const player = client.player orelse continue;
        const itself = number == router.own_client;
        if (player.flags.team != team and !itself) continue;

        try database.comment(router, line, @as(u32, @intCast(number)) << 11);
    }
}

/// Sends "name: text" to the writer and to the players whose name holds the
/// one typed, so part of a name is enough. Returns how many got it; with
/// none it is an ordinary line with a colon in it.
fn toPlayers(router: *Router, text: []const u8) !usize {
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return 0;
    const name = std.mem.trim(u8, text[0..colon], " ");
    const rest = std.mem.trimStart(u8, text[colon + 1 ..], " ");
    if (name.len == 0 or rest.len == 0) return 0;

    var buffer: [message.comment_capacity]u8 = undefined;
    const line = try written(&buffer, router, rest);
    var count: usize = 0;

    for (router.clients[1..], 1..) |*client, number| {
        if (message.isNone(&client.address) or number == router.own_client) continue;
        if (std.ascii.findIgnoreCase(client.playerName(), name) == null) continue;

        try database.comment(router, line, @as(u32, @intCast(number)) << 11);
        count += 1;
    }

    if (count != 0) try database.comment(router, line, own(router));

    return count;
}

fn sendAway(router: *Router, name: []const u8) bool {
    var found = false;

    for (router.clients[3..]) |*client| {
        if (message.isNone(&client.address) or !std.ascii.eqlIgnoreCase(client.playerName(), name)) continue;

        client.leaving = .kicked;
        found = true;
    }

    return found;
}

/// The writer's name in front, so nobody can write in another one's name.
/// The name never starts a text number of the game.
fn written(buffer: []u8, router: *const Router, text: []const u8) ![]const u8 {
    const name = std.mem.sliceTo(&router.player_name, 0);
    const shown = std.mem.trimStart(u8, name, "~$&");

    return std.fmt.bufPrint(buffer, "{s}: {s}", .{ if (shown.len == 0) "Player" else shown, text });
}

fn own(router: *const Router) u32 {
    return (router.own_client & 0xff) << 11;
}

fn expectLine(router: *Router, destination: u32, text: []const u8) !void {
    const bytes = try router.read(message.Queue.database) orelse return error.NoLine;
    defer router.release(bytes);

    try std.testing.expectEqual(destination << 11, message.get(bytes, message.reply_offset));
    try std.testing.expectEqualStrings(text, try message.readComment(bytes));
}

test "chat reaches the writer, and one line a second is the limit" {
    var router = try Router.init(std.testing.allocator);
    defer router.deinit();

    router.reset();
    router.player_name[0..7].* = "Jessie\x00".*;

    var chat: Chat = .{};
    try std.testing.expectEqual(.sent, try chat.send(&router, "Howdy", 5000));
    try std.testing.expectEqual(.wait, try chat.send(&router, "again", 5500));
    try std.testing.expectEqual(.sent, try chat.send(&router, "Hi: all", 6000));

    try expectLine(&router, 1, "Jessie: Howdy");
    try expectLine(&router, 1, "Jessie: Hi: all");
}

test "a team line names the team" {
    try std.testing.expectEqual(@as(u4, 1), teamLine("#r: go").?.team);
    try std.testing.expectEqualStrings("go now", teamLine("#B go now").?.text);
    try std.testing.expectEqual(@as(?TeamLine, null), teamLine("hello"));
    try std.testing.expectEqual(@as(?TeamLine, null), teamLine("#x hello"));
    try std.testing.expectEqual(@as(?TeamLine, null), teamLine("#ready"));
    try std.testing.expectEqual(@as(?TeamLine, null), teamLine("#really good"));
    try std.testing.expectEqualStrings("", teamLine("#B").?.text);
}

test "only a player who is there can be sent away" {
    var router = try Router.init(std.testing.allocator);
    defer router.deinit();

    router.reset();
    router.clients[3].address = @splat(1);
    router.clients[3].name[0..4].* = "Bob\x00".*;

    var chat: Chat = .{};
    try std.testing.expectEqual(.unknown_player, try chat.send(&router, "BOOT:Mary", 0));
    try std.testing.expectEqual(.sent, try chat.send(&router, "boot:bob", 0));
    try std.testing.expectEqual(.kicked, router.clients[3].leaving.?);
}
