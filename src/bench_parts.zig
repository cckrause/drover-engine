//! The engine parts the render bench draws with. The bench program lives in
//! `bench/` and reaches the engine only through this file.

pub const level = @import("assets/level.zig");
pub const texture = @import("assets/texture.zig");
pub const scene = @import("render/scene.zig");
pub const initial_state = @import("render/initial_state.zig");
pub const camera = @import("render/backends/software/camera.zig");
pub const walls = @import("render/backends/software/walls.zig");
pub const world = @import("render/backends/software/world.zig");
pub const ResourceStore = @import("platform/ResourceStore.zig");
pub const GameFiles = @import("platform/GameFiles.zig");
pub const Block = @import("memory/Block.zig");
pub const Scratch = @import("memory/Scratch.zig");
