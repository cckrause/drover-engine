//! Finds an item file in a list of archives. The record comes from the open
//! level's item store, so each file is parsed once per level however many
//! objects and callers ask for it.

const std = @import("std");

const Item = @import("../assets/item.zig").Item;
const Archive = @import("../platform/ResourceStore.zig").Archive;

/// The record of `name` from the first of `archives` that holds it, or null
/// when none does.
pub fn find(archives: []const Archive, name: []const u8, resource_type: u32) !?*const Item {
    std.debug.assert(name.len != 0);

    for (archives) |archive| {
        if (try archive.item(name, resource_type)) |record| return record;
    }

    return null;
}

/// Like `find`, for a file that must be there.
pub fn get(archives: []const Archive, name: []const u8, resource_type: u32) !*const Item {
    return try find(archives, name, resource_type) orelse error.ResourceNotFound;
}
