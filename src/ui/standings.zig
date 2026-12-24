//! The final standings after a network game: the two teams in a team game,
//! then the best players, over the winner's picture.

const std = @import("std");

const Font = @import("../assets/font.zig").Font;
const pcx = @import("../assets/pcx.zig");
const messages = @import("../assets/messages.zig");
const mode_state = @import("../network/mode_state.zig");
const BoardEntry = @import("../network/database.zig").BoardEntry;
const Archive = @import("../platform/ResourceStore.zig").Archive;
const scoreboard = @import("../render/scoreboard.zig");
const fixtures = @import("../testing/fixtures.zig");
const nearest = @import("surface.zig").nearest;

pub const width = 640;
pub const height = 480;
const name_x = 0x78;
const score_x = 0x1ae;
const shadow = 3;
const row_step = 0x28;
const max_players = 8;

pub const Entry = BoardEntry;

/// Draws the page into `pixels` and gives its colours in `palette`.
/// `entries` is reordered. False when nobody played.
pub fn draw(
    a: std.mem.Allocator,
    archive: Archive,
    entries: []Entry,
    team_points: [3]i16,
    mode: u32,
    pixels: []u8,
    palette: *[256]u32,
) !bool {
    const count = rank(entries, mode);
    if (count == 0) return false;

    const picture = try archive.parsed("OLWON.PCX", 0x50435850, pcx.decode, .{a});
    defer picture.deinit(a);
    if (picture.width != width or picture.height != height or pixels.len != picture.pixels.len) return error.InvalidStandingsPicture;

    @memcpy(pixels, picture.pixels);
    palette.* = picture.palette;

    const page: Page = .{
        .font = try Font.init(try archive.keep("sf3.laf", 0x4e464e54, .run)),
        .pixels = pixels,
        .red = nearest(palette, 1, 254, 0x0000ff),
        .blue = nearest(palette, 1, 254, 0xff0000),
    };

    const teams = scoreboard.isTeamMode(mode);
    var y: i32 = 0x1e;

    if (teams) {
        const text = try archive.keep("LOCAL.MSG", 0, .run);
        const order: [2]u8 = if (team_points[1] < team_points[2]) .{ 2, 1 } else .{ 1, 2 };

        for (order) |team| {
            const name = try messages.lookup(text, if (team == 1) 1096 else 1097);
            try page.row(y, name, .{ .points = team_points[team] }, page.teamColor(team));
            y += row_step;
        }

        y = 0x82;
    }

    for (entries[0..@min(count, max_players)]) |*entry| {
        const score: Score = .{
            .points = entry.points,
            .seconds = if (mode == mode_state.tag or mode == mode_state.chicken) entry.seconds else null,
        };

        try page.row(y, entry.nameText(), score, if (teams) page.teamColor(@intCast(entry.team & 0xf)) else 255);
        y += row_step;
    }

    return true;
}

const Score = struct { points: i32, seconds: ?i32 = null };

const Page = struct {
    font: Font,
    pixels: []u8,
    red: u8,
    blue: u8,

    fn teamColor(self: Page, team: u8) u8 {
        return if (team == 1) self.red else self.blue;
    }

    fn row(self: Page, y: i32, name: []const u8, score: Score, color: u8) !void {
        var buffer: [32]u8 = undefined;
        const text = if (score.seconds) |seconds|
            try std.fmt.bufPrint(&buffer, "{s}  ({d})", .{ scoreboard.clock(seconds).slice(), score.points })
        else
            try std.fmt.bufPrint(&buffer, "{d}", .{score.points});

        try self.shadowed(name_x, y, name, color);
        try self.shadowed(score_x, y, text, color);
    }

    fn shadowed(self: Page, x: i32, y: i32, text: []const u8, color: u8) !void {
        const baseline = y + self.font.baseline;
        const black: [256]u8 = @splat(0);
        var lit: [256]u8 = @splat(color);
        lit[0] = 0;

        try self.font.drawLeft(self.pixels, width, height, text, x + shadow, baseline + shadow, &black);
        try self.font.drawLeft(self.pixels, width, height, text, x, baseline, &lit);
    }
};

/// Moves the players to the front, best first, and returns how many there are.
fn rank(entries: []Entry, mode: u32) usize {
    var count: usize = 0;

    for (entries) |entry| {
        if (!entry.used) continue;

        entries[count] = entry;
        count += 1;
    }

    std.mem.sort(Entry, entries[0..count], mode, before);

    return count;
}

fn before(mode: u32, a: Entry, b: Entry) bool {
    return switch (mode) {
        mode_state.tag => a.seconds < b.seconds,
        mode_state.chicken => a.seconds > b.seconds,
        else => a.points > b.points,
    };
}

test "the standings rank by points, or by time in Tag and the chicken game" {
    var entries: [3]Entry = @splat(.{});
    entries[0] = .{ .used = true, .points = 2, .seconds = 90 };
    entries[2] = .{ .used = true, .points = 5, .seconds = 10 };

    try std.testing.expectEqual(@as(usize, 2), rank(&entries, 6));
    try std.testing.expectEqual(@as(i32, 5), entries[0].points);

    try std.testing.expectEqual(@as(usize, 2), rank(entries[0..2], mode_state.chicken));
    try std.testing.expectEqual(@as(i32, 90), entries[0].seconds);

    try std.testing.expectEqual(@as(usize, 2), rank(entries[0..2], mode_state.tag));
    try std.testing.expectEqual(@as(i32, 10), entries[0].seconds);
}

test "the standings draw over the winner's picture" {
    const a = std.testing.allocator;
    const archive = try fixtures.archive("inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB");
    const pixels = try a.alloc(u8, width * height);
    defer a.free(pixels);
    var palette: [256]u32 = undefined;
    var entries: [2]Entry = @splat(.{});

    try std.testing.expect(!try draw(a, archive, &entries, @splat(0), 5, pixels, &palette));

    entries[1] = .{ .used = true, .points = 7, .team = 2 };
    @memcpy(entries[1].name[0..5], "Marsh");
    try std.testing.expect(try draw(a, archive, &entries, .{ 0, 3, 7 }, 5, pixels, &palette));

    const picture = try archive.parsed("OLWON.PCX", 0x50435850, pcx.decode, .{a});
    defer picture.deinit(a);
    try std.testing.expect(!std.mem.eql(u8, picture.pixels, pixels));
}
