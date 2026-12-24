//! A loaded network level before play starts: the stand-in player, the
//! lobby inside level frames, then the start request and the wait until the
//! player is placed.
//!
//! Host and joiner both come through here. The host runs the level frame
//! without the stand-in's own logic while the lobby is up. The Escape menu and
//! the character page open over it while the game runs on, and quitting
//! returns to the menu.

const std = @import("std");

const lab = @import("../assets/lab.zig");
const nwx = @import("../assets/nwx.zig");
const campaign = @import("../campaign.zig");
const dialog = @import("../ui/dialog.zig");
const network_lobby = @import("../ui/network_lobby.zig");
const Chat = @import("../network/chat.zig").Chat;
const network_play = @import("network_play.zig");
const settings_file = @import("settings.zig");
const sdl = @import("sdl.zig");
const Session = @import("../render/session.zig").Session;
const c = sdl.c;

/// `left` goes back to the menu; `ending` tells whether there is a reason.
pub const Result = enum { playing, left, quit, frame_limit };

/// The lobby runs inside the level's frames, so its screen lives in the
/// level's memory.
pub fn run(host: *const network_play.Host, session: *Session, startup: *campaign.Startup) !Result {
    const a = session.arena.allocatorFor("lobby");

    try session.bindStandIn(session.animation_time);
    try startup.enterLobby();

    const fonts = try dialog.Fonts.load(host.archive);
    var cursor = try host.archive.parsed("CURSOR.NWX", 0x57415846, nwx.Costume.parse, .{a});
    defer cursor.deinit();
    var shared = dialog.Shared{};
    var page = network_lobby.Lobby{ .fonts = &fonts, .mode = startup.mode };
    var screen: dialog.Dialog = undefined;

    _ = c.SDL_ShowCursor(c.SDL_DISABLE);
    defer _ = c.SDL_ShowCursor(c.SDL_ENABLE);

    try screen.open(
        a,
        host.archive,
        &shared,
        null,
        page.page(),
        &network_lobby.records,
        &fonts,
        &cursor,
        try network_lobby.picture(startup.mode),
        null,
        host.palette,
        mouseState(),
    );

    var open = true;
    defer if (open) {
        session.lobby = null;
        _ = screen.close() catch {};
    };

    try network_lobby.showCharacter(&screen, startup.messages, startup.costume);
    session.lobby = &screen;

    const ended = try wait(host, session, startup, &page, &screen);

    open = false;
    session.lobby = null;
    const result = try screen.close();

    if (ended) |early| return early;
    if (result == 0) return .left;

    try session.removeStandIn(session.animation_time);
    try startup.leaveLobby(result);

    return waitForStart(host, session, startup);
}

/// Runs the lobby until a button closes it (null) or something else ends it.
fn wait(
    host: *const network_play.Host,
    session: *Session,
    startup: *campaign.Startup,
    page: *network_lobby.Lobby,
    screen: *dialog.Dialog,
) !?Result {
    const game = network_play.running(host, session, startup);
    var chat: Chat = .{};
    var played: u32 = 0;
    var left_pressed = false;

    while (true) {
        var event: c.SDL_Event = undefined;

        while (c.SDL_PollEvent(&event) != 0) {
            if (event.type == c.SDL_QUIT) return .quit;

            if (event.type == c.SDL_MOUSEBUTTONDOWN and event.button.button == c.SDL_BUTTON_LEFT) left_pressed = true;

            if (event.type == c.SDL_KEYDOWN) if (sdl.gameScanCode(
                event.key.keysym.scancode,
            )) |scan| screen.keys.push(scan);
        }

        if (!try game.step()) return .left;

        try refresh(session, startup, screen);

        var mouse = mouseState();

        if (left_pressed) mouse.buttons.left = true;

        left_pressed = false;
        mouse.shift = c.SDL_GetModState() & c.KMOD_SHIFT != 0;

        try screen.frame(mouse, c.SDL_GetTicks(), host.palette);

        if (try request(host, game, page, screen, &chat)) |ended| return ended;

        if (try screen.render(host.pixels, host.palette) or host.window.cameBack()) {
            try host.present();
            if (host.atLimit()) return .frame_limit;
        }

        for (played..screen.shared.sounds) |_| try host.playSound("RIFLOUT.WAV");

        played = screen.shared.sounds;

        try host.device.sync(host.audio);
        screen.reload();

        if (!screen.running) return null;

        sdl.waitForNextFrame();
    }
}

