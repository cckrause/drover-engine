//! A host and a joining game in one process for tests, both in the same
//! level and past the lobby, talking over local UDP ports.
//!
//! The test drives the clock. One `frame` services both drivers and runs one
//! level frame on each side.

const std = @import("std");

const campaign = @import("../campaign.zig");
const enet_driver = @import("../platform/enet_driver.zig");
const Archive = @import("../platform/ResourceStore.zig").Archive;
const player_input = @import("../player/input.zig");
const Session = @import("../render/session.zig").Session;
const test_memory = @import("../render/test_memory.zig");
const loading_display = @import("../ui/loading_display.zig");
const fixtures = @import("fixtures.zig");
const testing = std.testing;

pub const path = "inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB";

pub const Options = struct {
    mode: u32,
    level: []const u8 = "DRYGULCH",
    friendly_fire: bool = false,
    kill_limit: i32 = 0,
    host_team: u8 = 1,
    join_team: u8 = 2,
};

pub const Side = struct {
    startup: campaign.Startup = undefined,
    opener: enet_driver.Opener = undefined,
    level: *Session = undefined,

    pub fn driver(self: *Side) *enet_driver.Session {
        return &self.opener.session.?;
    }

    pub fn client(self: *const Side) u8 {
        return @intCast(self.startup.router.own_client);
    }

    /// Puts this side's player somewhere, standing still.
    pub fn place(self: *Side, position: @TypeOf(self.level.player.position), sector: usize) void {
        self.level.player.position = position;
        self.level.player.velocity = .{ .x = 0, .y = 0, .z = 0 };
        self.level.player.sector = sector;
    }

    pub fn shows(self: *const Side, text: []const u8) bool {
        for (&self.level.messages.entries) |*entry| {
            if (std.mem.eql(u8, std.mem.sliceTo(&entry.text, 0), text)) return true;
        }

        return false;
    }
};

