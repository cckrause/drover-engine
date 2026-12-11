//! The shared store for archive entries: each mounted archive's directory,
//! and the entries read from them.
//!
//! An entry is read straight into the memory of what it belongs to: the run
//! step for the few entries read once at startup, the level step for a
//! level's entries, and the scratch step for bytes borrowed only until they
//! are parsed. Together they may not pass the original game's resource heap:
//! a full store is an error, and nothing is thrown out to make room.

const builtin = @import("builtin");
const std = @import("std");

const item_module = @import("../assets/item.zig");
const lab = @import("../assets/lab.zig");
const Block = @import("../memory/Block.zig");
const GameFiles = @import("GameFiles.zig");
const Scratch = @import("../memory/Scratch.zig");

const ResourceStore = @This();

io: std.Io,
/// Opens the archives, from a folder or from inside the disc images; the
/// images belong to whoever opened them and stay open longer than the store.
files: GameFiles,
/// The raw sectors of an image read pass through here.
sectors: [16 * GameFiles.min_read_buffer]u8 = undefined,
/// Run records grow up from the front, level records down from the back.
records: []Record,
run_records: usize = 0,
level_records: usize = 0,
/// Where run entries go while they are read at startup; null afterwards, so
/// one that was not read then is an error instead of growing the run.
run_memory: ?std.mem.Allocator,
/// The open level's memory, from `beginLevel` until `endLevel`.
level_memory: ?std.mem.Allocator = null,
/// Where the open level's item records go, made on the first item asked for.
level_item_memory: ?std.mem.Allocator = null,
level_items: ?item_module.Store = null,
/// Items asked for with no level open, by tests and tools, kept for the run
/// in its memory. The game only reads items while a level is open.
run_items: ?item_module.Store = null,
scratch: *Scratch,
borrows: [max_borrows]Span = undefined,
borrow_count: usize = 0,
mounts: [slot_count]Mount = @splat(.{}),
/// Bytes the original's resource heap would hold: run and level entries and
/// live borrows.
cap: usize,
held: usize = 0,
/// The most the store has held at once.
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

pub const Options = struct {
    /// What run, level and borrowed entries may hold together.
    cap_bytes: usize,
    records: usize,
    /// Where entries kept for the run go until `endRunEntries`.
    run_memory: std.mem.Allocator,
    /// Lends the memory borrowed entries are read into.
    scratch: *Scratch,
};

/// The largest shipped directory is 31,856 bytes (OLTAUNT.LAB, 1,236 entries).
pub const max_directory_bytes = 32 * 1024;

/// The deepest the engine nests borrows is a model and one of its textures.
pub const max_borrows = 8;

const slot_count = @typeInfo(Slot).@"enum".field_names.len;
const max_entries = (max_directory_bytes - lab.header_bytes) / 16;
const no_record = std.math.maxInt(u16);

pub const Record = struct {
    slot: Slot,
    generation: u32,
    index: u16,
    bytes: []const u8,
};

const Span = struct { bytes: []u8, live: bool };

