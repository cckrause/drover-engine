//! The shared store for archive entries: one block reserved at startup and
//! filled from both ends like an arena.
//!
//! The bottom end holds bytes kept for the whole run. The top end holds the
//! level's kept bytes and bytes borrowed only until they are parsed. Nothing
//! is thrown out to make room: a full block is an error.

const builtin = @import("builtin");
const std = @import("std");

const lab = @import("../assets/lab.zig");

const ResourceStore = @This();

io: std.Io,
block: []u8,
/// End of the run's kept bytes; grows up.
low: usize = 0,
/// Start of the level's kept and borrowed bytes; grows down.
high: usize,
/// Run records grow up from the front, level records down from the back.
records: []Record,
run_records: usize = 0,
level_records: usize = 0,
level_open: bool = false,
borrows: [max_borrows]Span = undefined,
borrow_count: usize = 0,
mounts: [slot_count]Mount = @splat(.{}),
/// The most the block has held at once.
peak_bytes: usize = 0,

pub const Slot = enum(u4) {
    system_1,
    system_2,
    geometry,
    textures,
    objects,
    weapons,
    sounds_1,
    sounds_2,
    /// Patches are searched before every other archive, `patch_1` first.
    patch_1,
    patch_2,
};

pub const Lifetime = enum { run, level };

pub const Options = struct { block_bytes: usize, records: usize };

/// The largest shipped directory is 31,856 bytes (OLTAUNT.LAB, 1,236 entries).
pub const max_directory_bytes = 32 * 1024;

/// The deepest the engine nests borrows is a model and one of its textures.
pub const max_borrows = 8;

const slot_count = @typeInfo(Slot).@"enum".fields.len;
const max_entries = (max_directory_bytes - lab.header_bytes) / 16;
const no_record = std.math.maxInt(u16);

pub const Record = struct {
    slot: Slot,
    generation: u32,
    index: u16,
    start: u32,
    len: u32,
};

const Span = struct { start: usize, len: usize, live: bool };

