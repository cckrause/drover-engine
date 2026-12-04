//! What each step of the block holds, in sizes of the target being compiled,
//! and the stacks of steps the game can reach.
//!
//! Only sizes known in the source are counted. Movies stream through the
//! scratch step; the old level is gone before the next one opens.
//! TODO: Count level data and what the popup and options menus hold.

const std = @import("std");

const layout = @import("layout.zig");
const limits = @import("limits.zig");

pub const Sizes = struct {
    heap: u64,
    small_heap: u64,
    run: u64,
    game: u64,
    /// The scratch step while saving or loading a save.
    scratch_saving: u64,
    /// The scratch step while a movie plays.
    scratch_movie: u64,
    /// What a level holds that is known in the source.
    level: u64,
    /// What a menu, options or saving holds that is known in the source.
    activity: u64,
};

pub const sizes: Sizes = .{
    .heap = limits.current.heap_bytes,
    .small_heap = limits.current.small_heap_bytes,
    // Sound tables, archive directories and records, and the screen.
    .run = layout.resource_handles_bytes + layout.resource_store_bytes +
        layout.sound_state_bytes + layout.framebuffer_bytes,
    // The router, and a network game's object number tables or a
    // campaign's carry slot. Both are counted, though a game has only one.
    .game = layout.router_storage_bytes + layout.network_tables_bytes + layout.carry_slot_bytes,
    .scratch_saving = layout.scratch_bytes,
    .scratch_movie = layout.movie_workspace_bytes + layout.movie_decoder_bytes,
    // One level, its list of recent messages and its frame drawing, and the
    // resource store's limit: run
    // entries, level entries and borrows together stay under it, and most
    // of it is the level's.
    .level = limits.current.resource_bytes + layout.session_queue_bytes +
        layout.session_actor_bytes + layout.recent_messages_bytes + layout.software_frame_bytes,
    // A menu screen's picture.
    .activity = layout.menu_picture_bytes,
};

pub const Stack = enum {
    /// Run, game, a level with an activity open, and scratch while saving.
    level,
    /// Run, game, Ranch and `RAM.SAN`, the one movie that plays on a level.
    ranch_movie,
    /// Run, game and a story movie between levels.
    story_movie,
};

/// Every step at once, as if one stack reached them all.
pub fn all(from: Sizes) u64 {
    return from.run + from.game + from.scratch_saving + from.scratch_movie +
        from.level + from.activity;
}

/// What `stack` holds in each step; steps it has no part in are zero.
pub fn steps(from: Sizes, stack: Stack) Sizes {
    var result = from;

    switch (stack) {
        .level => result.scratch_movie = 0,
        .ranch_movie => {
            result.scratch_saving = 0;
            result.activity = 0;
        },
        .story_movie => {
            result.scratch_saving = 0;
            result.level = 0;
            result.activity = 0;
        },
    }

    std.debug.assert(result.run == from.run and result.game == from.game);
    std.debug.assert(all(result) <= all(from));

    return result;
}

/// The block bytes `stack` takes, not counting the small heap.
pub fn total(from: Sizes, stack: Stack) u64 {
    const result = all(steps(from, stack));

    std.debug.assert(result >= from.run + from.game);
    std.debug.assert(result <= all(from));

    return result;
}

/// The stack that takes the most of the block.
pub fn deepest(from: Sizes) Stack {
    var best: Stack = .level;

    for (std.enums.values(Stack)) |stack| {
        if (total(from, stack) > total(from, best)) best = stack;
    }

    for (std.enums.values(Stack)) |stack| std.debug.assert(total(from, stack) <= total(from, best));

    return best;
}

// `zig build check-memory -Dtarget=x86-windows-gnu` runs this for the
// 32-bit build, whose game is not built yet.
comptime {
    // Each layout entry sits in exactly one step: nothing left out, nothing
    // counted twice.
    if (all(sizes) != layout.known_storage_bytes)
        @compileError("Every layout entry must land in exactly one step");

    const deepest_bytes = total(sizes, deepest(sizes));

    if (deepest_bytes + sizes.small_heap > sizes.heap)
        @compileError("The deepest stack of steps and the small heap exceed the memory profile");
}

test "each stack holds only the steps it reaches" {
    const movie = steps(sizes, .story_movie);
    const ranch = steps(sizes, .ranch_movie);

    try std.testing.expectEqual(@as(u64, 0), movie.level);
    try std.testing.expectEqual(@as(u64, 0), movie.scratch_saving);
    try std.testing.expectEqual(sizes.level, ranch.level);
    try std.testing.expectEqual(sizes.scratch_movie, ranch.scratch_movie);
    try std.testing.expectEqual(@as(u64, 0), ranch.scratch_saving);
    try std.testing.expectEqual(total(sizes, .story_movie) + sizes.level, total(sizes, .ranch_movie));
}

test "the steps hold every layout entry exactly once" {
    try std.testing.expectEqual(layout.known_storage_bytes, all(sizes));
}
