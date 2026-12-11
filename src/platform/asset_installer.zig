//! Startup glue for the asset installer. The installing and its window live
//! in the standalone modules/asset_installer; the engine receives the demo's
//! archive path or the retail discs' images back.
//!
//! The game's SDL window is reused: the installer adds a native view to it
//! and removes that view before returning.

const builtin = @import("builtin");
const std = @import("std");

const installer = @import("asset_installer");

const title = @import("../game/title.zig");
const game_folder = @import("game_folder.zig");
const sdl = @import("sdl.zig");

const native = if (builtin.os.tag == .macos) sdl.c else struct {};

pub const Selection = union(installer.Kind) {
    /// The discs' images; their paths point into `retail.text`.
    retail: installer.Discs,
    /// The demo's system archive.
    demo: []u8,
};

pub fn bundledPath(a: std.mem.Allocator, io: std.Io) !?[]u8 {
    if (builtin.os.tag != .macos) return null;

    const executable = try std.process.executableDirPathAlloc(io, a);
    defer a.free(executable);
    const path = try title.current.bundledDataPath(a, executable);

    std.Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            a.free(path);
            return null;
        },
        else => {
            a.free(path);
            return err;
        },
    };

    return path;
}

/// Installs the game files if needed. All its work, and the returned path,
/// live in `a`.
pub fn run(init: std.process.Init, a: std.mem.Allocator, window: *sdl.Window) !?Selection {
    return switch (builtin.os.tag) {
        .macos => runMac(init, a, window),
        .emscripten => runWeb(init, a, window),
        else => error.AssetInstallerRequiresMacOS,
    };
}

const web_root = game_folder.browser_storage ++ "/assets";

fn runWeb(init: std.process.Init, a: std.mem.Allocator, window: *sdl.Window) !?Selection {
    var store = try installer.Store.init(a, init.io, web_root);
    defer store.deinit();
    const notice = switch (try store.retail()) {
        .ready => |discs| return .{ .retail = discs },
        .lost => |lost| try lostNotice(a, lost.disc, lost.reason),
        .none => "",
    };

    const kind = (try installer.web.run(
        a,
        &store,
        .{ .context = window, .pump = pump, .notice = notice },
    )) orelse return null;

    return try chosen(&store, kind);
}

/// Why the installer shows again although the discs were added before.
fn lostNotice(a: std.mem.Allocator, disc: u8, reason: anyerror) ![]u8 {
    std.log.warn("disc {d} can no longer be read from where it was added: {s}", .{ disc, @errorName(reason) });

    return std.fmt.allocPrint(
        a,
        "Disc {d} was moved or changed since it was added ({s}). Add it again.",
        .{ disc, @errorName(reason) },
    );
}

/// What the installer screen ended with.
fn chosen(store: *const installer.Store, kind: installer.Kind) !Selection {
    return switch (kind) {
        .demo => .{ .demo = try store.demoPath() },
        .retail => switch (try store.retail()) {
            .ready => |discs| .{ .retail = discs },
            .none, .lost => error.InvalidStagedDisc,
        },
    };
}

fn pump(_: *anyopaque) bool {
    var event: sdl.c.SDL_Event = undefined;

    while (sdl.c.SDL_PollEvent(&event) != 0) {
        if (event.type == sdl.c.SDL_QUIT) return false;
        if (event.type == sdl.c.SDL_DROPFILE) sdl.c.SDL_free(event.drop.file);
    }

    sdl.c.SDL_Delay(8);

    return true;
}

fn runMac(init: std.process.Init, a: std.mem.Allocator, window: *sdl.Window) !?Selection {
    const home = init.environ_map.get("HOME") orelse return error.MissingHomeDirectory;
    const root = try std.fs.path.join(
        a,
        &.{ home, "Library/Application Support/o-reverse/Outlaws/assets" },
    );

    defer a.free(root);
    var store = try installer.Store.init(a, init.io, root);
    defer store.deinit();
    const notice = switch (try store.retail()) {
        .ready => |discs| return .{ .retail = discs },
        .lost => |lost| try lostNotice(a, lost.disc, lost.reason),
        .none => "",
    };

    var info: native.SDL_SysWMinfo = undefined;

    native.SDL_GetVersion(&info.version);
    if (native.SDL_GetWindowWMInfo(
        @ptrCast(window.handle),
        &info,
    ) == 0 or info.subsystem != native.SDL_SYSWM_COCOA) return error.NativeWindowUnavailable;

    const kind = (try installer.macos.run(a, &store, .{
        .window = @ptrCast(info.info.cocoa.window.?),
        .context = window,
        .pump = pump,
        .notice = notice,
    })) orelse return null;

    return try chosen(&store, kind);
}
