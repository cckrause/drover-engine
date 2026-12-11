//! Program entry: command line, window, audio device, the menu shell and
//! the main loop that drives menus, movies, levels and the network game.
//!
//! Everything here is host-side sequencing; the engine modules it calls do
//! the work. The level renderer and HUD are implemented for view box size
//! 14 only - other sizes keep that size. Options with no implementation log
//! a warning and leave the setting as it is, so an unfinished page never
//! stops the game.

const builtin = @import("builtin");
const std = @import("std");

const lab = @import("assets/lab.zig");
const title = @import("game/title.zig");
const menu = @import("ui/menu.zig");
const Shell = @import("ui/shell.zig").Shell;
const Monitor = @import("ui/monitor.zig").Monitor;
const campaign = @import("campaign.zig");
const Session = @import("render/session.zig").Session;
const build_options = @import("build_options");

const audio_runtime = @import("audio/runtime.zig");
const Block = @import("memory/Block.zig");
const Counter = @import("memory/Counter.zig");
const Scratch = @import("memory/Scratch.zig");
const memory_bar = @import("memory/bar.zig");
const memory_limits = @import("memory/limits.zig");
const memory_pages = @import("memory/pages.zig");
const MemoryBudget = @import("platform/MemoryBudget.zig");
const ResourceStore = @import("platform/ResourceStore.zig");
const asset_installer = @import("platform/asset_installer.zig");
const GameFiles = @import("platform/GameFiles.zig");
const audio_platform = @import("platform/audio.zig");
const c_memory = @import("platform/c_memory.zig");
const drivers = @import("platform/drivers.zig");
const enet_driver = @import("platform/enet_driver.zig");
/// Browsers allow no plain UDP, so the browser build has no network driver.
const network_play = builtin.os.tag != .emscripten;
const memory_hooks = @import("platform/memory_hooks.zig");
const mission = @import("platform/mission.zig");
const mission_menu = @import("platform/mission_menu.zig");
const movie_platform = @import("platform/movie.zig");
const network_join = @import("platform/network_join.zig");
const network_lobby_platform = @import("platform/network_lobby.zig");
const network_menu_platform = @import("platform/network_menu.zig");
const options_platform = @import("platform/options.zig");
const patches = @import("platform/patches.zig");
const saved_game = @import("platform/saved_game.zig");
const platform = @import("platform/sdl.zig");
const settings_file = @import("platform/settings.zig");
const trigger_movie = @import("platform/trigger_movie.zig");
const display_palette = @import("render/display_palette.zig");
const view_box = @import("render/view_box.zig");
const save_game = @import("save/game.zig");
const save_header = @import("save/header.zig");
const save_menu = @import("save/menu.zig");
const save_player_module = @import("save/player_module.zig");
const save_stream = @import("save/stream.zig");
const settings = @import("settings.zig");
const Archive = ResourceStore.Archive;
const c = platform.c;

comptime {
    _ = @import("memory/layout.zig");
}

/// What SDL, ENet and `std.Io` take, the users of the small heap. Static,
/// because SDL may free memory from library destructors after main returns.
var small_heap_users: Counter = undefined;

const RestoredClock = struct { host_time: u32, engine_time: u32 };

pub fn main(init: std.process.Init) !void {
    // The small heap, for SDL, ENet and `std.Io` only. Everything the game
    // holds lives in the block.
    const capacity = memory_limits.small_heap_bytes;
    const backing = memory_pages.system;
    const memory = blk: {
        const owner = try backing.create(MemoryBudget);
        errdefer backing.destroy(owner);

        // The budget only uses uncancelable futex operations from this static
        // I/O instance; those remain valid for foreign threads at process exit.
        owner.* = try MemoryBudget.init(
            backing,
            std.Io.Threaded.global_single_threaded.io(),
            capacity,
        );

        break :blk owner;
    };

    var release_reservation = true;
    defer if (release_reservation) {
        memory.deinit(backing);
        backing.destroy(memory);
    };

    // Some SDL implementations retain process globals after SDL_Quit.
    // Their callbacks and allocator owner must outlive library destructors.
    small_heap_users = .init(memory.allocator());

    const hooks = try memory_hooks.install(small_heap_users.allocator());
    defer release_reservation = hooks.restore();

    var runtime_io = std.Io.Threaded.init(small_heap_users.allocator(), .{
        .argv0 = .init(init.minimal.args),
        .environ = init.minimal.environ,
    });

    defer runtime_io.deinit();

    var bounded = init;

    bounded.gpa = small_heap_users.allocator();
    bounded.io = runtime_io.io();

    // The one block, lent out by what is running. Its pages come straight
    // from the system.
    const range = try memory_pages.take(memory_limits.block_range_bytes);
    defer memory_pages.giveBack(range);
    var block: Block = undefined;

    block.init(range, .{
        .budget = memory_limits.block_bytes,
        .setting = memory_limits.current.setting,
    });

    run(bounded, memory, &block) catch |err| {
        if (block.first_failure) |failure| std.log.err("{f}", .{failure});

        if (err == error.OutOfMemory or err == error.MemoryBudgetExceeded or c_memory.exhausted()) {
            printMemoryUse(memory);
            printBlockUse(&block);

            const state = memory.stats();
            std.log.err("memory profile {s} exceeded: capacity {d} MiB, reserved {d} bytes, peak {d} bytes; fix residency or review the build profile", .{
                @tagName(
                    memory_limits.profile,
                ),
                state.capacity / (1024 * 1024),
                state.reserved,
                state.peak,
            });

            return error.MemoryBudgetExceeded;
        }

        return err;
    };

    printMemoryUse(memory);
    printBlockUse(&block);
    try checkMemory(memory);
}

/// What each step of the block held at most, and what it left as waste.
fn printBlockUse(block: *const Block) void {
    std.debug.print("\nblock at exit\n", .{});
    memory_bar.row("most held at once", "{d:>6.1} MiB", .{memory_bar.mib(block.peak)});
    memory_bar.row("failed requests", "{d:>6}", .{block.failures});

    for (std.enums.values(Block.Name)) |name| {
        const step = block.get(name);

        if (step.peak == 0) continue;

        memory_bar.row(@tagName(name), "{d:>6.1} MiB at most, {d:.1} MiB wasted", .{
            memory_bar.mib(step.peak),
            memory_bar.mib(@max(step.most_wasted, step.wasted)),
        });

        for (step.parts[0..step.part_count]) |part| {
            if (part.peak == 0) continue;

            memory_bar.row(part.name, "  {d:>6.1} MiB at most", .{memory_bar.mib(part.peak)});
        }
    }
}

/// How much of the small heap the run used at its busiest, as a bar.
fn printMemoryUse(memory: *MemoryBudget) void {
    const state = memory.stats();

    std.debug.print("\nsmall heap at exit (SDL, ENet and I/O)\n", .{});
    memory_bar.print(
        &.{.{ .letter = '#', .name = "peak use", .bytes = state.peak }},
        state.capacity,
    );

    memory_bar.row("in use at exit", "{d:>6.1} MiB", .{memory_bar.mib(state.used)});
    memory_bar.row("failed requests", "{d:>6}", .{state.failures});
    memory_bar.row("asked for at most", "{d:>6.1} MiB", .{
        memory_bar.mib(small_heap_users.peak.load(.monotonic)),
    });
}

