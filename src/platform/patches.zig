//! The official patches, as a real installation had them: each level
//! includes the ones before it, so 2.0 implies 1.1.
//!
//! Patch archives go in front of the base archive, highest number first.
//! Asking for a patch whose archive is missing is an error - the flag asked
//! for it. Only the archives matter; the patches' loose files change nothing
//! the engine reads.

const std = @import("std");

const ResourceStore = @import("ResourceStore.zig");

const archives = [_]struct { level: Level, path: []const u8 }{
    .{ .level = .@"2.0", .path = "patches/2.0/OLPATCH2.LAB" },
    .{ .level = .@"1.1", .path = "patches/1.1/OLPATCH1.LAB" },
};

pub const Level = enum {
    none,

    @"1.1",

    @"2.0",

    pub const latest: Level = .@"2.0";

    pub fn parse(text: []const u8) !Level {
        return std.meta.stringToEnum(Level, text) orelse error.InvalidPatch;
    }
};

/// Mounts the archives `level` includes into the store's patch slots, the
/// highest patch first.
pub fn mount(store: *ResourceStore, level: Level) !void {
    const slots = [_]ResourceStore.Slot{ .patch_1, .patch_2 };
    var count: usize = 0;

    for (archives) |entry| {
        if (@backingInt(entry.level) > @backingInt(level)) continue;

        store.mount(slots[count], entry.path) catch |err| {
            std.log.err(
                "cannot read {s}: {s}; install the patch archive there, or start with --patch none",
                .{ entry.path, @errorName(err) },
            );

            return err;
        };

        count += 1;
    }
}

test "patch levels include the ones before them" {
    try std.testing.expectEqual(Level.@"2.0", Level.latest);
    try std.testing.expectEqual(Level.@"1.1", try Level.parse("1.1"));
    try std.testing.expectError(error.InvalidPatch, Level.parse("1.2"));

    const store = try ResourceStore.create(std.testing.allocator, @import("GameFiles.zig").init(std.testing.io), .{
        .cap_bytes = 1024 * 1024,
        .records = 16,
        .run_memory = std.testing.failing_allocator,
        .scratch = @import("../render/test_memory.zig").scratch(),
    });

    defer store.destroy(std.testing.allocator);

    try mount(store, .none);
    try std.testing.expectEqual(false, store.isMounted(.patch_1));

    mount(store, .@"2.0") catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };

    store.mount(.system_1, "inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB") catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };

    const system = store.archive(.system_1);
    var buffer: [2]ResourceStore.Archive = undefined;
    const front = system.patches(&buffer);

    try std.testing.expectEqual(@as(usize, 2), front.len);
    try std.testing.expectEqual(ResourceStore.Slot.patch_1, front[0].slot);

    const Entry = @import("../assets/lab.zig").Entry;

    // LOCAL.MSG comes from 2.0, THERMOM.NWX from 1.1 and SYSPAL.PCX from the disc.
    try std.testing.expect((try front[0].directory().find("LOCAL.MSG", 0)) != null);
    try std.testing.expectEqual(@as(?Entry, null), try front[0].directory().find("THERMOM.NWX", 0));
    try std.testing.expect((try front[1].directory().find("THERMOM.NWX", 0)) != null);

    for (front) |patch| {
        try std.testing.expectEqual(@as(?Entry, null), try patch.directory().find("SYSPAL.PCX", 0));
    }
}
