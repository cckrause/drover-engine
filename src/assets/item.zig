//! ITEM resources: the text records describing pickups, weapons and the
//! other objects a level can place.
//!
//! Fields are prepended as they are read, so a lookup finds the *last*
//! matching definition first - shipped data relies on that. The declared
//! field count is advisory: a record may declare more fields than it has,
//! and a field whose value cannot be read stays empty instead of being
//! dropped. Unknown lines are counted and skipped. A level keeps one record
//! per file in a `Store`, with every name and text value kept once.

const std = @import("std");
const fixtures = @import("../testing/fixtures.zig");

pub const Value = union(enum) { string: []const u8, integer: i32, float: f32 };

pub const Field = struct { name: []const u8, value: Value };

/// The most fields one file may give; the most any shipped file has is 50.
pub const max_fields = 128;

pub const Item = struct {
    name: []const u8 = "",
    function: []const u8 = "",
    animation: []const u8 = "",
    fields: []Field = &.{},
    /// Lines the loader did not know and skipped.
    ignored_lines: u32 = 0,
    /// Only for an item parsed on its own; a record in a `Store` belongs to
    /// the store.
    owned: ?Owned = null,

    const Owned = struct { allocator: std.mem.Allocator, strings: *Strings };

    /// Parses one file on its own, for tests and tools. The item owns its
    /// text until `deinit`. A level keeps its items in a `Store` instead.
    pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) !Item {
        const strings = try allocator.create(Strings);
        errdefer allocator.destroy(strings);

        // Every line adds at most two texts, never longer than the file.
        const entries = 2 * lineCount(bytes) + 3;
        if (entries >= std.math.maxInt(u16)) return error.ItemFileTooLong;

        strings.* = try Strings.init(allocator, entries, bytes.len);
        errdefer strings.deinit(allocator);

        var result = try parseInto(allocator, strings, bytes);
        result.owned = .{ .allocator = allocator, .strings = strings };

        return result;
    }

    pub fn deinit(self: *Item) void {
        const owned = self.owned.?;

        owned.allocator.free(self.fields);
        owned.strings.deinit(owned.allocator);
        owned.allocator.destroy(owned.strings);
        self.* = undefined;
    }

    pub fn get(self: *const Item, name: []const u8) ?Value {
        var i = self.fields.len;

        while (i != 0) {
            i -= 1;
            if (std.ascii.eqlIgnoreCase(self.fields[i].name, name)) return self.fields[i].value;
        }

        return null;
    }

    pub fn floatValue(self: *const Item, name: []const u8) ?f32 {
        const value = self.get(name) orelse return null;

        return switch (value) {
            .float => |number| number,
            else => 0,
        };
    }

    pub fn intValue(self: *const Item, name: []const u8) ?i32 {
        const value = self.get(name) orelse return null;

        return switch (value) {
            .integer => |number| number,
            else => 0,
        };
    }

    pub fn stringValue(self: *const Item, name: []const u8) !?[]const u8 {
        const value = self.get(name) orelse return null;

        return switch (value) {
            .string => |string| string,
            else => error.ItemFieldIsNotString,
        };
    }
};