/// What the engine monitor shows about memory right now.
fn memoryNow(block: *const Block, memory: *MemoryBudget, resources: *const ResourceStore) @import("ui/monitor.zig").Memory {
    const small_heap = memory.stats();

    return .{
        .held = block.held(),
        .budget = block.budget,
        .most_held = block.peak,
        .level = block.get(.level).held,
        .files = resources.held,
        .files_budget = resources.cap,
        .small_heap = small_heap.used,
        .small_heap_budget = small_heap.capacity,
    };
}

/// Draws the level `count` more times and prints how long a frame took.
fn timeFrames(session: *Session, pixels: []u8, count: usize) !void {
    var times: [1024]u64 = undefined;
    const used = @min(count, times.len);

    for (times[0..used], 0..) |*time, index| {
        const start = platform.nanoseconds();
        _ = try session.render(pixels, @intCast(index * 16));
        time.* = platform.nanoseconds() - start;
    }

    std.mem.sort(u64, times[0..used], {}, std.sort.asc(u64));
    std.debug.print("{d} frames: median {d:.2} ms, slowest {d:.2} ms\n", .{
        used,
        @as(f64, @floatFromInt(times[used / 2])) / std.time.ns_per_ms,
        @as(f64, @floatFromInt(times[used - 1])) / std.time.ns_per_ms,
    });
}

fn checkMemory(memory: *MemoryBudget) error{MemoryBudgetExceeded}!void {
    try memory.check();
    if (c_memory.exhausted()) return error.MemoryBudgetExceeded;
}

