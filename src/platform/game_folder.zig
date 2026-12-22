//! The folder that holds REGISTRY.INI and SAVE/. On a computer it is the
//! program's own folder, as the original keeps them. In the browser it is
//! the page's storage folder, which the page makes the current directory and
//! writes back to the browser's storage when told.

const builtin = @import("builtin");
const std = @import("std");

const in_browser = builtin.os.tag == .emscripten;

/// The browser's storage folder; the installed game sits in it too.
pub const browser_storage = "/drover";

extern fn drover_storage_flush() void;

/// The folder's path, in `a`.
pub fn pathAlloc(io: std.Io, a: std.mem.Allocator) ![]u8 {
    if (in_browser) return a.dupe(u8, browser_storage);

    return std.process.executableDirPathAlloc(io, a);
}

/// Keeps what was just written there past this visit; nothing to do outside
/// the browser.
pub fn written() void {
    if (in_browser) drover_storage_flush();
}

/// Writes `data` as `sub_path` in `dir` through a temporary file beside it
/// that is only renamed over the old file once it is whole and on disk. A
/// failed write leaves the old file as it was and no temporary file behind.
pub fn replaceFile(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, data: []const u8) !void {
    var file = try dir.createFileAtomic(io, sub_path, .{ .replace = true });
    defer file.deinit(io);

    try file.file.writeStreamingAll(io, data);
    try file.file.sync(io);
    try file.replace(io);
    written();
}

test "replacing a file swaps in the whole new text and leaves nothing else" {
    const io = std.testing.io;
    var folder = std.testing.tmpDir(.{ .iterate = true });
    defer folder.cleanup();

    try folder.dir.writeFile(io, .{ .sub_path = "SAVE000.OSG", .data = "old save, longer than the new one" });
    try replaceFile(io, folder.dir, "SAVE000.OSG", "new save");

    var buffer: [64]u8 = undefined;
    const text = try folder.dir.readFile(io, "SAVE000.OSG", &buffer);

    try std.testing.expectEqualStrings("new save", text);

    // A folder in the way makes the final swap fail after the temporary
    // file was written.
    try folder.dir.createDir(io, "REGISTRY.INI", .default_dir);
    if (replaceFile(io, folder.dir, "REGISTRY.INI", "unwritten")) |_| {
        return error.TestUnexpectedResult;
    } else |_| {}

    var names = folder.dir.iterate();
    var count: usize = 0;

    while (try names.next(io)) |entry| : (count += 1) {
        const expected: []const u8 = if (entry.kind == .directory) "REGISTRY.INI" else "SAVE000.OSG";
        try std.testing.expectEqualStrings(expected, entry.name);
    }

    try std.testing.expectEqual(@as(usize, 2), count);
}
