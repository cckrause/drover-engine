//! The menu shell: which screen is open, what was selected on it, and what
//! the host should do next.
//!
//! It owns the campaign once a difficulty is confirmed, in a game step of
//! the block that closes when the game ends, and the flags the host polls
//! for load, options and multiplayer. A screen keeps its own
//! selection, so leaving and re-entering a menu lands on the previous item.
//! Cancelling a submenu re-opens the menu above it, which resets its palette
//! and input state. A campaign with no story is an error, not a default.

const std = @import("std");
const MouseButtons = @import("../mouse_buttons.zig").MouseButtons;

const lab = @import("../assets/lab.zig");
const campaign = @import("../campaign.zig");
const Block = @import("../memory/Block.zig");
const menu = @import("menu.zig");
const fixtures = @import("../testing/fixtures.zig");
const Archive = @import("../platform/ResourceStore.zig").Archive;

pub const MouseState = struct { x: i32 = 0, y: i32 = 0, buttons: MouseButtons = .{} };

pub const Shell = struct {
    block: *Block,
    /// The main or difficulty screen, in a menu step of the block. None
    /// while the game or another menu is shown: like the original, the
    /// shell lets go of its screen when it hands over and loads it again
    /// when it comes back.
    screen: ?menu.Menu = null,
    menu_step: ?*Block.Step = null,
    startup: ?campaign.Startup = null,
    game_step: ?*Block.Step = null,
    main_selection: i32 = 0,
    difficulty_selection: i32 = 0,
    load_requested: bool = false,
    options_requested: bool = false,
    multiplayer_requested: bool = false,

    pub fn init(archive: Archive, block: *Block, kind: menu.Kind) !Shell {
        var self: Shell = .{ .block = block };

        _ = try self.show(archive, kind);

        return self;
    }

    pub fn deinit(self: *Shell) void {
        self.closeScreen();
        self.closeGame();
    }

    /// Opens the game step a new campaign or network game takes its memory
    /// from. Only one game is open at a time.
    pub fn openGame(self: *Shell) std.mem.Allocator {
        std.debug.assert(self.startup == null and self.game_step == null);

        self.game_step = self.block.open(.game);

        return self.game_step.?.allocator();
    }

    /// The open game's memory.
    pub fn gameMemory(self: *const Shell) std.mem.Allocator {
        return self.game_step.?.allocator();
    }

    /// Ends the game, if one is open, and gives back its step with all the
    /// game took.
    pub fn closeGame(self: *Shell) void {
        const step = self.game_step orelse return;

        if (self.startup) |*startup| startup.database.stopLinks();

        self.startup = null;
        self.game_step = null;
        self.block.close(step);
    }

    /// Lets go of the open screen and its step, if there is one.
    pub fn closeScreen(self: *Shell) void {
        const step = self.menu_step orelse return;

        self.screen = null;
        self.menu_step = null;
        self.block.close(step);
    }

    pub fn endGame(self: *Shell, archive: Archive, now: u32, mouse: MouseState) !void {
        self.multiplayer_requested = false;
        try self.open(archive, .main, self.main_selection, now, mouse);

        if (self.startup) |*startup| {
            startup.router.close();
            startup.router.network.unload();
        }

        self.closeGame();
    }

    /// Acts on the open screen's result. Leaving it for a game or another
    /// menu closes the screen.
    pub fn accept(
        self: *Shell,
        archive: Archive,
        result: i32,
        now: u32,
        mouse: MouseState,
    ) !void {
        if (self.startup != null) return error.CampaignAlreadyPrepared;

        const screen = &self.screen.?;

        switch (screen.kind) {
            .main => {
                self.main_selection = screen.selected;
                if (result == -1) {
                    try self.open(archive, .main, self.main_selection, now, mouse);
                    return;
                }

                if (result == 3) {
                    self.load_requested = true;
                    self.closeScreen();
                    return;
                }

                if (result == 4) {
                    self.options_requested = true;
                    self.closeScreen();
                    return;
                }

                if (result == 1) {
                    self.multiplayer_requested = true;
                    self.closeScreen();
                    return;
                }

                if (result != 0) return error.MenuActionNotImplemented;

                try self.open(archive, .difficulty, self.difficulty_selection, now, mouse);
            },
            .difficulty => {
                self.difficulty_selection = screen.selected;
                if (result == -1 or result == 3) {
                    try self.open(archive, .main, self.main_selection, now, mouse);
                    return;
                }

                const difficulty = try campaign.Difficulty.fromSelection(result);
                const game = self.openGame();

                self.startup = campaign.Startup.prepare(
                    game,
                    archive,
                    difficulty,
                ) catch |err| switch (err) {
                    error.NoStoryCampaign => {
                        self.closeGame();
                        try self.open(
                            archive,
                            .difficulty,
                            self.difficulty_selection,
                            now,
                            mouse,
                        );

                        return;
                    },
                    else => return err,
                };

                self.closeScreen();
            },
        }
    }

    pub fn returnFromOptions(self: *Shell, archive: Archive, now: u32, mouse: MouseState) !void {
        self.options_requested = false;
        try self.open(archive, .main, self.main_selection, now, mouse);
    }

    pub fn returnFromLoad(self: *Shell, archive: Archive, now: u32, mouse: MouseState) !void {
        self.load_requested = false;
        try self.open(archive, .main, self.main_selection, now, mouse);
    }

    pub fn returnFromMultiplayer(
        self: *Shell,
        archive: Archive,
        now: u32,
        mouse: MouseState,
    ) !void {
        self.multiplayer_requested = false;
        try self.open(archive, .main, self.main_selection, now, mouse);
    }

    fn open(
        self: *Shell,
        archive: Archive,
        kind: menu.Kind,
        selected: i32,
        now: u32,
        mouse: MouseState,
    ) !void {
        const next = try self.show(archive, kind);

        next.selected = selected;
        next.selected_at = if (selected == -1) 0 else now;
        next.mouse_x = std.math.clamp(mouse.x, 0, menu.width - 1);
        next.mouse_y = std.math.clamp(mouse.y, 0, menu.height - 1);
        next.mouse_buttons = mouse.buttons;
    }

    /// Replaces the open screen, if any, with a new one of `kind` in a
    /// fresh menu step.
    fn show(self: *Shell, archive: Archive, kind: menu.Kind) !*menu.Menu {
        self.closeScreen();

        const step = self.block.open(.menu);
        errdefer self.block.close(step);

        self.screen = try menu.Menu.initKind(step.allocatorFor("menu screen"), archive, kind);
        self.menu_step = step;

        return &self.screen.?;
    }
};

