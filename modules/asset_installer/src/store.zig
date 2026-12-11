//! Persistent installation state. No imports from the game or other modules.
//!
//! The demo is unpacked from its archive. Retail discs are not: each disc is
//! checked once when it is added, and the install only records where its
//! image and its track list lie. The game then reads straight from them.
const builtin = @import("builtin");
const std = @import("std");

const image = @import("image.zig");
const media = @import("media.zig");
const browser = @import("platform/browser_files.zig");
const A = std.mem.Allocator;
const Dir = std.Io.Dir;
pub const Kind = enum { retail, demo };

pub const archives = [_][]const u8{
    "OUTLAWS.LAB",
    "OLGEO.LAB",
    "OLTEX.LAB",
    "OLOBJ.LAB",
    "OLWEAP.LAB",
    "OLSFX.LAB",
    "OLTAUNT.LAB",
};

const movies = [_][]const []const u8{
    &.{ "IN_SHB.SAN", "SHE_TOB.SAN", "TOE_TRB.SAN", "TRE_CAB.SAN", "CAE_SAB.SAN" },
    &.{ "SAE_HIB.SAN", "HIE_MNB.SAN", "MNE_CLB.SAN", "CLE_RAB.SAN", "RAM.SAN", "RAE.SAN" },
};

const demo_movies = [_][]const u8{ "START.SAN", "END.SAN" };

const common_hashes = [_][]const u8{
    "978b5d6ec53fc0b3d83f65cd32d3e5fbac2ed7dd6e45352f61bb67ce89c2dfc0", "",
    "66a188214bf1b05b8dd49bc0e10b963df6b1d348746face200f6859bc4dc934d", "6e9d9d9e621985e1a009fc93f9f90f65c4da7bd0401c27d657a6095139bc5652",
    "0d1f2afd138924e80c1be879ee3d14298db3f61604729487a562f3f5d2f47c07", "6ade7e39b27f3c38d7a1390df5fae6d8a85ac819eb7d62d82952b82ddb37794f",
    "0a1f5f3a289206dafabae786eec14a8a6eddcb6d38cdef0352107d6b7595b286",
};

/// Most files one drop or one choice may hold.
pub const max_import_files = 16;

const assets_header = "OUTLAWS-ASSETS-1";
const images_header = "OUTLAWS-IMAGES-1";
const disc_directory = "OUTLAWS";
/// Raw sectors read at once while checking an image.
const scratch_sectors = 64;

fn retailHash(index: usize, disc: u8) []const u8 {
    return if (index != 1) common_hashes[index] else if (disc == 1) "ca69fb4baecc973db1db4d5a1acdd755da9ca30652b4fa98ce759784fd57be4f" else "71180be5c3177ed4495df22b51fefa9d503f23dc4b27148512d56aa568ac2b7f";
}

fn discNumber(label: []const u8) !u8 {
    if (std.mem.eql(u8, label, "OUTLAWS_1")) return 1;
    if (std.mem.eql(u8, label, "OUTLAWS_2")) return 2;

    return error.NotAnOriginalOutlawsDisc;
}

/// One retail disc: its image, and the CD music tracks of the `.mds` or
/// `.cue` file added with it (none for a plain image).
pub const Disc = struct {
    image: []const u8,
    tracks: ?image.Tracks,
};

/// The installed retail discs, disc 1 first. The paths point into `text`.
pub const Discs = struct {
    text: []u8,
    list: [2]Disc,

    pub fn deinit(self: *const Discs, a: A) void {
        a.free(self.text);
    }
};

/// The retail install as found at startup.
pub const Retail = union(enum) {
    none,
    /// A disc's image or track list was moved, removed or changed since it
    /// was added, so it has to be added again.
    lost: struct { disc: u8, reason: anyerror },
    ready: Discs,
};

/// What an added file is, by its extension.
const FileKind = enum { demo, iso, bin, mdf, cue, mds };

fn fileKind(path: []const u8) !FileKind {
    const ext = std.fs.path.extension(path);
    const names = [_]struct { []const u8, FileKind }{
        .{ ".exe", .demo }, .{ ".iso", .iso }, .{ ".bin", .bin },
        .{ ".mdf", .mdf },  .{ ".cue", .cue }, .{ ".mds", .mds },
    };

    for (names) |entry| if (std.ascii.eqlIgnoreCase(ext, entry[0])) return entry[1];

    return error.UnsupportedDiscFormat;
}

