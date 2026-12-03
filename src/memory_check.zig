//! Compile-only entry point: no SDL, libc, assets or target execution needed.
const stacks = @import("memory/stacks.zig");

export fn droverKnownMemoryBytes() u64 {
    return stacks.total(stacks.sizes, stacks.deepest(stacks.sizes));
}

comptime {
    // Fails the compile when the deepest stack of steps does not fit.
    _ = stacks;
}
