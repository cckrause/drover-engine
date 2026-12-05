//! Render bench: draws every spot in `bench/spots.json` with the software
//! renderer, checks each frame against the golden snapshot the original
//! renderer made (`bench/golden.py`), and times it.
//!
//!     zig build bench -- [--frames N] [--warmup N] [--only NAME] [--compare FILE]
//!
//! A frame that differs from its golden snapshot by even one pixel fails the
//! run; its picture and a picture of the differing pixels go to
//! `testdata/bench/`. Each run's timings are saved to `testdata/bench/last.json`
//! so a later run can `--compare` against a copy of it.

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

const Golden = struct {
    sha256: []const u8,
    starting_state: bool,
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

const Options = struct {
    frames: usize = 50,
    warmup: usize = 3,
    only: ?[]const u8 = null,
    compare: ?[]const u8 = null,
};

var block_storage: [64 * 1024 * 1024]u8 align(std.heap.page_size_min) = undefined;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var arena_state = std.heap.ArenaAllocator.init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const options = try readOptions(init.minimal.args);

    const spots = try readSpots(arena, io);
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

    const previous = if (options.compare) |path| try readPrevious(arena, io, path) else null;
    const failed = report(results.items, previous);

    try saveResults(arena, io, results.items);
    if (failed) return error.FramesDifferFromGolden;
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
    inf: ?parts.initial_state.InfStartup,
    scene: parts.scene.Scene,
    textures: []parts.texture.Texture,
    color_map: []u8,
    depth_map: [128]u8,
    palette: [256]u32,
    view: parts.camera.View,

    fn matches(self: *const Loaded, spot: Spot, starting_state: bool) bool {
        return std.ascii.eqlIgnoreCase(self.name, spot.level) and self.disc == spot.disc and self.starting_state == starting_state;
    }

    // Loads the level the way the session does: binary level file, the INF
    // starting positions when the golden snapshot has them, the first color
    // map, and DEFAULT.PCX for a missing texture.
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

        var inf = if (starting_state) try parts.initial_state.InfStartup.apply(
            allocator,
            &level,
            try geometry.keep(
                try std.fmt.bufPrint(&name_buffer, "{s}.inf", .{spot.level}),
                0,
                .run,
            ),
        ) else null;

        errdefer if (inf) |*state| state.deinit();

        var scene = try parts.scene.Scene.init(allocator, &level, angles);
        errdefer scene.deinit();

        if (inf) |*state| state.applyScene(&level, &scene);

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
            .inf = inf,
            .scene = scene,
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
        self.scene.deinit();

        if (self.inf) |*state| state.deinit();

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

fn report(results: []const Result, previous: ?std.json.Value) bool {
    var failed = false;
    var total: u64 = 0;
    var previous_total: u64 = 0;
    var same: usize = 0;

    std.debug.print(
        "\n{s:<28} {s:>9} {s:>9} {s:>7} {s:>8}  {s}\n",
        .{ "spot", "median", "slowest", "rooms", "change", "pixels" },
    );

    for (results) |result| {
        total += result.median_ns;

        var change: [16]u8 = undefined;
        var change_text: []const u8 = "";

        if (previousMedian(previous, result.name)) |before| {
            previous_total += before;
            change_text = percent(&change, result.median_ns, before);
        }

        const pixels: []const u8 = switch (result.pixels) {
            .same => "same as original",
            .different => "DIFFERENT",
            .no_golden => "no golden snapshot",
            .failed => "FAILED",
        };

        if (result.pixels == .same) same += 1;

        if (result.pixels == .different or result.pixels == .failed) failed = true;

        std.debug.print("{s:<28} {d:>6.2} ms {d:>6.2} ms {d:>7} {s:>8}  {s}\n", .{
            result.name,
            milliseconds(result.median_ns),
            milliseconds(result.slowest_ns),
            result.sector_visits,
            change_text,
            pixels,
        });
    }

    var change: [16]u8 = undefined;
    std.debug.print("{s:<28} {d:>6.2} ms {s:>9} {s:>7} {s:>8}  {d}/{d} same\n\n", .{
        "total",
        milliseconds(total),
        "",
        "",
        if (previous_total != 0) percent(&change, total, previous_total) else "",
        same,
        results.len,
    });

    return failed;
}

fn milliseconds(nanoseconds: u64) f64 {
    return @as(f64, @floatFromInt(nanoseconds)) / 1_000_000.0;
}

fn percent(buffer: []u8, now: u64, before: u64) []const u8 {
    const change = (@as(f64, @floatFromInt(now)) / @as(f64, @floatFromInt(before)) - 1.0) * 100.0;

    const sign: []const u8 = if (change >= 0) "+" else "-";

    return std.fmt.bufPrint(buffer, "{s}{d:.0}%", .{ sign, @abs(change) }) catch "";
}

fn previousMedian(previous: ?std.json.Value, name: []const u8) ?u64 {
    const root = previous orelse return null;
    const results = root.object.get("results") orelse return null;

    for (results.array.items) |item| {
        const entry_name = item.object.get("name") orelse continue;
        if (!std.mem.eql(u8, entry_name.string, name)) continue;
        const median = item.object.get("median_ns") orelse return null;
        return @intCast(median.integer);
    }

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

fn readPrevious(arena: std.mem.Allocator, io: std.Io, path: []const u8) !std.json.Value {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 * 1024 * 1024));

    return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
}

fn readManifest(arena: std.mem.Allocator, io: std.Io) !std.StringHashMapUnmanaged(Golden) {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        golden_directory ++ "/manifest.json",
        arena,
        .limited(16 * 1024 * 1024),
    );

    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    var result: std.StringHashMapUnmanaged(Golden) = .empty;
    var entries = value.object.iterator();

    while (entries.next()) |entry| {
        const object = entry.value_ptr.object;
        try result.put(arena, entry.key_ptr.*, .{
            .sha256 = (object.get("sha256") orelse return error.InvalidManifest).string,
            .starting_state = if (object.get("starting_state")) |s| s.bool else true,
        });
    }

    return result;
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

fn readOptions(args: std.process.Args) !Options {
    var options = Options{};
    var iterator = std.process.Args.Iterator.init(args);

    _ = iterator.skip();

    while (iterator.next()) |arg| {
        if (std.mem.eql(u8, arg, "--frames")) {
            options.frames = try std.fmt.parseInt(
                usize,
                iterator.next() orelse return error.MissingFrameCount,
                10,
            );

            if (options.frames == 0) return error.InvalidFrameCount;
        } else if (std.mem.eql(u8, arg, "--warmup")) {
            options.warmup = try std.fmt.parseInt(
                usize,
                iterator.next() orelse return error.MissingWarmupCount,
                10,
            );
        } else if (std.mem.eql(u8, arg, "--only")) {
            options.only = iterator.next() orelse return error.MissingSpotName;
        } else if (std.mem.eql(u8, arg, "--compare")) {
            options.compare = iterator.next() orelse return error.MissingCompareFile;
        } else {
            std.debug.print("Unknown option {s}\n", .{arg});
            return error.UnknownOption;
        }
    }

    return options;
}