fn run(init: std.process.Init, memory: *MemoryBudget, block: *Block) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.skip();

    var data_path: []const u8 = title.current.default_data_path;
    var snapshot: ?[]const u8 = null;
    var headless = false;
    var frame_limit: ?usize = null;
    var initial_menu: menu.Kind = .main;
    var diagnostic_start: ?campaign.Difficulty = null;
    var movie_path: ?[]const u8 = null;
    var patch: patches.Level = .latest;
    var explicit_patch = false;
    var installer_requested = false;
    var monitor_requested = false;
    var time_frames: ?usize = null;

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--data")) {
            data_path = args.next() orelse return error.MissingDataPath;
        } else if (std.mem.eql(u8, arg, "--snapshot")) {
            snapshot = args.next() orelse return error.MissingSnapshotPath;
        } else if (std.mem.eql(u8, arg, "--headless")) {
            headless = true;
        } else if (std.mem.eql(u8, arg, "--menu")) {
            initial_menu = std.meta.stringToEnum(
                menu.Kind,
                args.next() orelse return error.MissingMenu,
            ) orelse return error.InvalidMenu;
        } else if (std.mem.eql(u8, arg, "--start")) {
            diagnostic_start = std.meta.stringToEnum(
                campaign.Difficulty,
                args.next() orelse return error.MissingDifficulty,
            ) orelse return error.InvalidDifficulty;
        } else if (std.mem.eql(u8, arg, "--frames")) {
            frame_limit = try std.fmt.parseInt(
                usize,
                args.next() orelse return error.MissingFrameCount,
                10,
            );

            if (frame_limit.? == 0) return error.InvalidFrameCount;
        } else if (std.mem.eql(u8, arg, "--movie")) {
            movie_path = args.next() orelse return error.MissingMoviePath;
        } else if (std.mem.eql(u8, arg, "--patch")) {
            patch = try patches.Level.parse(args.next() orelse return error.MissingPatch);
            explicit_patch = true;
        } else if (std.mem.eql(u8, arg, "--installer")) {
            installer_requested = true;
        } else if (std.mem.eql(u8, arg, "--monitor")) {
            monitor_requested = true;
        } else if (std.mem.eql(u8, arg, "--time-frames")) {
            time_frames = try std.fmt.parseInt(
                usize,
                args.next() orelse return error.MissingFrameCount,
                10,
            );

            if (time_frames.? == 0) return error.InvalidFrameCount;
        } else if (std.mem.eql(u8, arg, "--help")) {
            std.debug.print("drover [--data DATA.LAB] [--patch none|1.1|2.0] [--snapshot frame.ppm] [--frames N]\n" ++
                "        [--menu main|difficulty] [--headless [--start good|bad|ugly]]\n" ++
                "        [--movie FILE.SAN [--headless --frames N]] [--installer] [--monitor]\n" ++
                "        [--headless --start good|bad|ugly --time-frames N]\n" ++
                "--monitor shows frames per second and memory in a level; F12 turns it on and off\n" ++
                "--time-frames draws the started level N more times and prints how long a frame took\n" ++
                "memory profile: {s}, {d} MiB heap (selected at build time)\n", .{
                @tagName(memory_limits.profile), memory_limits.heap_bytes / (1024 * 1024),
            });

            return;
        } else {
            std.log.err("unknown argument: {s}", .{arg});
            return error.UnknownArgument;
        }
    }

    if (diagnostic_start != null and (!headless or initial_menu != .main)) return error.StartRequiresHeadlessMain;

    if (movie_path != null and (diagnostic_start != null or initial_menu != .main)) return error.IncompatibleMovieArguments;

    // Everything that lasts the whole run, taken before any game opens on top.
    const run_step = block.open(.run);
    defer block.close(run_step);
    const screen_memory = run_step.allocatorFor("screen");
    const monitor = try run_step.allocatorFor("monitor").create(Monitor);
    monitor.* = .{ .enabled = monitor_requested };

    // Short work borrows the scratch step: saving, a movie, bytes parsed.
    var scratch_memory = Scratch.init(block);
    const scratch = &scratch_memory;

    if (movie_path) |path| {
        const pixels = try screen_memory.alloc(u8, menu.width * menu.height);
        var palette: [256]u32 = @splat(0);
        // A movie named on the command line is a file in a folder.
        const movie_files = GameFiles.init(init.io);

        if (headless) {
            palette = try movie_platform.renderFrames(
                scratch,
                &movie_files,
                path,
                frame_limit orelse 1,
                pixels,
            );
        } else {
            const window = try platform.Window.init(pixels, menu.width, menu.height);
            defer window.deinit();
            var frames: usize = 0;
            const sound = try audio_platform.Device.open(run_step.allocatorFor("audio device"));
            defer sound.deinit();

            _ = try movie_platform.play(
                scratch,
                &movie_files,
                path,
                window,
                pixels,
                &palette,
                &frames,
                frame_limit,
                sound,
            );
        }

        if (snapshot) |path_out| try writeSnapshot(init, scratch, path_out, pixels, &palette);
        return;
    }

    const pixels = try screen_memory.alloc(u8, menu.width * menu.height);
    // The picture a menu shows behind it. A save runs while it is in use, so
    // it cannot come from the scratch step.
    const behind_menu = try screen_memory.alloc(u8, pixels.len);

    @memset(pixels, 0);

    // The game's files: from a folder, or from the disc images the installer
    // recorded, which stay open for the run.
    var game_files = GameFiles.init(init.io);
    defer game_files.close();

    // Lives in run memory.
    var owned_data_path: ?[]u8 = null;
    var startup_window: ?platform.Window = null;
    defer if (startup_window) |window| window.deinit();
    const missing_data = blk: {
        std.Io.Dir.cwd().access(init.io, data_path, .{}) catch |err| switch (err) {
            error.FileNotFound => break :blk true,
            else => return err,
        };

        break :blk false;
    };

    if (!headless and (installer_requested or missing_data)) {
        if (!installer_requested) owned_data_path = try asset_installer.bundledPath(
            run_step.allocatorFor("data path"),
            init.io,
        );

        if (owned_data_path == null) {
            startup_window = try platform.Window.init(pixels, menu.width, menu.height);

            // The installer works in scratch; its answer moves to the run step
            // only after scratch is given back, as the run step lies below it.
            var chosen: [std.fs.max_path_bytes]u8 = undefined;
            const chosen_len = chosen: {
                const work = scratch.borrow();
                defer work.end();
                const selected = (try asset_installer.run(
                    init,
                    work.memory(),
                    &startup_window.?,
                )) orelse return;

                switch (selected) {
                    .demo => |path| {
                        if (path.len > chosen.len) return error.NameTooLong;

                        game_files.one_archive = true;

                        @memcpy(chosen[0..path.len], path);
                        break :chosen path.len;
                    },
                    .retail => |discs| {
                        try game_files.openImages(&discs.list);
                        break :chosen (try GameFiles.imageDataPath(&chosen)).len;
                    },
                }
            };

            owned_data_path = try run_step.allocatorFor("data path").dupe(u8, chosen[0..chosen_len]);
        }

        data_path = owned_data_path.?;

        if (!explicit_patch) patch = .none;
    }

    // Archive directories; entries go to the steps they belong to.
    const archive_memory = run_step.allocatorFor("archives");
    const resources = try ResourceStore.create(archive_memory, game_files, .{
        .cap_bytes = @intCast(memory_limits.current.resource_bytes),
        .records = memory_limits.current.resource_handles,
        .run_memory = run_step.allocatorFor("archive entries"),
        .scratch = scratch,
    });

    // The store's memory goes when the run step closes.
    defer resources.closeFiles();

    resources.mount(.system_1, data_path) catch |err| {
        std.log.err("cannot read {s}: {s}", .{ data_path, @errorName(err) });
        return err;
    };

    try patches.mount(resources, patch);

    const archive = resources.archive(.system_1);

    try resources.readRunEntries(archive, title.current.run_entries);

    var mounts = mission.Mounts.init(data_path, archive);
    var shell = try Shell.init(archive, block, initial_menu);
    defer shell.deinit();
    var palette = try shell.screen.?.render(pixels, 0);
    var session: ?*Session = null;
    defer if (session) |loaded| loaded.deinit();

    if (headless) {
        resources.endRunEntries();

        if (diagnostic_start) |difficulty| {
            try shell.accept(archive, 0, 0, .{});
            const index: i32 = switch (difficulty) {
                .good => 0,
                .bad => 1,
                .ugly => 2,
                .unpicked => return error.InvalidDifficulty,
            };

            shell.screen.?.select(index, 0);
            palette = try shell.screen.?.render(pixels, 0);
            try shell.accept(archive, index, 0, .{});

            if (build_options.mission) |name| try mission.select(&shell.startup.?, name);

            const diagnostic_level = try shell.startup.?.levelForDiagnostics();
            try mounts.selectDisc(diagnostic_level.disc);

            session = try Session.openWithState(
                block,
                scratch,
                mounts.path(),
                mounts.system(),
                &shell.startup.?,
                0,
                .{ .base_palette = palette },
            );

            palette = try session.?.render(pixels, 0);

            reportStartup(&shell.startup.?, session.?);
        }

        if (snapshot) |path| try writeSnapshot(init, scratch, path, pixels, &palette);

        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(pixels, &hash, .{});

        if (session) |loaded| {
            std.debug.print(
                "Rendered level {s}: {d}x{d}, indexed pixels SHA256 {x}\n",
                .{ loaded.level_name, menu.width, menu.height, &hash },
            );
        } else {
            std.debug.print(
                "Rendered {s} menu: {d}x{d}, indexed pixels SHA256 {x}\n",
                .{ @tagName(shell.screen.?.kind), menu.width, menu.height, &hash },
            );
        }

        // After the snapshot and the hash, so timing never changes them.
        if (time_frames) |count| try timeFrames(
            session orelse return error.TimeFramesNeedsLevel,
            pixels,
            count,
        );

        return;
    }

    if (startup_window == null) startup_window = try platform.Window.init(
        pixels,
        menu.width,
        menu.height,
    );

    var window = startup_window.?;

    var store: settings.Store = .{};

    {
        const work = scratch.borrow();
        defer work.end();

        try settings_file.load(work.memory(), init.io, &store);
    }

    var view = view_box.State{ .index = try view_box.load(&store) };
    var display = display_palette.Display{};

    if (!try display_palette.load(&store, &display))
        std.log.warn(
            "\"Palette Tinting\" N (OTHER OPTIONS' TINTING off) is not implemented; tinting stays on",
            .{},
        );

    {
        const work = scratch.borrow();
        defer work.end();

        try settings_file.save(work.memory(), init.io, &store);
    }

    _ = display.setBrightness(0xff);

    window.display = &display;

    const audio = try audio_runtime.Runtime.open(
        run_step.allocatorFor("sound tables"),
        data_path,
        archive,
    );

    // Its tables go when the run step closes.
    defer audio.endLevel();

    try audio.readRunSounds(title.current.run_sounds);
    resources.endRunEntries();

    const audio_device = try audio_platform.Device.open(run_step.allocatorFor("audio device"));
    defer audio_device.deinit();

    var player_input = platform.PlayerInput{};
    defer player_input.deinit();
    // ENet's memory comes from the small heap.
    var network_opener: if (network_play) enet_driver.Opener else void =
        if (network_play) .{ .allocator = init.gpa } else {};
    var join_selection: network_menu_platform.JoinSelection = undefined;
    defer if (shell.startup) |*startup| startup.router.close();
    var persistent_state = Session.PersistentState{ .base_palette = palette };
    var engine_clock_offset: u32 = 0;

    _ = c.SDL_GetMouseState(&shell.screen.?.mouse_x, &shell.screen.?.mouse_y);
    shell.screen.?.mouse_x = std.math.clamp(shell.screen.?.mouse_x, 0, menu.width - 1);
    shell.screen.?.mouse_y = std.math.clamp(shell.screen.?.mouse_y, 0, menu.height - 1);
    shell.screen.?.selected_at = c.SDL_GetTicks();

    var running = true;
    var frames: usize = 0;
    var menu_requested = false;

    main_loop: while (running) {
        try checkMemory(memory);
        var event: c.SDL_Event = undefined;

        while (c.SDL_PollEvent(&event) != 0) {
            const now = c.SDL_GetTicks();

            if (session != null and mission_menu.opens(&event)) {
                menu_requested = true;
                continue;
            }

            if (session != null and event.type == c.SDL_KEYDOWN and event.key.repeat == 0 and
                event.key.keysym.sym == c.SDLK_F12)
            {
                monitor.toggle();
                continue;
            }

            if (session != null) try player_input.event(&event);

            switch (event.type) {
                c.SDL_QUIT => running = false,
                c.SDL_KEYDOWN => {
                    if (session != null) continue;

                    if (event.key.repeat != 0) continue;

                    switch (event.key.keysym.sym) {
                        c.SDLK_TAB => shell.screen.?.tab(
                            event.key.keysym.mod & c.KMOD_SHIFT != 0,
                            now,
                        ),
                        c.SDLK_UP => shell.screen.?.arrow(.up, now),
                        c.SDLK_DOWN => shell.screen.?.arrow(.down, now),
                        c.SDLK_LEFT => shell.screen.?.arrow(.left, now),
                        c.SDLK_RIGHT => shell.screen.?.arrow(.right, now),
                        c.SDLK_RETURN, c.SDLK_KP_ENTER => shell.screen.?.enter(),
                        c.SDLK_ESCAPE => shell.screen.?.escape(),
                        else => {},
                    }
                },
                else => {},
            }
        }

        if (!running) break;

        try audio_device.sync(audio);

        if (session) |loaded| {
            if (loaded.campaign_completion_requested) {
                loaded.campaign_completion_requested = false;

                const startup = &shell.startup.?;
                // The carried inventory waits in the game's carry slot
                // while the story movies play.
                var carry = try loaded.campaignState(try startup.carrySlot(), null);
                defer carry.deinit();

                persistent_state = loaded.persistentState();
                engine_clock_offset = player_input.last_sample -% loaded.animation_time;

                player_input.suspendMenu();
                try loaded.closeSounds();
                try audio_device.sync(audio);
                loaded.deinit();

                session = null;
                try startup.finishLevel();
                const story_result = try playCampaignMovies(
                    scratch,
                    &game_files,
                    data_path,
                    &mounts,
                    startup,
                    window,
                    pixels,
                    &palette,
                    audio,
                    audio_device,
                    &frames,
                    frame_limit,
                );

                if (story_result == .quit or story_result == .frame_limit) break :main_loop;

                if (startup.currentEvent() == null) {
                    const mouse = mission_menu.mouseState();
                    try shell.endGame(
                        archive,
                        c.SDL_GetTicks(),
                        .{ .x = mouse.x, .y = mouse.y, .buttons = mouse.buttons },
                    );

                    continue :main_loop;
                }

                const next_entry = startup.currentEvent().?;
                if (next_entry.kind != .level) return error.UnsupportedCampaignStoryEvent;

                try mounts.selectDisc(next_entry.disc);
                try audio.remount(mounts.path(), mounts.system());

                const opened_at = c.SDL_GetTicks();
                warnViewBox(&view);
                const next = try Session.openWithCampaignState(
                    block,
                    scratch,
                    mounts.path(),
                    mounts.system(),
                    startup,
                    opened_at -% engine_clock_offset,
                    persistent_state,
                    &carry,
                );

                startRequest(next);
                session = next;

                try next.bindAudio(audio);
                try audio.engine.updateListener(next.audioListener());
                try audio.beginLevel(
                    next.arena.allocator(),
                    &next.level,
                    next.geometry_archive,
                    c.SDL_GetTicks(),
                );

                try audio.beginAmbient(&next.level, &next.objects, startup.difficulty);
                try audio_device.sync(audio);

                palette = try next.render(pixels, c.SDL_GetTicks());

                try window.present(&palette);
                player_input.clearLevelKeys();

                player_input.last_sample = opened_at;
                player_input.capture_map_arrows = next.automap.capture_arrows;

                try player_input.resumeMenu();
                menu_requested = false;
                continue :main_loop;
            }

            if (loaded.death_restart_requested and loaded.game_type.isNetwork()) {
                loaded.death_restart_requested = false;

                try loaded.revive(loaded.animation_time);
                try audio_device.sync(audio);
                try mounts.selectDisc(0);
                try loaded.removePlayer(loaded.animation_time);
                try shell.startup.?.restartInLevel();

                switch (try network_lobby_platform.waitForStart(
                    audio,
                    audio_device,
                    &player_input,
                    loaded,
                    &shell.startup.?,
                )) {
                    .quit, .frame_limit => break :main_loop,
                    .playing => {},
                }

                continue :main_loop;
            }

            if (loaded.death_restart_requested) {
                loaded.death_restart_requested = false;

                player_input.suspendMenu();
                audio.stopAll();
                try audio_device.sync(audio);

                const opened_at = c.SDL_GetTicks();
                const engine_now = loaded.animation_time +% (opened_at -% player_input.last_sample);

                warnViewBox(&view);
                // Restart closes the old level on every path.
                session = null;
                const next = try loaded.restart(
                    mounts.path(),
                    mounts.system(),
                    &shell.startup.?,
                    engine_now,
                );

                startRequest(next);

                session = next;

                try next.bindAudio(audio);
                shell.startup.?.bindLevel();
                try audio.engine.updateListener(next.audioListener());
                try audio.beginLevel(
                    next.arena.allocator(),
                    &next.level,
                    next.geometry_archive,
                    c.SDL_GetTicks(),
                );

                try audio.beginAmbient(&next.level, &next.objects, shell.startup.?.difficulty);
                try audio_device.sync(audio);
                player_input.clearLevelKeys();

                player_input.last_sample = opened_at;
                player_input.capture_map_arrows = next.automap.capture_arrows;

                try player_input.resumeMenu();
                menu_requested = false;
                continue :main_loop;
            }
        }

        if (session) |loaded| if (menu_requested and loaded.animation_tick_count > 2) {
            menu_requested = false;
            try loaded.prepareMenu(audio);

            const game_pixels = behind_menu;

            @memcpy(game_pixels, pixels);

            const game_palette = palette;
            const result = popup: {
                // The game waits while the popup is open, so the level does
                // not grow under it.
                const popup_step = block.open(.menu);
                defer block.close(popup_step);

                break :popup try mission_menu.run(
                    popup_step.allocatorFor("popup menu"),
                    archive,
                    window,
                    pixels,
                    &palette,
                    &player_input,
                    audio,
                    audio_device,
                    &frames,
                    frame_limit,
                );
            };

            try audio_device.sync(audio);

            switch (result) {
                .resume_game => {
                    loaded.framebuffer_initialized = false;
                    try player_input.resumeMenu();
                },
                .restart => {
                    audio.stopAll();
                    try audio_device.sync(audio);

                    const opened_at = c.SDL_GetTicks();
                    const engine_now = loaded.animation_time +% (opened_at -% player_input.last_sample);

                    warnViewBox(&view);
                    // Restart closes the old level on every path.
                    session = null;
                    const next = try loaded.restart(
                        mounts.path(),
                        mounts.system(),
                        &shell.startup.?,
                        engine_now,
                    );

                    startRequest(next);

                    session = next;

                    try next.bindAudio(audio);
                    shell.startup.?.bindLevel();
                    try audio.engine.updateListener(next.audioListener());
                    try audio.beginLevel(
                        next.arena.allocator(),
                        &next.level,
                        next.geometry_archive,
                        c.SDL_GetTicks(),
                    );

                    try audio.beginAmbient(&next.level, &next.objects, shell.startup.?.difficulty);
                    try audio_device.sync(audio);
                    player_input.clearLevelKeys();

                    player_input.last_sample = opened_at;
                    player_input.capture_map_arrows = next.automap.capture_arrows;

                    try player_input.resumeMenu();
                },
                .options => {
                    switch (try runOptions(
                        init,
                        block,
                        archive,
                        window,
                        pixels,
                        &palette,
                        data_path,
                        &store,
                        &display,
                        &view,
                        audio,
                        audio_device,
                        &frames,
                        frame_limit,
                    )) {
                        .quit, .frame_limit => break :main_loop,
                        .done => {},
                    }

                    warnViewBox(&view);
                    audio.resumeMusic(c.SDL_GetTicks());

                    loaded.framebuffer_initialized = false;
                    try player_input.resumeMenu();
                },
                .save, .load => {
                    // The save menu, its slots and a save being written.
                    const saving_step = block.open(.saving);
                    var saving_open = true;
                    defer if (saving_open) block.close(saving_step);
                    const saving_memory = saving_step.allocatorFor("save menu");
                    const catalog = try saved_game.Catalog.open(saving_memory, init.io);
                    const choice = try saved_game.run(
                        saving_memory,
                        archive,
                        if (result == .save) .save else .load,
                        &catalog,
                        window,
                        pixels,
                        &palette,
                        game_pixels,
                        game_palette,
                        &player_input,
                        audio,
                        audio_device,
                        &frames,
                        frame_limit,
                    );

                    switch (choice) {
                        .quit, .frame_limit => break :main_loop,
                        .cancel => {},
                        .selection => |selected| {
                            if (result == .save) {
                                const engine_now = loaded.animation_time +% (c.SDL_GetTicks() -% player_input.last_sample);
                                const links = save_player_module.TaskLinks.of(&loaded.inventory);
                                const bytes_out = try save_game.write(
                                    saving_memory,
                                    loaded,
                                    &shell.startup.?,
                                    audio,
                                    mounts.active,
                                    engine_now,
                                    selected.description,
                                    .{
                                        .width = save_menu.thumbnail_width,
                                        .height = save_menu.thumbnail_height,
                                        .pixels = selected.thumbnail orelse return error.MissingSaveThumbnail,
                                    },
                                );

                                catalog.write(init.io, selected.slot, bytes_out) catch |err| {
                                    links.restore(&loaded.inventory);
                                    return err;
                                };
                            } else {
                                persistent_state = loaded.persistentState();

                                var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
                                const path = try catalog.savePath(&path_buffer, selected.slot);

                                // The menu closes before the old level does.
                                saving_open = false;

                                block.close(saving_step);

                                warnViewBox(&view);

                                const restored = try restoreGame(
                                    block,
                                    scratch,
                                    init.io,
                                    path,
                                    &shell,
                                    &mounts,
                                    &session,
                                    audio,
                                    audio_device,
                                    persistent_state,
                                );

                                engine_clock_offset = restored.host_time -% restored.engine_time;
                                player_input.last_sample = restored.host_time;

                                player_input.clearLevelKeys();
                                player_input.capture_map_arrows = session.?.automap.capture_arrows;
                            }
                        },
                    }

                    session.?.framebuffer_initialized = false;
                    try player_input.resumeMenu();
                },
                .end_game => {
                    try loaded.closeSounds();
                    try audio_device.sync(audio);

                    persistent_state = loaded.persistentState();
                    engine_clock_offset = player_input.last_sample -% loaded.animation_time;

                    loaded.deinit();
                    session = null;
                    const mouse = mission_menu.mouseState();
                    try shell.endGame(
                        archive,
                        c.SDL_GetTicks(),
                        .{ .x = mouse.x, .y = mouse.y, .buttons = mouse.buttons },
                    );

                    palette = try shell.screen.?.render(pixels, c.SDL_GetTicks());
                    try window.present(&palette);
                    continue :main_loop;
                },
                .quit, .frame_limit => break :main_loop,
            }
        };

        if (session) |loaded| {
            const network_game = loaded.game_type.isNetwork();
            const frame_start = platform.nanoseconds();
            const sampled = (try player_input.sample(c.SDL_GetTicks())) orelse
                if (network_game) player_input.sampleIdle(c.SDL_GetTicks()) else null;

            if (sampled) |sample| {
                loaded.automap_input = sample.map_input;
                var movie_host = trigger_movie.Host{
                    .scratch = scratch,
                    .files = &game_files,
                    .initial_data_path = data_path,
                    .disc = mounts.active,
                    .window = window,
                    .pixels = pixels,
                    .palette = &palette,
                    .input = &player_input,
                    .audio = audio,
                    .device = audio_device,
                    .frames = &frames,
                    .limit = frame_limit,
                };

                loaded.movie_host = .{ .context = &movie_host, .play = trigger_movie.Host.play };
                defer loaded.movie_host = null;

                loaded.advanceWithAudio(
                    &sample.packet,
                    sample.elapsed_ms,
                    audio,
                ) catch |err| switch (err) {
                    error.QuitFromMovie, error.MovieFrameLimit => break :main_loop,
                    else => return err,
                };

                for (loaded.pickup_effects.items) |effect| switch (effect) {
                    .sound => |request| {
                        if (!request.delivered) _ = try audio.play(
                            request,
                            loaded.audioWorld(),
                            c.SDL_GetTicks(),
                        );
                    },
                    else => {},
                };

                try audio.engine.updateListener(loaded.audioListener());
            }

            const stepped = platform.nanoseconds();
            palette = try loaded.render(pixels, c.SDL_GetTicks());
            const drawn = platform.nanoseconds();
            player_input.capture_map_arrows = loaded.automap.capture_arrows;

            try monitor.draw(pixels, menu.width, menu.height, loaded.messages.font, memoryNow(block, memory, resources));

            if (loaded.hud.sound_request) |effect| {
                _ = try audio.play(effect.sound, loaded.audioWorld(), c.SDL_GetTicks());
            }

            try audio.advanceMusic(c.SDL_GetTicks());
            try audio.advanceAmbient(
                c.SDL_GetTicks(),
                loaded.level.sectors[loaded.player.sector].layer,
            );

            try audio_device.sync(audio);
            const showing = platform.nanoseconds();
            try window.present(&palette);
            const shown = platform.nanoseconds();
            monitor.restore(pixels, menu.width);
            monitor.frame(shown, stepped - frame_start, drawn - stepped, shown - showing);

            frames += 1;

            if (frame_limit) |limit| if (frames >= limit) break;

            platform.waitForNextFrame();
            continue;
        }

        var mouse_x: c_int = 0;
        var mouse_y: c_int = 0;
        const buttons = platform.mouseButtons(c.SDL_GetMouseState(&mouse_x, &mouse_y));

        shell.screen.?.mouseState(mouse_x, mouse_y, buttons, c.SDL_GetTicks());

        if (shell.screen.?.takeSelectionSound()) {
            _ = try audio.play(
                .{ .basename = "RIFLOUT.WAV", .priority = 64, .volume = 127, .flags = .default },
                null,
                c.SDL_GetTicks(),
            );
        }

        try audio_device.sync(audio);
        palette = try shell.screen.?.render(pixels, c.SDL_GetTicks());

        try window.present(&palette);
        shell.screen.?.presented(c.SDL_GetTicks());

        if (shell.screen.?.takeResult(c.SDL_GetTicks(), buttons)) |result| {
            shell.accept(
                archive,
                result,
                c.SDL_GetTicks(),
                .{ .x = mouse_x, .y = mouse_y, .buttons = buttons },
            ) catch |err| switch (err) {
                error.MenuActionNotImplemented => std.log.info(
                    "Requested menu branch is not implemented",
                    .{},
                ),
                else => return err,
            };

            if (shell.load_requested) {
                shell.load_requested = false;

                // The load menu and its slots.
                const saving_step = block.open(.saving);
                var saving_open = true;
                defer if (saving_open) block.close(saving_step);
                const saving_memory = saving_step.allocatorFor("load menu");
                const catalog = try saved_game.Catalog.open(saving_memory, init.io);
                const background = behind_menu;

                @memcpy(background, pixels);
                const choice = try saved_game.run(
                    saving_memory,
                    archive,
                    .load,
                    &catalog,
                    window,
                    pixels,
                    &palette,
                    background,
                    palette,
                    &player_input,
                    audio,
                    audio_device,
                    &frames,
                    frame_limit,
                );

                switch (choice) {
                    .quit, .frame_limit => break :main_loop,
                    .cancel => {
                        saving_open = false;
                        block.close(saving_step);

                        const mouse = mission_menu.mouseState();
                        try shell.returnFromLoad(
                            archive,
                            c.SDL_GetTicks(),
                            .{ .x = mouse.x, .y = mouse.y, .buttons = mouse.buttons },
                        );
                    },
                    .selection => |selected| {
                        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
                        const path = try catalog.savePath(&path_buffer, selected.slot);

                        saving_open = false;

                        block.close(saving_step);

                        warnViewBox(&view);

                        const restored = try restoreGame(
                            block,
                            scratch,
                            init.io,
                            path,
                            &shell,
                            &mounts,
                            &session,
                            audio,
                            audio_device,
                            persistent_state,
                        );

                        engine_clock_offset = restored.host_time -% restored.engine_time;
                        player_input.last_sample = restored.host_time;

                        player_input.clearLevelKeys();
                        player_input.capture_map_arrows = session.?.automap.capture_arrows;
                        try player_input.resumeMenu();
                    },
                }

                continue :main_loop;
            }

            if (shell.options_requested) {
                switch (try runOptions(
                    init,
                    block,
                    archive,
                    window,
                    pixels,
                    &palette,
                    data_path,
                    &store,
                    &display,
                    &view,
                    audio,
                    audio_device,
                    &frames,
                    frame_limit,
                )) {
                    .quit, .frame_limit => break :main_loop,
                    .done => {},
                }

                const mouse = mission_menu.mouseState();
                try shell.returnFromOptions(
                    archive,
                    c.SDL_GetTicks(),
                    .{ .x = mouse.x, .y = mouse.y, .buttons = mouse.buttons },
                );

                continue :main_loop;
            }

            if (shell.multiplayer_requested) {
                // Each network menu takes a menu step and gives it back
                // before the game it chose opens.
                const choice = network: {
                    const network_step = block.open(.menu);
                    defer block.close(network_step);

                    break :network try network_menu_platform.run(
                        network_step.allocatorFor("network menu"),
                        init.io,
                        archive,
                        window,
                        pixels,
                        &palette,
                        &store,
                        audio,
                        audio_device,
                        &frames,
                        frame_limit,
                    );
                };

                switch (choice) {
                    .quit, .frame_limit => break :main_loop,
                    .choice => |selected| switch (selected) {
                        .cancel => {},
                        .host => if (!network_play) warnNoNetworkPlay() else switch (host: {
                            const network_step = block.open(.menu);
                            defer block.close(network_step);

                            break :host try network_menu_platform.runHost(
                                network_step.allocatorFor("host menu"),
                                init.io,
                                archive,
                                data_path,
                                window,
                                pixels,
                                &palette,
                                &store,
                                audio,
                                audio_device,
                                &frames,
                                frame_limit,
                            );
                        }) {
                            .quit, .frame_limit => break :main_loop,
                            .cancel => {},
                            .selected => |selection| {
                                shell.startup = try campaign.Startup.initHost(
                                    shell.openGame(),
                                    try network_menu_platform.hostChoice(&selection),
                                );

                                const startup = &shell.startup.?;
                                try network_menu_platform.bindPlayer(startup, &store, archive);
                                startup.router.now = c.SDL_GetTicks() -% engine_clock_offset;

                                if (try hostSession(startup, &network_opener)) {
                                    try startup.beginHost(
                                        shell.gameMemory(),
                                        data_path,
                                        archive,
                                    );

                                    const level_entry = startup.currentEvent() orelse return error.CampaignHasNoLevel;

                                    try mounts.selectDisc(level_entry.disc);
                                    try audio.remount(mounts.path(), mounts.system());

                                    const opened_at = c.SDL_GetTicks();
                                    warnViewBox(&view);

                                    persistent_state.base_palette = palette;
                                    session = try Session.openWithState(
                                        block,
                                        scratch,
                                        mounts.path(),
                                        mounts.system(),
                                        startup,
                                        opened_at -% engine_clock_offset,
                                        persistent_state,
                                    );

                                    try session.?.bindAudio(audio);
                                    try audio.engine.updateListener(session.?.audioListener());
                                    try audio.beginLevel(
                                        session.?.arena.allocator(),
                                        &session.?.level,
                                        session.?.geometry_archive,
                                        c.SDL_GetTicks(),
                                    );

                                    try audio.beginAmbient(
                                        &session.?.level,
                                        &session.?.objects,
                                        startup.difficulty,
                                    );

                                    try audio_device.sync(audio);
                                    startup.networkLevelLoaded();

                                    player_input.last_sample = opened_at;

                                    switch (try network_lobby_platform.run(
                                        archive,
                                        window,
                                        pixels,
                                        &palette,
                                        audio,
                                        audio_device,
                                        &frames,
                                        frame_limit,
                                        &player_input,
                                        session.?,
                                        startup,
                                    )) {
                                        .quit, .frame_limit => break :main_loop,
                                        .playing => {},
                                    }

                                    palette = try session.?.render(pixels, c.SDL_GetTicks());

                                    try window.present(&palette);
                                    reportNetworkStartup(startup, session.?);

                                    player_input.capture_map_arrows = session.?.automap.capture_arrows;
                                    try player_input.resumeMenu();
                                    continue :main_loop;
                                }

                                shell.closeGame();
                            },
                        },
                        .join => if (!network_play) warnNoNetworkPlay() else switch (join: {
                            const network_step = block.open(.menu);
                            defer block.close(network_step);

                            break :join try network_menu_platform.runJoin(
                                network_step.allocatorFor("join menu"),
                                init.io,
                                archive,
                                window,
                                pixels,
                                &palette,
                                &store,
                                audio,
                                audio_device,
                                &frames,
                                frame_limit,
                            );
                        }) {
                            .quit, .frame_limit => break :main_loop,
                            .cancel => {},
                            .selected => |selection| {
                                join_selection = selection;
                                const host_length = std.mem.indexOfScalar(
                                    u8,
                                    &join_selection.host,
                                    0,
                                ) orelse return error.InvalidJoinHost;

                                network_opener.host = join_selection.host[0..host_length :0];
                                shell.startup = try campaign.Startup.initJoin(shell.openGame(), .{
                                    .session_name = std.mem.sliceTo(&join_selection.name, 0),
                                    .password = std.mem.sliceTo(&join_selection.password, 0),
                                });

                                const startup = &shell.startup.?;

                                try network_menu_platform.bindPlayer(startup, &store, archive);
                                warnViewBox(&view);

                                switch (try network_join.run(
                                    shell.gameMemory(),
                                    block,
                                    scratch,
                                    archive,
                                    data_path,
                                    &mounts,
                                    window,
                                    pixels,
                                    &palette,
                                    audio,
                                    audio_device,
                                    &frames,
                                    frame_limit,
                                    startup,
                                    &network_opener,
                                    std.mem.sliceTo(&join_selection.name, 0),
                                    engine_clock_offset,
                                    persistent_state,
                                )) {
                                    .quit, .frame_limit => break :main_loop,
                                    .menu => {
                                        shell.closeGame();
                                    },
                                    .level => |loaded| {
                                        session = loaded;
                                        const opened_at = c.SDL_GetTicks();

                                        try session.?.bindAudio(audio);
                                        try audio.engine.updateListener(session.?.audioListener());
                                        try audio.beginLevel(
                                            session.?.arena.allocator(),
                                            &session.?.level,
                                            session.?.geometry_archive,
                                            opened_at,
                                        );

                                        try audio.beginAmbient(
                                            &session.?.level,
                                            &session.?.objects,
                                            startup.difficulty,
                                        );

                                        try audio_device.sync(audio);
                                        startup.networkLevelLoaded();

                                        player_input.last_sample = opened_at;

                                        switch (try network_lobby_platform.run(
                                            archive,
                                            window,
                                            pixels,
                                            &palette,
                                            audio,
                                            audio_device,
                                            &frames,
                                            frame_limit,
                                            &player_input,
                                            session.?,
                                            startup,
                                        )) {
                                            .quit, .frame_limit => break :main_loop,
                                            .playing => {},
                                        }

                                        palette = try session.?.render(pixels, c.SDL_GetTicks());

                                        try window.present(&palette);
                                        reportNetworkStartup(startup, session.?);

                                        player_input.capture_map_arrows = session.?.automap.capture_arrows;
                                        try player_input.resumeMenu();
                                        continue :main_loop;
                                    },
                                }
                            },
                        },
                    },
                }

                const mouse = mission_menu.mouseState();
                try shell.returnFromMultiplayer(
                    archive,
                    c.SDL_GetTicks(),
                    .{ .x = mouse.x, .y = mouse.y, .buttons = mouse.buttons },
                );

                continue :main_loop;
            }

            if (shell.startup) |*startup| {
                if (build_options.mission) |name| try mission.select(startup, name);

                const story_result = try playCampaignMovies(
                    scratch,
                    &game_files,
                    data_path,
                    &mounts,
                    startup,
                    window,
                    pixels,
                    &palette,
                    audio,
                    audio_device,
                    &frames,
                    frame_limit,
                );

                if (story_result == .quit or story_result == .frame_limit) break;

                const level_entry = startup.currentEvent() orelse return error.CampaignHasNoLevel;

                try mounts.selectDisc(level_entry.disc);
                try audio.remount(mounts.path(), mounts.system());

                const opened_at = c.SDL_GetTicks();
                warnViewBox(&view);

                persistent_state.base_palette = palette;
                session = try Session.openWithState(
                    block,
                    scratch,
                    mounts.path(),
                    mounts.system(),
                    startup,
                    opened_at -% engine_clock_offset,
                    persistent_state,
                );

                startRequest(session.?);
                try session.?.bindAudio(audio);
                try audio.engine.updateListener(session.?.audioListener());
                try audio.beginLevel(
                    session.?.arena.allocator(),
                    &session.?.level,
                    session.?.geometry_archive,
                    c.SDL_GetTicks(),
                );

                try audio.beginAmbient(&session.?.level, &session.?.objects, startup.difficulty);
                try audio_device.sync(audio);

                {
                    palette = try session.?.render(pixels, c.SDL_GetTicks());
                    try window.present(&palette);
                }

                reportStartup(startup, session.?);
                player_input.clearLevelKeys();

                player_input.last_sample = opened_at;
                player_input.capture_map_arrows = session.?.automap.capture_arrows;

                try player_input.resumeMenu();
            }
        }

        frames += 1;

        if (frame_limit) |limit| if (frames >= limit) break;

        platform.waitForNextFrame();
    }

    if (snapshot) |path| try writeSnapshot(init, scratch, path, pixels, &palette);
}

