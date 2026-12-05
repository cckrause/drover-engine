const std = @import("std");
const Store = @import("store.zig").Store;
const media = @import("media.zig");

test "demo extraction and persistent launch state" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const exe = std.Io.Dir.cwd().readFileAlloc(
        io,
        "bin/outdemo_v2.exe",
        a,
        .limited(media.demo_size + 1),
    ) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };

    defer a.free(exe);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var store = try Store.init(a, io, path);
    defer store.deinit();

    try std.testing.expect(!try store.installed(.demo));
    try std.testing.expect(!try store.installed(.retail));

    try store.installDemo(exe);

    try std.testing.expect(try store.installed(.demo));
    try std.testing.expect(!try store.installed(.retail));

    const lab = try tmp.dir.readFileAlloc(
        io,
        "demo/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB",
        a,
        .limited(64 * 1024 * 1024),
    );

    defer a.free(lab);

    try media.validateLab(lab);
    try std.testing.expectEqualStrings(
        "79223e21e9562741240c8d4901dcefb35134af6d8c0a9b04568eff9530fc1248",
        &media.hash(lab),
    );

    // The game opens the one archive under the other archive names itself.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "demo/OUTLAWS_CD1/OUTLAWS/OLGEO.LAB", .{}));

    // A damaged install must never suppress the installer on a later launch.
    try tmp.dir.writeFile(
        io,
        .{ .sub_path = "demo/OUTLAWS_CD1/OUTLAWS/START.SAN", .data = "truncated" },
    );

    try std.testing.expect(!try store.installed(.demo));
    try std.testing.expectError(error.DemoIntegrityCheckFailed, store.installDemo("MZ"));

    try store.installDemo(exe);
    try std.testing.expect(try store.installed(.demo));
}

test "discs are recorded, not copied, and publish only after both are added" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const first = [_][]const u8{ "bin/Outlaws_CD1/OUTLAWS_CD1.mdf", "bin/Outlaws_CD1/OUTLAWS_CD1.mds" };
    const second = [_][]const u8{"bin/Outlaws_CD2/OUTLAWS_CD2.mdf"};

    for (first ++ second) |file| std.Io.Dir.cwd().access(io, file, .{}) catch return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var store = try Store.init(a, io, path);
    defer store.deinit();

    try std.testing.expectEqual(Store.ImportResult.need_disc_1, try store.importFiles(&second));
    try std.testing.expect(!try store.installed(.retail));
    try std.testing.expectError(error.UnsupportedDiscFormat, store.importFiles(&.{"unsupported.nrg"}));
    try std.testing.expectError(error.TrackListWithoutImage, store.importFiles(first[1..]));
    try std.testing.expectEqual(Store.ImportResult.complete, try store.importFiles(&first));
    try std.testing.expect(try store.installed(.retail));
    try std.testing.expect(!try store.installed(.demo));
    try std.testing.expectError(error.DemoIntegrityCheckFailed, store.installDemo("not a demo"));

    const discs = (try store.retail()).ready;
    defer discs.deinit(a);

    // Disc 1 came with its .mds and has CD music; disc 2 came alone.
    try std.testing.expect(std.mem.endsWith(u8, discs.list[0].image, "bin/Outlaws_CD1/OUTLAWS_CD1.mdf"));
    try std.testing.expect(std.fs.path.isAbsolute(discs.list[0].image));
    try std.testing.expect(discs.list[0].tracks.?.items().len > 1);
    try std.testing.expect(discs.list[1].tracks == null);

    // The browser keeps exactly the recorded files.
    const kept = try store.recordedFiles(a);
    defer a.free(kept);
    var lines = std.mem.tokenizeScalar(u8, kept, '\n');

    try std.testing.expect(std.mem.endsWith(u8, lines.next().?, "OUTLAWS_CD1.mdf"));
    try std.testing.expect(std.mem.endsWith(u8, lines.next().?, "OUTLAWS_CD1.mds"));
    try std.testing.expect(std.mem.endsWith(u8, lines.next().?, "OUTLAWS_CD2.mdf"));
    try std.testing.expectEqual(null, lines.next());

    // Nothing was unpacked.
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.access(io, "retail/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB", .{}),
    );

    // A moved image sends the player back to the installer.
    const record = try tmp.dir.readFileAlloc(io, "retail/installed.txt", a, .limited(32 * 1024));
    defer a.free(record);
    const moved = try std.mem.replaceOwned(u8, a, record, "OUTLAWS_CD2.mdf", "MOVED.mdf");
    defer a.free(moved);

    try tmp.dir.writeFile(io, .{ .sub_path = "retail/installed.txt", .data = moved });

    const lost = try store.retail();

    try std.testing.expectEqual(@as(u8, 2), lost.lost.disc);
    try std.testing.expectEqual(error.FileNotFound, lost.lost.reason);
}