/// The item files of one level, each parsed once, in memory taken when the
/// level opens. Records and their fields come from the level's allocator in
/// exact sizes; names and text values sit once in `strings`.
pub const Store = struct {
    allocator: std.mem.Allocator,
    strings: Strings,
    /// The records of each file name, by the place of its upper-case name in
    /// `strings`. Files of the same name from different archives get one
    /// record each, told apart by their holder.
    records: []?*Record,

    /// Which file a record was parsed from: the caller's number for the
    /// archive that holds it.
    pub const Holder = u64;

    const Record = struct { holder: Holder, item: Item, next: ?*Record };

    /// Every shipped item file at once holds 1,741 different names and
    /// texts in 18 KiB, file names included.
    pub const max_strings = 2048;
    pub const max_text = 32 * 1024;

    pub fn init(allocator: std.mem.Allocator) !Store {
        var strings = try Strings.init(allocator, max_strings, max_text);
        errdefer strings.deinit(allocator);

        const records = try allocator.alloc(?*Record, max_strings);
        @memset(records, null);

        return .{ .allocator = allocator, .strings = strings, .records = records };
    }

    /// The record of file `name` from `holder`, if it was added.
    pub fn get(self: *const Store, holder: Holder, name: []const u8) ?*const Item {
        var buffer: [max_line]u8 = undefined;
        const key = upperInto(&buffer, name) catch return null;
        const index = self.strings.find(key) orelse return null;

        return self.recordOf(holder, index);
    }

    /// Parses file `name` of `holder` from `bytes`, which may be gone
    /// afterwards, unless it was added before. Keeps its record until the
    /// level closes.
    pub fn add(self: *Store, holder: Holder, name: []const u8, bytes: []const u8) !*const Item {
        const index = try self.strings.keep(name, .upper);
        if (self.recordOf(holder, index)) |existing| return existing;

        const record = try self.allocator.create(Record);
        errdefer self.allocator.destroy(record);

        record.* = .{
            .holder = holder,
            .item = try parseInto(self.allocator, &self.strings, bytes),
            .next = self.records[index],
        };
        self.records[index] = record;

        return &record.item;
    }

    fn recordOf(self: *const Store, holder: Holder, index: u16) ?*const Item {
        var next = self.records[index];

        while (next) |record| : (next = record.next) {
            if (record.holder == holder) return &record.item;
        }

        return null;
    }
};

/// Texts kept once however often they appear, in fixed room. A full list is
/// an error, never a reason to grow.
pub const Strings = struct {
    text: []u8,
    text_used: usize = 0,
    entries: [][]const u8,
    count: usize = 0,
    /// Open addressing: each slot holds an entry's place plus one, or zero.
    slots: []u16,

    pub const Case = enum { as_is, upper };

    pub fn init(allocator: std.mem.Allocator, max_entries: usize, max_text_bytes: usize) !Strings {
        std.debug.assert(max_entries > 0 and max_entries < std.math.maxInt(u16));

        const text = try allocator.alloc(u8, max_text_bytes);
        errdefer allocator.free(text);

        const entries = try allocator.alloc([]const u8, max_entries);
        errdefer allocator.free(entries);

        const slots = try allocator.alloc(u16, try std.math.ceilPowerOfTwo(usize, 2 * max_entries));
        @memset(slots, 0);

        return .{ .text = text, .entries = entries, .slots = slots };
    }

    /// Gives the memory back in the reverse order it was taken, so a level's
    /// allocator can take it back too.
    pub fn deinit(self: *Strings, allocator: std.mem.Allocator) void {
        allocator.free(self.slots);
        allocator.free(self.entries);
        allocator.free(self.text);
        self.* = undefined;
    }

    /// The place of `value`, kept in upper case when `case` says so. The kept
    /// text stays valid as long as the list.
    pub fn keep(self: *Strings, value: []const u8, case: Case) !u16 {
        var buffer: [max_line]u8 = undefined;
        const key = switch (case) {
            .as_is => value,
            .upper => try upperInto(&buffer, value),
        };

        const slot = self.slotFor(key);
        if (self.slots[slot] != 0) return self.slots[slot] - 1;

        if (self.count == self.entries.len) return error.ItemNameListFull;
        if (key.len > self.text.len - self.text_used) return error.ItemTextFull;

        const copy = self.text[self.text_used..][0..key.len];
        @memcpy(copy, key);
        self.text_used += key.len;
        self.entries[self.count] = copy;
        self.count += 1;
        self.slots[slot] = @intCast(self.count);

        return @intCast(self.count - 1);
    }

    pub fn find(self: *const Strings, value: []const u8) ?u16 {
        const slot = self.slotFor(value);

        return if (self.slots[slot] == 0) null else self.slots[slot] - 1;
    }

    pub fn get(self: *const Strings, index: u16) []const u8 {
        std.debug.assert(index < self.count);

        return self.entries[index];
    }

    /// The slot holding `value`, or the empty slot where it would go. The
    /// table is at least twice the entries, so an empty slot always exists.
    fn slotFor(self: *const Strings, value: []const u8) usize {
        const mask = self.slots.len - 1;
        var slot: usize = @intCast(std.hash.Wyhash.hash(0, value) & mask);

        for (0..self.slots.len) |_| {
            const held = self.slots[slot];
            if (held == 0 or std.mem.eql(u8, self.entries[held - 1], value)) return slot;

            slot = (slot + 1) & mask;
        }

        unreachable;
    }
};