const Mount = struct {
    file: ?GameFiles.File = null,
    /// Changes on every remount, so records of an older file never match.
    generation: u32 = 0,
    directory: lab.Directory = .{ .records = "", .strings = "" },
    directory_bytes: [max_directory_bytes]u8 = undefined,
    kept: [max_entries]u16 = @splat(no_record),
    path: [std.fs.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
};

const Found = struct { slot: Slot, entry: lab.Entry };

/// The store and its records come from `allocator`; entries go to the
/// memory of what they belong to.
pub fn create(allocator: std.mem.Allocator, files: GameFiles, options: Options) !*ResourceStore {
    std.debug.assert(options.records <= no_record);

    const self = try allocator.create(ResourceStore);
    errdefer allocator.destroy(self);
    const records = try allocator.alloc(Record, options.records);

    self.* = .{
        .io = files.io,
        .files = files,
        .records = records,
        .run_memory = options.run_memory,
        .scratch = options.scratch,
        .cap = options.cap_bytes,
    };

    return self;
}

pub fn destroy(self: *ResourceStore, allocator: std.mem.Allocator) void {
    self.closeFiles();

    allocator.free(self.records);
    allocator.destroy(self);
}

/// Closes every archive file, for a store whose memory goes away with the
/// step it lives in.
pub fn closeFiles(self: *ResourceStore) void {
    std.debug.assert(self.liveBorrows() == 0);

    for (std.enums.values(Slot)) |slot| self.unmount(slot);
}

/// Reads `entries` (each with a `name` and a `resource_type`) from `from`
/// for the whole run. A name a later disc also has is found again by name.
pub fn readRunEntries(self: *ResourceStore, from: Archive, entries: anytype) !void {
    std.debug.assert(from.store == self);

    for (entries) |entry| _ = try self.keep(from.slot, entry.name, entry.resource_type, .run);
}

/// The run's entries are all read: from now on asking for one that was not
/// is an error instead of growing the run.
pub fn endRunEntries(self: *ResourceStore) void {
    self.run_memory = null;
}

/// Opens the archive at `path` into `slot` and reads its directory. Bytes
/// kept from the slot's previous file stay valid until their lifetime ends.
pub fn mount(self: *ResourceStore, slot: Slot, path: []const u8) !void {
    const target = &self.mounts[@backingInt(slot)];
    if (target.file != null and std.mem.eql(u8, target.path[0..target.path_len], path)) return;
    if (path.len > target.path.len) return error.NameTooLong;

    self.unmount(slot);

    const file = try self.files.open(path);
    errdefer file.close();

    var header_bytes: [lab.header_bytes]u8 = undefined;
    if (try file.read(0, &header_bytes, &self.sectors) != header_bytes.len)
        return error.TruncatedArchive;

    const header = try lab.Header.parse(&header_bytes);
    const directory_len = header.directoryBytes();
    if (directory_len > max_directory_bytes) return error.ArchiveDirectoryTooLarge;

    const directory_bytes = target.directory_bytes[0..@intCast(directory_len)];
    if (try file.read(0, directory_bytes, &self.sectors) != directory_bytes.len)
        return error.TruncatedArchive;

    target.directory = try lab.Directory.parse(directory_bytes, try file.length());
    target.file = file;

    @memcpy(target.path[0..path.len], path);
    target.path_len = path.len;
}

pub fn unmount(self: *ResourceStore, slot: Slot) void {
    const target = &self.mounts[@backingInt(slot)];

    if (target.file) |file| file.close();

    target.file = null;
    target.generation +%= 1;
    target.directory = .{ .records = "", .strings = "" };
    target.path_len = 0;

    @memset(&target.kept, no_record);
}

pub fn isMounted(self: *const ResourceStore, slot: Slot) bool {
    return self.mounts[@backingInt(slot)].file != null;
}

pub fn archive(self: *ResourceStore, slot: Slot) Archive {
    return .{ .store = self, .slot = slot };
}

pub const LevelMemory = struct {
    entries: std.mem.Allocator,
    /// The item store and every record parsed for the level.
    items: std.mem.Allocator,
};

/// Starts keeping the level's entries and item records in `memory`, which
/// must outlive `endLevel`. Only one level is open at a time: the previous
/// level must have ended before the next one loads.
pub fn beginLevel(self: *ResourceStore, memory: LevelMemory) !void {
    if (self.level_memory != null) return error.LevelResourcesAlreadyOpen;

    std.debug.assert(self.level_records == 0);
    std.debug.assert(self.level_items == null);
    self.level_memory = memory.entries;
    self.level_item_memory = memory.items;
}

/// The directory entry of each file kept for the open level, in `buffer`.
pub fn levelEntries(self: *const ResourceStore, buffer: []lab.Entry) ![]const lab.Entry {
    const records = self.records[self.records.len - self.level_records ..];
    if (records.len > buffer.len) return error.LevelEntryBufferTooSmall;

    for (records, buffer[0..records.len]) |record, *entry| {
        const owner = &self.mounts[@backingInt(record.slot)];
        if (owner.generation != record.generation) return error.StaleLevelRecord;

        entry.* = try owner.directory.entry(record.index);
    }

    return buffer[0..records.len];
}

/// Forgets everything the level kept; its bytes go with the level's memory.
pub fn endLevel(self: *ResourceStore) void {
    std.debug.assert(self.liveBorrows() == 0);

    for (self.records[self.records.len - self.level_records ..]) |record| {
        const owner = &self.mounts[@backingInt(record.slot)];
        const ref = &owner.kept[record.index];

        if (owner.generation == record.generation and ref.* != no_record and
            ref.* >= self.records.len - self.level_records) ref.* = no_record;

        self.held -= record.bytes.len;
    }

    self.level_records = 0;
    self.level_memory = null;
    self.level_item_memory = null;
    self.level_items = null;
}

/// The item records of the open level, or of the run when no level is open.
fn items(self: *ResourceStore) !*item_module.Store {
    if (self.level_item_memory) |memory| {
        if (self.level_items == null) self.level_items = try item_module.Store.init(memory);

        return &self.level_items.?;
    }

    if (self.run_items == null) self.run_items = try item_module.Store.init(
        self.run_memory orelse return error.ItemReadWithNoLevelOpen,
    );

    return &self.run_items.?;
}

/// Tells apart item records of the archive in `slot`: a remounted slot holds
/// another file, so its mount count is part of it.
fn holderOf(self: *const ResourceStore, slot: Slot) item_module.Store.Holder {
    const generation = self.mounts[@backingInt(slot)].generation;

    return (@as(item_module.Store.Holder, generation) << 8) | @backingInt(slot);
}

pub fn levelOpen(self: *const ResourceStore) bool {
    return self.level_memory != null;
}

/// Working space for a decoder, taken like a borrow and given back with
/// `release`.
pub fn space(self: *ResourceStore, size: usize) !Space {
    std.debug.assert(size > 0);

    const span = try self.takeBorrow(size);

    return .{ .store = self, .span = span, .bytes = self.borrows[span].bytes };
}

pub fn freeBytes(self: *const ResourceStore) usize {
    return self.cap - self.held;
}

fn liveBorrows(self: *const ResourceStore) usize {
    var count: usize = 0;

    for (self.borrows[0..self.borrow_count]) |span| count += @intFromBool(span.live);

    return count;
}

fn search(self: *const ResourceStore, slot: Slot, name: []const u8, resource_type: u32) !?Found {
    if (!self.isMounted(slot)) return error.ArchiveNotMounted;

    for ([_]Slot{ .patch_1, .patch_2, slot }) |candidate| {
        const directory = self.mounts[@backingInt(candidate)].directory;

        if (try directory.find(name, resource_type)) |entry|
            return .{ .slot = candidate, .entry = entry };
    }

    return null;
}

/// The bytes already kept for `found`, if any are and they last long enough.
fn keptBytes(self: *const ResourceStore, found: Found, lifetime: Lifetime) !?[]const u8 {
    const ref = self.mounts[@backingInt(found.slot)].kept[found.entry.index];

    if (ref != no_record) {
        const is_run = ref < self.run_records;

        if (lifetime == .level or is_run) return self.records[ref].bytes;
    }

    return self.runEntryNamed(found);
}

/// A run entry read from another archive under the same name and type, as
/// when the second disc's system archive asks for a font read at startup.
fn runEntryNamed(self: *const ResourceStore, found: Found) !?[]const u8 {
    if (!isSystem(found.slot)) return null;

    const name = found.entry.name;

    for (self.records[0..self.run_records]) |record| {
        const owner = &self.mounts[@backingInt(record.slot)];

        if (!isSystem(record.slot) or owner.generation != record.generation) continue;

        const entry = try owner.directory.entry(record.index);

        if (entry.resource_type == found.entry.resource_type and
            std.ascii.eqlIgnoreCase(entry.name, name)) return record.bytes;
    }

    return null;
}

/// The discs' system archives, which hold the same menu fonts and texts.
fn isSystem(slot: Slot) bool {
    return slot == .system_1 or slot == .system_2;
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
    if (try self.keptBytes(found, lifetime)) |bytes| return bytes;

    const memory = switch (lifetime) {
        .run => self.run_memory orelse return error.RunEntryNotReadAtStartup,
        .level => self.level_memory orelse return error.NoLevelResourcesOpen,
    };

    if (self.run_records + self.level_records == self.records.len) return error.ResourceRecordsFull;

    const size: usize = found.entry.size;

    try self.countAgainstCap(size);
    errdefer self.held -= size;

    const bytes = try memory.alloc(u8, size);
    errdefer memory.free(bytes);

    try self.readEntry(found, bytes);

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
        .generation = self.mounts[@backingInt(found.slot)].generation,
        .index = @intCast(found.entry.index),
        .bytes = bytes,
    };

    self.mounts[@backingInt(found.slot)].kept[found.entry.index] = @intCast(ref);

    return bytes;
}

