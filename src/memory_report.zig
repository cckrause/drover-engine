//! Inspect the selected profile and the steps of the block using sizes from
//! this executable's target.
const builtin = @import("builtin");
const std = @import("std");

const sound_runtime = @import("audio/runtime.zig");
const bar = @import("memory/bar.zig");
const layout = @import("memory/layout.zig");
const limits = @import("memory/limits.zig");
const stacks = @import("memory/stacks.zig");
const actor_slots = @import("render/actor_slots.zig");

pub fn main() void {
    const row = bar.row;

    printSteps(stacks.sizes);

    std.debug.print("profile\n", .{});
    row("memory profile", "{s}", .{@tagName(limits.profile)});
    row("target", "{s}-{s}, {d}-bit pointers", .{
        @tagName(builtin.cpu.arch),
        @tagName(builtin.os.tag),
        @bitSizeOf(usize),
    });

    row("budget", "{d} bytes", .{limits.heap_bytes});
    row("setting", "{s}", .{@tagName(limits.current.setting)});
    row("block budget", "{d} bytes", .{limits.block_bytes});
    row("block range", "{d} bytes", .{limits.block_range_bytes});
    row("small heap", "{d} bytes (TODO: measure)", .{limits.small_heap_bytes});
    row("small heap bookkeeping", "{d} bytes", .{layout.heap_metadata_bytes});

    std.debug.print("\nresources\n", .{});
    row("resource store", "{d} bytes", .{limits.current.resource_bytes});
    row("resource handles", "{d} ({d} bytes)", .{
        limits.current.resource_handles,
        layout.resource_handles_bytes,
    });

    row("archive directories", "{d} bytes", .{layout.resource_store_bytes});

    std.debug.print("\nmovies and sound\n", .{});
    row("movie input", "{d} bytes", .{limits.current.movie_input_bytes});
    row("movie storage", "{d} bytes, in scratch while a movie plays", .{layout.movie_workspace_bytes});
    row("sound instances", "{d}", .{limits.current.sound_instances});
    row("sound voices", "{d}", .{limits.current.sound_voices});
    row("sound files", "{d}", .{sound_runtime.max_sounds});
    row("sound state", "{d} bytes", .{layout.sound_state_bytes});

    std.debug.print("\ndrawing and levels\n", .{});
    row("software frame", "{d} bytes", .{layout.software_frame_bytes});
    row("saving", "{d} bytes, in scratch while saving or loading", .{layout.scratch_bytes});
    row("level queues", "{d} bytes", .{layout.session_queue_bytes});
    row("actor slots", "{d} (level {d}, corpses {d}, bullet marks {d}, no limit {d})", .{
        actor_slots.capacity,
        actor_slots.level_actors,
        actor_slots.corpses,
        actor_slots.bullet_marks,
        actor_slots.unlimited_actors,
    });

    row("actor storage", "{d} bytes", .{layout.session_actor_bytes});
    row("recent messages", "{d} bytes at most", .{layout.recent_messages_bytes});
    row("network router", "{d} bytes per game", .{layout.router_storage_bytes});
    row("network object tables", "{d} bytes per network game", .{layout.network_tables_bytes});
    row("campaign carry slot", "{d} bytes per campaign", .{layout.carry_slot_bytes});

    std.debug.print(
        "\nTODO: Give runtime containers fixed startup capacities.\n" ++
            "Native libraries, thread stacks, bootstrap and the allocator owner are additional.\n",
        .{},
    );
}

/// The deepest stack as a bar, then what each stack takes.
fn printSteps(sizes: stacks.Sizes) void {
    const deepest = stacks.deepest(sizes);
    const held = stacks.steps(sizes, deepest);
    const scratch = held.scratch_saving + held.scratch_movie;
    const parts = [_]bar.Part{
        .{ .letter = 'R', .name = "run", .bytes = held.run },
        .{ .letter = 'G', .name = "game", .bytes = held.game },
        .{ .letter = 'C', .name = "scratch", .bytes = scratch },
        .{ .letter = 'L', .name = "level (data: TODO)", .bytes = held.level },
        .{ .letter = 'A', .name = "activity (menus: TODO)", .bytes = held.activity },
        .{ .letter = 'H', .name = "small heap (TODO)", .bytes = sizes.small_heap, .right = true },
    };

    std.debug.print("deepest stack: {s}\n", .{stackName(deepest)});
    bar.print(&parts, sizes.heap);

    for (std.enums.values(stacks.Stack)) |stack| {
        bar.row(stackName(stack), "{d:>6.1} MiB", .{bar.mib(stacks.total(sizes, stack))});
    }

    std.debug.print("\n", .{});
}

fn stackName(stack: stacks.Stack) []const u8 {
    return switch (stack) {
        .level => "in a level, saving",
        .ranch_movie => "Ranch with RAM.SAN",
        .story_movie => "story movie",
    };
}