/// The kind of file that pairs with `kind`: an image's track list, or a
/// track list's image.
fn partner(kind: FileKind) ?FileKind {
    return switch (kind) {
        .mdf => .mds,
        .mds => .mdf,
        .bin => .cue,
        .cue => .bin,
        .demo, .iso => null,
    };
}

/// The file in `paths` with the same name as `path` and its partner's kind.
fn findPartner(paths: []const []const u8, path: []const u8) !?[]const u8 {
    std.debug.assert(paths.len <= max_import_files);

    const wanted = partner(try fileKind(path)) orelse return null;
    const name = std.fs.path.stem(std.fs.path.basename(path));
    var found: ?[]const u8 = null;

    for (paths) |other| {
        if (try fileKind(other) != wanted) continue;

        if (!std.ascii.eqlIgnoreCase(std.fs.path.stem(std.fs.path.basename(other)), name)) continue;

        if (found != null) return error.SeveralFilesWithOneName;

        found = other;
    }

    return found;
}

/// The whole file at `path` inside the disc; the caller frees it.
fn findImageFile(disc: *const image.Image, path: []const u8, scratch: []u8) !image.Extent {
    const extent = try disc.find(path, scratch);
    if (extent.size == 0 or extent.size > 512 * 1024 * 1024) return error.InvalidAssetSize;

    return extent;
}

/// The file's hash, as `media.hash` gives it, read a `chunk` at a time.
fn hashImageFile(disc: *const image.Image, extent: image.Extent, chunk: []u8, scratch: []u8) ![64]u8 {
    std.debug.assert(chunk.len > 0);

    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    var offset: u32 = 0;

    while (offset < extent.size) {
        const piece = chunk[0..@min(chunk.len, extent.size - offset)];

        try disc.read(extent, offset, piece, scratch);
        sha.update(piece);
        offset += @intCast(piece.len);
    }

    std.debug.assert(offset == extent.size);
    return std.fmt.bytesToHex(sha.finalResult(), .lower);
}

/// `OUTLAWS/<name>`, the place of a game file inside a disc.
fn discFilePath(buffer: []u8, name: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{s}/{s}", .{ disc_directory, name }) catch error.NameTooLong;
}

/// The files the game reads from disc `number`, in archive then movie order.
fn requiredNames(number: u8) [2][]const []const u8 {
    std.debug.assert(number == 1 or number == 2);

    return .{ &archives, movies[number - 1] };
}

/// A record line: what it is, its disc, its size, then its path.
const Item = struct { size: u64, path: []const u8 };

/// One record line: `image|tracks <disc> <size> <path>`.
const Line = struct {
    tracks: bool,
    number: u8,
    item: Item,

    fn parse(line: []const u8) ?Line {
        var words = std.mem.splitScalar(u8, line, ' ');
        const what = words.next().?;
        const tracks = if (std.mem.eql(u8, what, "image"))
            false
        else if (std.mem.eql(u8, what, "tracks"))
            true
        else
            return null;

        const number = std.fmt.parseInt(u8, words.next() orelse return null, 10) catch return null;
        const size = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;
        const path = words.rest();
        if (number < 1 or number > 2 or path.len == 0) return null;

        return .{ .tracks = tracks, .number = number, .item = .{ .size = size, .path = path } };
    }
};

/// An install record read back; paths point into its text.
const Record = struct {
    discs: [2]struct { image: ?Item = null, tracks: ?Item = null } = .{ .{}, .{} },

    /// Null when the text is not a complete record of both discs.
    fn parse(text: []const u8) ?Record {
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        if (!std.mem.eql(u8, lines.next() orelse return null, images_header)) return null;

        var record: Record = .{};

        while (lines.next()) |text_line| {
            const line = Line.parse(text_line) orelse return null;
            const disc = &record.discs[line.number - 1];
            const slot = if (line.tracks) &disc.tracks else &disc.image;

            if (slot.* != null) return null;

            slot.* = line.item;
        }

        for (record.discs) |disc| if (disc.image == null) return null;

        return record;
    }
};

fn writeItem(writer: *std.Io.Writer, what: []const u8, number: u8, item: Item) !void {
    std.debug.assert(number == 1 or number == 2);
    std.debug.assert(std.mem.indexOfScalar(u8, item.path, '\n') == null);

    try writer.print("{s} {d} {d} {s}\n", .{ what, number, item.size, item.path });
}

