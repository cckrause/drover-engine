//! LAB archives: the container every other asset is read out of.
//!
//! Only the header and the directory are parsed here; the resource store reads
//! entry bytes from the file when they are asked for. Lookup walks the entries
//! in archive order and takes the first match, so a duplicate name later in
//! the archive is unreachable.

const std = @import("std");

pub const header_bytes = 16;

const record_bytes = 16;

pub const Header = struct {
    count: u32,
    strings_bytes: u32,

    pub fn parse(bytes: *const [header_bytes]u8) !Header {
        if (!std.mem.eql(u8, bytes[0..4], "LABN")) return error.InvalidArchive;
        if (read32(bytes, 4) > 0x10000) return error.UnsupportedArchiveVersion;

        return .{ .count = read32(bytes, 8), .strings_bytes = read32(bytes, 12) };
    }

    /// Bytes from the start of the file to the end of the name strings.
    pub fn directoryBytes(self: Header) u64 {
        return header_bytes + @as(u64, self.count) * record_bytes + self.strings_bytes;
    }
};

pub const Entry = struct {
    index: u32,
    name: []const u8,
    resource_type: u32,
    offset: u32,
    size: u32,
};

/// A parsed directory. It borrows the bytes it was parsed from, and entry
/// names point into them.
pub const Directory = struct {
    records: []const u8,
    strings: []const u8,

    pub const Iterator = struct {
        directory: Directory,
        index: u32 = 0,

        pub fn next(self: *Iterator) !?Entry {
            if (self.index == self.directory.count()) return null;

            self.index += 1;

            return try self.directory.entry(self.index - 1);
        }
    };

    /// `bytes` is the start of the file: header, records and name strings.
    /// Every entry must lie inside a file of `file_bytes`.
    pub fn parse(bytes: []const u8, file_bytes: u64) !Directory {
        if (bytes.len < header_bytes) return error.TruncatedArchive;

        const header = try Header.parse(bytes[0..header_bytes]);
        if (header.directoryBytes() > bytes.len or header.directoryBytes() > file_bytes)
            return error.TruncatedArchive;

        const strings_start = header_bytes + @as(usize, header.count) * record_bytes;
        const directory: Directory = .{
            .records = bytes[header_bytes..strings_start],
            .strings = bytes[strings_start..][0..header.strings_bytes],
        };

        var entries = directory.iterator();

        while (try entries.next()) |found| {
            if (found.offset > file_bytes or found.size > file_bytes - found.offset)
                return error.TruncatedArchive;
        }

        return directory;
    }

    pub fn count(self: Directory) u32 {
        return @intCast(self.records.len / record_bytes);
    }

    pub fn iterator(self: Directory) Iterator {
        return .{ .directory = self };
    }

    pub fn entry(self: Directory, index: u32) !Entry {
        std.debug.assert(index < self.count());

        const record = self.records[index * record_bytes ..][0..record_bytes];

        return .{
            .index = index,
            .name = try self.entryName(record),
            .resource_type = read32(record, 12),
            .offset = read32(record, 4),
            .size = read32(record, 8),
        };
    }

    /// A zero type on either side matches any type.
    pub fn find(self: Directory, name: []const u8, resource_type: u32) !?Entry {
        const wanted_hash = nameHash(name);
        var entries = self.iterator();

        while (try entries.next()) |found| {
            if (resource_type != 0 and found.resource_type != 0 and
                found.resource_type != resource_type) continue;

            if (nameHash(found.name) != wanted_hash or
                !std.ascii.eqlIgnoreCase(found.name, name)) continue;

            return found;
        }

        return null;
    }

    fn entryName(self: Directory, record: []const u8) ![]const u8 {
        const offset: usize = read32(record, 0);
        if (offset >= self.strings.len) return error.InvalidArchiveName;

        const tail = self.strings[offset..];
        const length = std.mem.indexOfScalar(u8, tail, 0) orelse
            return error.InvalidArchiveName;

        return tail[0..length];
    }
};

/// Longest resource name a lookup buffer holds; the save format stores names
/// with a one-byte length.
pub const max_name_len = 255;

pub const NameBuffer = [max_name_len]u8;

