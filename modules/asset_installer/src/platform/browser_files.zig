//! File work Zig's standard library cannot do in the browser yet: it reads
//! no directories under emscripten. The C library's own walk does it there.

const std = @import("std");

const Stat = opaque {};
const Ftw = opaque {};

/// musl's `nftw` flags: children before their directory, links not followed.
const ftw_depth = 8;
const ftw_phys = 1;
/// Directory handles `nftw` may hold open, one per level it descends.
const open_limit = 16;

extern fn nftw(
    path: [*:0]const u8,
    visit: *const fn ([*:0]const u8, ?*const Stat, c_int, ?*Ftw) callconv(.c) c_int,
    open: c_int,
    flags: c_int,
) c_int;
extern fn remove(path: [*:0]const u8) c_int;

/// Removes `root/sub_path` and everything in it; a missing path is fine.
pub fn deleteTree(a: std.mem.Allocator, root: []const u8, sub_path: []const u8) !void {
    std.debug.assert(root.len > 0);
    std.debug.assert(sub_path.len > 0);

    const path = try std.fs.path.joinZ(a, &.{ root, sub_path });
    defer a.free(path);

    // `nftw` calls `removeOne` for each entry, deepest first, and stops at
    // the first refusal; it calls nothing else back.
    if (nftw(path, removeOne, open_limit, ftw_depth | ftw_phys) == 0) return;

    switch (std.posix.errno(-1)) {
        .NOENT => return,
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

fn removeOne(path: [*:0]const u8, _: ?*const Stat, _: c_int, _: ?*Ftw) callconv(.c) c_int {
    return remove(path);
}
