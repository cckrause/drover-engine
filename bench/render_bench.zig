//! Render bench: draws every spot in `bench/spots.json` with the software
//! renderer, checks each frame against the golden snapshot the original
//! renderer made (`bench/golden.py`), and times it.
//!
//!     zig build bench -- [--frames N] [--warmup N] [--only NAME] [--compare FILE]
//!                         [--allow-missing-golden]
//!
//! A frame that differs from its golden snapshot by even one pixel fails the
//! run; its picture and a picture of the differing pixels go to
//! `testdata/bench/`. So does a spot with no golden snapshot, unless
//! `--allow-missing-golden` is given, and an `--only` that names no spot.
//! Each run's timings are saved to `testdata/bench/last.json` so a later run
//! can `--compare` against a copy of it; the total's change is over the spots
//! both runs have.

const std = @import("std");

const parts = @import("drover_parts");

const width = 640;
const height = 480;
const golden_directory = "testdata/golden/render";
const output_directory = "testdata/bench";

const Spot = struct {
    name: []const u8,
    level: []const u8,
    disc: u8,
    x: f32,
    y: f32,
    z: f32,
    yaw: i16,
    pitch: i16,
    sector: usize,
};

/// One entry of the golden manifest; golden.py writes more fields, which
/// the bench does not need.
const Golden = struct {
    sha256: []const u8,
    starting_state: bool = true,
};

/// One spot's timing from an earlier run's `last.json`.
const Previous = struct {
    name: []const u8,
    median_ns: u64,
};

const Pixels = enum { same, different, no_golden, failed };

const Result = struct {
    name: []const u8,
    median_ns: u64,
    slowest_ns: u64,
    sector_visits: usize,
    pixels: Pixels,
    different_pixels: usize = 0,
    /// Why the level would not load or the frame would not draw.
    failure: ?[]const u8 = null,
};

/// Strings are copies in the arena, so they outlive the argument iterator.
const Options = struct {
    frames: usize = 50,
    warmup: usize = 3,
    only: ?[]const u8 = null,
    compare: ?[]const u8 = null,
    allow_missing_golden: bool = false,
};

