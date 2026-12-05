//! The installer screen in the browser: the page shows `screen.html` over the
//! game's canvas and passes its buttons on. The page also does the browser's
//! own work, the file picker and the demo download, and puts the chosen file
//! into emscripten's file system; from there the import is the same as on
//! macOS.

const std = @import("std");

const Store = @import("../store.zig").Store;
const Kind = @import("../store.zig").Kind;

pub const Host = struct {
    context: *anyopaque,
    /// Handles the game window's events and lets the browser run; false when
    /// the page closes.
    pump: *const fn (*anyopaque) bool,
    /// Shown when the screen opens, such as why the game cannot start.
    notice: []const u8 = "",
};

/// What the page reports, one at a time.
const Event = enum(i32) {
    none = 0,
    /// "Download Outlaws Demo" or "Play Demo".
    demo = 1,
    /// A chosen or downloaded file is in the file system; its path follows.
    file = 2,
    /// The page could not get a file; its message follows.
    failed = 3,
};

const path_limit = 512;

extern fn drover_installer_show(html: [*]const u8, html_len: usize) void;
extern fn drover_installer_hide() void;
extern fn drover_installer_state(json: [*]const u8, json_len: usize) void;
/// Writes the event's text into `text` and returns its kind; the length goes
/// to `text_len`.
extern fn drover_installer_poll(text: [*]u8, capacity: usize, text_len: *usize) i32;
extern fn drover_installer_download() void;
/// Makes the installed files last past this visit.
extern fn drover_storage_flush() void;

const Screen = struct {
    a: std.mem.Allocator,
    demo: bool,

    fn state(self: *const Screen, busy: bool, message: []const u8) !void {
        const json = try std.json.Stringify.valueAlloc(
            self.a,
            .{ .busy = busy, .demo = self.demo, .message = message },
            .{},
        );

        defer self.a.free(json);

        drover_installer_state(json.ptr, json.len);
    }
};

pub fn run(a: std.mem.Allocator, store: *Store, host: Host) !?Kind {
    var screen: Screen = .{ .a = a, .demo = try store.installed(.demo) };
    const html = @embedFile("../screen.html");

    drover_installer_show(html, html.len);
    defer drover_installer_hide();

    try screen.state(false, host.notice);

    var text: [path_limit]u8 = undefined;

    // The player stays on this screen until a game is installed and chosen.
    while (host.pump(host.context)) {
        var len: usize = 0;
        const event = std.enums.fromInt(Event, drover_installer_poll(&text, text.len, &len)) orelse
            return error.UnknownInstallerEvent;

        if (len > text.len) return error.InstallerTextTooLong;

        switch (event) {
            .none => {},
            .demo => {
                if (screen.demo) return .demo;

                try screen.state(true, "Downloading the demo…");
                drover_installer_download();
            },
            .failed => try screen.state(false, text[0..len]),
            .file => if (try install(&screen, store, text[0..len])) |kind| return kind,
        }
    }

    return null;
}

/// Imports the file the page put at `path`, then removes it; the screen shows
/// how it went.
fn install(screen: *Screen, store: *Store, path: []const u8) !?Kind {
    std.debug.assert(path.len > 0);

    try screen.state(true, "Installing…");

    const result = store.importFiles(&.{path});

    std.Io.Dir.cwd().deleteFile(store.io, path) catch |err| {
        std.log.warn("installer: cannot remove {s}: {s}", .{ path, @errorName(err) });
    };

    const imported = result catch |err| {
        const message = try std.fmt.allocPrint(
            screen.a,
            "Installation failed: {s}. Your existing installation is unchanged. Choose your files or try the download again.",
            .{@errorName(err)},
        );

        defer screen.a.free(message);

        try screen.state(false, message);
        return null;
    };

    drover_storage_flush();

    if (imported == .complete) return .retail;

    if (imported == .demo) screen.demo = true;

    try screen.state(false, switch (imported) {
        .need_disc_1 => "Disc 2 added. Add disc 1 to finish.",
        .need_disc_2 => "Disc 1 added. Add disc 2 to finish.",
        .demo => "Demo installed. Choose Play Demo when you’re ready.",
        .complete => unreachable,
    });

    return null;
}