fn borrow(self: *ResourceStore, slot: Slot, name: []const u8, resource_type: u32) !Borrowed {
    const found = try self.search(slot, name, resource_type) orelse return error.ResourceNotFound;
    if (try self.keptBytes(
        found,
        .level,
    )) |bytes| return .{ .store = self, .span = null, .bytes = bytes };

    const span = try self.takeBorrow(found.entry.size);
    errdefer self.releaseBorrow(span);

    try self.readEntry(found, self.borrows[span].bytes);

    return .{ .store = self, .span = span, .bytes = self.borrows[span].bytes };
}

/// Room for a borrow in the scratch step, which stays open until the last
/// borrow is given back.
fn takeBorrow(self: *ResourceStore, size: usize) !usize {
    if (self.borrow_count == max_borrows) return error.TooManyBorrowedResources;

    try self.countAgainstCap(size);
    errdefer self.held -= size;

    const memory = self.scratch.take();
    errdefer self.scratch.give();

    self.borrows[self.borrow_count] = .{ .bytes = try memory.alloc(u8, size), .live = true };
    self.borrow_count += 1;

    return self.borrow_count - 1;
}

/// Counts `size` more bytes against the cap.
fn countAgainstCap(self: *ResourceStore, size: usize) !void {
    if (size > self.freeBytes()) return error.ResourceStoreFull;

    self.held += size;
    self.peak_bytes = @max(self.peak_bytes, self.held);
}

