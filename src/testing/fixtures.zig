//! File access for tests that check engine output against generated reference
//! fixtures.
//!
//! Neither the game data nor the fixtures live in this repository: `inputs/`
//! points at an installed copy of the game and `testdata/` at the generated
//! fixtures. A test that cannot find what it needs skips instead of failing,
//! so a fresh clone still runs the tests that stand on their own.

const std = @import("std");

const title = @import("../game/title.zig");
const ResourceStore = @import("../platform/ResourceStore.zig");
const GameFiles = @import("../platform/GameFiles.zig");
const image = @import("asset_installer").image;
const Archive = ResourceStore.Archive;

/// Opens the retail discs' images from `bin/` into `files`, skipping the
/// test without them. Disc 2 gets its CD music only when `disc_2_music`.
pub fn openDiscImages(files: *GameFiles, disc_2_music: bool) !void {
    const images = [_][]const u8{ "bin/Outlaws_CD1/OUTLAWS_CD1", "bin/Outlaws_CD2/OUTLAWS_CD2" };
    var discs: [images.len]@import("asset_installer").Disc = undefined;
    var paths: [images.len][std.fs.max_path_bytes]u8 = undefined;

    for (images, &discs, &paths, 0..) |name, *disc, *path, i| {
        const image_path = try std.fmt.bufPrint(path, "{s}.mdf", .{name});
        const size = (std.Io.Dir.cwd().statFile(std.testing.io, image_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return error.SkipZigTest,
            else => return err,
        }).size;

        disc.* = .{ .image = image_path, .tracks = null };
        if (i == 1 and !disc_2_music) continue;

        var mds_path: [std.fs.max_path_bytes]u8 = undefined;
        const mds = try std.Io.Dir.cwd().readFileAlloc(
            std.testing.io,
            try std.fmt.bufPrint(&mds_path, "{s}.mds", .{name}),
            std.testing.allocator,
            .limited(image.max_mds_size),
        );

        defer std.testing.allocator.free(mds);
        disc.tracks = try image.parseMds(mds, size);
    }

    try files.openImages(&discs);
}

/// Where generated reference fixtures are looked up.
pub const directory = "testdata";

/// Reads a file a test needs, skipping the test when it is not installed.
///
/// A path that already names a directory is used as given. A bare file name,
/// or a path a fixture stored for one of its sibling files, is looked up in
/// `directory`: fixtures record the tree they were generated in, which says
/// nothing about where the files sit here.
pub fn read(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const local = if (isLocal(
        path,
    )) path else try std.fmt.bufPrint(&buffer, directory ++ "/{s}", .{std.fs.path.basename(path)});

    return std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        local,
        allocator,
        .limited(128 * 1024 * 1024),
    ) catch |err| switch (err) {
        error.FileNotFound => error.SkipZigTest,
        else => err,
    };
}

/// The archive at `path`, mounted in the slot its file name belongs to, in a
/// store shared by every test that asks for the same path. Skips the test
/// when the file is not installed.
///
/// `Archive.find` keeps each entry until the run ends, so a shared store reads
/// every entry at most once.
pub fn archive(path: []const u8) !Archive {
    for (shared[0..shared_count]) |entry| {
        if (std.mem.eql(u8, entry.path[0..entry.path_len], path)) return entry.archive;
    }

    if (shared_count == shared.len) return error.TooManyTestArchives;
    if (path.len > shared[0].path.len) return error.NameTooLong;

    const opened = try privateArchive(path);
    const entry = &shared[shared_count];

    entry.archive = opened;
    @memcpy(entry.path[0..path.len], path);
    entry.path_len = path.len;
    shared_count += 1;

    return opened;
}

/// Like `archive`, but in a store of its own, for tests that open two levels
/// at once. Close it with `closeArchive`.
pub fn privateArchive(path: []const u8) !Archive {
    const store = try ResourceStore.create(std.heap.page_allocator, @import("../platform/GameFiles.zig").init(std.testing.io), .{
        .cap_bytes = 256 * 1024 * 1024,
        .records = std.math.maxInt(u16),
        .run_memory = run_memory,
        .scratch = @import("../render/test_memory.zig").scratch(),
    });

    errdefer store.destroy(std.heap.page_allocator);
    const slot = if (std.mem.startsWith(u8, path, "patches/"))
        .patch_1
    else
        try slotFor(std.fs.path.basename(path));

    store.mount(slot, path) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };

    return store.archive(slot);
}

/// An archive a test built by hand: `bytes` are written to a file under
/// `.zig-cache` and mounted in `slot` of a store of its own. Close it with
/// `closeArchive`.
pub fn bytesArchive(bytes: []const u8, slot: ResourceStore.Slot) !Archive {
    const archive_directory = ".zig-cache/test-archives";
    var buffer: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, archive_directory ++ "/{x}.lab", .{std.hash.Wyhash.hash(0, bytes)});

    try std.Io.Dir.cwd().createDirPath(std.testing.io, archive_directory);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });

    const store = try ResourceStore.create(std.heap.page_allocator, @import("../platform/GameFiles.zig").init(std.testing.io), .{
        .cap_bytes = 1024 * 1024,
        .records = 64,
        .run_memory = run_memory,
        .scratch = @import("../render/test_memory.zig").scratch(),
    });

    errdefer store.destroy(std.heap.page_allocator);
    try store.mount(slot, path);

    return store.archive(slot);
}

/// A mounted archive with no entries.
pub fn emptyArchive(slot: ResourceStore.Slot) !Archive {
    return bytesArchive("LABN" ++ @as([12]u8, @splat(0)), slot);
}

pub fn closeArchive(opened: Archive) void {
    opened.store.destroy(std.heap.page_allocator);
}

/// Test stores keep what `Archive.find` reads until the test program ends.
const run_memory = std.heap.smp_allocator;

const Shared = struct {
    archive: Archive,
    path: [std.fs.max_path_bytes]u8,
    path_len: usize,
};

var shared: [32]Shared = undefined;
var shared_count: usize = 0;

fn slotFor(basename: []const u8) !ResourceStore.Slot {
    const names = title.current.level_archives;
    const slots = [_]struct { []const u8, ResourceStore.Slot }{
        .{ title.current.system_archive, .system_1 },
        .{ names.geometry, .geometry },
        .{ names.textures, .textures },
        .{ names.objects, .objects },
        .{ names.weapons, .weapons },
        .{ title.current.sound_archives[0], .sounds_1 },
        .{ title.current.sound_archives[1], .sounds_2 },
    };

    for (slots) |entry| if (std.ascii.eqlIgnoreCase(entry[0], basename)) return entry[1];

    return error.UnknownTestArchive;
}

fn isLocal(path: []const u8) bool {
    for ([_][]const u8{ directory ++ "/", "inputs/", "patches/" }) |prefix| {
        if (std.mem.startsWith(u8, path, prefix)) return true;
    }

    return false;
}

test "a fixture's own sibling path is looked up in the fixture directory" {
    try std.testing.expectError(
        error.SkipZigTest,
        read(std.testing.allocator, "somewhere/else/not-installed.bin"),
    );
}
