//! The window started the way the game starts it: SDL's memory comes from
//! the small heap through the real memory hooks, and SDL's dummy video
//! driver stands in for a screen, so it renders in software.
//!
//! A program of its own: SDL keeps some blocks past SDL_Quit, so the hooks
//! and the heap stay in place until the process ends, as they do in the game.

const std = @import("std");

const memory_limits = @import("memory/limits.zig");
const MemoryBudget = @import("platform/MemoryBudget.zig");
const c_memory = @import("platform/c_memory.zig");
const memory_hooks = @import("platform/memory_hooks.zig");
const sdl = @import("platform/sdl.zig");
const c = sdl.c;

test "the window starts and shows frames within the small heap" {
    const backing = std.heap.page_allocator;
    // On the heap and never given back unless SDL lets go of everything:
    // SDL may free its last blocks from library destructors at exit.
    const budget = try backing.create(MemoryBudget);

    budget.* = try MemoryBudget.init(backing, std.testing.io, memory_limits.small_heap_bytes);

    const hooks = try memory_hooks.install(budget.allocator());

    defer if (hooks.restore()) {
        budget.deinit(backing);
        backing.destroy(budget);
    };

    if (c.SDL_setenv("SDL_VIDEODRIVER", "dummy", 1) != 0) return error.SdlTestEnvironment;

    var pixels: [640 * 480]u8 = @splat(3);

    {
        const window = try sdl.Window.init(&pixels, 640, 480);
        defer window.deinit();
        var palette: [256]u32 = @splat(0x123456);

        // With no graphics card the frames go through the window surface.
        try std.testing.expect(window.output == .surface);

        for (0..3) |_| try window.present(&palette);

        // A window that is on no screen does not count as covered.
        try std.testing.expect(!window.cameBack());
    }

    try budget.check();
    try std.testing.expect(!c_memory.exhausted());
}