fn readEntry(self: *ResourceStore, found: Found, destination: []u8) !void {
    std.debug.assert(destination.len == found.entry.size);

    const file = self.mounts[@backingInt(found.slot)].file.?;
    if (try file.read(found.entry.offset, destination, &self.sectors) != destination.len)
        return error.TruncatedArchive;
}

/// Gives a borrow back. Borrows on top of the scratch step go back in the
/// order they came; one given back below a live borrow waits for it.
fn releaseBorrow(self: *ResourceStore, span: usize) void {
    std.debug.assert(span < self.borrow_count and self.borrows[span].live);

    self.borrows[span].live = false;

    while (self.borrow_count > 0) {
        const top = self.borrows[self.borrow_count - 1];

        if (top.live) break;

        self.scratch.memory().free(top.bytes);
        self.scratch.give();
        self.held -= top.bytes.len;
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
        const lifetime: Lifetime = if (self.store.levelOpen()) .level else .run;

        return self.store.keep(self.slot, name, resource_type, lifetime);
    }

    /// Reads the entry into memory of `allocator`, for a caller that keeps
    /// it with its own data. The bytes are the caller's, not the store's.
    pub fn readInto(
        self: Archive,
        allocator: std.mem.Allocator,
        name: []const u8,
        resource_type: u32,
    ) ![]u8 {
        const found = try self.store.search(self.slot, name, resource_type) orelse
            return error.ResourceNotFound;
        const bytes = try allocator.alloc(u8, found.entry.size);
        errdefer allocator.free(bytes);

        try self.store.readEntry(found, bytes);

        return bytes;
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

    /// The parsed item file `name`, or null when this archive and its
    /// patches lack it. Each file is parsed once per level; the record lasts
    /// until the level ends. Records are kept by the archive that holds the
    /// file as well as its name, so two archives with a file of the same name
    /// each get their own, whichever is asked for first.
    pub fn item(self: Archive, name: []const u8, resource_type: u32) !?*const item_module.Item {
        const found = try self.store.search(self.slot, name, resource_type) orelse return null;
        const holder = self.store.holderOf(found.slot);

        const records = try self.store.items();
        if (records.get(holder, name)) |record| return record;

        const raw = try self.borrow(name, resource_type);
        defer raw.release();

        return records.add(holder, name, raw.bytes) catch |err| {
            std.log.err("cannot parse item file {s}: {s}", .{ name, @errorName(err) });
            return err;
        };
    }

    pub fn contains(self: Archive, name: []const u8, resource_type: u32) !bool {
        return try self.store.search(self.slot, name, resource_type) != null;
    }

    /// This archive's own entries, without the patches. Names stay valid
    /// until the slot is mounted again.
    pub fn directory(self: Archive) lab.Directory {
        return self.store.mounts[@backingInt(self.slot)].directory;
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

pub const Space = struct {
    store: *ResourceStore,
    span: usize,
    bytes: []u8,

    pub fn release(self: Space) void {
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

/// A store over `base.lab` with its own block, scratch step and run memory.
const TestStore = struct {
    storage: [1024]u8 align(16) = undefined,
    block: Block = undefined,
    scratch: Scratch = undefined,
    run: std.heap.ArenaAllocator = undefined,
    level: std.heap.ArenaAllocator = undefined,
    store: *ResourceStore = undefined,

    fn init(self: *TestStore, tmp: *std.testing.TmpDir, cap_bytes: usize) !void {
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

        self.block.init(&self.storage, .{ .budget = self.storage.len, .setting = .fixed });
        self.scratch = .init(&self.block);
        self.run = .init(std.testing.allocator);
        self.level = .init(std.testing.allocator);
        errdefer self.run.deinit();
        errdefer self.level.deinit();

        self.store = try create(std.testing.allocator, GameFiles.init(std.testing.io), .{
            .cap_bytes = cap_bytes,
            .records = 4,
            .run_memory = self.run.allocator(),
            .scratch = &self.scratch,
        });

        errdefer self.store.destroy(std.testing.allocator);
        var path: [std.fs.max_path_bytes]u8 = undefined;

        try self.store.mount(.system_1, try tmpPath(tmp, &path, "base.lab"));
    }

    fn deinit(self: *TestStore) void {
        self.store.destroy(std.testing.allocator);
        self.level.deinit();
        self.run.deinit();
    }
};

fn tmpPath(tmp: *std.testing.TmpDir, buffer: []u8, name: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, ".zig-cache/tmp/{s}/{s}", .{ &tmp.sub_path, name });
}

test "patches are searched first and kept bytes are read once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var t: TestStore = .{};
    try t.init(&tmp, 64);
    defer t.deinit();
    const store = t.store;
    const system = store.archive(.system_1);

    try std.testing.expectEqualStrings("base a", try system.keep("A.TXT", 0, .run));

    var path: [std.fs.max_path_bytes]u8 = undefined;
    try store.mount(.patch_1, try tmpPath(&tmp, &path, "patch.lab"));

    const patched = try system.keep("a.txt", 0, .run);

    try std.testing.expectEqualStrings("patched", patched);
    try std.testing.expectEqual(patched.ptr, (try system.keep("A.TXT", 0, .run)).ptr);
    try std.testing.expectEqualStrings("base b", try system.keep("b.txt", 0, .run));
    try std.testing.expectEqual(@as(usize, 6 + 7 + 6), store.held);
    try std.testing.expectError(error.ResourceNotFound, system.keep("c.txt", 0, .run));
    try std.testing.expectError(
        error.ArchiveNotMounted,
        store.archive(.geometry).keep("a.txt", 0, .run),
    );
}

test "borrowed bytes sit in the scratch step until the last one is given back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var t: TestStore = .{};
    try t.init(&tmp, 64);
    defer t.deinit();
    const system = t.store.archive(.system_1);

    const first = try system.borrow("a.txt", 0);
    const second = try system.borrow("big.txt", 0);

    try std.testing.expectEqualStrings("base a", first.bytes);
    try std.testing.expectEqualStrings("0123456789", second.bytes);
    try std.testing.expect(t.block.get(.scratch).is_open);

    first.release();
    try std.testing.expectEqual(@as(usize, 16), t.store.held);
    second.release();

    try std.testing.expect(!t.block.get(.scratch).is_open);
    try std.testing.expectEqual(@as(usize, 0), t.store.held);
    try std.testing.expectEqual(@as(usize, 0), t.store.borrow_count);
}

test "working space sits on top of a borrow and both count against the cap" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var t: TestStore = .{};
    try t.init(&tmp, 64);
    defer t.deinit();
    const store = t.store;

    const raw = try store.archive(.system_1).borrow("big.txt", 0);
    const space_ = try store.space(20);

    try std.testing.expectEqual(@as(usize, 30), store.held);
    @memset(space_.bytes, 7);
    try std.testing.expectEqualStrings("0123456789", raw.bytes);
    try std.testing.expectError(error.ResourceStoreFull, store.space(64));

    space_.release();
    raw.release();

    try std.testing.expectEqual(@as(usize, 0), store.held);
    try std.testing.expect(!t.block.get(.scratch).is_open);
}

test "level entries last until the level ends and a full store is refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var t: TestStore = .{};
    try t.init(&tmp, 20);
    defer t.deinit();
    const store = t.store;
    const system = store.archive(.system_1);

    try std.testing.expectError(error.NoLevelResourcesOpen, system.keep("a.txt", 0, .level));
    try store.beginLevel(.{ .entries = t.level.allocator(), .items = t.level.allocator() });
    try std.testing.expectError(
        error.LevelResourcesAlreadyOpen,
        store.beginLevel(.{ .entries = t.level.allocator(), .items = t.level.allocator() }),
    );

    const kept = try system.keep("a.txt", 0, .level);
    const borrowed = try system.borrow("a.txt", 0);

    try std.testing.expectEqual(kept.ptr, borrowed.bytes.ptr);
    borrowed.release();
    _ = try system.keep("b.txt", 0, .run);

    try std.testing.expectError(error.ResourceStoreFull, system.keep("big.txt", 0, .run));
    try std.testing.expectEqual(@as(usize, 8), store.freeBytes());

    store.endLevel();

    try std.testing.expectEqual(@as(usize, 6), store.held);
    try std.testing.expectEqualStrings("0123456789", try system.keep("big.txt", 0, .run));
}