var block_storage: [64 * 1024 * 1024]u8 align(std.heap.page_size_min) = undefined;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var arena_state = std.heap.ArenaAllocator.init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const options = try readOptions(arena, init.minimal.args);

    const spots = try readSpots(arena, io);

    checkOnly(spots, options.only) catch |err| {
        std.debug.print("No spot named {s} in bench/spots.json.\n", .{options.only.?});
        return err;
    };

    // Read before any drawing, so a bad baseline fails at once.
    const previous = if (options.compare) |path| try readPrevious(arena, io, path) else &.{};
    const manifest = readManifest(arena, io) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print(
                "No golden snapshots in {s}; run bench/golden.py first.\n",
                .{golden_directory},
            );

            return error.MissingGoldenSnapshots;
        },
        else => return err,
    };

    var block: parts.Block = undefined;

    block.init(&block_storage, .{ .budget = block_storage.len, .setting = .fixed });

    var scratch = parts.Scratch.init(&block);
    var discs: [2]?*parts.ResourceStore = .{ null, null };
    defer for (discs) |store| if (store) |s| s.destroy(std.heap.page_allocator);

    const angles = try arena.create(parts.camera.Angles);

    angles.* = parts.camera.Angles.init();

    const workspace = try parts.world.Workspace.create(init.gpa);
    defer workspace.destroy(init.gpa);
    const pixels = try arena.alloc(u8, width * height);
    const samples = try arena.alloc(u64, options.frames);

    var results: std.ArrayList(Result) = .empty;
    var loaded: ?Loaded = null;
    defer if (loaded) |*level| level.deinit(init.gpa);

    try std.Io.Dir.cwd().createDirPath(io, output_directory);

    for (spots) |spot| {
        if (options.only) |only| if (!std.mem.eql(u8, only, spot.name)) continue;

        const golden = manifest.get(spot.name);
        const starting_state = if (golden) |g| g.starting_state else true;

        if (loaded == null or !loaded.?.matches(spot, starting_state)) {
            if (loaded) |*level| level.deinit(init.gpa);

            loaded = null;
            if (spot.disc != 1 and spot.disc != 2) return error.InvalidDisc;

            const store = discs[spot.disc - 1] orelse try openDisc(io, &scratch, spot.disc);

            discs[spot.disc - 1] = store;
            loaded = Loaded.open(init.gpa, store, angles, spot, starting_state) catch |err| {
                try results.append(arena, failedResult(spot, "level would not load", err));
                continue;
            };
        }

        const level = &loaded.?;
        level.view.setPose(angles, spot.x, spot.y, spot.z, spot.yaw, spot.pitch);

        // The first frame is the one checked: it starts from the level as
        // loaded, like the original's frame. The last is checked too, so a
        // frame that leaves state behind for the next one shows up.
        const visits = level.draw(workspace, angles, pixels, spot.sector) catch |err| {
            try results.append(arena, failedResult(spot, "frame would not draw", err));
            continue;
        };

        var result = Result{
            .name = spot.name,
            .median_ns = 0,
            .slowest_ns = 0,
            .sector_visits = visits,
            .pixels = .no_golden,
        };

        if (golden) |g| result.pixels = if (try check(
            arena,
            io,
            spot.name,
            pixels,
            g,
            level.palette,
            &result.different_pixels,
        )) .same else .different;

        for (0..options.warmup) |_| _ = try level.draw(workspace, angles, pixels, spot.sector);

        for (samples) |*sample| {
            const begin = std.Io.Timestamp.now(io, .awake);
            _ = try level.draw(workspace, angles, pixels, spot.sector);
            const end = std.Io.Timestamp.now(io, .awake);
            sample.* = @intCast(begin.durationTo(end).nanoseconds);
        }

        if (golden) |g| if (result.pixels == .same and !(try check(
            arena,
            io,
            spot.name,
            pixels,
            g,
            level.palette,
            &result.different_pixels,
        ))) {
            result.pixels = .different;
        };

        std.mem.sort(u64, samples, {}, std.sort.asc(u64));

        result.median_ns = samples[samples.len / 2];
        result.slowest_ns = samples[samples.len - 1];

        try results.append(arena, result);
    }

    const failed = report(results.items, previous, options.allow_missing_golden);

    try saveResults(arena, io, results.items);
    if (failed) return error.FramesDifferFromGolden;
}

/// An `--only` that names no spot would check nothing and pass.
fn checkOnly(spots: []const Spot, only: ?[]const u8) !void {
    const name = only orelse return;

    for (spots) |spot| if (std.mem.eql(u8, spot.name, name)) return;

    return error.UnknownSpot;
}

fn failedResult(spot: Spot, what: []const u8, err: anyerror) Result {
    std.debug.print("{s}: {s}: {s}\n", .{ spot.name, what, @errorName(err) });

    return .{
        .name = spot.name,
        .median_ns = 0,
        .slowest_ns = 0,
        .sector_visits = 0,
        .pixels = .failed,
        .failure = @errorName(err),
    };
}

