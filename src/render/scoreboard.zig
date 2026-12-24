//! The list of players and scores in the upper right corner of a network
//! game. Team games show the two teams first; Tag and the chicken game show
//! each player's time.

const std = @import("std");

const Font = @import("../assets/font.zig").Font;
const mode_state = @import("../network/mode_state.zig");
const Router = @import("../network/router.zig").Router;
const nearest = @import("../ui/surface.zig").nearest;

const white = 15;
const gray = 7;
const top = 4;
const right = 636;
/// The list stops above the ammunition and health displays.
const bottom = 320;

pub const Board = struct {
    font: Font,
    palette: *const [256]u32,
    router: *const Router,
    /// The players in the order they rank.
    players: []const u8,
    mode: u32,

    pub fn draw(self: *const Board, pixels: []u8, stride: usize, height: usize) !void {
        const colors: Colors = .{
            .red = nearest(self.palette, 1, 254, 0x0000ff),
            .blue = nearest(self.palette, 1, 254, 0xff4040),
        };
        const surface: Surface = .{ .font = self.font, .pixels = pixels, .stride = stride, .height = height };
        const spacing = self.font.height;
        var y: i32 = top;

        if (isTeamMode(self.mode)) {
            const points = &self.router.team_points;
            const order: [2]u8 = if (points[1] < points[2]) .{ 2, 1 } else .{ 1, 2 };

            for (order) |team| {
                const name = if (team == 1) "Red Team" else "Blue Team";
                try self.line(surface, y, name, points[team], null, colors.of(team), false);
                y += spacing;
            }

            y += @divTrunc(spacing, 2);
        }

        for (self.players) |number| {
            if (y + spacing > bottom) break;

            try self.playerLine(surface, y, number, colors);
            y += spacing;
        }
    }

    fn playerLine(self: *const Board, surface: Surface, y: i32, number: u8, colors: Colors) !void {
        const client = &self.router.clients[number];
        const score = self.router.scores[number];
        var color: u8 = gray;

        if (client.player) |player| if (!player.flags.waiting_for_start) {
            color = switch (self.mode) {
                mode_state.tag, mode_state.chicken => if (player.flags.team == 1) colors.red else white,
                else => if (isTeamMode(self.mode)) colors.of(player.flags.team) else white,
            };
        };

        const seconds: ?i16 = switch (self.mode) {
            mode_state.tag, mode_state.chicken => score.seconds,
            else => null,
        };

        const own = number == self.router.own_client;
        try self.line(surface, y, client.playerName(), score.points, seconds, color, own);
    }

    fn line(
        _: *const Board,
        surface: Surface,
        y: i32,
        name: []const u8,
        points: i16,
        seconds: ?i16,
        color: u8,
        own: bool,
    ) !void {
        var buffer: [96]u8 = undefined;
        const shown = name[0..@min(name.len, 24)];
        const text = if (seconds) |time| try std.fmt.bufPrint(
            &buffer,
            "{s}  {d}/{s}",
            .{ shown, points, clock(time).slice() },
        ) else try std.fmt.bufPrint(&buffer, "{s}  {d}", .{ shown, points });

        try surface.text(y, text, color, own);
    }
};

const Colors = struct {
    red: u8,
    blue: u8,

    fn of(self: Colors, team: u4) u8 {
        return switch (team) {
            1 => self.red,
            2 => self.blue,
            else => white,
        };
    }
};

const Surface = struct {
    font: Font,
    pixels: []u8,
    stride: usize,
    height: usize,

    fn text(self: Surface, y: i32, value: []const u8, color: u8, own: bool) !void {
        var translation: [256]u8 = undefined;
        for (&translation, 0..) |*entry, index| entry.* = @intCast(index);

        translation[255] = color;

        const clip: Font.Clip = .{ .x = 0, .y = 0, .width = @intCast(self.stride), .height = @intCast(self.height) };
        const baseline = y + self.font.baseline;

        // This machine's own line stands out on a dark bar.
        translation[0] = 0;
        if (own) try self.font.drawFilled(self.pixels, self.stride, clip, value, right, baseline, .right, &translation) else try self.font.drawClipped(self.pixels, self.stride, clip, value, right, baseline, .right, &translation);
    }
};

/// Minutes and seconds.
pub const Clock = struct {
    buffer: [12]u8 = undefined,
    length: usize = 0,

    pub fn slice(self: *const Clock) []const u8 {
        return self.buffer[0..self.length];
    }
};

pub fn clock(seconds: i32) Clock {
    const total: u32 = @intCast(@max(seconds, 0));
    var result: Clock = .{};
    const text = std.fmt.bufPrint(&result.buffer, "{d}:{d:0>2}", .{ total / 60, total % 60 }) catch unreachable;

    result.length = text.len;

    return result;
}

pub fn isTeamMode(mode: u32) bool {
    return switch (mode) {
        1, 4, 5 => true,
        else => false,
    };
}

test "a player's time shows as minutes and seconds" {
    try std.testing.expectEqualStrings("0:05", clock(5).slice());
    try std.testing.expectEqualStrings("12:34", clock(754).slice());
    try std.testing.expectEqualStrings("0:00", clock(-3).slice());
}