fn warnViewBox(view: *view_box.State) void {
    if (view.index == view_box.default) return;

    std.log.warn(
        "view box {d} (OPTIONS' SCREEN SIZE) is not implemented; the level keeps view box 14",
        .{view.index},
    );
}

fn runOptions(
    init: std.process.Init,
    block: *Block,
    archive: Archive,
    window: platform.Window,
    pixels: []u8,
    palette: *[256]u32,
    data_path: []const u8,
    store: *settings.Store,
    display: *display_palette.Display,
    view: *view_box.State,
    audio: *audio_runtime.Runtime,
    device: *audio_platform.Device,
    frames: *usize,
    frame_limit: ?usize,
) !options_platform.Result {
    const options_step = block.open(.options);
    defer block.close(options_step);
    const memory = options_step.allocatorFor("options");
    const names = drivers.names(
        memory,
        &archive.store.files,
        std.fs.path.dirname(data_path) orelse ".",
        "LEC INPUT DRIVER",
    ) catch |err| blk: {
        std.log.warn(
            "OPTIONS: cannot list the input drivers ({s}); the controls buttons are disabled",
            .{@errorName(err)},
        );

        break :blk &.{};
    };

    return options_platform.run(
        memory,
        init.io,
        archive,
        window,
        pixels,
        palette,
        .{ .settings = store, .display = display, .view_box = view, .drivers = names },
        audio,
        device,
        frames,
        frame_limit,
    );
}

