//! The host side of the in-level popup: SDL events, the clock, the sound
//! sync and presentation around the popup's own frame loop.
//!
//! Text, cursor pixels and palette work all stay in the engine. The popup
//! blocks the game loop while it is open, which is why the music is paused
//! here and resumed unless the caller takes over. A network game cannot wait
//! and runs on behind the popup.

const std = @import("std");

const lab = @import("../assets/lab.zig");
const popup = @import("../ui/mission_menu.zig");
const network_play = @import("network_play.zig");
const sdl = @import("sdl.zig");
const Runtime = @import("../audio/runtime.zig").Runtime;
const Device = @import("audio.zig").Device;
const Archive = @import("ResourceStore.zig").Archive;
const c = sdl.c;

pub const Result = enum { resume_game, restart, end_game, options, save, load, quit, frame_limit };

pub fn mouseState() popup.Mouse {
    var mouse = popup.Mouse{};
    mouse.buttons = sdl.mouseButtons(c.SDL_GetMouseState(&mouse.x, &mouse.y));

    return mouse;
}

pub fn opens(event: *const c.SDL_Event) bool {
    return event.type == c.SDL_KEYDOWN and
        event.key.keysym.sym == c.SDLK_ESCAPE and
        event.key.keysym.mod & (c.KMOD_SHIFT | c.KMOD_CTRL | c.KMOD_ALT) == 0;
}

pub const Options = struct {
    kind: popup.Kind = .mission,
    /// The text of a notice.
    text: []const u8 = "",
    /// The network game that goes on behind the popup.
    running: ?network_play.Running = null,
};

pub fn run(
    a: std.mem.Allocator,
    archive: Archive,
    window: sdl.Window,
    pixels: []u8,
    palette: *[256]u32,
    input: *sdl.PlayerInput,
    audio: *Runtime,
    device: *Device,
    frames: *usize,
    frame_limit: ?usize,
    options: Options,
) !Result {
    input.suspendMenu();

    _ = c.SDL_ShowCursor(c.SDL_DISABLE);
    defer _ = c.SDL_ShowCursor(c.SDL_ENABLE);

    var music_paused = options.running == null;
    if (music_paused) audio.pauseMusic(c.SDL_GetTicks());
    defer if (music_paused) audio.resumeMusic(c.SDL_GetTicks());
    var screen = try popup.Popup.init(a, archive, pixels, palette.*, mouseState());
    defer screen.deinit(a);

    screen.notice = options.text;
    screen.open(options.kind, mouseState());

    var keys = popup.KeyQueue{};
    var left_pressed = false;

    while (true) {
        var event: c.SDL_Event = undefined;

        while (c.SDL_PollEvent(&event) != 0) {
            if (event.type == c.SDL_QUIT) return .quit;

            input.menuEvent(&event, screen.control.result == null);

            if (event.type == c.SDL_MOUSEBUTTONDOWN and event.button.button == c.SDL_BUTTON_LEFT) left_pressed = true;

            if (event.type != c.SDL_KEYDOWN or screen.control.result != null) continue;

            const key: popup.Key = switch (sdl.gameScanCode(event.key.keysym.scancode) orelse 0) {
                1 => .escape,
                28 => .enter,
                72 => .up,
                80 => .down,
                15 => .tab,
                else => .none,
            };

            keys.push(key);
        }

        var mouse = mouseState();

        if (left_pressed) mouse.buttons.left = true;

        left_pressed = false;

        if (screen.control.result == null) {
            var key = keys.next();

            if (key == .tab and c.SDL_GetModState() & c.KMOD_SHIFT != 0) key = .back_tab;

            try screen.frame(pixels, mouse, key);

            if (screen.control.takeSound()) |name|
                _ = try audio.play(
                    .{ .basename = name, .priority = 64, .volume = 127, .flags = .default },
                    null,
                    c.SDL_GetTicks(),
                );

            try device.sync(audio);
            palette.* = screen.paletteAt(c.SDL_GetTicks());
            try window.present(palette);

            screen.control.presented = true;
            frames.* += 1;

            if (frame_limit) |limit| if (frames.* >= limit) return .frame_limit;
        }

        if (screen.control.takeResult(mouseState().buttons)) |result| {
            keys = .{};

            if (screen.control.kind == .quit) {
                if (result == 0) return .quit;
                reopen(&screen, options.kind);
            } else if (try choice(options.kind, result)) |chosen| {
                if (chosen == .options) music_paused = false;

                return chosen;
            } else reopen(&screen, .quit);
        }

        if (options.running) |game| if (!try game.step()) {
            // The notice that follows should not show the rows behind it.
            @memcpy(pixels, screen.background);
            palette.* = screen.palette;

            return .resume_game;
        };

        try device.sync(audio);
        sdl.waitForNextFrame();
    }
}

/// What a row means. Null is the last row, which first asks.
fn choice(kind: popup.Kind, row: i32) !?Result {
    if (row <= 0 or kind == .notice) return .resume_game;

    return switch (kind) {
        .mission => switch (row) {
            1 => .restart,
            2 => .end_game,
            3 => .options,
            4 => .save,
            5 => .load,
            6 => null,
            else => error.InvalidMissionMenuResult,
        },
        .hosting, .joined => switch (row) {
            1 => .end_game,
            2 => .options,
            3 => null,
            else => error.InvalidMissionMenuResult,
        },
        .quit, .notice => error.InvalidMissionMenuResult,
    };
}

fn reopen(screen: *popup.Popup, kind: popup.Kind) void {
    screen.open(kind, mouseState());
}