const Loaded = struct {
    name: []const u8,
    disc: u8,
    starting_state: bool,
    level: parts.level.Level,
    scene: parts.scene.Scene,
    inf: ?parts.initial_state.InfStartup,
    textures: []parts.texture.Texture,
    color_map: []u8,
    depth_map: [128]u8,
    palette: [256]u32,
    view: parts.camera.View,

    fn matches(self: *const Loaded, spot: Spot, starting_state: bool) bool {
        return std.ascii.eqlIgnoreCase(self.name, spot.level) and self.disc == spot.disc and self.starting_state == starting_state;
    }

    // Loads the level the way the session does: binary level file, the INF
    // starting positions when the golden snapshot has them, run against the
    // scene that is drawn so a lift's first tilt stays, the first color map,
    // and DEFAULT.PCX for a missing texture.
    fn open(
        allocator: std.mem.Allocator,
        store: *parts.ResourceStore,
        angles: *const parts.camera.Angles,
        spot: Spot,
        starting_state: bool,
    ) !Loaded {
        const geometry = store.archive(.geometry);
        const textures_archive = store.archive(.textures);
        const system = store.archive(.system_1);
        var name_buffer: [64]u8 = undefined;

        // The binary level file when the disc has one, else the text one.
        const level_bytes = geometry.keep(
            try std.fmt.bufPrint(&name_buffer, "{s}.lvb", .{spot.level}),
            0,
            .run,
        ) catch |err| switch (err) {
            error.ResourceNotFound => try geometry.keep(
                try std.fmt.bufPrint(&name_buffer, "{s}.lvt", .{spot.level}),
                0,
                .run,
            ),
            else => return err,
        };

        var level = try parts.level.Level.parse(allocator, level_bytes);

        errdefer level.deinit();

        var scene = try parts.scene.Scene.init(allocator, &level, angles);
        errdefer scene.deinit();

        var inf = if (starting_state) try parts.initial_state.InfStartup.applyWithScene(
            allocator,
            &level,
            try geometry.keep(
                try std.fmt.bufPrint(&name_buffer, "{s}.inf", .{spot.level}),
                0,
                .run,
            ),
            &scene,
            angles,
        ) else null;

        errdefer if (inf) |*state| state.deinit();

        const textures = try allocator.alloc(parts.texture.Texture, level.textures.len);
        var count: usize = 0;
        errdefer {
            for (textures[0..count]) |texture| texture.deinit(allocator);
            allocator.free(textures);
        }

        for (textures, level.textures) |*texture, texture_name| {
            texture.* = try parts.texture.loadLevelInitial(
                allocator,
                textures_archive,
                texture_name,
            );

            count += 1;
        }

        const color_map = try system.parsed(
            level.cmaps[0],
            0,
            parts.texture.decodeColorMap,
            .{allocator},
        );

        errdefer allocator.free(color_map);
        const palette = try parts.texture.decodePalette(
            try system.keep(level.palettes[0], 0, .run),
        );

        var view = try parts.camera.View.init(allocator, angles, width, height);

        view.setParallax(level.parallax.x, level.parallax.z);

        return .{
            .name = spot.level,
            .disc = spot.disc,
            .starting_state = starting_state,
            .level = level,
            .scene = scene,
            .inf = inf,
            .textures = textures,
            .color_map = color_map,
            .depth_map = parts.texture.defaultDepthMap(),
            .palette = palette,
            .view = view,
        };
    }

    fn draw(
        self: *Loaded,
        workspace: *parts.world.Workspace,
        angles: *const parts.camera.Angles,
        pixels: []u8,
        sector: usize,
    ) !usize {
        @memset(pixels, 0);

        var frame = try parts.world.Frame.init(workspace, &self.view, angles, &self.level, &self.scene, self.textures, pixels, .{
            .force_depth = 0,
            .depth_bias = 0,
            .depth_strength = 0,
            .ambient_bias = 0,
            .ambient = 0,
            .ambient_min = 0,
            .color_map = self.color_map,
            .depth_map = &self.depth_map,
        }, .scalar, 0);

        defer frame.deinit();

        try frame.draw(sector);

        return frame.sector_visits;
    }

    fn deinit(self: *Loaded, allocator: std.mem.Allocator) void {
        self.view.deinit(allocator);
        allocator.free(self.color_map);

        for (self.textures) |texture| texture.deinit(allocator);

        allocator.free(self.textures);

        if (self.inf) |*state| state.deinit();

        self.scene.deinit();
        self.level.deinit();
        self.* = undefined;
    }
};

fn openDisc(io: std.Io, scratch: *parts.Scratch, disc: u8) !*parts.ResourceStore {
    const store = try parts.ResourceStore.create(std.heap.page_allocator, parts.GameFiles.init(
        io,
    ), .{
        .cap_bytes = 256 * 1024 * 1024,
        .records = std.math.maxInt(u16),
        .run_memory = std.heap.smp_allocator,
        .scratch = scratch,
    });

    errdefer store.destroy(std.heap.page_allocator);

    var path: [64]u8 = undefined;

    for ([_]struct { parts.ResourceStore.Slot, []const u8 }{
        .{ .system_1, "OUTLAWS.LAB" },
        .{ .geometry, "OLGEO.LAB" },
        .{ .textures, "OLTEX.LAB" },
    }) |entry| {
        try store.mount(
            entry[0],
            try std.fmt.bufPrint(&path, "inputs/OUTLAWS_CD{d}/OUTLAWS/{s}", .{ disc, entry[1] }),
        );
    }

    return store;
}