pub const TwoGames = struct {
    host: Side = .{},
    join: Side = .{},
    now: u32 = 1000,
    window: Window = .{},
    system: Archive = undefined,
    join_system: Archive = undefined,

    const Window = struct {
        pixels: [loading_display.width * loading_display.height]u8 = @splat(0),
        palette: [256]u32 = @splat(0),
    };

    /// Opens both games. The struct must not move afterwards.
    pub fn open(self: *TwoGames, options: Options) !void {
        self.system = try fixtures.archive(path);
        self.join_system = try fixtures.privateArchive(path);
        errdefer fixtures.closeArchive(self.join_system);

        try self.openHost(options);
        errdefer self.closeSide(&self.host);

        try self.openJoin();
        errdefer self.closeSide(&self.join);

        self.host.startup.team = options.host_team;
        self.join.startup.team = options.join_team;

        try self.enter(&self.host, options.host_team);
        try self.enter(&self.join, options.join_team);
        try self.frames(30);
    }

    pub fn close(self: *TwoGames) void {
        self.closeSide(&self.join);
        self.closeSide(&self.host);
        fixtures.closeArchive(self.join_system);
    }

    pub fn frame(self: *TwoGames) !void {
        self.now += 10;
        self.host.driver().service(1);
        self.join.driver().service(1);

        const packet: player_input.Packet = .{};

        for ([_]*Side{ &self.host, &self.join }) |side| {
            side.startup.router.now = self.now;
            try side.level.advance(&packet, self.now -% side.level.animation_time);
        }
    }

    pub fn frames(self: *TwoGames, count: usize) !void {
        for (0..count) |_| try self.frame();
    }

    fn openHost(self: *TwoGames, options: Options) !void {
        const a = testing.allocator;
        const host = &self.host.startup;

        host.* = try campaign.Startup.initHost(a, .{
            .basename = options.level,
            .location = options.level,
            .mode = options.mode,
            .mode_name = "Test",
            .game_name = "Outlaws",
            .kill_limit = options.kill_limit,
            .options = .{ false, options.friendly_fire, false, false, false, false, false },
        });
        errdefer host.deinit(a);

        host.bindRouterParts(try self.system.find("LOCAL.MSG", 0));
        host.router.now = self.now;
        self.host.opener = .{ .allocator = a, .port = 0 };

        if (!try host.connectHost(self.host.opener.provider())) return error.NoHostSession;
        errdefer host.router.close();

        try host.beginHost(a, path, self.system);
        self.host.level = try openLevel(test_memory.block(), self.system, host);
        errdefer self.host.level.deinit();

        host.networkLevelLoaded();
        try self.host.level.bindStandIn(self.host.level.animation_time);
        try host.enterLobby();

        for (0..100) |_| try self.hostFrame();
    }

    fn openJoin(self: *TwoGames) !void {
        const a = testing.allocator;
        const joiner = &self.join.startup;

        joiner.* = try campaign.Startup.initJoin(a, .{ .session_name = " (1.1) Outlaws" });
        errdefer joiner.deinit(a);

        joiner.bindRouterParts(try self.system.find("LOCAL.MSG", 0));
        joiner.router.player_name[0..7].* = "Joiner\x00".*;
        joiner.frame_host = self.frameHost();
        joiner.router.now = self.now;

        self.join.opener = .{ .allocator = a, .host = "127.0.0.1", .port = self.host.driver().port() };
        errdefer joiner.router.close();

        try self.connect();
        try self.waitForRecord();
        try joiner.beginJoinedLevel();

        self.join.level = try openLevel(test_memory.secondBlock(), self.join_system, joiner);
        errdefer self.join.level.deinit();

        try joiner.endJoinedLevel();
        joiner.networkLevelLoaded();
        try self.join.level.bindStandIn(self.join.level.animation_time);
        try joiner.enterLobby();
        try self.frames(300);
    }

    fn connect(self: *TwoGames) !void {
        var answering: Answering = .{ .session = self.host.driver() };
        const thread = try std.Thread.spawn(.{}, Answering.run, .{&answering});
        defer {
            answering.stop.store(true, .release);
            thread.join();
        }

        if (!try self.join.startup.beginJoin(self.join.opener.provider(), " (1.1) Outlaws")) return error.NotConnected;
    }

    fn waitForRecord(self: *TwoGames) !void {
        var keys: campaign.KeyQueue = .{};
        var joined = false;

        for (0..8000) |_| {
            self.host.driver().service(1);
            self.join.driver().service(1);
            try self.hostFrame();

            if (!joined) {
                const end = try self.join.startup.stepJoin(&keys) orelse continue;
                if (end != .joined) return error.JoinRefused;
                joined = true;
            } else if (try self.join.startup.joinPass(testing.allocator, path, self.join_system, &keys) == .story) return;
        }

        return error.NoGameRecord;
    }

    fn enter(self: *TwoGames, side: *Side, team: u8) !void {
        const other = if (side == &self.host) &self.join else &self.host;
        const packet: player_input.Packet = .{};

        try side.level.removeStandIn(side.level.animation_time);
        // The lobby answers 2 for JOIN RED and 3 for JOIN BLUE.
        try side.startup.leaveLobby(@as(i32, team) + 1);
        if (side.level.server_enabled) side.level.seedStartRequest(self.now);

        for (0..1000) |_| {
            self.now += 10;
            self.host.driver().service(1);
            self.join.driver().service(1);

            side.startup.router.now = self.now;
            other.startup.router.now = self.now;
            try side.level.networkPass(self.now -% side.level.animation_time, null);
            try other.level.advance(&packet, self.now -% other.level.animation_time);

            if (side.startup.engine.game_state == 1) return;
            try side.startup.startStep(side.level.animation_time);
        }

        return error.NeverStarted;
    }

    fn hostFrame(self: *TwoGames) !void {
        self.now += 10;
        const packet: player_input.Packet = .{};
        try self.host.level.advance(&packet, self.now -% self.host.level.animation_time);
    }

    fn openLevel(block: anytype, system: Archive, startup: *campaign.Startup) !*Session {
        // The levels name a few things the data does not have.
        const log_level = testing.log_level;
        testing.log_level = .err;
        defer testing.log_level = log_level;

        return Session.open(block, test_memory.scratch(), path, system, startup);
    }

    fn closeSide(_: *TwoGames, side: *Side) void {
        side.level.deinit();
        side.startup.router.close();
        side.startup.deinit(testing.allocator);
    }

    fn frameHost(self: *TwoGames) campaign.FrameHost {
        return .{
            .context = self,
            .pump = nothing,
            .sound = nothing,
            .clock = clock,
            .screen = .{
                .pixels = &self.window.pixels,
                .palette = &self.window.palette,
                .context = self,
                .present = present,
            },
            .archive = self.system,
        };
    }

    fn nothing(_: *anyopaque) anyerror!void {}

    fn present(_: *anyopaque, _: []const u8, _: *const [256]u32) anyerror!void {}

    fn clock(context: *anyopaque) u32 {
        const self: *TwoGames = @ptrCast(@alignCast(context));
        return self.now;
    }
};

/// Keeps the host's driver answering while the joiner waits for its welcome.
const Answering = struct {
    session: *enet_driver.Session,
    stop: std.atomic.Value(bool) = .init(false),

    fn run(self: *Answering) void {
        while (!self.stop.load(.acquire)) self.session.service(1);
    }
};