fn playCampaignMovies(
    scratch: *Scratch,
    files: *const GameFiles,
    initial_data_path: []const u8,
    mounts: *mission.Mounts,
    startup: *campaign.Startup,
    window: platform.Window,
    pixels: []u8,
    palette: *[256]u32,
    audio: *audio_runtime.Runtime,
    device: *audio_platform.Device,
    frames: *usize,
    limit: ?usize,
) !movie_platform.Result {
    audio.stopAll();
    try device.sync(audio);

    while (startup.currentEvent()) |entry| {
        if (entry.kind != .movie) break;

        if (startup.recipe.paths.len != 0) return error.MovieSearchPathsNotImplemented;

        try mounts.selectDisc(entry.disc);
        try audio.remount(mounts.path(), mounts.system());

        // The path and the pieces it is built from.
        var path_buffer: [4 * std.fs.max_path_bytes]u8 = undefined;
        var path_memory = std.heap.FixedBufferAllocator.init(&path_buffer);
        const path = mission.moviePath(
            path_memory.allocator(),
            initial_data_path,
            .{ .kind = entry.kind, .disc = mounts.active, .name = entry.name },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.NameTooLong,
            else => return err,
        };

        const result = try movie_platform.play(
            scratch,
            files,
            path,
            window,
            pixels,
            palette,
            frames,
            limit,
            device,
        );

        if (result == .quit or result == .frame_limit) return result;

        try startup.finishMovie(result == .cancelled);
    }

    return .completed;
}

