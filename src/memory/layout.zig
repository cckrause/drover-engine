//! Target-sized parts of the block's steps: resource and movie storage,
//! sound state, decoder storage, frame buffers, what saving borrows, and a
//! level's actor and queue storage. `stacks.zig` adds them up by step.
//! TODO: Account for cache capacities.

const std = @import("std");

const sound = @import("../audio/engine.zig");
const sound_runtime = @import("../audio/runtime.zig");
const database = @import("../network/database.zig");
const message_store = @import("../network/message_store.zig");
const router = @import("../network/router.zig");
const MemoryBudget = @import("../platform/MemoryBudget.zig");
const ResourceStore = @import("../platform/ResourceStore.zig");
const actor_slots = @import("../render/actor_slots.zig");
const world = @import("../render/backends/software/world.zig");
const session_queues = @import("../render/session_queues.zig");
const inf = @import("../script/inf.zig");
const pcm = @import("../video/audio.zig");
const codec = @import("../video/smush_codec.zig");
const save_session = @import("../save/session.zig");
const carry = @import("../save/carry.zig");
const MovieWorkspace = @import("../video/workspace.zig").Workspace;
const limits = @import("limits.zig");

// One record per kept archive entry, made with the resource store at startup.
pub const resource_handles_bytes: u64 = limits.current.resource_handles * @as(
    u64,
    @sizeOf(ResourceStore.Record),
);

// The store itself: each mounted archive's directory and lookup table.
pub const resource_store_bytes: u64 = @sizeOf(ResourceStore);
// The engine's voices and the registration and loaded-sound tables, made
// once when the audio runtime opens.
pub const sound_state_bytes: u64 = @sizeOf(sound.Engine) + @sizeOf(sound_runtime.Tables);
// Movie input, images and sound, borrowed from the scratch step while a
// movie plays, with the decoders' own state.
pub const movie_workspace_bytes: u64 = @sizeOf(MovieWorkspace);
pub const movie_decoder_bytes: u64 = @sizeOf(codec.Decoder) + @sizeOf(pcm.Decoder);
// The window picture and the copy of the game a menu shows behind it, both
// in the run step.
pub const framebuffer_bytes: u64 = 2 * 640 * 480;
// A menu screen's picture, in the activity step.
pub const menu_picture_bytes: u64 = 640 * 480;
// The software renderer's frame storage, in each level step, sized for a
// 640-wide view and the largest shipped level.
pub const software_frame_bytes: u64 = @sizeOf(world.Workspace);

// What saving or loading a save borrows from the scratch step at most.
pub const scratch_bytes: u64 = save_session.scratch_bytes;

// Queues a level holds from frame to frame, in its level step.
pub const session_queue_bytes: u64 = @sizeOf(session_queues.Storage) +
    inf.max_pending * @sizeOf(inf.Pending) + inf.max_effects * @sizeOf(inf.Effect);

// Every actor slot's arrays and the made-order list, in the level step.
pub const session_actor_bytes: u64 = @sizeOf(actor_slots.Storage) + @sizeOf(actor_slots.Made);

// The level's list of recent messages, in its level step, sized for the
// most sectors and walls of any shipped level.
pub const recent_messages_bytes: u64 = @sizeOf(database.Repeat) * database.Repeats.capacity(
    world.max_level_sectors,
    world.max_level_walls,
    actor_slots.capacity + 1,
);

// The router's message storage, allocated with each new game's router; one
// game at a time.
pub const router_storage_bytes: u64 = message_store.MessageStore.storageBytes(
    router.max_queued_bytes,
    router.max_queued_messages,
);

// A network game's object number tables, made when it opens.
pub const network_tables_bytes: u64 = @sizeOf(database.Table) * database.Kind.network.tables();

// The inventory a campaign carries from one level into the next, made when
// it opens.
pub const carry_slot_bytes: u64 = @sizeOf(carry.Slot);

// Every entry above once. `stacks.zig` checks that its steps hold exactly
// this, so an entry added here has to land in a step.
pub const known_storage_bytes: u64 = limits.current.resource_bytes + resource_handles_bytes +
    resource_store_bytes + sound_state_bytes + movie_workspace_bytes + movie_decoder_bytes +
    framebuffer_bytes + menu_picture_bytes + software_frame_bytes + scratch_bytes +
    session_queue_bytes + session_actor_bytes + recent_messages_bytes + router_storage_bytes +
    network_tables_bytes + carry_slot_bytes;

// What the small heap takes from the system, its bookkeeping included.
pub const reservation_bytes: u64 = MemoryBudget.reservationSize(limits.small_heap_bytes) catch
    @compileError("Memory profile reservation exceeds the target address space");

pub const heap_metadata_bytes: u64 = reservation_bytes - limits.current.small_heap_bytes;

comptime {
    if (reservation_bytes > std.math.maxInt(usize))
        @compileError("Memory profile bookkeeping exceeds the target address space");
}
