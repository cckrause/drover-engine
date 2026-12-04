//! Build-selected memory limits, independent of the build host and CPU target.
//! Raising a limit is a deliberate source change. No runtime override or
//! fallback profile may expand storage after startup.

/// `original_pc` is the shipping profile. `development` has the same limits
/// with the growing setting, for measuring what a level or a change needs.
pub const Profile = enum { original_pc, development };

/// What the block does when its steps together pass the budget.
pub const Setting = enum {
    /// Builds for players: the block is exactly the budget, and a request
    /// that does not fit is the named "step full" error.
    fixed,
    /// Development only: the block is a far larger range of addresses, steps
    /// keep going past the budget, and the report says which step passed it
    /// and by how much. Closing a step hands its pages back to the system.
    growing,
};

pub const Limits = struct {
    heap_bytes: u64,
    setting: Setting,
    /// The heap SDL, ENet and `std.Io` keep apart from the block, because
    /// they take and free memory in any order and on other threads. Part of
    /// `heap_bytes`; the block gets the rest.
    small_heap_bytes: u64,
    /// The range the growing setting takes, by the target's pointer size.
    growing_range_bytes_64: u64,
    growing_range_bytes_32: u64,
    resource_bytes: u64,
    resource_handles: u32,
    movie_input_bytes: u64,
    sound_instances: u32,
    sound_voices: u32,
};

pub fn get(profile: Profile) Limits {
    const shipping: Limits = .{
        // Usable managed heap capacity; excludes process and host overhead.
        .heap_bytes = 64 * 1024 * 1024,
        .setting = .fixed,
        // TODO: Measure network games. SDL asks for the 640x480 window picture
        // in one 1.2 MiB piece, which the buddy heap rounds up to 2 MiB, so the
        // heap needs 4 MiB to have room for it next to everything else.
        .small_heap_bytes = 4 * 1024 * 1024,
        .growing_range_bytes_64 = 1024 * 1024 * 1024,
        // Leaves a 32-bit process room for SDL, drivers and the system.
        .growing_range_bytes_32 = 256 * 1024 * 1024,
        // The original game's default resource heap and handle count.
        .resource_bytes = 6000 * 1024,
        .resource_handles = 8192,
        // What the original asks for to stream a movie; one frame must fit.
        .movie_input_bytes = 1024 * 1024,
        // Size of the original's playing-sound table; the mixer still has eight voices.
        .sound_instances = 200,
        .sound_voices = 8,
    };

    return switch (profile) {
        .original_pc => shipping,
        .development => development: {
            var limits = shipping;

            limits.setting = .growing;

            break :development limits;
        },
    };
}