const Mount = struct {
    file: ?std.Io.File = null,
    /// Changes on every remount, so records of an older file never match.
    generation: u32 = 0,
    directory: lab.Directory = .{ .records = "", .strings = "" },
    directory_bytes: [max_directory_bytes]u8 = undefined,
    kept: [max_entries]u16 = @splat(no_record),
    path: [std.fs.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
};

const Found = struct { slot: Slot, entry: lab.Entry };

pub fn create(allocator: std.mem.Allocator, io: std.Io, options: Options) !*ResourceStore {
    std.debug.assert(options.records <= no_record);
    std.debug.assert(options.block_bytes <= std.math.maxInt(u32));

    const self = try allocator.create(ResourceStore);
    errdefer allocator.destroy(self);
    const block = try allocator.alloc(u8, options.block_bytes);
    errdefer allocator.free(block);
    const records = try allocator.alloc(Record, options.records);

    self.* = .{ .io = io, .block = block, .high = block.len, .records = records };

    return self;
}

pub fn destroy(self: *ResourceStore, allocator: std.mem.Allocator) void {
    std.debug.assert(self.liveBorrows() == 0);

    for (std.enums.values(Slot)) |slot| self.unmount(slot);

    allocator.free(self.records);
    allocator.free(self.block);
    allocator.destroy(self);
}

/// Opens the archive at `path` into `slot` and reads its directory. Bytes
/// kept from the slot's previous file stay valid until their lifetime ends.
pub fn mount(self: *ResourceStore, slot: Slot, path: []const u8) !void {
    const target = &self.mounts[@intFromEnum(slot)];
    if (target.file != null and std.mem.eql(u8, target.path[0..target.path_len], path)) return;
    if (path.len > target.path.len) return error.NameTooLong;

    self.unmount(slot);

    const file = try std.Io.Dir.cwd().openFile(self.io, path, .{});
    errdefer file.close(self.io);

    var header_bytes: [lab.header_bytes]u8 = undefined;
    if (try file.readPositionalAll(self.io, &header_bytes, 0) != header_bytes.len)
        return error.TruncatedArchive;

    const header = try lab.Header.parse(&header_bytes);
    const directory_len = header.directoryBytes();
    if (directory_len > max_directory_bytes) return error.ArchiveDirectoryTooLarge;

    const directory_bytes = target.directory_bytes[0..@intCast(directory_len)];
    if (try file.readPositionalAll(self.io, directory_bytes, 0) != directory_bytes.len)
        return error.TruncatedArchive;

    target.directory = try lab.Directory.parse(directory_bytes, try file.length(self.io));
    target.file = file;

    @memcpy(target.path[0..path.len], path);
    target.path_len = path.len;
}

pub fn unmount(self: *ResourceStore, slot: Slot) void {
    const target = &self.mounts[@intFromEnum(slot)];

    if (target.file) |file| file.close(self.io);

    target.file = null;
    target.generation +%= 1;
    target.directory = .{ .records = "", .strings = "" };
    target.path_len = 0;

    @memset(&target.kept, no_record);
}

pub fn isMounted(self: *const ResourceStore, slot: Slot) bool {
    return self.mounts[@intFromEnum(slot)].file != null;
}

pub fn archive(self: *ResourceStore, slot: Slot) Archive {
    return .{ .store = self, .slot = slot };
}

/// Starts the level's part of the top end. Only one level is open at a time:
/// the previous level must have ended before the next one loads.
pub fn beginLevel(self: *ResourceStore) !void {
    if (self.level_open) return error.LevelResourcesAlreadyOpen;

    std.debug.assert(self.level_records == 0);
    self.level_open = true;
}

/// Drops everything the level kept, and the space of borrows that were
/// released while a level keep sat below them.
pub fn endLevel(self: *ResourceStore) void {
    std.debug.assert(self.liveBorrows() == 0);

    for (self.records[self.records.len - self.level_records ..]) |record| {
        const owner = &self.mounts[@intFromEnum(record.slot)];
        const ref = &owner.kept[record.index];

        if (owner.generation == record.generation and ref.* != no_record and
            ref.* >= self.records.len - self.level_records) ref.* = no_record;
    }

    @memset(self.block[self.high..], undefined);

    self.high = self.block.len;
    self.level_records = 0;
    self.borrow_count = 0;
    self.level_open = false;
}

/// Working space for a decoder, taken from the top end like a borrow and
/// given back with `release`.
pub fn scratch(self: *ResourceStore, size: usize) !Scratch {
    std.debug.assert(size > 0);
    if (self.borrow_count == max_borrows) return error.TooManyBorrowedResources;

    const start = try self.reserve(size, .level);

    self.borrows[self.borrow_count] = .{ .start = start, .len = size, .live = true };
    self.borrow_count += 1;
    std.debug.assert(self.high == start);

    return .{ .store = self, .span = self.borrow_count - 1, .bytes = self.block[start..][0..size] };
}

pub fn freeBytes(self: *const ResourceStore) usize {
    return self.high - self.low;
}

fn liveBorrows(self: *const ResourceStore) usize {
    var count: usize = 0;

    for (self.borrows[0..self.borrow_count]) |span| count += @intFromBool(span.live);

    return count;
}

fn search(self: *const ResourceStore, slot: Slot, name: []const u8, resource_type: u32) !?Found {
    if (!self.isMounted(slot)) return error.ArchiveNotMounted;

    for ([_]Slot{ .patch_1, .patch_2, slot }) |candidate| {
        const directory = self.mounts[@intFromEnum(candidate)].directory;

        if (try directory.find(name, resource_type)) |entry|
            return .{ .slot = candidate, .entry = entry };
    }

    return null;
}

/// The bytes already kept for `found`, if any are and they last long enough.
fn keptBytes(self: *const ResourceStore, found: Found, lifetime: Lifetime) ?[]const u8 {
    const ref = self.mounts[@intFromEnum(found.slot)].kept[found.entry.index];
    if (ref == no_record) return null;

    const is_run = ref < self.run_records;
    if (lifetime == .run and !is_run) return null;

    const record = self.records[ref];

    return self.block[record.start..][0..record.len];
}

fn keep(
    self: *ResourceStore,
    slot: Slot,
    name: []const u8,
    resource_type: u32,
    lifetime: Lifetime,
) ![]const u8 {
    const found = try self.search(slot, name, resource_type) orelse return error.ResourceNotFound;

    return self.keepFound(found, lifetime);
}

fn keepFound(self: *ResourceStore, found: Found, lifetime: Lifetime) ![]const u8 {
    if (self.keptBytes(found, lifetime)) |bytes| return bytes;
    if (lifetime == .level and !self.level_open) return error.NoLevelResourcesOpen;
    if (self.run_records + self.level_records == self.records.len) return error.ResourceRecordsFull;

    const size: usize = found.entry.size;
    const start = try self.reserve(size, lifetime);
    errdefer self.unreserve(start, size, lifetime);

    try self.readEntry(found, self.block[start..][0..size]);

    const ref = switch (lifetime) {
        .run => self.run_records,
        .level => self.records.len - self.level_records - 1,
    };

    switch (lifetime) {
        .run => self.run_records += 1,
        .level => self.level_records += 1,
    }

    self.records[ref] = .{
        .slot = found.slot,
        .generation = self.mounts[@intFromEnum(found.slot)].generation,
        .index = @intCast(found.entry.index),
        .start = @intCast(start),
        .len = @intCast(size),
    };

    self.mounts[@intFromEnum(found.slot)].kept[found.entry.index] = @intCast(ref);

    return self.block[start..][0..size];
}

fn borrow(self: *ResourceStore, slot: Slot, name: []const u8, resource_type: u32) !Borrowed {
    const found = try self.search(slot, name, resource_type) orelse return error.ResourceNotFound;
    if (self.keptBytes(
        found,
        .level,
    )) |bytes| return .{ .store = self, .span = null, .bytes = bytes };

    if (self.borrow_count == max_borrows) return error.TooManyBorrowedResources;

    const size: usize = found.entry.size;
    const start = try self.reserve(size, .level);
    errdefer self.unreserve(start, size, .level);

    try self.readEntry(found, self.block[start..][0..size]);

    self.borrows[self.borrow_count] = .{ .start = start, .len = size, .live = true };
    self.borrow_count += 1;

    return .{ .store = self, .span = self.borrow_count - 1, .bytes = self.block[start..][0..size] };
}

fn reserve(self: *ResourceStore, size: usize, lifetime: Lifetime) !usize {
    if (size > self.freeBytes()) return error.ResourceStoreFull;

    switch (lifetime) {
        .run => self.low += size,
        .level => self.high -= size,
    }

    self.peak_bytes = @max(self.peak_bytes, self.block.len - self.freeBytes());

    return switch (lifetime) {
        .run => self.low - size,
        .level => self.high,
    };
}

/// Gives back the space of a read that failed; nothing was placed after it.
fn unreserve(self: *ResourceStore, start: usize, size: usize, lifetime: Lifetime) void {
    switch (lifetime) {
        .run => {
            std.debug.assert(self.low == start + size);
            self.low = start;
        },
        .level => {
            std.debug.assert(self.high == start);
            self.high += size;
        },
    }
}

fn readEntry(self: *const ResourceStore, found: Found, destination: []u8) !void {
    std.debug.assert(destination.len == found.entry.size);

    const file = self.mounts[@intFromEnum(found.slot)].file.?;
    if (try file.readPositionalAll(self.io, destination, found.entry.offset) != destination.len)
        return error.TruncatedArchive;
}

/// Marks a borrow released and gives back every released borrow on top of the
/// top end. A borrow with a level keep below it waits for the level's end.
fn releaseBorrow(self: *ResourceStore, span: usize) void {
    std.debug.assert(span < self.borrow_count and self.borrows[span].live);

    self.borrows[span].live = false;

    while (self.borrow_count > 0) {
        const top = self.borrows[self.borrow_count - 1];

        if (top.live) break;

        if (top.start == self.high) {
            @memset(self.block[top.start..][0..top.len], undefined);
            self.high += top.len;
        }

        self.borrow_count -= 1;
    }
}

/// One mounted archive, with the patches searched before it.
pub const Archive = struct {
    store: *ResourceStore,
    slot: Slot,

    /// Reads the entry once and keeps it: for the whole run, or until the
    /// level ends. Asking again returns the same bytes.
    pub fn keep(
        self: Archive,
        name: []const u8,
        resource_type: u32,
        lifetime: Lifetime,
    ) ![]const u8 {
        return self.store.keep(self.slot, name, resource_type, lifetime);
    }

    /// Kept until the open level ends. With no level open (a test or tool
    /// that parses one file) it is kept for the run instead.
    pub fn keepForLevel(self: Archive, name: []const u8, resource_type: u32) ![]const u8 {
        const lifetime: Lifetime = if (self.store.level_open) .level else .run;

        return self.store.keep(self.slot, name, resource_type, lifetime);
    }

    /// Reads the entry for a short use; release it once it is parsed.
    pub fn borrow(self: Archive, name: []const u8, resource_type: u32) !Borrowed {
        return self.store.borrow(self.slot, name, resource_type);
    }

    /// Borrows the entry just long enough for `parseFn(args..., bytes)`. Only
    /// for parsers that copy everything they keep.
    pub fn parsed(
        self: Archive,
        name: []const u8,
        resource_type: u32,
        comptime parseFn: anytype,
        args: anytype,
    ) !Parsed(parseFn) {
        const raw = try self.borrow(name, resource_type);
        defer raw.release();

        return @call(.auto, parseFn, args ++ .{raw.bytes});
    }

    pub fn contains(self: Archive, name: []const u8, resource_type: u32) !bool {
        return try self.store.search(self.slot, name, resource_type) != null;
    }

    /// This archive's own entries, without the patches. Names stay valid
    /// until the slot is mounted again.
    pub fn directory(self: Archive) lab.Directory {
        return self.store.mounts[@intFromEnum(self.slot)].directory;
    }

    /// The mounted patches, in the order they are searched.
    pub fn patches(self: Archive, buffer: *[2]Archive) []const Archive {
        var count: usize = 0;

        for ([_]Slot{ .patch_1, .patch_2 }) |slot| if (self.store.isMounted(slot)) {
            buffer[count] = self.store.archive(slot);
            count += 1;
        };

        return buffer[0..count];
    }

    /// Tests only: this archive's own entry, without the patches, by its
    /// place in the directory. Kept until the store is destroyed.
    pub fn findEntry(self: Archive, entry: lab.Entry) ![]const u8 {
        if (!builtin.is_test) @compileError("findEntry keeps entries for the whole run");

        return self.store.keepFound(.{ .slot = self.slot, .entry = entry }, .run);
    }

    /// Tests only: the entry stays kept until the store is destroyed.
    pub fn find(self: Archive, name: []const u8, resource_type: u32) ![]const u8 {
        if (!builtin.is_test) @compileError(
            "find keeps entries for the whole run; use keep or borrow",
        );

        return self.store.keep(self.slot, name, resource_type, .run);
    }
};

fn Parsed(comptime parseFn: anytype) type {
    const Return = @typeInfo(@TypeOf(parseFn)).@"fn".return_type.?;

    return switch (@typeInfo(Return)) {
        .error_union => |result| result.payload,
        else => Return,
    };
}

pub const Scratch = struct {
    store: *ResourceStore,
    span: usize,
    bytes: []u8,

    pub fn release(self: Scratch) void {
        self.store.releaseBorrow(self.span);
    }
};

pub const Borrowed = struct {
    store: *ResourceStore,
    /// Null when the bytes were already kept and nothing was read.
    span: ?usize,
    bytes: []const u8,

    pub fn release(self: Borrowed) void {
        if (self.span) |span| self.store.releaseBorrow(span);
    }
};

const TestArchive = struct {
    entries: []const struct { name: []const u8, bytes: []const u8 },
};

fn writeTestArchive(dir: std.Io.Dir, path: []const u8, contents: TestArchive) !void {
    var buffer: [512]u8 = @splat(0);
    var strings: usize = 0;

    for (contents.entries) |entry| strings += entry.name.len + 1;

    const records_end = lab.header_bytes + contents.entries.len * 16;
    var name_cursor: usize = records_end;
    var data_cursor: usize = records_end + strings;

    @memcpy(buffer[0..4], "LABN");

    std.mem.writeInt(u32, buffer[8..12], @intCast(contents.entries.len), .little);
    std.mem.writeInt(u32, buffer[12..16], @intCast(strings), .little);

    for (contents.entries, 0..) |entry, index| {
        const record = buffer[lab.header_bytes + index * 16 ..][0..16];

        std.mem.writeInt(u32, record[0..4], @intCast(name_cursor - records_end), .little);
        std.mem.writeInt(u32, record[4..8], @intCast(data_cursor), .little);
        std.mem.writeInt(u32, record[8..12], @intCast(entry.bytes.len), .little);

        @memcpy(buffer[name_cursor..][0..entry.name.len], entry.name);
        @memcpy(buffer[data_cursor..][0..entry.bytes.len], entry.bytes);

        name_cursor += entry.name.len + 1;
        data_cursor += entry.bytes.len;
    }

    try dir.writeFile(std.testing.io, .{ .sub_path = path, .data = buffer[0..data_cursor] });
}

fn testStore(tmp: *std.testing.TmpDir, block_bytes: usize) !*ResourceStore {
    try writeTestArchive(tmp.dir, "base.lab", .{ .entries = &.{
        .{ .name = "a.txt", .bytes = "base a" },
        .{ .name = "b.txt", .bytes = "base b" },
        .{ .name = "big.txt", .bytes = "0123456789" },
    } });

    try writeTestArchive(
        tmp.dir,
        "patch.lab",
        .{ .entries = &.{.{ .name = "A.TXT", .bytes = "patched" }} },
    );

    try writeTestArchive(
        tmp.dir,
        "other.lab",
        .{ .entries = &.{.{ .name = "a.txt", .bytes = "other" }} },
    );

    const store = try create(
        std.testing.allocator,
        std.testing.io,
        .{ .block_bytes = block_bytes, .records = 4 },
    );

    errdefer store.destroy(std.testing.allocator);
    var path: [std.fs.max_path_bytes]u8 = undefined;

    try store.mount(.system_1, try tmpPath(tmp, &path, "base.lab"));

    return store;
}

fn tmpPath(tmp: *std.testing.TmpDir, buffer: []u8, name: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, ".zig-cache/tmp/{s}/{s}", .{ &tmp.sub_path, name });
}