fn warnNoNetworkPlay() void {
    std.log.warn("network play is not in the browser version; staying in the menu", .{});
}

fn hostSession(startup: *campaign.Startup, opener: *enet_driver.Opener) !bool {
    return startup.connectHost(opener.provider()) catch |err| switch (err) {
        error.CannotOpen, error.UnknownHost, error.NoAnswer, error.Refused => {
            std.log.err("network: cannot open the game ({s})", .{@errorName(err)});
            return false;
        },
        else => return err,
    };
}

fn reportNetworkStartup(startup: *const campaign.Startup, session: *const Session) void {
    std.debug.print(
        "Network level loaded: {s}\n  game type {d}, mode {d}, own client {d}, clients {d}\n  level: {s}, sector {d}\n",
        .{
            startup.request.path(),
            startup.engine.game_type,
            startup.mode,
            startup.router.own_client,
            startup.router.clientCount(),
            session.level_name,
            session.player.sector,
        },
    );
}

fn reportStartup(startup: *const campaign.Startup, session: *const Session) void {
    std.debug.print("Campaign level loaded: {s}\n" ++
        "  recipe: {s}\n  difficulty: {s} (0x{x})\n" ++
        "  player definition: {s} ({c})\n" ++
        "  movies: {d} completed, {d} cancelled, {d} diagnostic skips\n  level: {s}, disc {d}\n" ++
        "  software view: sector {d}, eye ({d}, {d}, {d})\n", .{
        startup.recipe.name,
        startup.request.path(),
        @tagName(startup.difficulty),
        @backingInt(startup.difficulty),
        startup.player_definition,
        startup.character_code,
        startup.completed_movies,
        startup.cancelled_movies,
        startup.skipped_movies,
        session.level_name,
        startup.selected_level.?.disc,
        session.spawn.sector,
        session.view.x,
        session.view.y,
        session.view.z,
    });
}