test "run entries are read only at startup, and another disc finds them by name" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var t: TestStore = .{};
    try t.init(&tmp, 64);
    defer t.deinit();
    const store = t.store;
    const system = store.archive(.system_1);
    var path: [std.fs.max_path_bytes]u8 = undefined;

    try store.readRunEntries(system, &[_]struct { name: []const u8, resource_type: u32 }{
        .{ .name = "A.TXT", .resource_type = 0 },
    });

    store.endRunEntries();

    try std.testing.expectError(error.RunEntryNotReadAtStartup, system.keep("b.txt", 0, .run));

    // The second disc's system archive has an entry of the same name.
    try store.mount(.system_2, try tmpPath(&tmp, &path, "other.lab"));
    try std.testing.expectEqualStrings("base a", try store.archive(.system_2).keep("a.txt", 0, .run));
}

test "remounting a slot keeps old bytes and finds the new file's entries" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var t: TestStore = .{};
    try t.init(&tmp, 64);
    defer t.deinit();
    const store = t.store;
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

test "item files of the same name in two archives each get their own record" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var t: TestStore = .{};
    try t.init(&tmp, 256);
    defer t.deinit();

    try writeTestArchive(
        tmp.dir,
        "first.lab",
        .{ .entries = &.{.{ .name = "x.itm", .bytes = "ITEM 1.0\nNAME FIRST\n" }} },
    );
    try writeTestArchive(
        tmp.dir,
        "second.lab",
        .{ .entries = &.{.{ .name = "X.ITM", .bytes = "ITEM 1.0\nNAME SECOND\n" }} },
    );

    const store = t.store;
    var path: [std.fs.max_path_bytes]u8 = undefined;
    try store.mount(.objects, try tmpPath(&tmp, &path, "first.lab"));
    try store.mount(.weapons, try tmpPath(&tmp, &path, "second.lab"));

    const objects = store.archive(.objects);
    const weapons = store.archive(.weapons);
    const second = (try weapons.item("x.itm", 0)).?;
    const first = (try objects.item("X.ITM", 0)).?;

    try std.testing.expectEqualStrings("SECOND", second.name);
    try std.testing.expectEqualStrings("FIRST", first.name);
    try std.testing.expectEqual(first, (try objects.item("x.itm", 0)).?);
    try std.testing.expectEqual(second, (try weapons.item("x.itm", 0)).?);
    try std.testing.expectEqual(
        @as(?*const item_module.Item, null),
        try store.archive(.system_1).item("x.itm", 0),
    );

    // A remounted slot holds another file, so its old record is not reused.
    try store.mount(.objects, try tmpPath(&tmp, &path, "second.lab"));
    try std.testing.expectEqualStrings("SECOND", (try objects.item("x.itm", 0)).?.name);
}

test "the demo's one archive opens under the full game's archive names" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var t: TestStore = .{};
    try t.init(&tmp, 64);
    defer t.deinit();
    const store = t.store;

    try writeTestArchive(tmp.dir, "OUTLAWS.LAB", .{ .entries = &.{.{ .name = "level.lvt", .bytes = "demo" }} });

    var path: [std.fs.max_path_bytes]u8 = undefined;

    try std.testing.expectError(error.FileNotFound, store.mount(.geometry, try tmpPath(&tmp, &path, "OLGEO.LAB")));

    store.files.one_archive = true;
    try store.mount(.geometry, try tmpPath(&tmp, &path, "OLGEO.LAB"));
    try std.testing.expectEqualStrings("demo", try store.archive(.geometry).keep("level.lvt", 0, .run));
}
