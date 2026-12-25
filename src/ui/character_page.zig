//! The six characters of a network game over one picture. The lit one shows
//! its name; the arrows, Enter and the mouse choose.
//!
//! The original also plays a small portrait film of the lit character. It is
//! left out here.

const std = @import("std");

const nwx = @import("../assets/nwx.zig");
const pcx = @import("../assets/pcx.zig");
const hud = @import("../render/hud.zig");
const fixtures = @import("../testing/fixtures.zig");
const Mouse = @import("mission_menu.zig").Mouse;
const Archive = @import("../platform/ResourceStore.zig").Archive;

pub const width = 640;
pub const height = 480;
const columns = 3;
const count = 6;

pub const Key = enum { escape, enter, up, down, left, right };

pub const Result = union(enum) { cancel, chosen: u32 };

pub const Page = struct {
    picture: pcx.Image,
    names: nwx.Costume,
    cursor: nwx.Costume,
    /// Costumes count from one, these from zero.
    lit: u32,
    sounded: u32,
    mouse: Mouse,
    result: ?Result = null,

    pub fn init(a: std.mem.Allocator, archive: Archive, costume: u32, mouse: Mouse) !Page {
        const picture = try archive.parsed("PICKSCRN.PCX", 0x50435850, pcx.decode, .{a});
        errdefer picture.deinit(a);
        if (picture.width != width or picture.height != height) return error.InvalidCharacterPicture;

        var names = try archive.parsed("PICKNAME.NWX", 0x57415846, nwx.Costume.parse, .{a});
        errdefer names.deinit();
        const cursor = try archive.parsed("CURSOR.NWX", 0x57415846, nwx.Costume.parse, .{a});
        const lit = if (costume >= 1 and costume <= count) costume - 1 else 1;

        return .{ .picture = picture, .names = names, .cursor = cursor, .lit = lit, .sounded = lit, .mouse = mouse };
    }

    pub fn deinit(self: *Page, a: std.mem.Allocator) void {
        self.cursor.deinit();
        self.names.deinit();
        self.picture.deinit(a);
    }

    pub fn key(self: *Page, pressed: Key) void {
        if (self.result != null) return;

        switch (pressed) {
            .escape => self.result = .cancel,
            .enter => self.choose(),
            .left => self.lit = (self.lit + count - 1) % count,
            .right => self.lit = (self.lit + 1) % count,
            .up, .down => self.lit = (self.lit + columns) % count,
        }
    }

    /// A button that was already down when the page opened chooses nothing.
    pub fn move(self: *Page, mouse: Mouse) void {
        const previous = self.mouse;
        self.mouse = mouse;
        if (self.result != null) return;

        const clicked = mouse.buttons.left and !previous.buttons.left;
        if (mouse.x == previous.x and mouse.y == previous.y and !clicked) return;

        const column = std.math.clamp(@divTrunc(mouse.x * columns, width), 0, columns - 1);
        const row: i32 = if (mouse.y < height / 2) 0 else 1;

        self.lit = @intCast(row * columns + column);
        if (clicked) self.choose();
    }

    fn choose(self: *Page) void {
        std.debug.assert(self.lit < count);
        self.result = .{ .chosen = self.lit + 1 };
    }

    /// Whether another character lit up since the last call.
    pub fn takeSound(self: *Page) bool {
        defer self.sounded = self.lit;

        return self.sounded != self.lit;
    }

    pub fn render(self: *const Page, pixels: []u8, palette: *[256]u32) !void {
        if (pixels.len != self.picture.pixels.len) return error.InvalidFramebuffer;

        const clip: hud.Rect = .{ .width = width, .height = height };

        @memcpy(pixels, self.picture.pixels);
        palette.* = self.picture.palette;

        const name = try self.names.select(self.lit, 0, 0, 0);
        try hud.blit(pixels, width, height, &self.names, name, .{}, clip);

        const pointer = try self.cursor.select(0, 0, 0, 0);
        const at: hud.Rect = .{
            .x = std.math.clamp(self.mouse.x, 0, width - 1),
            .y = std.math.clamp(self.mouse.y, 0, height - 1),
        };
        try hud.blit(pixels, width, height, &self.cursor, pointer, at, clip);
    }
};

test "the character page: arrows wrap, Enter and a click choose, Escape cancels" {
    const a = std.testing.allocator;
    const archive = try fixtures.archive("inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB");
    const pixels = try a.alloc(u8, width * height);
    defer a.free(pixels);
    var palette: [256]u32 = undefined;

    var page = try Page.init(a, archive, 2, .{ .x = 5, .y = 5, .buttons = .{ .left = true } });
    defer page.deinit(a);
    const plain = try a.dupe(u8, page.picture.pixels);
    defer a.free(plain);

    // The held button of the click that opened the page.
    page.move(.{ .x = 5, .y = 5, .buttons = .{ .left = true } });
    try std.testing.expectEqual(@as(?Result, null), page.result);

    for (0..count) |_| {
        page.key(.right);
        try std.testing.expect(page.takeSound());
        try page.render(pixels, &palette);
        try std.testing.expect(!std.mem.eql(u8, plain, pixels));
    }

    page.key(.up);
    try std.testing.expectEqual(@as(u32, 4), page.lit);
    page.key(.enter);
    try std.testing.expectEqual(@as(u32, 5), page.result.?.chosen);

    page.result = null;
    page.move(.{ .x = 630, .y = 10 });
    page.move(.{ .x = 630, .y = 10, .buttons = .{ .left = true } });
    try std.testing.expectEqual(@as(u32, 3), page.result.?.chosen);

    page.result = null;
    page.key(.escape);
    try std.testing.expect(page.result.? == .cancel);
}