/// Upper-cases `name` into `buffer`, for cache keys that are only copied
/// when a new entry is stored.
pub fn upperName(buffer: *NameBuffer, name: []const u8) ![]const u8 {
    if (name.len > buffer.len) return error.ResourceNameTooLong;

    return std.ascii.upperString(buffer[0..name.len], name);
}

/// Formats a resource name into `buffer` without keeping a copy.
pub fn printName(buffer: *NameBuffer, comptime format: []const u8, args: anytype) ![]const u8 {
    return std.fmt.bufPrint(buffer, format, args) catch error.ResourceNameTooLong;
}

fn read32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn nameHash(name: []const u8) u32 {
    const length: u32 = @truncate(name.len);
    var hash = length | ((length << 16 | length) << 8) | (length << 16);

    for (name) |character| {
        hash = ((hash << 1) | (hash >> 31)) ^ std.ascii.toUpper(character);
    }

    return hash;
}

fn payload(data: []const u8, found: ?Entry) ![]const u8 {
    const entry = found orelse return error.ResourceNotFound;

    return data[entry.offset..][0..entry.size];
}

test "lookup preserves duplicate order, case and optional resource type" {
    var data: [81]u8 = @splat(0);
    @memcpy(data[0..4], "LABN");

    std.mem.writeInt(u32, data[4..8], 0x10000, .little);
    std.mem.writeInt(u32, data[8..12], 3, .little);
    std.mem.writeInt(u32, data[12..16], 14, .little);

    @memcpy(data[16..32], &[_]u8{ 0, 0, 0, 0, 78, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0 });
    @memcpy(data[32..48], &[_]u8{ 0, 0, 0, 0, 79, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0 });
    @memcpy(data[48..64], &[_]u8{ 7, 0, 0, 0, 80, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0 });
    @memcpy(data[64..78], "a.pcx\x00\x00b.pcx\x00\x00");
    @memcpy(data[78..81], "123");

    const directory = try Directory.parse(&data, data.len);

    try std.testing.expectEqualStrings("1", try payload(&data, try directory.find("A.PCX", 0)));
    try std.testing.expectEqualStrings("2", try payload(&data, try directory.find("a.PcX", 2)));
    try std.testing.expectEqualStrings(
        "3",
        try payload(&data, try directory.find("B.PCX", 0x50424d50)),
    );

    try std.testing.expectEqual(@as(?Entry, null), try directory.find("A.PCX", 3));
    try std.testing.expectEqual(@as(?Entry, null), try directory.find("C.PCX", 0));
}

test "directory, string and payload extents are validated before lookup" {
    var data: [34]u8 = @splat(0);
    @memcpy(data[0..4], "LABN");

    std.mem.writeInt(u32, data[8..12], 1, .little);
    std.mem.writeInt(u32, data[12..16], 2, .little);

    @memcpy(data[32..34], "a\x00");
    _ = try Directory.parse(&data, data.len);

    std.mem.writeInt(u32, data[16..20], 2, .little);
    try std.testing.expectError(error.InvalidArchiveName, Directory.parse(&data, data.len));
    std.mem.writeInt(u32, data[16..20], 0, .little);
    data[33] = 'b';
    try std.testing.expectError(error.InvalidArchiveName, Directory.parse(&data, data.len));
    data[33] = 0;

    std.mem.writeInt(u32, data[20..24], 34, .little);
    std.mem.writeInt(u32, data[24..28], 1, .little);

    try std.testing.expectError(error.TruncatedArchive, Directory.parse(&data, data.len));
    try std.testing.expectError(error.TruncatedArchive, Directory.parse(&data, 33));

    std.mem.writeInt(u32, data[8..12], 0xffffffff, .little);
    try std.testing.expectError(error.TruncatedArchive, Directory.parse(&data, data.len));
}

test "lookup names are built in a fixed buffer and refused when too long" {
    var buffer: NameBuffer = undefined;

    try std.testing.expectEqualStrings("PDYNAM.3DO", try upperName(&buffer, "pdynam.3do"));
    try std.testing.expectEqualStrings("bang.wav", try printName(&buffer, "{s}.wav", .{"bang"}));

    const long = &@as([max_name_len + 1]u8, @splat('x'));

    try std.testing.expectError(error.ResourceNameTooLong, upperName(&buffer, long));
    try std.testing.expectError(error.ResourceNameTooLong, printName(&buffer, "{s}", .{long}));
}