pub const Store = struct {
    a: A,
    io: std.Io,
    root: Dir,
    path: []u8,

    pub fn init(a: A, io: std.Io, path: []const u8) !Store {
        const root = try Dir.cwd().createDirPathOpen(io, path, .{});
        errdefer root.close(io);

        return .{ .a = a, .io = io, .root = root, .path = try a.dupe(u8, path) };
    }

    pub fn deinit(self: *Store) void {
        self.root.close(self.io);
        self.a.free(self.path);
    }

    /// The demo's system archive; the caller frees it.
    pub fn demoPath(self: *const Store) ![]u8 {
        return std.fs.path.join(self.a, &.{ self.path, "demo/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB" });
    }

    /// Removes `sub_path` and everything in it; a missing path is fine.
    fn deleteTree(self: *const Store, sub_path: []const u8) !void {
        if (builtin.os.tag != .emscripten) return self.root.deleteTree(self.io, sub_path);

        try browser.deleteTree(self.a, self.path, sub_path);
    }

    fn lock(self: *const Store) !std.Io.File {
        const file = try self.root.createFile(self.io, "install.lock", .{ .truncate = false });
        errdefer file.close(self.io);
        if (!try file.tryLock(self.io, .exclusive)) return error.AnotherInstallationIsRunning;

        return file;
    }

    /// Whether `kind` is installed and usable: the demo's files match their
    /// SHA-256, the retail discs' images are still where they were added.
    pub fn installed(self: *const Store, kind: Kind) !bool {
        return self.installedAt(@tagName(kind), kind);
    }

    fn installedAt(self: *const Store, directory: []const u8, kind: Kind) !bool {
        if (kind == .demo) return self.demoInstalledAt(directory);

        const found = try self.retailAt(directory);
        if (found == .ready) found.ready.deinit(self.a);

        return found == .ready;
    }

    /// The retail discs, checked: each image and track list is still there
    /// with its size, its volume is the right disc and has the game's files.
    /// File contents were checked when the disc was added.
    pub fn retail(self: *const Store) !Retail {
        return self.retailAt(@tagName(Kind.retail));
    }

    fn retailAt(self: *const Store, directory: []const u8) !Retail {
        const name = try std.fmt.allocPrint(self.a, "{s}/installed.txt", .{directory});
        defer self.a.free(name);
        const text = self.root.readFileAlloc(
            self.io,
            name,
            self.a,
            .limited(32 * 1024),
        ) catch |err| switch (err) {
            error.FileNotFound => return .none,
            else => return err,
        };

        var kept = false;
        defer if (!kept) self.a.free(text);
        const record = Record.parse(text) orelse return .none;
        const scratch = try self.a.alloc(u8, scratch_sectors * image.raw_sector_size);
        defer self.a.free(scratch);
        var discs: Discs = .{ .text = text, .list = undefined };

        for (record.discs, &discs.list, 1..) |entry, *disc, number| {
            disc.* = self.checkDisc(
                @intCast(number),
                entry.image.?,
                entry.tracks,
                scratch,
            ) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return .{ .lost = .{ .disc = @intCast(number), .reason = err } },
            };
        }

        kept = true;

        return .{ .ready = discs };
    }

    fn checkDisc(
        self: *const Store,
        number: u8,
        item: Item,
        tracks_item: ?Item,
        scratch: []u8,
    ) !Disc {
        std.debug.assert(number == 1 or number == 2);
        std.debug.assert(scratch.len >= image.raw_sector_size);

        const source = try image.FileSource.open(self.io, Dir.cwd(), item.path);
        defer source.close();
        if (source.len != item.size) return error.ImageChanged;

        var tracks: ?image.Tracks = null;

        if (tracks_item) |list| {
            const loaded = try self.loadTracks(list.path, item.path, source.len);
            if (loaded.size != list.size) return error.TrackListChanged;

            tracks = loaded.tracks;
        }

        const disc = try image.Image.open(.{ .file = source }, tracks, scratch);
        if (try discNumber(disc.label()) != number) return error.ImageChanged;

        var buffer: [64]u8 = undefined;

        for (requiredNames(number)) |names| for (names) |file| {
            _ = try disc.find(try discFilePath(&buffer, file), scratch);
        };

        return .{ .image = item.path, .tracks = tracks };
    }

    /// Reads the `.mds` or `.cue` file at `path`, which belongs to the image
    /// at `image_path` of `image_size` bytes.
    fn loadTracks(
        self: *const Store,
        path: []const u8,
        image_path: []const u8,
        image_size: u64,
    ) !struct { tracks: image.Tracks, size: u64 } {
        const kind = try fileKind(path);
        const limit: usize = switch (kind) {
            .mds => image.max_mds_size,
            .cue => image.max_cue_size,
            .demo, .iso, .bin, .mdf => return error.UnsupportedDiscFormat,
        };
        const bytes = try self.readTrackList(path, limit);
        defer self.a.free(bytes);
        const tracks = if (kind == .mds)
            try image.parseMds(bytes, image_size)
        else
            try image.parseCue(bytes, std.fs.path.basename(image_path), image_size);

        return .{ .tracks = tracks, .size = bytes.len };
    }

    /// Reads a whole track list through the image reader's file source, as
    /// in the browser it lies in the page's storage next to its image.
    fn readTrackList(self: *const Store, path: []const u8, limit: usize) ![]u8 {
        const source = try image.FileSource.open(self.io, Dir.cwd(), path);
        defer source.close();
        if (source.len > limit) return error.TrackListTooLarge;

        const bytes = try self.a.alloc(u8, @intCast(source.len));
        errdefer self.a.free(bytes);
        const whole: image.Source = .{ .file = source };

        try whole.readAt(0, bytes);

        return bytes;
    }

    /// The image and track list paths that the retail records name, one a
    /// line: the finished install's and those of discs added toward a new
    /// one. The browser keeps these files and lets go of every other image
    /// it was given. The caller owns the text.
    pub fn recordedFiles(self: *const Store, a: A) ![]u8 {
        var out = std.Io.Writer.Allocating.init(a);
        errdefer out.deinit();
        const records = [_][]const u8{
            "retail/installed.txt",
            "retail-pending/disc1.txt",
            "retail-pending/disc2.txt",
        };

        for (records) |name| {
            const text = self.root.readFileAlloc(
                self.io,
                name,
                a,
                .limited(32 * 1024),
            ) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };

            defer a.free(text);
            var lines = std.mem.tokenizeScalar(u8, text, '\n');

            while (lines.next()) |text_line| if (Line.parse(text_line)) |line| {
                try out.writer.print("{s}\n", .{line.item.path});
            };
        }

        return out.toOwnedSlice();
    }

    fn demoInstalledAt(self: *const Store, directory: []const u8) !bool {
        const name = try std.fmt.allocPrint(self.a, "{s}/installed.txt", .{directory});
        defer self.a.free(name);
        const text = self.root.readFileAlloc(
            self.io,
            name,
            self.a,
            .limited(32 * 1024),
        ) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };

        defer self.a.free(text);
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        if (!std.mem.eql(u8, lines.next() orelse return false, assets_header)) return false;

        var seen: u32 = 0;

        while (lines.next()) |line| {
            if (line.len < 66 or line[64] != ' ') return false;

            const relative = line[65..];
            const index = demoIndex(relative) orelse return false;
            const bit = @as(u32, 1) << index;
            if (seen & bit != 0) return false;

            seen |= bit;

            const path = try std.fs.path.join(self.a, &.{ directory, relative });
            defer self.a.free(path);
            const data = self.root.readFileAlloc(
                self.io,
                path,
                self.a,
                .limited(512 * 1024 * 1024),
            ) catch |err| switch (err) {
                error.FileNotFound => return false,
                else => return err,
            };

            defer self.a.free(data);
            if (!std.mem.eql(u8, &media.hash(data), line[0..64])) return false;
        }

        // Older installs also list the archive under the full game's other
        // archive names; the game no longer needs them.
        const archive_bit: u32 = 1;
        const movie_bits: u32 = ((1 << demo_movies.len) - 1) << archives.len;

        return seen & (archive_bit | movie_bits) == archive_bit | movie_bits;
    }

    fn demoIndex(path: []const u8) ?u5 {
        const prefix = "OUTLAWS_CD1/OUTLAWS/";
        if (!std.mem.startsWith(u8, path, prefix)) return null;

        const name = path[prefix.len..];

        for (archives, 0..) |archive, i| if (std.mem.eql(u8, name, archive)) return @intCast(i);

        for (demo_movies, 0..) |movie, i| if (std.mem.eql(
            u8,
            name,
            movie,
        )) return @intCast(archives.len + i);

        return null;
    }

    fn add(
        self: *const Store,
        stage: Dir,
        manifest: *std.Io.Writer.Allocating,
        path: []const u8,
        data: []const u8,
    ) !void {
        if (std.fs.path.dirname(path)) |parent| try stage.createDirPath(self.io, parent);
        try stage.writeFile(self.io, .{ .sub_path = path, .data = data });
        try manifest.writer.print("{s} {s}\n", .{ media.hash(data), path });
    }

    fn publish(self: *const Store, stage: []const u8, kind: Kind, manifest: []const u8) !void {
        var directory = try self.root.openDir(self.io, stage, .{});
        defer directory.close(self.io);

        try directory.writeFile(self.io, .{ .sub_path = "installed.txt", .data = manifest });
        if (!try self.installedAt(stage, kind)) return error.InvalidStagedInstallation;
        // Only replace an incomplete/corrupt installation. A complete retail
        // install is never modified by the demo or a failed disc import.
        if (try self.installed(kind)) {
            try self.deleteTree(stage);
            return;
        }

        try self.deleteTree(@tagName(kind));
        try self.root.rename(stage, self.root, @tagName(kind), self.io);
    }

    pub fn installDemo(self: *const Store, exe: []const u8) !void {
        const guard = try self.lock();
        defer guard.close(self.io);
        if (exe.len != media.demo_size or !std.mem.eql(
            u8,
            &media.hash(exe),
            media.demo_hash,
        )) return error.DemoIntegrityCheckFailed;

        const stage = "demo-staging";

        try self.deleteTree(stage);

        var directory = try self.root.createDirPathOpen(self.io, stage, .{});
        defer directory.close(self.io);
        defer self.deleteTree(stage) catch {};
        var manifest = std.Io.Writer.Allocating.init(self.a);
        defer manifest.deinit();

        try manifest.writer.writeAll(assets_header ++ "\n");

        for ([_][]const u8{ "OUTLAWS.LAB", "START.SAN", "END.SAN" }) |name| {
            const data = try media.demoAsset(self.a, exe, name);
            defer self.a.free(data);

            if (std.mem.endsWith(
                u8,
                name,
                ".LAB",
            )) try media.validateLab(data) else try media.validateMovie(data);

            const path = try std.fs.path.join(self.a, &.{ "OUTLAWS_CD1/OUTLAWS", name });
            defer self.a.free(path);

            // The demo's one archive holds what the full game keeps in
            // several; the game opens it under every archive name.
            try self.add(directory, &manifest, path, data);
        }

        try self.publish(stage, .demo, manifest.written());
    }

    pub const ImportResult = enum { need_disc_1, need_disc_2, complete, demo };

    /// Adds the files of one drop or one choice: the demo's `.exe`, or disc
    /// images, each with the `.mds` or `.cue` file of the same name if one
    /// came with it. A track list without its image is refused.
    pub fn importFiles(self: *const Store, paths: []const []const u8) !ImportResult {
        if (paths.len == 0 or paths.len > max_import_files) return error.UnsupportedFileCount;

        var images: usize = 0;

        for (paths) |path| switch (try fileKind(path)) {
            .demo => {},
            .iso, .bin, .mdf => images += 1,
            .cue, .mds => if (try findPartner(paths, path) == null) return error.TrackListWithoutImage,
        };

        var result: ?ImportResult = null;

        for (paths) |path| if (try fileKind(path) == .demo) {
            try self.importDemo(path);
            result = .demo;
        };

        if (images > 0) result = try self.importDiscs(paths);

        // Every file was a demo, an image, or a track list with its image.
        std.debug.assert(result != null);
        return result.?;
    }

    fn importDemo(self: *const Store, path: []const u8) !void {
        const bytes = try Dir.cwd().readFileAlloc(
            self.io,
            path,
            self.a,
            .limited(media.demo_size + 1),
        );

        defer self.a.free(bytes);

        try self.installDemo(bytes);
    }

    fn importDiscs(self: *const Store, paths: []const []const u8) !ImportResult {
        std.debug.assert(paths.len > 0 and paths.len <= max_import_files);

        const guard = try self.lock();
        defer guard.close(self.io);

        for (paths) |path| switch (try fileKind(path)) {
            .iso, .bin, .mdf => try self.stageDisc(path, try findPartner(paths, path)),
            .demo, .cue, .mds => {},
        };

        return self.publishDiscs();
    }

    /// `path` as a full path, which stays right when the working folder changes.
    fn fullPath(self: *const Store, path: []const u8) ![]u8 {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const found = if (std.fs.path.isAbsolute(path))
            path
        else
            buffer[0..try Dir.cwd().realPathFile(self.io, path, &buffer)];
        const full = try self.a.dupe(u8, found);
        errdefer self.a.free(full);

        // The install record keeps one path a line.
        if (std.mem.indexOfAny(u8, full, "\r\n") != null) return error.UnsupportedFileName;

        return full;
    }

    /// Checks one disc's files inside its image and records the image in
    /// `retail-pending`; nothing is copied.
    fn stageDisc(self: *const Store, path: []const u8, tracks_path: ?[]const u8) !void {
        const image_path = try self.fullPath(path);
        defer self.a.free(image_path);
        const tracks_file = if (tracks_path) |list| try self.fullPath(list) else null;
        defer if (tracks_file) |list| self.a.free(list);
        const source = try image.FileSource.open(self.io, Dir.cwd(), image_path);
        defer source.close();
        const tracks = if (tracks_file) |list| try self.loadTracks(list, image_path, source.len) else null;
        const scratch = try self.a.alloc(u8, scratch_sectors * image.raw_sector_size);
        defer self.a.free(scratch);
        const disc = try image.Image.open(
            .{ .file = source },
            if (tracks) |t| t.tracks else null,
            scratch,
        );

        const number = try discNumber(disc.label());

        try self.checkContents(&disc, number, scratch);

        var record = std.Io.Writer.Allocating.init(self.a);
        defer record.deinit();

        try writeItem(&record.writer, "image", number, .{ .size = source.len, .path = image_path });

        if (tracks) |t| try writeItem(
            &record.writer,
            "tracks",
            number,
            .{ .size = t.size, .path = tracks_file.? },
        );

        var staged: [32]u8 = undefined;
        var final: [32]u8 = undefined;
        const staged_name = try std.fmt.bufPrint(&staged, "retail-pending/disc{d}.new", .{number});
        const final_name = try std.fmt.bufPrint(&final, "retail-pending/disc{d}.txt", .{number});

        try self.root.createDirPath(self.io, "retail-pending");
        try self.root.writeFile(self.io, .{ .sub_path = staged_name, .data = record.written() });
        try self.root.rename(staged_name, self.root, final_name, self.io);
    }

    /// The archives must be the supported retail revision; the movies must
    /// be movies the game can play. Each is read a piece at a time, as the
    /// largest is bigger than the installer's memory.
    fn checkContents(
        self: *const Store,
        disc: *const image.Image,
        number: u8,
        scratch: []u8,
    ) !void {
        var buffer: [64]u8 = undefined;
        const chunk = try self.a.alloc(u8, scratch_sectors * image.sector_size);
        defer self.a.free(chunk);

        // The hash names the exact supported file, so it also has the layout
        // `media.validateLab` checks for the demo.
        for (archives, 0..) |name, i| {
            const extent = try findImageFile(disc, try discFilePath(&buffer, name), scratch);

            if (!std.mem.eql(
                u8,
                &try hashImageFile(disc, extent, chunk, scratch),
                retailHash(i, number),
            )) return error.UnsupportedRetailAssetRevision;
        }

        for (movies[number - 1]) |name| {
            const extent = try findImageFile(disc, try discFilePath(&buffer, name), scratch);
            var head: [media.movie_head_size]u8 = undefined;
            if (extent.size < head.len) return error.MalformedMovie;

            try disc.read(extent, 0, &head, scratch);
            try media.validateMovieStart(&head, extent.size);
        }
    }

    /// Publishes the retail install once both discs are recorded.
    fn publishDiscs(self: *const Store) !ImportResult {
        var complete = std.Io.Writer.Allocating.init(self.a);
        defer complete.deinit();

        try complete.writer.writeAll(images_header ++ "\n");

        for (1..3) |number| {
            var buffer: [32]u8 = undefined;
            const name = try std.fmt.bufPrint(&buffer, "retail-pending/disc{d}.txt", .{number});
            const text = self.root.readFileAlloc(
                self.io,
                name,
                self.a,
                .limited(16 * 1024),
            ) catch |err| switch (err) {
                error.FileNotFound => return if (number == 1) .need_disc_1 else .need_disc_2,
                else => return err,
            };

            defer self.a.free(text);

            try complete.writer.writeAll(text);
        }

        try self.publish("retail-pending", .retail, complete.written());
        if (!try self.installed(.retail)) return error.InvalidStagedDisc;

        return .complete;
    }

    pub fn downloadDemo(self: *const Store) !void {
        var client = std.http.Client{ .allocator = self.a, .io = self.io };
        defer client.deinit();
        const bytes = try self.a.alloc(u8, media.demo_size);
        defer self.a.free(bytes);
        var output = std.Io.Writer.fixed(bytes);
        const result = try client.fetch(.{
            .location = .{ .url = media.demo_url },
            .response_writer = &output,
        });

        if (result.status != .ok) return error.DemoDownloadFailed;

        try self.installDemo(output.buffered());
    }
};