test "patches are searched first and kept bytes are read once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try testStore(&tmp, 64);
    defer store.destroy(std.testing.allocator);
    const system = store.archive(.system_1);

    try std.testing.expectEqualStrings("base a", try system.keep("A.TXT", 0, .run));

    var path: [std.fs.max_path_bytes]u8 = undefined;
    try store.mount(.patch_1, try tmpPath(&tmp, &path, "patch.lab"));

    const patched = try system.keep("a.txt", 0, .run);

    try std.testing.expectEqualStrings("patched", patched);
    try std.testing.expectEqual(patched.ptr, (try system.keep("A.TXT", 0, .run)).ptr);
    try std.testing.expectEqualStrings("base b", try system.keep("b.txt", 0, .run));
    try std.testing.expectEqual(@as(usize, 6 + 7 + 6), store.low);
    try std.testing.expectError(error.ResourceNotFound, system.keep("c.txt", 0, .run));
    try std.testing.expectError(
        error.ArchiveNotMounted,
        store.archive(.geometry).keep("a.txt", 0, .run),
    );
}

test "borrowed bytes are given back on release, in any order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try testStore(&tmp, 64);
    defer store.destroy(std.testing.allocator);
    const system = store.archive(.system_1);

    const first = try system.borrow("a.txt", 0);
    const second = try system.borrow("big.txt", 0);

    try std.testing.expectEqualStrings("base a", first.bytes);
    try std.testing.expectEqualStrings("0123456789", second.bytes);

    first.release();
    try std.testing.expectEqual(@as(usize, 64 - 16), store.high);
    second.release();

    try std.testing.expectEqual(@as(usize, 64), store.high);
    try std.testing.expectEqual(@as(usize, 0), store.borrow_count);
}

