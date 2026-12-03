//! Memory as text: a bar showing how a budget is split (one letter per
//! part, dots for what is left) and table rows of a label and its value.

const std = @import("std");

pub const Part = struct { letter: u8, name: []const u8, bytes: u64 };

/// Wide enough for the longest label, so values start in one column.
const label_width = 28;

/// Prints the bar for `parts` against `capacity` with the total after it,
/// then one row per part and one for what is free.
pub fn print(parts: []const Part, capacity: u64) void {
    var used: u64 = 0;

    for (parts) |part| used += part.bytes;

    var line: [64]u8 = undefined;

    draw(&line, parts, capacity);
    std.debug.print("[{s}] {d:.1} of {d:.1} MiB\n", .{ &line, mib(used), mib(capacity) });

    for (parts) |part| {
        var label: [label_width]u8 = undefined;
        const text = std.fmt.bufPrint(
            &label,
            "{c} {s}",
            .{ part.letter, part.name },
        ) catch part.name;

        row(text, "{d:>6.1} MiB", .{mib(part.bytes)});
    }

    row(". free", "{d:>6.1} MiB", .{mib(capacity - used)});
}

/// One table row: `label` padded to the value column, then the value.
pub fn row(label: []const u8, comptime format: []const u8, args: anytype) void {
    std.debug.print(
        "  {s:<" ++ std.fmt.comptimePrint("{d}", .{label_width}) ++ "} " ++ format ++ "\n",
        .{label} ++ args,
    );
}

pub fn mib(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1024 * 1024);
}

/// Fills `buffer` with `parts` in order, the whole buffer standing for
/// `capacity` bytes. Each part ends where its running total falls, rounded,
/// so small parts can't add up to a bar that is too long.
pub fn draw(buffer: []u8, parts: []const Part, capacity: u64) void {
    std.debug.assert(capacity > 0);

    const width: u64 = buffer.len;
    var total: u64 = 0;
    var start: usize = 0;

    for (parts) |part| {
        total += part.bytes;
        std.debug.assert(total <= capacity);

        const end: usize = @intCast((total * width + capacity / 2) / capacity);

        @memset(buffer[start..end], part.letter);
        start = end;
    }

    @memset(buffer[start..], '.');
}

test "parts fill the bar in order and free space is dots" {
    var buffer: [10]u8 = undefined;

    draw(&buffer, &.{
        .{ .letter = 'A', .name = "a", .bytes = 30 },
        .{ .letter = 'B', .name = "b", .bytes = 20 },
    }, 100);

    try std.testing.expectEqualStrings("AAABB.....", &buffer);
}

test "rounding follows the running total so the bar never runs long" {
    var buffer: [10]u8 = undefined;

    draw(&buffer, &.{
        .{ .letter = 'A', .name = "a", .bytes = 14 },
        .{ .letter = 'B', .name = "b", .bytes = 14 },
        .{ .letter = 'C', .name = "c", .bytes = 72 },
    }, 100);

    try std.testing.expectEqualStrings("ABBCCCCCCC", &buffer);
}