/// The longest line the loader reads, as the original does.
const max_line = 254;

fn upperInto(buffer: *[max_line]u8, value: []const u8) ![]const u8 {
    if (value.len > buffer.len) return error.AssetLineTooLong;

    return std.ascii.upperString(buffer[0..value.len], value);
}

fn lineCount(bytes: []const u8) usize {
    return std.mem.count(u8, bytes, "\n") + 1;
}

/// Parses into `strings`; the fields array comes from `allocator` in its
/// exact size.
fn parseInto(allocator: std.mem.Allocator, strings: *Strings, bytes: []const u8) !Item {
    var lines = Lines{ .bytes = bytes };
    if (!std.mem.eql(
        u8,
        try lines.next() orelse return error.MissingItemHeader,
        "ITEM 1.0",
    )) return error.UnsupportedItemVersion;

    var result: Item = .{};
    var fields: [max_fields]Field = undefined;
    var field_count: usize = 0;

    while (try lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t\r");
        const key = words.next().?;

        if (std.mem.eql(u8, key, "DATA")) {
            var count = try std.fmt.parseInt(
                u32,
                words.next() orelse return error.MissingItemDataCount,
                10,
            );

            while (count != 0) {
                const data_line = try lines.next() orelse break;
                const field = try parseField(strings, data_line) orelse {
                    result.ignored_lines += 1;
                    continue;
                };

                if (field_count == fields.len) return error.TooManyItemFields;

                fields[field_count] = field;
                field_count += 1;
                count -= 1;
            }
        } else if (!try header(&result, strings, key, &words)) {
            result.ignored_lines += 1;
        }
    }

    result.fields = try allocator.dupe(Field, fields[0..field_count]);

    return result;
}

/// Reads a NAME, FUNC or ANIM line into `result`; false for any other line.
fn header(
    result: *Item,
    strings: *Strings,
    key: []const u8,
    words: *std.mem.TokenIterator(u8, .any),
) !bool {
    if (std.mem.eql(u8, key, "NAME")) {
        const value = words.next() orelse return error.MissingItemName;
        if (value.len > 32) return error.ItemNameTooLong;

        result.name = strings.get(try strings.keep(value, .upper));
    } else if (std.mem.eql(u8, key, "FUNC")) {
        const value = words.next() orelse return error.MissingItemFunction;
        if (value.len > 32) return error.ItemFunctionTooLong;

        result.function = if (std.ascii.eqlIgnoreCase(value, "NULL"))
            ""
        else
            strings.get(try strings.keep(value, .as_is));
    } else if (std.mem.eql(u8, key, "ANIM")) {
        const value = words.next() orelse return true;
        if (value.len > 32) return error.ItemAnimationTooLong;

        result.animation = if (std.ascii.eqlIgnoreCase(value, "NULL"))
            ""
        else
            strings.get(try strings.keep(value, .upper));
    } else return false;

    return true;
}

pub const Lines = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub fn next(self: *Lines) !?[]const u8 {
        while (self.offset < self.bytes.len) {
            const start = self.offset;
            const end = std.mem.indexOfScalarPos(u8, self.bytes, start, '\n') orelse self.bytes.len;

            self.offset = if (end < self.bytes.len) end + 1 else end;
            if (end - start > 254) return error.AssetLineTooLong;

            const line = std.mem.trim(u8, self.bytes[start..end], " \t\r");

            if (line.len == 0 or line[0] == '#') continue;
            return line;
        }

        return null;
    }
};

