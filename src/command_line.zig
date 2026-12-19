//! What the command line asks for. Every argument is read and every
//! combination checked here, before a window opens or a level is drawn, so a
//! wrong command line never leaves a half-done run behind.

const std = @import("std");

const campaign = @import("campaign.zig");
const title = @import("game/title.zig");
const patches = @import("platform/patches.zig");
const menu = @import("ui/menu.zig");

/// The most frames `--time-frames` draws: their times are kept in a fixed
/// table to find the median.
pub const max_timed_frames = 1024;

/// Strings point into the arguments, which outlive the run.
pub const Options = struct {
    data_path: []const u8 = title.current.default_data_path,
    snapshot: ?[]const u8 = null,
    headless: bool = false,
    frame_limit: ?usize = null,
    initial_menu: menu.Kind = .main,
    diagnostic_start: ?campaign.Difficulty = null,
    movie_path: ?[]const u8 = null,
    patch: patches.Level = .latest,
    explicit_patch: bool = false,
    installer_requested: bool = false,
    monitor_requested: bool = false,
    time_frames: ?usize = null,
    help: bool = false,
};

/// Reads the arguments after the program name. `args` gives them one at a
/// time through `next`.
pub fn parse(args: anytype) !Options {
    var options: Options = .{};

    while (args.next()) |arg| {
        if (try readArgument(&options, args, arg)) continue;

        if (std.mem.eql(u8, arg, "--help")) {
            options.help = true;
            return options;
        }

        std.log.err("unknown argument: {s}", .{arg});
        return error.UnknownArgument;
    }

    try check(options);

    return options;
}

/// Reads one known argument and its value into `options`. False when `arg`
/// is not one of them.
fn readArgument(options: *Options, args: anytype, arg: []const u8) !bool {
    if (eql(arg, "--data")) {
        options.data_path = args.next() orelse return error.MissingDataPath;
    } else if (eql(arg, "--snapshot")) {
        options.snapshot = args.next() orelse return error.MissingSnapshotPath;
    } else if (eql(arg, "--headless")) {
        options.headless = true;
    } else if (eql(arg, "--menu")) {
        options.initial_menu = std.meta.stringToEnum(
            menu.Kind,
            args.next() orelse return error.MissingMenu,
        ) orelse return error.InvalidMenu;
    } else if (eql(arg, "--start")) {
        options.diagnostic_start = std.meta.stringToEnum(
            campaign.Difficulty,
            args.next() orelse return error.MissingDifficulty,
        ) orelse return error.InvalidDifficulty;
    } else if (eql(arg, "--frames")) {
        options.frame_limit = try frameCount(args.next(), std.math.maxInt(usize));
    } else if (eql(arg, "--movie")) {
        options.movie_path = args.next() orelse return error.MissingMoviePath;
    } else if (eql(arg, "--patch")) {
        options.patch = try patches.Level.parse(args.next() orelse return error.MissingPatch);
        options.explicit_patch = true;
    } else if (eql(arg, "--installer")) {
        options.installer_requested = true;
    } else if (eql(arg, "--monitor")) {
        options.monitor_requested = true;
    } else if (eql(arg, "--time-frames")) {
        options.time_frames = try frameCount(args.next(), max_timed_frames);
    } else return false;

    return true;
}

/// A frame count from 1 to `max`.
fn frameCount(raw: ?[]const u8, max: usize) !usize {
    const count = try std.fmt.parseInt(usize, raw orelse return error.MissingFrameCount, 10);

    if (count == 0 or count > max) return error.InvalidFrameCount;

    return count;
}

/// Refuses arguments that cannot go together.
fn check(options: Options) !void {
    const main_menu = options.initial_menu == .main;

    if (options.diagnostic_start != null and (!options.headless or !main_menu))
        return error.StartRequiresHeadlessMain;

    if (options.movie_path != null and (options.diagnostic_start != null or !main_menu))
        return error.IncompatibleMovieArguments;

    // Timing draws a level, and only a headless start opens one before the
    // timing runs.
    if (options.time_frames != null) {
        if (options.movie_path != null) return error.IncompatibleMovieArguments;
        if (options.diagnostic_start == null) return error.TimeFramesNeedsLevel;
    }
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Hands out a fixed list of arguments, as the process's iterator does.
const TestArgs = struct {
    items: []const []const u8,
    index: usize = 0,

    fn next(self: *TestArgs) ?[]const u8 {
        if (self.index == self.items.len) return null;

        defer self.index += 1;

        return self.items[self.index];
    }
};

fn parseList(items: []const []const u8) !Options {
    var args = TestArgs{ .items = items };

    return parse(&args);
}

test "time-frames takes 1 to 1024 frames of a started headless level" {
    const start = [_][]const u8{ "--headless", "--start", "good", "--time-frames" };

    for ([_][]const u8{ "1", "1024" }) |count| {
        const options = try parseList(&(start ++ .{count}));

        try std.testing.expectEqual(
            try std.fmt.parseInt(usize, count, 10),
            options.time_frames.?,
        );
    }

    for ([_][]const u8{ "0", "1025" }) |count| try std.testing.expectError(
        error.InvalidFrameCount,
        parseList(&(start ++ .{count})),
    );

    try std.testing.expectError(error.MissingFrameCount, parseList(&start));
    try std.testing.expectError(
        error.InvalidCharacter,
        parseList(&(start ++ .{"many"})),
    );
}

test "time-frames is refused without a level or with a movie" {
    try std.testing.expectError(
        error.TimeFramesNeedsLevel,
        parseList(&.{ "--headless", "--time-frames", "10" }),
    );

    try std.testing.expectError(
        error.TimeFramesNeedsLevel,
        parseList(&.{ "--time-frames", "10" }),
    );

    try std.testing.expectError(
        error.IncompatibleMovieArguments,
        parseList(&.{ "--movie", "IN_SHB.SAN", "--headless", "--time-frames", "10" }),
    );
}

test "the other arguments read as before" {
    const options = try parseList(&.{
        "--data",  "X.LAB",     "--snapshot", "out.ppm", "--headless",
        "--start", "ugly",      "--frames",   "5",       "--patch",
        "1.1",     "--monitor",
    });

    try std.testing.expectEqualStrings("X.LAB", options.data_path);
    try std.testing.expectEqualStrings("out.ppm", options.snapshot.?);
    try std.testing.expect(
        options.headless and options.monitor_requested and options.explicit_patch,
    );

    try std.testing.expectEqual(campaign.Difficulty.ugly, options.diagnostic_start.?);
    try std.testing.expectEqual(@as(?usize, 5), options.frame_limit);
    try std.testing.expectEqual(@as(?usize, null), options.time_frames);

    try std.testing.expect((try parseList(&.{"--help"})).help);
    try std.testing.expectError(error.InvalidFrameCount, parseList(&.{ "--frames", "0" }));
    try std.testing.expectError(
        error.StartRequiresHeadlessMain,
        parseList(&.{ "--start", "good" }),
    );
}
