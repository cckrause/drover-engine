//! Compile-only entry point: no SDL, libc, assets or target execution needed.
const layout = @import("memory/layout.zig");
const stacks = @import("memory/stacks.zig");

export fn droverKnownMemoryBytes() u64 {
    return layout.known_storage_bytes;
}

comptime {
    // Fails the compile when the deepest stack of steps does not fit.
    _ = stacks;
}
