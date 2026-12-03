//! The memory tests open sessions with. Tests run one at a time and each
//! session gives its level step back when it closes, so one block is enough;
//! a test that keeps two levels open at once, like two machines in a network
//! game or a save loaded next to the game it came from, takes the second
//! block for the other one. The scratch step is the first block's; both
//! levels' short work takes turns with it.

const std = @import("std");

const Block = @import("../memory/Block.zig");
const Scratch = @import("../memory/Scratch.zig");

/// Room for the largest level the tests open, with what a session keeps
/// next to it.
const block_bytes = 64 * 1024 * 1024;

var first_storage: [block_bytes]u8 align(std.heap.page_size_min) = undefined;
var second_storage: [block_bytes]u8 align(std.heap.page_size_min) = undefined;
var first_block: Block = undefined;
var second_block: Block = undefined;
var first_ready = false;
var second_ready = false;
var scratch_memory: ?Scratch = null;

pub fn block() *Block {
    return prepared(&first_block, &first_ready, &first_storage);
}

/// For the second of two levels open at the same time.
pub fn secondBlock() *Block {
    return prepared(&second_block, &second_ready, &second_storage);
}

pub fn scratch() *Scratch {
    if (scratch_memory == null) scratch_memory = .init(block());

    return &scratch_memory.?;
}

fn prepared(target: *Block, ready: *bool, storage: []u8) *Block {
    if (!ready.*) {
        target.init(storage, .{ .budget = storage.len, .setting = .fixed });
        ready.* = true;
    }

    return target;
}