fn writeSnapshot(
    init: std.process.Init,
    scratch: *Scratch,
    path: []const u8,
    pixels: []const u8,
    palette: *const [256]u32,
) !void {
    const header = "P6\n640 480\n255\n";
    const work = scratch.borrow();
    defer work.end();
    const output = try work.memory().alloc(u8, header.len + pixels.len * 3);

    @memcpy(output[0..header.len], header);

    for (pixels, 0..) |index, i| {
        const color = palette[index];
        output[header.len + i * 3] = @truncate(color);
        output[header.len + i * 3 + 1] = @truncate(color >> 8);
        output[header.len + i * 3 + 2] = @truncate(color >> 16);
    }

    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = output });
    std.debug.print("Saved {s}\n", .{path});
}

fn startRequest(session: *Session) void {
    session.seedStartRequest(c.SDL_GetTicks());
}

/// Loads the save at `path` in place of the open game. The file is read
/// twice into the scratch step: first to check it, while a bad save still
/// leaves the old game running, then again once the old game has closed and
/// the new one is open, to fill in the level.
fn restoreGame(
    block: *Block,
    scratch: *Scratch,
    io: std.Io,
    path: []const u8,
    shell: *Shell,
    mounts: *mission.Mounts,
    session: *?*Session,
    audio: *audio_runtime.Runtime,
    device: *audio_platform.Device,
    persistent: Session.PersistentState,
) !RestoredClock {
    const checked = try checkSave(scratch, io, path, mounts);

    if (session.*) |old| try old.closeSounds() else audio.endLevel();

    try device.sync(audio);

    if (session.*) |old| old.deinit();

    session.* = null;

    // The old game closes before the restored one opens in its place.
    shell.closeGame();
    shell.startup = try campaign.Startup.restore(
        shell.openGame(),
        mounts.system(),
        checked.difficulty,
        checked.filename(),
        checked.ordinal,
    );

    const startup = &shell.startup.?;
    try audio.remount(mounts.path(), mounts.system());

    const next = try Session.openForRestore(
        block,
        scratch,
        mounts.path(),
        mounts.system(),
        startup,
        checked.clock,
        persistent,
    );

    errdefer next.deinit();

    try next.bindAudio(audio);

    {
        const memory = scratch.take();
        defer scratch.give();

        const bytes = try saved_game.readSave(memory, io, path);
        if (std.hash.Wyhash.hash(0, bytes) != checked.hash) return error.SaveChangedWhileLoading;

        var reader: save_stream.Reader = .{ .bytes = bytes };
        const header = try save_header.Header.read(memory, &reader);

        try save_game.readBody(next, startup, audio, &reader, header);
    }

    try audio.engine.updateListener(next.audioListener());

    const host_time = c.SDL_GetTicks();
    try audio.beginLevel(next.arena.allocator(), &next.level, next.geometry_archive, host_time);

    if (next.saved_music) |music| try audio.restoreMusic(music.name, music.cue, host_time);

    try audio.beginEmptyAmbient();
    try device.sync(audio);

    session.* = next;

    return .{ .host_time = host_time, .engine_time = checked.clock };
}