/// Compares a frame with its golden snapshot. On a difference, writes the
/// frame and a picture marking the differing pixels.
fn check(
    arena: std.mem.Allocator,
    io: std.Io,
    name: []const u8,
    pixels: []const u8,
    golden: Golden,
    palette: [256]u32,
    different: *usize,
) !bool {
    var digest: [32]u8 = undefined;

    std.crypto.hash.sha2.Sha256.hash(pixels, &digest, .{});
    if (std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), golden.sha256)) return true;

    const golden_path = try std.fmt.allocPrint(arena, golden_directory ++ "/raw/{s}.bin", .{name});
    const expected = try std.Io.Dir.cwd().readFileAlloc(
        io,
        golden_path,
        arena,
        .limited(width * height + 1),
    );

    if (expected.len != pixels.len) return error.InvalidGoldenSnapshot;

    var first: ?usize = null;
    const marked = try arena.alloc(u8, pixels.len);

    different.* = 0;

    for (pixels, expected, marked, 0..) |actual, wanted, *mark, i| {
        mark.* = @intFromBool(actual != wanted);
        if (actual == wanted) continue;
        different.* += 1;
        if (first == null) first = i;
    }

    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, output_directory ++ "/{s}-drover.bin", .{name}),
        .data = pixels,
    });

    try writePicture(
        arena,
        io,
        try std.fmt.allocPrint(arena, output_directory ++ "/{s}-drover.ppm", .{name}),
        pixels,
        palette,
        null,
    );

    try writePicture(
        arena,
        io,
        try std.fmt.allocPrint(arena, output_directory ++ "/{s}-diff.ppm", .{name}),
        expected,
        palette,
        marked,
    );

    if (first) |i| std.debug.print(
        "{s}: {d} pixels differ, first at ({d}, {d}); pictures in {s}/\n",
        .{ name, different.*, i % width, i / width, output_directory },
    );

    return false;
}

