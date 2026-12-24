//! What a network game needs around its frames: menus that leave the game
//! running, notices, and the way out with the reason and the final
//! standings.
//!
//! The other players cannot wait for a menu, so an open one keeps the level
//! going with a player who touches nothing. All menus over a level take
//! their memory from the scratch step, which leaves the level free to grow.

const std = @import("std");

const lab = @import("../assets/lab.zig");
const campaign = @import("../campaign.zig");
const player_input = @import("../player/input.zig");
const settings = @import("../settings.zig");
const character_page = @import("../ui/character_page.zig");
const options_page = @import("../ui/options.zig");
const popup = @import("../ui/mission_menu.zig");
const standings = @import("../ui/standings.zig");
const mission_menu = @import("mission_menu.zig");
const options_platform = @import("options.zig");
const sdl = @import("sdl.zig");
const Session = @import("../render/session.zig").Session;
const Scratch = @import("../memory/Scratch.zig");
const Runtime = @import("../audio/runtime.zig").Runtime;
const Device = @import("audio.zig").Device;
const Archive = @import("ResourceStore.zig").Archive;
const c = sdl.c;

/// The window, the sound and the settings, as every page of a network game
/// needs them.
pub const Host = struct {
    io: std.Io,
    scratch: *Scratch,
    archive: Archive,
    window: sdl.Window,
    pixels: []u8,
    palette: *[256]u32,
    options: options_page.State,
    audio: *Runtime,
    device: *Device,
    input: *sdl.PlayerInput,
    frames: *usize,
    frame_limit: ?usize,

    pub fn atLimit(self: *const Host) bool {
        return if (self.frame_limit) |limit| self.frames.* >= limit else false;
    }

    pub fn present(self: *const Host) !void {
        try self.window.present(self.palette);
        self.frames.* += 1;
    }

    pub fn playSound(self: *const Host, name: []const u8) !void {
        _ = try self.audio.play(
            .{ .basename = name, .priority = 64, .volume = 127, .flags = .default },
            null,
            c.SDL_GetTicks(),
        );
    }
};

/// The game behind an open menu.
pub const Running = struct {
    session: *Session,
    startup: *campaign.Startup,
    audio: *Runtime,
    input: *sdl.PlayerInput,

    /// Lets the game go on up to now. False once it is over.
    pub fn step(self: Running) !bool {
        const now = c.SDL_GetTicks();
        const elapsed = now -% self.input.last_sample;

        if (elapsed != 0 and self.startup.ending == null) {
            const empty: player_input.Packet = .{};

            self.input.last_sample = now;
            try self.session.advanceWithAudio(&empty, elapsed, self.audio);
            try playEffects(self.session, self.audio);
        }

        return self.startup.ending == null;
    }
};

pub fn running(host: *const Host, session: *Session, startup: *campaign.Startup) Running {
    return .{ .session = session, .startup = startup, .audio = host.audio, .input = host.input };
}

pub fn playEffects(session: *Session, audio: *Runtime) !void {
    for (session.pickup_effects.items) |effect| switch (effect) {
        .sound => |request| {
            if (!request.delivered) _ = try audio.play(
                request,
                session.audioWorld(),
                c.SDL_GetTicks(),
            );
        },
        else => {},
    };
}

pub const MenuResult = enum { resume_game, leave, quit, frame_limit };

/// The Escape menu over a running network game.
pub fn menu(host: *const Host, session: *Session, startup: *campaign.Startup) !MenuResult {
    const game = running(host, session, startup);
    const kind: popup.Kind = if (startup.engine.game_type == .hosting) .hosting else .joined;

    const result = popup: {
        const work = host.scratch.borrow();
        defer work.end();

        break :popup try mission_menu.run(
            work.memory(),
            host.archive,
            host.window,
            host.pixels,
            host.palette,
            host.input,
            host.audio,
            host.device,
            host.frames,
            host.frame_limit,
            .{ .kind = kind, .running = game },
        );
    };

    switch (result) {
        .resume_game => return .resume_game,
        .end_game => return .leave,
        .quit => return .quit,
        .frame_limit => return .frame_limit,
        .options => {},
        .restart, .save, .load => return error.InvalidMissionMenuResult,
    }

    const work = host.scratch.borrow();
    defer work.end();

    return switch (try options_platform.run(
        work.memory(),
        host.io,
        host.archive,
        host.window,
        host.pixels,
        host.palette,
        host.options,
        host.audio,
        host.device,
        host.frames,
        host.frame_limit,
        game,
    )) {
        .done => .resume_game,
        .quit => .quit,
        .frame_limit => .frame_limit,
    };
}