test "scratch space sits on top of a borrow and both are given back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try testStore(&tmp, 64);
    defer store.destroy(std.testing.allocator);

    const raw = try store.archive(.system_1).borrow("big.txt", 0);
    const space = try store.scratch(20);

    try std.testing.expectEqual(@as(usize, 64 - 10 - 20), store.high);
    @memset(space.bytes, 7);
    try std.testing.expectEqualStrings("0123456789", raw.bytes);
    try std.testing.expectError(error.ResourceStoreFull, store.scratch(64));

    space.release();
    raw.release();

    try std.testing.expectEqual(@as(usize, 64), store.high);
    try std.testing.expectEqual(@as(usize, 0), store.borrow_count);
}

test "level keeps last until the level ends and a full block is refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try testStore(&tmp, 20);
    defer store.destroy(std.testing.allocator);
    const system = store.archive(.system_1);

    try std.testing.expectError(error.NoLevelResourcesOpen, system.keep("a.txt", 0, .level));
    try store.beginLevel();
    try std.testing.expectError(error.LevelResourcesAlreadyOpen, store.beginLevel());

    const kept = try system.keep("a.txt", 0, .level);
    const borrowed = try system.borrow("a.txt", 0);

    try std.testing.expectEqual(kept.ptr, borrowed.bytes.ptr);
    borrowed.release();
    _ = try system.keep("b.txt", 0, .run);

    try std.testing.expectError(error.ResourceStoreFull, system.keep("big.txt", 0, .run));
    try std.testing.expectEqual(@as(usize, 8), store.freeBytes());

    store.endLevel();

    try std.testing.expectEqual(@as(usize, 20), store.high);
    try std.testing.expectEqualStrings("0123456789", try system.keep("big.txt", 0, .run));
}