/// Writes a PPM picture. With `marked`, the picture is dimmed and marked
/// pixels are shown in red.
fn writePicture(
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    pixels: []const u8,
    palette: [256]u32,
    marked: ?[]const u8,
) !void {
    const header = std.fmt.comptimePrint("P6\n{d} {d}\n255\n", .{ width, height });
    const data = try arena.alloc(u8, header.len + pixels.len * 3);

    @memcpy(data[0..header.len], header);

    for (pixels, 0..) |index, i| {
        const color = palette[index];
        var rgb = [3]u8{ @truncate(color), @truncate(color >> 8), @truncate(color >> 16) };

        if (marked) |marks| {
            if (marks[i] != 0) {
                rgb = .{ 255, 0, 0 };
            } else for (&rgb) |*channel| {
                channel.* /= 3;
            }
        }

        @memcpy(data[header.len + i * 3 ..][0..3], &rgb);
    }

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

/// The run's totals. The change is over the spots the baseline also has,
/// so a baseline with fewer spots still compares like with like.
const Summary = struct {
    total_ns: u64 = 0,
    /// This run's and the baseline's medians, over the spots both have.
    matched_ns: u64 = 0,
    matched_before_ns: u64 = 0,
    matched: usize = 0,
    same: usize = 0,
    failed: bool = false,
};

fn summarize(results: []const Result, previous: []const Previous, allow_missing_golden: bool) Summary {
    // Nothing checked is no pass.
    var summary = Summary{ .failed = results.len == 0 };

    for (results) |result| {
        summary.total_ns += result.median_ns;

        if (previousMedian(previous, result.name)) |before| {
            summary.matched += 1;
            summary.matched_ns += result.median_ns;
            summary.matched_before_ns += before;
        }

        switch (result.pixels) {
            .same => summary.same += 1,
            .different, .failed => summary.failed = true,
            .no_golden => if (!allow_missing_golden) {
                summary.failed = true;
            },
        }
    }

    std.debug.assert(summary.same <= results.len and summary.matched <= results.len);

    return summary;
}

fn report(results: []const Result, previous: []const Previous, allow_missing_golden: bool) bool {
    std.debug.print(
        "\n{s:<28} {s:>9} {s:>9} {s:>7} {s:>8}  {s}\n",
        .{ "spot", "median", "slowest", "rooms", "change", "pixels" },
    );

    for (results) |result| {
        var change: [16]u8 = undefined;
        const change_text = if (previousMedian(previous, result.name)) |before|
            percent(&change, result.median_ns, before)
        else
            "";

        const pixels: []const u8 = switch (result.pixels) {
            .same => "same as original",
            .different => "DIFFERENT",
            .no_golden => if (allow_missing_golden) "no golden snapshot" else "NO GOLDEN SNAPSHOT",
            .failed => "FAILED",
        };

        std.debug.print("{s:<28} {d:>6.2} ms {d:>6.2} ms {d:>7} {s:>8}  {s}\n", .{
            result.name,
            milliseconds(result.median_ns),
            milliseconds(result.slowest_ns),
            result.sector_visits,
            change_text,
            pixels,
        });
    }

    const summary = summarize(results, previous, allow_missing_golden);
    var change: [16]u8 = undefined;

    std.debug.print("{s:<28} {d:>6.2} ms {s:>9} {s:>7} {s:>8}  {d}/{d} same\n", .{
        "total",
        milliseconds(summary.total_ns),
        "",
        "",
        if (summary.matched != 0) percent(&change, summary.matched_ns, summary.matched_before_ns) else "",
        summary.same,
        results.len,
    });

    if (summary.matched != 0 and summary.matched != results.len) std.debug.print(
        "The total's change is over the {d} spots the baseline also has.\n",
        .{summary.matched},
    );

    std.debug.print("\n", .{});

    return summary.failed;
}

fn milliseconds(nanoseconds: u64) f64 {
    return @as(f64, @floatFromInt(nanoseconds)) / 1_000_000.0;
}

/// `before` is above zero: baselines are checked when read.
fn percent(buffer: []u8, now: u64, before: u64) []const u8 {
    std.debug.assert(before > 0);

    const change = (@as(f64, @floatFromInt(now)) / @as(f64, @floatFromInt(before)) - 1.0) * 100.0;

    const sign: []const u8 = if (change >= 0) "+" else "-";

    return std.fmt.bufPrint(buffer, "{s}{d:.0}%", .{ sign, @abs(change) }) catch "";
}

fn previousMedian(previous: []const Previous, name: []const u8) ?u64 {
    for (previous) |entry| if (std.mem.eql(u8, entry.name, name)) return entry.median_ns;

    return null;
}

fn saveResults(arena: std.mem.Allocator, io: std.Io, results: []const Result) !void {
    const text = try std.json.Stringify.valueAlloc(
        arena,
        .{ .results = results },
        .{ .whitespace = .indent_2 },
    );

    try std.Io.Dir.cwd().writeFile(
        io,
        .{ .sub_path = output_directory ++ "/last.json", .data = text },
    );
}

fn readPrevious(arena: std.mem.Allocator, io: std.Io, path: []const u8) ![]const Previous {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 * 1024 * 1024));

    return parsePrevious(arena, bytes) catch |err| {
        std.debug.print("{s} is not a bench result file: {s}\n", .{ path, @errorName(err) });
        return error.InvalidBaseline;
    };
}

/// An earlier run's `last.json`: every spot named once, with a median above
/// zero, so a change can be worked out from it.
fn parsePrevious(arena: std.mem.Allocator, bytes: []const u8) ![]const Previous {
    const File = struct { results: []const Previous };
    const file = try std.json.parseFromSliceLeaky(
        File,
        arena,
        bytes,
        .{ .ignore_unknown_fields = true },
    );

    for (file.results, 0..) |entry, index| {
        if (entry.median_ns == 0) return error.InvalidBaselineTiming;

        for (file.results[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.name, entry.name)) return error.DuplicateBaselineSpot;
        }
    }

    return file.results;
}

fn readManifest(arena: std.mem.Allocator, io: std.Io) !std.StringArrayHashMapUnmanaged(Golden) {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        golden_directory ++ "/manifest.json",
        arena,
        .limited(16 * 1024 * 1024),
    );

    return parseManifest(arena, bytes) catch |err| {
        std.debug.print("{s}/manifest.json is not a golden manifest: {s}\n", .{
            golden_directory,
            @errorName(err),
        });

        return error.InvalidManifest;
    };
}

