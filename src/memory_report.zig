//! Inspect the selected profile using sizes from this executable's target.
const builtin = @import("builtin");
const std = @import("std");

const sound_runtime = @import("audio/runtime.zig");
const bar = @import("memory/bar.zig");
const layout = @import("memory/layout.zig");
const limits = @import("memory/limits.zig");
const actor_slots = @import("render/actor_slots.zig");

pub fn main() void {
    const row = bar.row;

    printBar();

    std.debug.print("profile\n", .{});
    row("memory profile", "{s}", .{@tagName(limits.profile)});
    row("target", "{s}-{s}, {d}-bit pointers", .{
        @tagName(builtin.cpu.arch),
        @tagName(builtin.os.tag),
        @bitSizeOf(usize),
    });

    row("heap", "{d} bytes", .{limits.heap_bytes});
    row("heap bookkeeping", "{d} bytes", .{layout.heap_metadata_bytes});
    row("reservation", "{d} bytes", .{layout.reservation_bytes});

    std.debug.print("\nresources\n", .{});
    row("resource store", "{d} bytes", .{limits.current.resource_bytes});
    row("resource handles", "{d} ({d} bytes)", .{
        limits.current.resource_handles,
        layout.resource_handles_bytes,
    });

    row("archive directories", "{d} bytes", .{layout.resource_store_bytes});

    std.debug.print("\nmovies and sound\n", .{});
    row("movie input", "{d} bytes", .{limits.current.movie_input_bytes});
    row("movie storage", "{d} bytes", .{layout.movie_workspace_bytes});
    row("sound instances", "{d}", .{limits.current.sound_instances});
    row("sound voices", "{d}", .{limits.current.sound_voices});
    row("sound files", "{d}", .{sound_runtime.max_sounds});
    row("sound state", "{d} bytes", .{layout.sound_state_bytes});

    std.debug.print("\ndrawing and levels\n", .{});
    row("software frame", "{d} bytes", .{layout.software_frame_bytes});
    row("scratch memory", "{d} bytes, shared by every level", .{layout.scratch_bytes});
    row("session queues", "{d} bytes per level session", .{layout.session_queue_bytes});
    row("actor slots", "{d} (level {d}, corpses {d}, bullet marks {d}, no limit {d})", .{
        actor_slots.capacity,
        actor_slots.level_actors,
        actor_slots.corpses,
        actor_slots.bullet_marks,
        actor_slots.unlimited_actors,
    });

    row("actor storage", "{d} bytes per level session", .{layout.session_actor_bytes});
    row("network router", "{d} bytes per game", .{layout.router_storage_bytes});

    std.debug.print("\n", .{});
    row("known storage floor", "{d} bytes", .{layout.known_storage_bytes});

    std.debug.print(
        "\nTODO: Give runtime containers fixed startup capacities.\n" ++
            "Native libraries, thread stacks, bootstrap and the allocator owner are additional.\n",
        .{},
    );
}

/// The known storage floor against the heap, one character per MiB of the
/// shipping profile.
fn printBar() void {
    const parts = [_]bar.Part{
        .{
            .letter = 'R',
            .name = "resource store",
            .bytes = limits.current.resource_bytes + layout.resource_handles_bytes + layout.resource_store_bytes,
        },
        .{
            .letter = 'M',
            .name = "movies",
            .bytes = layout.movie_workspace_bytes + layout.movie_decoder_bytes,
        },
        .{ .letter = 'S', .name = "sound", .bytes = layout.sound_state_bytes },
        .{
            .letter = 'F',
            .name = "frame drawing",
            .bytes = layout.software_frame_bytes + layout.framebuffer_bytes,
        },
        .{ .letter = 'C', .name = "scratch memory", .bytes = layout.scratch_bytes },
        // Two sessions overlap while a level changes.
        .{
            .letter = 'L',
            .name = "two level sessions",
            .bytes = 2 * (layout.session_queue_bytes + layout.session_actor_bytes),
        },
    };

    var used: u64 = 0;

    for (parts) |part| used += part.bytes;

    std.debug.assert(used == layout.known_storage_bytes);

    std.debug.print("reserved at startup\n", .{});
    bar.print(&parts, limits.current.heap_bytes);
    std.debug.print("\n", .{});
}