test "an image pairs with the track list of the same name" {
    const paths = [_][]const u8{ "a/CD1.mdf", "b/cd1.MDS", "c/CD2.bin", "c/CD2.cue", "d/CD3.iso" };

    try std.testing.expectEqualStrings("b/cd1.MDS", (try findPartner(&paths, "a/CD1.mdf")).?);
    try std.testing.expectEqualStrings("a/CD1.mdf", (try findPartner(&paths, "b/cd1.MDS")).?);
    try std.testing.expectEqualStrings("c/CD2.cue", (try findPartner(&paths, "c/CD2.bin")).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try findPartner(&paths, "d/CD3.iso"));
    try std.testing.expectEqual(@as(?[]const u8, null), try findPartner(paths[2..], "a/CD1.mdf"));
    try std.testing.expectError(error.UnsupportedDiscFormat, fileKind("x/CD1.nrg"));
    try std.testing.expectError(
        error.SeveralFilesWithOneName,
        findPartner(&.{ "a/CD1.mdf", "a/CD1.mds", "b/CD1.mds" }, "a/CD1.mdf"),
    );
}

test "an install record needs an image for both discs and one line of each kind" {
    const good = images_header ++ "\nimage 1 100 /x/my disc 1.mdf\ntracks 1 10 /x/my disc 1.mds\nimage 2 200 /x/2.iso\n";
    const record = Record.parse(good).?;

    try std.testing.expectEqualStrings("/x/my disc 1.mdf", record.discs[0].image.?.path);
    try std.testing.expectEqual(@as(u64, 10), record.discs[0].tracks.?.size);
    try std.testing.expectEqual(@as(?Item, null), record.discs[1].tracks);
    try std.testing.expectEqual(
        @as(?Record, null),
        Record.parse(images_header ++ "\nimage 1 100 /x/1.mdf\n"),
    );

    try std.testing.expectEqual(
        @as(?Record, null),
        Record.parse(assets_header ++ "\nimage 1 1 /a\nimage 2 1 /b\n"),
    );

    try std.testing.expectEqual(@as(?Record, null), Record.parse(good ++ "image 2 1 /c\n"));
    try std.testing.expectEqual(@as(?Record, null), Record.parse(good ++ "image 3 1 /c\n"));
    try std.testing.expectEqual(@as(?Record, null), Record.parse(good ++ "movie 2 1 /c\n"));
}

test "the recorded files are the install's and the added discs', without the header" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var store = try Store.init(a, io, path);
    defer store.deinit();

    const none = try store.recordedFiles(a);
    defer a.free(none);

    try std.testing.expectEqualStrings("", none);

    try tmp.dir.createDirPath(io, "retail");
    try tmp.dir.createDirPath(io, "retail-pending");
    try tmp.dir.writeFile(io, .{
        .sub_path = "retail/installed.txt",
        .data = images_header ++ "\nimage 1 10 /opfs/discs/1/A B.mdf\ntracks 1 5 /opfs/discs/1/A B.mds\nimage 2 10 /c.iso\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "retail-pending/disc2.txt", .data = "image 2 10 /opfs/discs/2/d.bin\n" });

    const kept = try store.recordedFiles(a);
    defer a.free(kept);

    try std.testing.expectEqualStrings(
        "/opfs/discs/1/A B.mdf\n/opfs/discs/1/A B.mds\n/c.iso\n/opfs/discs/2/d.bin\n",
        kept,
    );
}