/// The golden manifest: an object from spot name to its snapshot, each with
/// a 64-digit SHA-256.
fn parseManifest(arena: std.mem.Allocator, bytes: []const u8) !std.StringArrayHashMapUnmanaged(Golden) {
    const parsed = try std.json.parseFromSliceLeaky(
        std.json.ArrayHashMap(Golden),
        arena,
        bytes,
        .{ .ignore_unknown_fields = true },
    );

    for (parsed.map.values()) |golden| {
        if (golden.sha256.len != 64) return error.InvalidGoldenHash;

        for (golden.sha256) |digit| switch (digit) {
            '0'...'9', 'a'...'f' => {},
            else => return error.InvalidGoldenHash,
        };
    }

    return parsed.map;
}

fn readSpots(arena: std.mem.Allocator, io: std.Io) ![]const Spot {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "bench/spots.json",
        arena,
        .limited(16 * 1024 * 1024),
    );

    const File = struct { spots: []const Spot };
    const parsed = try std.json.parseFromSliceLeaky(
        File,
        arena,
        bytes,
        .{ .ignore_unknown_fields = true },
    );

    return parsed.spots;
}

/// Reads the options through an iterator that also works where the
/// arguments have to be decoded first, as on Windows.
fn readOptions(arena: std.mem.Allocator, args: std.process.Args) !Options {
    var iterator = try std.process.Args.Iterator.initAllocator(args, arena);
    defer iterator.deinit();

    _ = iterator.skip();

    return parseOptions(arena, &iterator);
}

/// `args` gives the arguments after the program name through `next`. The
/// strings kept are copied into `arena`.
fn parseOptions(arena: std.mem.Allocator, args: anytype) !Options {
    var options = Options{};

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--frames")) {
            options.frames = try std.fmt.parseInt(
                usize,
                args.next() orelse return error.MissingFrameCount,
                10,
            );

            if (options.frames == 0) return error.InvalidFrameCount;
        } else if (std.mem.eql(u8, arg, "--warmup")) {
            options.warmup = try std.fmt.parseInt(
                usize,
                args.next() orelse return error.MissingWarmupCount,
                10,
            );
        } else if (std.mem.eql(u8, arg, "--only")) {
            options.only = try arena.dupe(u8, args.next() orelse return error.MissingSpotName);
        } else if (std.mem.eql(u8, arg, "--compare")) {
            options.compare = try arena.dupe(u8, args.next() orelse return error.MissingCompareFile);
        } else if (std.mem.eql(u8, arg, "--allow-missing-golden")) {
            options.allow_missing_golden = true;
        } else {
            std.debug.print("Unknown option {s}\n", .{arg});
            return error.UnknownOption;
        }
    }

    return options;
}

fn testResult(name: []const u8, median_ns: u64, pixels: Pixels) Result {
    return .{
        .name = name,
        .median_ns = median_ns,
        .slowest_ns = median_ns,
        .sector_visits = 1,
        .pixels = pixels,
    };
}

test "nothing checked or a spot without a golden snapshot fails the run" {
    try std.testing.expect(summarize(&.{}, &.{}, false).failed);
    try std.testing.expect(summarize(&.{}, &.{}, true).failed);

    const missing = [_]Result{testResult("a", 10, .no_golden)};

    try std.testing.expect(summarize(&missing, &.{}, false).failed);
    try std.testing.expect(!summarize(&missing, &.{}, true).failed);

    const same = [_]Result{testResult("a", 10, .same)};
    const summary = summarize(&same, &.{}, false);

    try std.testing.expect(!summary.failed);
    try std.testing.expectEqual(@as(usize, 1), summary.same);
}

test "an --only that names no spot is refused" {
    const spots = [_]Spot{.{
        .name = "canyon-start",
        .level = "canyon",
        .disc = 1,
        .x = 0,
        .y = 0,
        .z = 0,
        .yaw = 0,
        .pitch = 0,
        .sector = 0,
    }};

    try checkOnly(&spots, null);
    try checkOnly(&spots, "canyon-start");
    try std.testing.expectError(error.UnknownSpot, checkOnly(&spots, "canyon-nowhere"));
}