/// What the first read of a save keeps for opening its game.
const CheckedSave = struct {
    difficulty: campaign.Difficulty,
    filename_bytes: [24]u8,
    filename_len: u8,
    ordinal: u32,
    clock: u32,
    /// The whole file's, to tell the second read it is the same save.
    hash: u64,

    fn filename(self: *const CheckedSave) []const u8 {
        return self.filename_bytes[0..self.filename_len];
    }
};

/// Reads the save at `path` and checks that it fits its campaign, and
/// mounts the disc it was made on.
fn checkSave(
    scratch: *Scratch,
    io: std.Io,
    path: []const u8,
    mounts: *mission.Mounts,
) !CheckedSave {
    const memory = scratch.take();
    defer scratch.give();

    const bytes = try saved_game.readSave(memory, io, path);
    var reader: save_stream.Reader = .{ .bytes = bytes };
    const header = try save_header.Header.read(memory, &reader);
    const difficulty = try save_game.validate(header);
    const recipe = header.recipe.?;

    try mounts.selectDisc(@intCast(header.mounted_disc));

    // A save that does not fit its campaign leaves the old game running.
    const selected = try campaign.Startup.restoredLevel(
        memory,
        mounts.system(),
        recipe.filename,
        recipe.ordinal,
    );

    if (!std.ascii.eqlIgnoreCase(
        selected.name,
        header.level_name,
    ) or (selected.disc != 0 and selected.disc != header.mounted_disc)) return error.SaveCampaignLevelMismatch;

    var checked: CheckedSave = .{
        .difficulty = difficulty,
        .filename_bytes = @splat(0),
        .filename_len = 0,
        .ordinal = recipe.ordinal,
        .clock = header.clock,
        .hash = std.hash.Wyhash.hash(0, bytes),
    };

    if (recipe.filename.len > checked.filename_bytes.len) return error.CampaignFilenameTooLong;

    @memcpy(checked.filename_bytes[0..recipe.filename.len], recipe.filename);
    checked.filename_len = @intCast(recipe.filename.len);

    return checked;
}
