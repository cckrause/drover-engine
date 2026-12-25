//! What a flag, Tag or chicken game keeps track of: who carries what, where
//! the flags, their bases and the chicken are, and who is "it".
//!
//! Only the host changes it. The host sends the whole of it after every
//! change and again every few seconds, so a machine that missed something
//! is right again with the next message.

const std = @import("std");

const ActorKind = @import("../actor_flags.zig").ActorKind;
const message = @import("message.zig");

pub const capture_the_flag = 1;
pub const tag = 2;
pub const chicken = 3;
pub const secret_document = 4;

pub const Thing = enum {
    red_flag,
    blue_flag,
    red_base,
    blue_base,
    chicken,

    /// The item file the thing on the ground is made from.
    pub fn groundItem(self: Thing) []const u8 {
        return switch (self) {
            .red_flag => "grflag",
            .blue_flag => "gbflag",
            .red_base => "rfbase",
            .blue_base => "bfbase",
            .chicken => "gball",
        };
    }

    /// The item its carrier has, for the things that can be carried.
    pub fn carriedItem(self: Thing) ?[]const u8 {
        return switch (self) {
            .red_flag => "irflag",
            .blue_flag => "ibflag",
            .chicken => "iball",
            .red_base, .blue_base => null,
        };
    }

    pub fn base(self: Thing) ?Thing {
        return switch (self) {
            .red_flag => .red_base,
            .blue_flag => .blue_base,
            else => null,
        };
    }

    /// The team a flag or a base belongs to.
    pub fn team(self: Thing) u4 {
        return switch (self) {
            .red_flag, .red_base => 1,
            .blue_flag, .blue_base => 2,
            .chicken => 0,
        };
    }
};

/// A thing on the ground. Number 0 means it is not there.
pub const Placed = struct {
    number: u32 = 0,
    position: [3]f32 = @splat(0),
    sector: u16 = 0,
};

const flag_things = [_]Thing{ .red_flag, .blue_flag, .red_base, .blue_base };
const chicken_things = [_]Thing{.chicken};

/// The things a mode has, in the order the message carries them.
pub fn things(mode: u32) []const Thing {
    return switch (mode) {
        capture_the_flag => &flag_things,
        chicken => &chicken_things,
        else => &.{},
    };
}

const placed_size = 18;
const things_offset = message.header_size + 8;
pub const capacity = things_offset + placed_size * flag_things.len;

pub const ModeState = struct {
    /// The clients carrying the red flag, the blue flag and the chicken;
    /// 0 is nobody.
    red_flag: u8 = 0,
    blue_flag: u8 = 0,
    chicken: u8 = 0,
    /// The client that is "it".
    it: u8 = 0,
    placed: [std.enums.values(Thing).len]Placed = @splat(.{}),

    pub fn carrier(self: *const ModeState, thing: Thing) u8 {
        return switch (thing) {
            .red_flag => self.red_flag,
            .blue_flag => self.blue_flag,
            .chicken => self.chicken,
            .red_base, .blue_base => 0,
        };
    }

    pub fn setCarrier(self: *ModeState, thing: Thing, client: u8) void {
        switch (thing) {
            .red_flag => self.red_flag = client,
            .blue_flag => self.blue_flag = client,
            .chicken => self.chicken = client,
            .red_base, .blue_base => unreachable,
        }
    }

    pub fn at(self: *ModeState, thing: Thing) *Placed {
        return &self.placed[@backingInt(thing)];
    }

    pub fn get(self: *const ModeState, thing: Thing) Placed {
        return self.placed[@backingInt(thing)];
    }

    /// The one client whose playing time counts.
    pub fn timed(self: *const ModeState, mode: u32) u8 {
        return switch (mode) {
            tag => self.it,
            chicken => self.chicken,
            else => 0,
        };
    }

    /// What a player's kind says about the game: its team, what it carries
    /// and whether it is "it". `joined_team` is the team it chose.
    pub fn kind(self: *const ModeState, mode: u32, client: u8, joined_team: u4, base: ActorKind) ActorKind {
        std.debug.assert(client != 0);

        var result = base;

        result.team = joined_team;
        result.own_tint = 0;
        result.tint_table = 0;

        switch (mode) {
            capture_the_flag => {
                if (self.red_flag == client) result.own_tint |= carries_red_flag;
                if (self.blue_flag == client) result.own_tint |= carries_blue_flag;
            },
            tag => {
                result.team = if (self.it == client) 1 else 2;
                result.tint_table = if (self.it == client) is_it else 0;
            },
            chicken => {
                result.team = if (self.chicken == client) 1 else 2;
                result.tint_table = if (self.chicken == client) has_chicken else 0;
            },
            else => {},
        }

        return result;
    }

    pub fn write(self: *const ModeState, buffer: *[capacity]u8, own_client: u32, mode: u32) []u8 {
        const list = things(mode);
        const bytes = buffer[0 .. things_offset + placed_size * list.len];

        @memset(bytes, 0);
        @memcpy(bytes[0..message.header_size], &message.request(0x423, own_client));

        switch (mode) {
            capture_the_flag => {
                message.set(bytes, 0x10, self.red_flag);
                message.set(bytes, 0x14, self.blue_flag);
            },
            tag => message.set(bytes, 0x10, self.it),
            chicken => message.set(bytes, 0x10, self.chicken),
            else => {},
        }

        for (list, 0..) |thing, index| {
            const entry = bytes[things_offset + placed_size * index ..][0..placed_size];
            const value = self.get(thing);

            message.set(entry, 0, value.number);
            for (value.position, 0..) |word, axis| message.set(entry, 4 + 4 * axis, @bitCast(word));
            std.mem.writeInt(u16, entry[16..18], value.sector, .little);
        }

        return bytes;
    }

    /// Reads the host's message. `sectors` is the size of the open level, or
    /// null while no level is open and positions cannot be checked.
    pub fn read(bytes: []const u8, mode: u32, sectors: ?usize) !ModeState {
        const list = things(mode);
        if (bytes.len < things_offset + placed_size * list.len) return error.MalformedNetworkMessage;

        var state: ModeState = .{};

        const first = try clientNumber(message.get(bytes, 0x10));
        const second = try clientNumber(message.get(bytes, 0x14));

        switch (mode) {
            capture_the_flag => {
                state.red_flag = first;
                state.blue_flag = second;
            },
            tag => state.it = first,
            chicken => state.chicken = first,
            else => {},
        }

        for (list, 0..) |thing, index| {
            const entry = bytes[things_offset + placed_size * index ..][0..placed_size];
            const value = state.at(thing);

            value.number = message.get(entry, 0);
            value.sector = std.mem.readInt(u16, entry[16..18], .little);

            for (&value.position, 0..) |*word, axis| {
                word.* = @bitCast(message.get(entry, 4 + 4 * axis));
                if (!std.math.isFinite(word.*)) return error.MalformedNetworkMessage;
            }

            if (value.number == 0) continue;
            // The host makes these, so they carry its client number.
            if (message.client(value.number) != 1) return error.MalformedNetworkMessage;
            if (sectors) |count| if (value.sector >= count) return error.MalformedNetworkMessage;
        }

        return state;
    }

    fn clientNumber(word: u32) !u8 {
        return std.math.cast(u8, word) orelse error.MalformedNetworkMessage;
    }
};