test "the total's change is over the spots the baseline also has" {
    const results = [_]Result{
        testResult("a", 104, .same),
        testResult("b", 5000, .same),
        testResult("c", 5000, .same),
    };

    const previous = [_]Previous{.{ .name = "a", .median_ns = 100 }};
    const summary = summarize(&results, &previous, false);

    try std.testing.expectEqual(@as(u64, 10104), summary.total_ns);
    try std.testing.expectEqual(@as(usize, 1), summary.matched);
    try std.testing.expectEqual(@as(u64, 104), summary.matched_ns);
    try std.testing.expectEqual(@as(u64, 100), summary.matched_before_ns);

    var buffer: [16]u8 = undefined;

    try std.testing.expectEqualStrings(
        "+4%",
        percent(&buffer, summary.matched_ns, summary.matched_before_ns),
    );
}

test "a malformed baseline is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_][]const u8{
        "[]",
        "{\"results\": {}}",
        "{\"results\": [{\"name\": \"a\", \"median_ns\": \"fast\"}]}",
        "{\"results\": [{\"name\": \"a\", \"median_ns\": -5}]}",
        "{\"results\": [{\"name\": \"a\"}]}",
    }) |bytes| {
        if (parsePrevious(a, bytes)) |_| return error.TestExpectedError else |_| {}
    }

    try std.testing.expectError(
        error.InvalidBaselineTiming,
        parsePrevious(a, "{\"results\": [{\"name\": \"a\", \"median_ns\": 0}]}"),
    );

    try std.testing.expectError(error.DuplicateBaselineSpot, parsePrevious(
        a,
        "{\"results\": [{\"name\": \"a\", \"median_ns\": 1}, {\"name\": \"a\", \"median_ns\": 2}]}",
    ));

    const good = try parsePrevious(
        a,
        "{\"results\": [{\"name\": \"a\", \"median_ns\": 7, \"pixels\": \"same\"}]}",
    );

    try std.testing.expectEqual(@as(?u64, 7), previousMedian(good, "a"));
}

test "a malformed golden manifest is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hash = "759ffa203135eb00afb472d5f089a09f63a580a166266ac82492abb98601b6c0";

    for ([_][]const u8{
        "[]",
        "[{\"sha256\": \"" ++ hash ++ "\"}]",
        "{\"a\": []}",
        "{\"a\": {\"starting_state\": true}}",
        "{\"a\": {\"sha256\": 5}}",
    }) |bytes| {
        if (parseManifest(a, bytes)) |_| return error.TestExpectedError else |_| {}
    }

    try std.testing.expectError(error.InvalidGoldenHash, parseManifest(a, "{\"a\": {\"sha256\": \"abc\"}}"));
    try std.testing.expectError(
        error.InvalidGoldenHash,
        parseManifest(a, "{\"a\": {\"sha256\": \"GGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGG\"}}"),
    );

    const manifest = try parseManifest(
        a,
        "{\"a\": {\"sha256\": \"" ++ hash ++ "\", \"spot\": {\"x\": 1}, \"starting_state\": false}," ++
            " \"b\": {\"sha256\": \"" ++ hash ++ "\"}}",
    );

    try std.testing.expect(!manifest.get("a").?.starting_state);
    try std.testing.expect(manifest.get("b").?.starting_state);
}

test "options keep their strings after the arguments are gone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const List = struct {
        items: [][]u8,
        index: usize = 0,

        fn next(self: *@This()) ?[]const u8 {
            if (self.index == self.items.len) return null;

            defer self.index += 1;

            return self.items[self.index];
        }
    };

    var only = "--only".*;
    var name = "canyon-start".*;
    var compare = "--compare".*;
    var path = "before.json".*;
    var allow = "--allow-missing-golden".*;
    var items = [_][]u8{ &only, &name, &compare, &path, &allow };
    var list = List{ .items = &items };
    const options = try parseOptions(arena.allocator(), &list);

    // The iterator's own copies go away with it.
    @memset(&name, 'x');
    @memset(&path, 'x');

    try std.testing.expectEqualStrings("canyon-start", options.only.?);
    try std.testing.expectEqualStrings("before.json", options.compare.?);
    try std.testing.expect(options.allow_missing_golden);
}
