//! The frame drawing storage and scratch memory tests open sessions with.
//! Tests run one at a time, a frame holds the drawing storage only while it
//! draws, and a job holds the scratch memory only while it runs, so one of
//! each is enough.

const layout = @import("../memory/layout.zig");
const Scratch = @import("../memory/Scratch.zig");
const world = @import("backends/software/world.zig");

var storage: world.Workspace = .{};
var scratch_storage: [layout.scratch_bytes]u8 = undefined;
var scratch_memory: ?Scratch = null;

pub fn get() *world.Workspace {
    return &storage;
}

pub fn scratch() *Scratch {
    if (scratch_memory == null) scratch_memory = .init(&scratch_storage);

    return &scratch_memory.?;
}