test "CD1 main-game transitions preserve descriptor selection and sample the current pointer" {
    const archive = try fixtures.archive("inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB");
    var shell = try Shell.init(archive, @import("../render/test_memory.zig").block(), .main);
    defer shell.deinit();

    shell.screen.?.select(-1, 1);
    shell.screen.?.enter();
    shell.screen.?.presented(1);
    try shell.accept(
        archive,
        shell.screen.?.takeResult(101, .{}).?,
        101,
        .{ .x = -10, .y = 500 },
    );

    try std.testing.expectEqual(menu.Kind.main, shell.screen.?.kind);
    try std.testing.expectEqual(@as(i32, -1), shell.screen.?.selected);
    try std.testing.expectEqual(@as(i32, 0), shell.screen.?.mouse_x);
    try std.testing.expectEqual(@as(i32, 479), shell.screen.?.mouse_y);
    try std.testing.expect(shell.screen.?.mouse_suppressed);

    shell.screen.?.mouseState(100, 170, .{}, 10);
    shell.screen.?.mouseState(100, 350, .{ .left = true }, 11);

    try std.testing.expectEqual(@as(?i32, 0), shell.screen.?.pending_result);
    try std.testing.expectEqual(@as(i32, 2), shell.screen.?.selected);

    shell.screen.?.presented(20);
    shell.screen.?.mouseState(500, 270, .{}, 70);

    try std.testing.expectEqual(@as(?i32, null), shell.screen.?.takeResult(119, .{}));
    try std.testing.expectEqual(@as(?i32, null), shell.screen.?.takeResult(120, .{ .left = true }));

    const clicked = shell.screen.?.takeResult(120, .{}).?;
    try shell.accept(archive, clicked, 120, .{ .x = 500, .y = 270 });
    try std.testing.expectEqual(menu.Kind.difficulty, shell.screen.?.kind);
    shell.screen.?.mouseState(500, 270, .{}, 121);

    try std.testing.expectEqual(@as(i32, 0), shell.screen.?.selected);
    try std.testing.expect(shell.screen.?.mouse_suppressed);

    shell.screen.?.escape();
    shell.screen.?.presented(200);
    try shell.accept(
        archive,
        shell.screen.?.takeResult(300, .{}).?,
        300,
        .{ .x = 500, .y = 270 },
    );

    try std.testing.expectEqual(menu.Kind.main, shell.screen.?.kind);
    try std.testing.expectEqual(@as(i32, 2), shell.screen.?.selected);
    try std.testing.expect(shell.startup == null);

    shell.screen.?.select(0, 400);
    shell.screen.?.enter();
    shell.screen.?.presented(400);
    try shell.accept(archive, shell.screen.?.takeResult(500, .{}).?, 500, .{});
    shell.screen.?.tab(true, 510);

    try std.testing.expectEqual(@as(i32, 3), shell.screen.?.selected);

    shell.screen.?.enter();
    shell.screen.?.presented(520);
    try shell.accept(archive, shell.screen.?.takeResult(620, .{}).?, 620, .{});

    try std.testing.expectEqual(menu.Kind.main, shell.screen.?.kind);
    try std.testing.expectEqual(@as(i32, 0), shell.screen.?.selected);
    try std.testing.expect(shell.startup == null);

    shell.screen.?.escape();
    try std.testing.expect(shell.screen.?.pending_result == null);

    shell.screen.?.enter();
    shell.screen.?.presented(700);
    try shell.accept(archive, shell.screen.?.takeResult(800, .{}).?, 800, .{});

    try std.testing.expectEqual(@as(i32, 3), shell.screen.?.selected);

    shell.screen.?.tab(true, 810);
    try std.testing.expectEqual(@as(i32, 2), shell.screen.?.selected);

    shell.screen.?.enter();
    shell.screen.?.presented(820);

    try std.testing.expect(shell.startup == null);
    try shell.accept(archive, shell.screen.?.takeResult(920, .{}).?, 920, .{});

    try std.testing.expectEqual(campaign.Difficulty.ugly, shell.startup.?.difficulty);
    try std.testing.expect(shell.screen == null);
    try std.testing.expectEqualStrings("OUTLAWS.rcs", shell.startup.?.request.path());
    try std.testing.expectEqualStrings("in_shb.san", shell.startup.?.first_event.name);

    try shell.endGame(archive, 1000, .{ .x = 123, .y = 456 });

    try std.testing.expect(shell.startup == null);
    try std.testing.expectEqual(menu.Kind.main, shell.screen.?.kind);
    try std.testing.expectEqual(@as(i32, 0), shell.screen.?.selected);
    try std.testing.expectEqual(@as(i32, 123), shell.screen.?.mouse_x);

    try shell.accept(archive, 0, 1010, .{});
    try std.testing.expectEqual(@as(i32, 2), shell.screen.?.selected);
    try shell.accept(archive, 2, 1020, .{});
    try std.testing.expectEqual(campaign.Difficulty.ugly, shell.startup.?.difficulty);
}

test "1.1.1 multiplayer entry returns to the saved main selection" {
    const archive = try fixtures.archive("inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB");
    var shell = try Shell.init(archive, @import("../render/test_memory.zig").block(), .main);
    defer shell.deinit();

    shell.screen.?.select(1, 10);
    try shell.accept(archive, 1, 20, .{});

    try std.testing.expect(shell.multiplayer_requested);
    try std.testing.expect(shell.screen == null);
    try std.testing.expectEqual(@as(i32, 1), shell.main_selection);

    try shell.returnFromMultiplayer(archive, 30, .{ .x = 321, .y = 123 });

    try std.testing.expect(!shell.multiplayer_requested);
    try std.testing.expectEqual(menu.Kind.main, shell.screen.?.kind);
    try std.testing.expectEqual(@as(i32, 1), shell.screen.?.selected);
    try std.testing.expectEqual(@as(i32, 321), shell.screen.?.mouse_x);
}