const carries_red_flag: u3 = 1;
const carries_blue_flag: u3 = 2;
const has_chicken: u2 = 1;
const is_it: u2 = 2;

test "the state of a flag game survives the trip to another machine" {
    var state: ModeState = .{ .red_flag = 3, .blue_flag = 0 };
    state.at(.blue_flag).* = .{ .number = 0x805, .position = .{ 1, -2, 3.5 }, .sector = 7 };
    state.at(.red_base).* = .{ .number = 0x806, .position = .{ 4, 5, 6 }, .sector = 8 };

    var buffer: [capacity]u8 = undefined;
    const bytes = state.write(&buffer, 1, capture_the_flag);

    try std.testing.expectEqual(@as(usize, 0x18 + 4 * 0x12), bytes.len);
    try std.testing.expectEqual(state, try ModeState.read(bytes, capture_the_flag, 9));
    try std.testing.expectError(
        error.MalformedNetworkMessage,
        ModeState.read(bytes, capture_the_flag, 8),
    );

    try std.testing.expectError(
        error.MalformedNetworkMessage,
        ModeState.read(bytes[0 .. bytes.len - 1], capture_the_flag, 9),
    );

    message.set(bytes, 0x18 + 0x12 + 4, @bitCast(std.math.nan(f32)));
    try std.testing.expectError(
        error.MalformedNetworkMessage,
        ModeState.read(bytes, capture_the_flag, 9),
    );
}

test "a thing that does not carry the host's number is refused" {
    var state: ModeState = .{};
    state.at(.chicken).number = 0x1805;

    var buffer: [capacity]u8 = undefined;
    const bytes = state.write(&buffer, 1, chicken);

    try std.testing.expectError(error.MalformedNetworkMessage, ModeState.read(bytes, chicken, 1));
}

test "a player's kind shows its team, its flag, the chicken and who is it" {
    const player: ActorKind = .{ .player = true, .takes_hits = true };
    const bits = @import("../util/bits.zig");
    const state: ModeState = .{ .red_flag = 4, .blue_flag = 3, .chicken = 3, .it = 4 };

    try std.testing.expectEqual(@as(u32, 0x20091), bits.word(state.kind(capture_the_flag, 3, 1, player)));
    try std.testing.expectEqual(@as(u32, 0x10092), bits.word(state.kind(capture_the_flag, 4, 2, player)));
    try std.testing.expectEqual(@as(u32, 0x80091), bits.word(state.kind(chicken, 3, 0, player)));
    try std.testing.expectEqual(@as(u32, 0x100091), bits.word(state.kind(tag, 4, 0, player)));
    try std.testing.expectEqual(@as(u32, 0x92), bits.word(state.kind(tag, 3, 0, player)));
    try std.testing.expectEqual(@as(u32, 0x90), bits.word(state.kind(6, 3, 0, player)));
}