pub const End = enum { done, quit, frame_limit };

/// One text and CONTINUE.
pub fn notice(host: *const Host, text: []const u8) !End {
    const work = host.scratch.borrow();
    defer work.end();

    return switch (try mission_menu.run(
        work.memory(),
        host.archive,
        host.window,
        host.pixels,
        host.palette,
        host.input,
        host.audio,
        host.device,
        host.frames,
        host.frame_limit,
        .{ .kind = .notice, .text = text },
    )) {
        .quit => .quit,
        .frame_limit => .frame_limit,
        else => .done,
    };
}

/// The way out of a network game that ended or is being left: the network
/// closes, then the reason and the standings show. The level stays for the
/// caller to close.
pub fn finish(host: *const Host, startup: *campaign.Startup) !End {
    const ending = startup.ending;

    try startup.leaveNetworkGame();
    host.audio.stopAll();
    try host.device.sync(host.audio);

    const reason = if (ending) |*found| found.text() else "";
    if (reason.len != 0) {
        const seen = try notice(host, reason);
        if (seen != .done) return seen;
    }

    // Who leaves on their own does not wait for the others' result.
    if (ending == null) return .done;

    return showStandings(host, startup);
}

fn showStandings(host: *const Host, startup: *campaign.Startup) !End {
    {
        const work = host.scratch.borrow();
        defer work.end();

        if (!try standings.draw(
            work.memory(),
            host.archive,
            &startup.database.board,
            startup.router.team_points,
            startup.mode,
            host.pixels,
            host.palette,
        )) return .done;
    }

    host.input.suspendMenu();
    try host.playSound("CHACHING.WAV");

    while (true) {
        var event: c.SDL_Event = undefined;

        while (c.SDL_PollEvent(&event) != 0) switch (event.type) {
            c.SDL_QUIT => return .quit,
            c.SDL_KEYDOWN => if (event.key.repeat == 0) return .done,
            c.SDL_MOUSEBUTTONDOWN => return .done,
            else => {},
        };

        try host.device.sync(host.audio);
        try host.present();
        if (host.atLimit()) return .frame_limit;

        sdl.waitForNextFrame();
    }
}

pub const CharacterResult = union(enum) { chosen: u32, cancel, quit, frame_limit };

/// The page with the six characters. `costume` is lit first.
pub fn chooseCharacter(host: *const Host, game: Running, costume: u32) !CharacterResult {
    const work = host.scratch.borrow();
    defer work.end();

    var page = try character_page.Page.init(work.memory(), host.archive, costume, mission_menu.mouseState());
    defer page.deinit(work.memory());

    _ = c.SDL_ShowCursor(c.SDL_DISABLE);
    defer _ = c.SDL_ShowCursor(c.SDL_ENABLE);

    while (page.result == null) {
        var event: c.SDL_Event = undefined;

        while (c.SDL_PollEvent(&event) != 0) {
            if (event.type == c.SDL_QUIT) return .quit;

            if (event.type == c.SDL_KEYDOWN) page.key(switch (sdl.gameScanCode(event.key.keysym.scancode) orelse 0) {
                1 => .escape,
                28 => .enter,
                72 => .up,
                80 => .down,
                75 => .left,
                77 => .right,
                else => continue,
            });
        }

        page.move(mission_menu.mouseState());
        if (page.takeSound()) try host.playSound("RIFLOUT.WAV");

        try page.render(host.pixels, host.palette);
        try host.present();
        if (host.atLimit()) return .frame_limit;

        if (!try game.step()) {
            @memset(host.pixels, 0);
            return .cancel;
        }

        try host.device.sync(host.audio);
        sdl.waitForNextFrame();
    }

    return switch (page.result.?) {
        .cancel => .cancel,
        .chosen => |chosen| .{ .chosen = chosen },
    };
}
