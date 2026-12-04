//! Target-sized accounting for resource and movie storage, sound state,
//! decoder storage, frame buffers, the scratch memory and level session actor
//! and queue storage.
//! TODO: Account for cache capacities.

const std = @import("std");

const sound = @import("../audio/engine.zig");
const sound_runtime = @import("../audio/runtime.zig");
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
// Movie input, images and sound, reserved once in main; the decoders' own
// state lives with each playing movie.
pub const movie_workspace_bytes: u64 = @sizeOf(MovieWorkspace);
pub const movie_decoder_bytes: u64 = @sizeOf(codec.Decoder) + @sizeOf(pcm.Decoder);
// The window picture and the copy of the game a menu shows behind it, both
// reserved once in main.
pub const framebuffer_bytes: u64 = 2 * 640 * 480;
// The software renderer's frame storage, reserved once in main, sized for a
// 640-wide view and the largest shipped level.
pub const software_frame_bytes: u64 = @sizeOf(world.Workspace);

// The one scratch memory, reserved once in main and lent to each level.
// Saving and loading are its biggest users.
pub const scratch_bytes: u64 = save_session.scratch_bytes;

// Queues each level session holds from frame to frame, allocated with the
// session. One session at a time: the old level closes before the next opens.
pub const session_queue_bytes: u64 = @sizeOf(session_queues.Storage) +
    inf.max_pending * @sizeOf(inf.Pending) + inf.max_effects * @sizeOf(inf.Effect);

// Every actor slot's arrays and the made-order list, held inside each level
// session.
pub const session_actor_bytes: u64 = @sizeOf(actor_slots.Storage) + @sizeOf(actor_slots.Made);

// The router's message storage, allocated with each new game's router; one
// game at a time.
pub const router_storage_bytes: u64 = message_store.MessageStore.storageBytes(
    router.max_queued_bytes,
    router.max_queued_messages,
);

// Every entry above once. `stacks.zig` checks that its steps hold exactly
// this, so an entry added here has to land in a step.
pub const known_storage_bytes: u64 = limits.current.resource_bytes + resource_handles_bytes + resource_store_bytes +
    sound_state_bytes + movie_workspace_bytes + movie_decoder_bytes +
    framebuffer_bytes + software_frame_bytes + scratch_bytes +
    session_queue_bytes + session_actor_bytes + router_storage_bytes;

pub const reservation_bytes: u64 = MemoryBudget.reservationSize(limits.heap_bytes) catch
    @compileError("Memory profile reservation exceeds the target address space");

pub const heap_metadata_bytes: u64 = reservation_bytes - limits.current.heap_bytes;

comptime {
    if (known_storage_bytes > limits.current.heap_bytes)
        @compileError("Known target storage exceeds the memory profile; review capacities");
    if (reservation_bytes > std.math.maxInt(usize))
        @compileError("Memory profile bookkeeping exceeds the target address space");
}
