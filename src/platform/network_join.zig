//! Joining a game from the menu, up to the point where the level is loaded:
//! the window's messages, the clock, the sound sync and the screen the
//! loading display draws on.
//!
//! The game-side work belongs to campaign.Startup and the loading display.
//! Whatever goes wrong on the way ends in the menu, with the reason in the
//! startup's `ending`. Escape gives up without one.

const std = @import("std");

const campaign = @import("../campaign.zig");
const enet_driver = @import("enet_driver.zig");
const mission = @import("mission.zig");
const network_play = @import("network_play.zig");
const sdl = @import("sdl.zig");
const Session = @import("../render/session.zig").Session;
const Block = @import("../memory/Block.zig");
const Runtime = @import("../audio/runtime.zig").Runtime;
const Device = @import("audio.zig").Device;
const c = sdl.c;

pub const Result = union(enum) {
    level: *Session,
    /// The startup's `ending` says why, if there is anything to say.
    menu,
    quit,
    frame_limit,
};

const Window = struct {
    window: sdl.Window,
    audio: *Runtime,
    device: *Device,
    frames: *usize,
    frame_limit: ?usize,
    clock_offset: u32,
    keys: campaign.KeyQueue = .{},
    quit: bool = false,

    fn of(context: *anyopaque) *Window {
        return @ptrCast(@alignCast(context));
    }

    fn pump(context: *anyopaque) anyerror!void {
        const self = of(context);
        var event: c.SDL_Event = undefined;

        while (c.SDL_PollEvent(&event) != 0) {
            if (event.type == c.SDL_QUIT) self.quit = true;
            if (event.type == c.SDL_KEYDOWN and event.key.repeat == 0)
                if (sdl.gameScanCode(event.key.keysym.scancode)) |scan| self.keys.push(scan);
        }

        if (self.quit) return error.WindowClosed;
    }

    /// While the driver waits for the host's first answer.
    fn keepGoing(context: *anyopaque) anyerror!bool {
        try pump(context);
        try sound(context);

        return !campaign.Startup.escapePressed(&of(context).keys);
    }

    fn sound(context: *anyopaque) anyerror!void {
        const self = of(context);
        try self.device.sync(self.audio);
    }

    fn clock(context: *anyopaque) u32 {
        const self = of(context);

        return c.SDL_GetTicks() -% self.clock_offset;
    }

    fn present(context: *anyopaque, _: []const u8, palette: *const [256]u32) anyerror!void {
        const self = of(context);
        try self.window.present(palette);
        self.frames.* += 1;
        if (self.frame_limit) |limit| if (self.frames.* >= limit) return error.FrameLimit;
    }
};

/// What opening the joined game needs besides the window.
pub const Place = struct {
    /// The game's memory: the joined game's story file stays in it.
    a: std.mem.Allocator,
    block: *Block,
    data_path: []const u8,
    mounts: *mission.Mounts,
    opener: *enet_driver.Opener,
    clock_offset: u32,
    persistent: Session.PersistentState,
};

pub fn run(
    host: *const network_play.Host,
    place: Place,
    startup: *campaign.Startup,
    session_name: []const u8,
) !Result {
    var window = Window{
        .window = host.window,
        .audio = host.audio,
        .device = host.device,
        .frames = host.frames,
        .frame_limit = host.frame_limit,
        .clock_offset = place.clock_offset,
    };

    startup.frame_host = .{
        .context = &window,
        .pump = Window.pump,
        .sound = Window.sound,
        .clock = Window.clock,
        .screen = .{
            .pixels = host.pixels,
            .palette = host.palette,
            .context = &window,
            .present = Window.present,
        },
        .archive = host.archive,
    };
    place.opener.waiting = .{ .context = &window, .keepGoing = Window.keepGoing };

    defer startup.frame_host = null;
    defer place.opener.waiting = null;

    return joinGame(host, place, startup, session_name, &window) catch |err| switch (err) {
        error.WindowClosed => .quit,
        error.FrameLimit => .frame_limit,
        else => err,
    };
}

fn joinGame(
    host: *const network_play.Host,
    place: Place,
    startup: *campaign.Startup,
    session_name: []const u8,
    window: *Window,
) !Result {
    startup.router.now = Window.clock(window);

    const opened = startup.beginJoin(place.opener.provider(), session_name) catch |err| switch (err) {
        error.CannotOpen, error.UnknownHost, error.NoAnswer, error.Refused => {
            std.log.warn("network: cannot join the game ({s})", .{@errorName(err)});
            try startup.endNetworkGame("&5128");
            return .menu;
        },
        error.JoinCancelled => return .menu,
        else => return err,
    };

    if (!opened) {
        try startup.endNetworkGame("&5128");
        return .menu;
    }

    while (true) {
        const end = try startup.stepJoin(&window.keys) orelse {
            c.SDL_Delay(1);
            continue;
        };

        switch (end) {
            .joined => break,
            .failed => return .menu,
        }
    }

    while (true) : (c.SDL_Delay(1)) {
        switch (try startup.joinPass(place.a, place.data_path, host.archive, &window.keys)) {
            .pass => {},
            .story => break,
            .ended => {
                try startup.closeLoadingAll();
                return .menu;
            },
        }
    }

    return openLevel(host, place, startup, window) catch |err| switch (err) {
        error.LevelDiffersFromHost => {
            try startup.closeLoadingAll();
            try startup.endNetworkGame("&6140");
            return .menu;
        },
        else => err,
    };
}

fn openLevel(
    host: *const network_play.Host,
    place: Place,
    startup: *campaign.Startup,
    window: *Window,
) !Result {
    host.audio.stopAll();
    try host.device.sync(host.audio);

    const level_entry = startup.currentEvent() orelse return error.CampaignHasNoLevel;
    if (level_entry.kind != .level) return error.UnsupportedNetworkStoryEvent;

    try place.mounts.selectDisc(level_entry.disc);
    try host.audio.remount(place.mounts.path(), place.mounts.system());
    try startup.beginJoinedLevel();

    const session = try Session.openWithState(
        place.block,
        host.scratch,
        place.mounts.path(),
        place.mounts.system(),
        startup,
        Window.clock(window),
        place.persistent,
    );

    errdefer session.deinit();

    try startup.endJoinedLevel();

    return .{ .level = session };
}