fn refresh(session: *Session, startup: *const campaign.Startup, screen: *dialog.Dialog) !void {
    const work = session.scratch.borrow();
    defer work.end();

    try network_lobby.refreshPlayers(
        work.memory(),
        screen,
        session.router,
        session.database.player_order[0..session.database.player_count],
        startup.mode,
        startup.engine.game_type,
    );
}

/// Does what the page asked for. A result ends the lobby.
fn request(
    host: *const network_play.Host,
    game: network_play.Running,
    page: *network_lobby.Lobby,
    screen: *dialog.Dialog,
    chat: *Chat,
) !?Result {
    const session = game.session;

    // A line sent too early stays asked for until its turn comes.
    if (page.chat_requested) switch (try chat.send(session.router, page.typed(), session.animation_time)) {
        .wait => {},
        .sent, .unknown_player => |result| {
            if (result == .unknown_player) try network_lobby.addChat(screen, "Nobody here has that name.");

            page.chat_requested = false;
            try page.clearChat(screen);
        },
    };

    if (page.menu_requested) {
        page.menu_requested = false;

        switch (try network_play.menu(host, session, game.startup)) {
            .resume_game => {},
            .leave => return .left,
            .quit => return .quit,
            .frame_limit => return .frame_limit,
        }
    }

    if (page.character_requested) {
        page.character_requested = false;

        switch (try network_play.chooseCharacter(host, game, game.startup.costume)) {
            .cancel => {},
            .quit => return .quit,
            .frame_limit => return .frame_limit,
            .chosen => |costume| try changeCharacter(host, game, screen, costume),
        }
    }

    return null;
}

fn changeCharacter(
    host: *const network_play.Host,
    game: network_play.Running,
    screen: *dialog.Dialog,
    costume: u32,
) !void {
    if (costume == game.startup.costume or game.startup.ending != null) return;

    try game.session.changeCharacter(costume, game.session.animation_time);
    try network_lobby.showCharacter(screen, game.startup.messages, costume);

    var digits: [4]u8 = undefined;
    const store = host.options.settings;
    try store.write("", "Multiplayer", "Character", try std.fmt.bufPrint(&digits, "{d}", .{costume}));

    const work = host.scratch.borrow();
    defer work.end();
    try settings_file.save(work.memory(), host.io, store);
}

/// A start normally comes at once; after this long Escape gives up on it.
const patience_ms = 2000;

pub fn waitForStart(host: *const network_play.Host, session: *Session, startup: *campaign.Startup) !Result {
    const input = host.input;
    const began = c.SDL_GetTicks();

    if (session.server_enabled) session.seedStartRequest(c.SDL_GetTicks());

    while (!(startup.engine.game_state == 1 and startup.engine.scenario == 2)) {
        var event: c.SDL_Event = undefined;

        // A joiner whose host is slow to answer can still leave.
        while (c.SDL_PollEvent(&event) != 0) switch (event.type) {
            c.SDL_QUIT => return .quit,
            c.SDL_KEYDOWN => if (event.key.keysym.sym == c.SDLK_ESCAPE and
                c.SDL_GetTicks() -% began > patience_ms) return .left,
            else => {},
        };

        const now = c.SDL_GetTicks();
        try session.networkPass(now -% input.last_sample, host.audio);
        input.last_sample = now;
        try network_play.playEffects(session, host.audio);

        if (startup.ending != null) return .left;
        if (startup.engine.game_state == 1) break;

        try startup.startStep(session.animation_time);
        try host.device.sync(host.audio);
        sdl.waitForNextFrame();
    }

    session.start_keys_cleared = false;
    input.clearLevelKeys();

    return .playing;
}

fn mouseState() dialog.Input {
    var input = dialog.Input{};
    input.buttons = sdl.mouseButtons(c.SDL_GetMouseState(&input.x, &input.y));

    return input;
}
