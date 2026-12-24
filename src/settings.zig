//! The settings store: named values under a key path, as plain text.
//!
//! Key paths are either the bare version key or a per-user path, where an
//! empty user name means the default user. Values are text whatever they
//! represent, so a reader parses and a writer formats. Every write marks the
//! store dirty for the host to save; see platform/settings.zig for the file
//! behind it.

const std = @import("std");

pub const Store = struct {
    /// Known keys in the order they were first set, so the file keeps its order.
    entries: [known_keys.len]Entry = undefined,
    count: usize = 0,
    dirty: bool = false,

    pub const Entry = struct {
        /// Index into `known_keys`.
        key: usize,
        value: [max_value_bytes]u8 = undefined,
        len: usize = 0,

        pub fn name(entry: *const Entry) []const u8 {
            return known_keys[entry.key];
        }

        pub fn text(entry: *const Entry) []const u8 {
            return entry.value[0..entry.len];
        }
    };

    /// Every key the engine reads or writes, which is every key its own
    /// settings file can hold. Anything else is refused.
    pub const known_keys = [_][]const u8{
        "v1.0\\View Box",
        "v1.0\\Gamma",
        "v1.0\\Palette Tinting",
        "v1.0\\Network Driver",
        "Users\\Default User\\Multiplayer\\Default Game",
        "Users\\Default User\\Multiplayer\\Start Options",
        "Users\\Default User\\Multiplayer\\End Game After N Minutes",
        "Users\\Default User\\Multiplayer\\End Game After N Kills",
        "Users\\Default User\\Multiplayer\\Minutes To End Game",
        "Users\\Default User\\Multiplayer\\Kills To End Game",
        "Users\\Default User\\Multiplayer\\Maximum Players",
        "Users\\Default User\\Multiplayer\\Network Name",
        "Users\\Default User\\Multiplayer\\Character",
        "Users\\Default User\\Multiplayer\\Server Address",
        "Users\\Default User\\Multiplayer\\Session Search Seconds",
    };

    /// Longer than any value the menus write; the longest is the 19-letter
    /// network name.
    pub const max_value_bytes = 64;

    pub fn path(
        buffer: []u8,
        user: ?[]const u8,
        section: ?[]const u8,
        name: []const u8,
    ) ![]const u8 {
        var writer = std.Io.Writer.fixed(buffer);

        if (user) |who| {
            try writer.writeAll("Users\\");
            try writer.writeAll(if (who.len == 0) "Default User" else who);
        } else try writer.writeAll("v1.0");

        if (section) |part| {
            try writer.writeAll("\\");
            try writer.writeAll(part);
        }

        try writer.writeAll("\\");
        try writer.writeAll(name);

        return writer.buffered();
    }

    pub fn read(
        self: *const Store,
        user: ?[]const u8,
        section: ?[]const u8,
        name: []const u8,
    ) !?[]const u8 {
        var buffer: [512]u8 = undefined;

        return self.get(try path(&buffer, user, section, name));
    }

    pub fn write(
        self: *Store,
        user: ?[]const u8,
        section: ?[]const u8,
        name: []const u8,
        value: []const u8,
    ) !void {
        var buffer: [512]u8 = undefined;
        try self.put(try path(&buffer, user, section, name), value);
    }

    pub fn get(self: *const Store, name: []const u8) ?[]const u8 {
        for (self.entries[0..self.count]) |*entry| if (std.ascii.eqlIgnoreCase(
            known_keys[entry.key],
            name,
        )) return entry.text();

        return null;
    }

    pub fn put(self: *Store, name: []const u8, value: []const u8) !void {
        if (std.mem.indexOfAny(
            u8,
            value,
            "\r\n\x00",
        ) != null or std.mem.indexOfAny(u8, name, "\r\n\x00=") != null)
            return error.InvalidSettingText;

        if (value.len > max_value_bytes) return error.SettingTooLong;

        const index = for (known_keys, 0..) |known, index| {
            if (std.ascii.eqlIgnoreCase(known, name)) break index;
        } else return error.UnknownSetting;

        self.dirty = true;

        const entry = for (self.entries[0..self.count]) |*entry| {
            if (entry.key == index) break entry;
        } else added: {
            std.debug.assert(self.count < known_keys.len);

            self.entries[self.count] = .{ .key = index };
            self.count += 1;

            break :added &self.entries[self.count - 1];
        };

        @memcpy(entry.value[0..value.len], value);
        entry.len = value.len;
    }
};

pub fn atoi(text: []const u8) i32 {
    var at: usize = 0;

    while (at < text.len and std.ascii.isWhitespace(text[at])) at += 1;

    var negative = false;

    if (at < text.len and (text[at] == '-' or text[at] == '+')) {
        negative = text[at] == '-';
        at += 1;
    }

    var value: i32 = 0;

    while (at < text.len and std.ascii.isDigit(
        text[at],
    )) : (at += 1) value = value *% 10 +% (text[at] - '0');

    return if (negative) -%value else value;
}

pub fn keep(
    store: *Store,
    user: ?[]const u8,
    section: ?[]const u8,
    name: []const u8,
    default: []const u8,
    buffer: []u8,
) ![]const u8 {
    const text = (try store.read(user, section, name)) orelse default;
    if (text.len > buffer.len) return error.SettingTooLong;

    const copy = buffer[0..text.len];

    @memcpy(copy, text);
    try store.write(user, section, name, copy);

    return copy;
}

test "registry paths of the root and of a user's section" {
    var buffer: [128]u8 = undefined;

    try std.testing.expectEqualStrings(
        "v1.0\\View Box",
        try Store.path(&buffer, null, null, "View Box"),
    );

    try std.testing.expectEqualStrings(
        "Users\\Default User\\SOUND\\Master Volume",
        try Store.path(&buffer, "", "SOUND", "Master Volume"),
    );

    var store: Store = .{};

    try store.write(null, null, "Gamma", "2");
    try store.write(null, null, "gamma", "3");

    try std.testing.expectEqualStrings("3", (try store.read(null, null, "Gamma")).?);
    try std.testing.expect(try store.read("", "SOUND", "Master Volume") == null);
    try std.testing.expectError(error.UnknownSetting, store.write("", "SOUND", "Master Volume", "100"));
    try std.testing.expectError(error.SettingTooLong, store.write(null, null, "Gamma", &@as([65]u8, @splat('1'))));
}