test "a borrow released below a level keep waits for the level's end" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try testStore(&tmp, 64);
    defer store.destroy(std.testing.allocator);
    const system = store.archive(.system_1);

    try store.beginLevel();

    const parsed = try system.borrow("big.txt", 0);
    _ = try system.keep("a.txt", 0, .level);
    parsed.release();

    try std.testing.expectEqual(@as(usize, 64 - 16), store.high);
    try std.testing.expectEqual(@as(usize, 0), store.borrow_count);

    store.endLevel();
    try std.testing.expectEqual(@as(usize, 64), store.high);
}

test "remounting a slot keeps old bytes and finds the new file's entries" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try testStore(&tmp, 64);
    defer store.destroy(std.testing.allocator);
    const system = store.archive(.system_1);
    const before = try system.keep("a.txt", 0, .run);

    var path: [std.fs.max_path_bytes]u8 = undefined;

    try store.mount(.system_1, try tmpPath(&tmp, &path, "other.lab"));

    try std.testing.expectEqualStrings("base a", before);
    try std.testing.expectEqualStrings("other", try system.keep("a.txt", 0, .run));
    try std.testing.expectEqual(false, try system.contains("b.txt", 0));
    try std.testing.expectError(error.ResourceRecordsFull, blk: {
        _ = try system.keep("a.txt", 0, .run);
        try store.mount(.system_1, try tmpPath(&tmp, &path, "base.lab"));

        _ = try system.keep("b.txt", 0, .run);
        _ = try system.keep("big.txt", 0, .run);

        break :blk system.keep("a.txt", 0, .run);
    });
}