fn parseField(strings: *Strings, line: []const u8) !?Field {
    var entry = std.mem.tokenizeAny(u8, line, " \t\r");
    const kind = entry.next() orelse return null;
    const name = entry.next() orelse return null;
    const raw = entry.next() orelse return null;
    const value: Value = if (std.mem.eql(u8, kind, "STR"))
        .{ .string = strings.get(try strings.keep(raw, .upper)) }
    else if (std.mem.eql(u8, kind, "INT"))
        .{ .integer = std.fmt.parseInt(i32, raw, 10) catch return null }
    else if (std.mem.eql(u8, kind, "FLOAT"))
        .{ .float = parseFloat(raw) catch |err| switch (err) {
            error.InvalidCharacter => return null,
            else => return err,
        } }
    else
        return null;

    return .{ .name = strings.get(try strings.keep(name, .upper)), .value = value };
}

fn parseFloat(raw: []const u8) !f32 {
    const value = try std.fmt.parseFloat(f32, raw);
    if (!std.math.isFinite(value)) return error.InvalidItemFloat;

    return value;
}

test "CIDJAMES metadata retains default-height distinction" {
    const a = std.testing.allocator;

    const archive = try fixtures.archive("inputs/OUTLAWS_CD1/OUTLAWS/OLOBJ.LAB");
    var item = try Item.parse(a, try archive.find("cidjames.itm", 0x4954454d));
    defer item.deinit();

    try std.testing.expectEqualStrings("JAMES", item.name);
    try std.testing.expectEqual(@as(usize, 42), item.fields.len);
    try std.testing.expectEqual(@as(?f32, null), item.floatValue("HEIGHT"));
    try std.testing.expectEqual(@as(?f32, 0.5), item.floatValue("HEAD_HEIGHT"));
    try std.testing.expectEqualStrings("JAMES.NWX", (try item.stringValue("PLAYER_WAX")).?);
}

test "ITEM loader leaves empty STR and unknown DATA records absent" {
    const a = std.testing.allocator;
    const fixture = std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "testdata/item-loader-reference.json",
        a,
        .limited(1024 * 1024),
    ) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };

    defer a.free(fixture);
    const json = try std.json.parseFromSlice(std.json.Value, a, fixture, .{});
    defer json.deinit();

    const archive = try fixtures.archive("inputs/OUTLAWS_CD2/OUTLAWS/OLOBJ.LAB");

    for (json.value.object.get("cases").?.array.items) |case| {
        var item = try Item.parse(a, try archive.find(case.object.get("name").?.string, 0));
        defer item.deinit();

        try std.testing.expectEqualStrings(case.object.get("item_name").?.string, item.name);
        try std.testing.expectEqualStrings(case.object.get("function").?.string, item.function);
        try std.testing.expectEqualStrings(case.object.get("animation").?.string, item.animation);

        const fields = case.object.get("fields").?.array.items;
        try std.testing.expectEqual(fields.len, item.fields.len);

        for (fields, item.fields) |expected, actual| {
            try std.testing.expectEqualStrings(expected.object.get("name").?.string, actual.name);

            switch (actual.value) {
                .string => |value| {
                    try std.testing.expectEqual(@as(i64, 1), expected.object.get("kind").?.integer);
                    try std.testing.expectEqualStrings(
                        expected.object.get("string").?.string,
                        value,
                    );
                },
                .integer => |value| {
                    try std.testing.expectEqual(@as(i64, 4), expected.object.get("kind").?.integer);
                    try std.testing.expectEqual(expected.object.get("integer").?.integer, value);
                },
                .float => |value| {
                    try std.testing.expectEqual(@as(i64, 2), expected.object.get("kind").?.integer);
                    try std.testing.expectEqual(
                        @as(u32, @intCast(expected.object.get("bits").?.integer)),
                        @as(u32, @bitCast(value)),
                    );
                },
            }
        }
    }
}
