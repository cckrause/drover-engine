//! What the player carries into the next level, kept between levels the
//! way a saved game keeps the player: the player record and the player
//! module, written into a fixed slot of the game's memory.
//!
//! A saved game registers its items' sounds again when it loads. Carried
//! items still hold the sounds they registered in earlier levels, so
//! reading them back looks those sounds up instead.

const std = @import("std");

const sound_registration = @import("../audio/registration.zig");
const audio_runtime = @import("../audio/runtime.zig");
const inventory_module = @import("../player/inventory.zig");
const PlayerFlags = @import("../player/flags.zig").PlayerFlags;
const Mode = @import("../player/weapon_config.zig").Mode;
const bits = @import("../util/bits.zig");
const player_save = @import("player.zig");
const player_module = @import("player_module.zig");
const sound = @import("sound.zig");
const stream = @import("stream.zig");

pub const Slot = struct {
    bytes: [max_bytes]u8 = undefined,
    len: usize = 0,
};

/// The longest carry the save reader accepts: every inventory slot filled
/// with a weapon, every text as long as the reader allows and every sound
/// present.
pub const max_bytes = player_bytes + tasks_bytes;

fn text(comptime longest: usize) usize {
    return 1 + longest;
}

// A name of 13 bytes or more is written cut to its first 13.
const sound_bytes = 1 + text(13) + 4 + 1 + 4 + 4 + 1;
const costume_bytes = 1 + text(255) + 4 + 2 + 4 + 4 + 4 + 4 + 4 + 1 + text(32);

const weapon_bytes = text(63) + text(31) + text(63) + text(31) + 1 + 4 + 4 + 2 + 3 * 2 +
    3 * 2 + 2 + 2 + 2 + 3 * 2 + 3 * 2 + 11 * sound_bytes +
    3 * @typeInfo(Mode).@"struct".field_names.len * 4 + 4 + 4 + 1 + 1 + 4 + 4 + 4 + text(31) +
    text(31);

const item_bytes = 4 + 4 + text(31) + text(31) + text(31) + 1 + 1 + text(255) +
    costume_bytes + 2 * sound_bytes + 4 * 4 + @max(sound_bytes, weapon_bytes);

// The player record's numbers, without its two texts and its slots.
const player_numbers_bytes = 1 + 4 + 4 + 4 + 2 * 2 + 3 * 4 + 4 + 2 + 4 + 4 + 4 + 4 + 1;
const player_bytes = player_numbers_bytes + text(31) + 25 * (1 + item_bytes) + text(31);

const tasks_bytes = 3 * 4 + 2 * (1 + 2 * 4) + 4 + 4;

/// The shortest carry: empty texts, empty slots and no running tasks.
const min_bytes = player_numbers_bytes + text(0) + 25 + text(0) + 3 * 4 + 1 + 1 + 4 + 4;

/// Writes `session`'s inventory into `slot`. Lit lamps and running
/// sheriff stars and cloaks stay behind; the next level reopens the
/// player.
pub fn write(slot: *Slot, session: anytype) !void {
    slot.len = 0;

    var player = try player_save.capture(session, Captured{
        .audio = session.sound_ledger.audio,
        .own = &session.sound_ledger,
        .inherited = session.inherited_sound_ledgers,
    });

    var flags = bits.from(PlayerFlags, player.flags);

    flags.lamp_on = false;
    player.flags = bits.word(flags);
    player.booleans_a4 = @splat(false);

    var tasks = player_module.capture(&session.inventory);

    tasks.star = null;
    tasks.cloak = null;

    var writer = stream.Writer.fixed(&slot.bytes);

    writeRecords(&writer, player, &tasks) catch |err| return switch (err) {
        error.WriterFull => error.CarriedInventoryTooLarge,
        else => |other| other,
    };

    slot.len = writer.bytes.items.len;

    std.debug.assert(slot.len >= min_bytes and slot.len <= max_bytes);
}

/// Reads the inventory back from `slot`, with its strings in `a`. The
/// items' sound names are borrowed from where `sounds` found them: the
/// audio runtime's registrations or the new level's copy of the sound
/// lists. They stay valid while the items hold those sounds.
pub fn read(
    slot: *const Slot,
    a: std.mem.Allocator,
    now: u32,
    sounds: Found,
) !inventory_module.Inventory {
    if (slot.len == 0) return error.NothingCarried;

    std.debug.assert(slot.len >= min_bytes and slot.len <= max_bytes);

    var reader: stream.Reader = .{ .bytes = slot.bytes[0..slot.len] };
    const player = try player_save.State.read(&reader, a);
    const tasks = try player_module.State.read(&reader);

    try reader.end();

    var inventory: inventory_module.Inventory = .{
        .health = player.health,
        .player_flags = bits.from(PlayerFlags, player.flags),
        .selected = player.selected,
        .selected_weapon = player.selected_weapon,
        .browse_cursor = player.browse_cursor,
        .browsing = player.browsing,
        .cloak_active = player.booleans_a4[0],
        .cloak_visible = player.booleans_a4[1],
        .sheriff_active = player.booleans_a4[2],
        .sheriff_visible = player.booleans_a4[3],
        .character = player.character,
        .player_definition = player.definition,
        .player_name = player.name_138,
        .aim_angles = player.angles_64,
        .clock = now,
    };

    for (player.inventory, inventory.slots[1..]) |item, *slot_item| {
        const owned = item orelse continue;
        slot_item.* = try player_save.restoreInventory(owned, sounds);
    }

    player_module.apply(&inventory, tasks);

    // The player reader refuses slot numbers past the inventory.
    std.debug.assert(inventory.selected < inventory.slots.len);
    std.debug.assert(inventory.selected_weapon < inventory.slots.len);

    return inventory;
}

fn writeRecords(
    writer: *stream.Writer,
    player: player_save.State,
    tasks: *player_module.State,
) !void {
    try player.write(writer);
    try tasks.write(writer);
}

/// Where the carried items' sound records come from: the bound audio
/// runtime, or without one the sounds this level and the earlier ones
/// registered.
const Captured = struct {
    audio: ?*audio_runtime.Runtime,
    own: *const sound_registration.Ledger,
    inherited: []const sound_registration.Ledger,

    pub fn capture(self: Captured, name: ?[]const u8) !?sound.Record {
        const requested = name orelse return null;

        if (self.audio) |audio| return sound.capture(audio, requested);

        const record = newest(self.own, requested) orelse for (0..self.inherited.len) |i| {
            if (newest(&self.inherited[self.inherited.len - 1 - i], requested)) |found| break found;
        } else return error.MissingCarriedSound;

        var result: sound.Record = .{
            .name = record.name,
            .resource_type = record.resource_type,
            .priority = record.priority,
            .flags = record.flags,
            .registered_at = record.registered_at,
            .volume = record.volume,
        };

        if (result.name.len >= 13) {
            result.name = result.name[0..13];
            result.zero_tail = true;
        }

        std.debug.assert(result.name.len < 13 or result.zero_tail);

        return result;
    }

    fn newest(
        ledger: *const sound_registration.Ledger,
        name: []const u8,
    ) ?audio_runtime.Registration {
        var index = ledger.records.items.len;

        while (index != 0) {
            index -= 1;

            const record = ledger.records.items[index];
            if (!ledger.handles.items[index].released and sound.matches(
                record.name,
                name,
            )) return record;
        }

        return null;
    }
};

/// Where a carried item finds the sounds it still holds: the audio runtime
/// the last level was bound to, or without one the sounds the earlier
/// levels registered, handed to the new level.
pub const Found = struct {
    audio: ?*audio_runtime.Runtime,
    ledgers: []const sound_registration.Ledger,

    pub fn restore(self: Found, record: ?sound.Record) !?[]const u8 {
        const value = record orelse return null;

        if (self.audio) |audio| {
            var walk = audio.inUse();

            while (walk.next()) |index| {
                const registered = audio.registrations.items[index].name;
                if (sameSound(registered, value.name)) return registered;
            }

            return error.MissingCarriedSound;
        }

        for (0..self.ledgers.len) |i| {
            const ledger = &self.ledgers[self.ledgers.len - 1 - i];

            for (ledger.records.items, ledger.handles.items) |registered, handle| {
                if (!handle.released and sameSound(
                    registered.name,
                    value.name,
                )) return registered.name;
            }
        }

        return error.MissingCarriedSound;
    }
};

fn sameSound(registered: []const u8, carried: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(registered, carried)) return true;

    return carried.len == 13 and registered.len > 13 and std.ascii.startsWithIgnoreCase(
        registered,
        carried,
    );
}

test "the slot holds the longest carry the save reader accepts" {
    const a = std.testing.allocator;
    const player = longestPlayer();
    var tasks: player_module.State = .{
        .star = .{ .due = 0, .parameter = 0 },
        .cloak = .{ .due = 0, .parameter = 0 },
    };

    var writer: stream.Writer = .{ .allocator = a };
    defer writer.deinit();

    try player.write(&writer);
    try tasks.write(&writer);

    // The native name has to be a real one, so it is the only text
    // shorter than the reader allows.
    const native_short = 31 - longest_native.len;

    try std.testing.expectEqual(max_bytes, writer.bytes.items.len + 25 * native_short);

    var slot: Slot = .{};
    var fixed = stream.Writer.fixed(&slot.bytes);

    try player.write(&fixed);

    var short = stream.Writer.fixed(slot.bytes[0..100]);
    try std.testing.expectError(error.WriterFull, player.write(&short));
}

const longest_native = "Weapon_PistolHandler";
const longest_sound: sound.Record = .{ .name = &@as([13]u8, @splat('X')), .registered_at = 0, .zero_tail = true };

fn longestPlayer() player_save.State {
    return .{
        .character = 'J',
        .definition = &@as([31]u8, @splat('D')),
        .word_1c = 0,
        .health = 0,
        .energy = 0,
        .angles_64 = @splat(0),
        .words_8c = @splat(0),
        .flags = 0,
        .short_9c = 0,
        .booleans_a4 = @splat(false),
        .selected = 0,
        .selected_weapon = 0,
        .browse_cursor = 0,
        .browsing = false,
        .inventory = @splat(longestItem()),
        .name_138 = &@as([31]u8, @splat('M')),
    };
}

fn longestItem() player_save.Inventory {
    return .{
        .allocation_size = 0x250,
        .item_class = 0,
        .name = &@as([31]u8, @splat('I')),
        .ground_item = &@as([31]u8, @splat('G')),
        .native = longest_native,
        .no_show = false,
        .no_drop = false,
        .wax_resource = &@as([255]u8, @splat('W')),
        .instance = .{ .resource = &@as([255]u8, @splat('R')), .playback = .{}, .native = &@as([32]u8, @splat('B')) },
        .success_sound = longest_sound,
        .failure_sound = longest_sound,
        .flags = 0,
        .count = 0,
        .maximum = 0,
        .use_id = 0,
        .weapon = longestWeapon(),
    };
}

fn longestWeapon() player_save.Weapon {
    return .{
        .native_88 = &@as([63]u8, @splat('N')),
        .costume_name = &@as([31]u8, @splat('C')),
        .native_e8 = &@as([63]u8, @splat('E')),
        .scope_item = &@as([31]u8, @splat('S')),
        .has_scope = true,
        .scope_x = 0,
        .scope_y = 0,
        .rest = 0,
        .fire = @splat(0),
        .empty = @splat(0),
        .reload = 0,
        .extra = 0,
        .scope_rest = 0,
        .scope_fire = @splat(0),
        .scope_empty = @splat(0),
        .fire_sound = @splat(longest_sound),
        .empty_sound = @splat(longest_sound),
        .action_sound = @splat(longest_sound),
        .reload_sound = longest_sound,
        .extra_sound = longest_sound,
        .modes = @splat(.{}),
        .flash = 0,
        .kick = 0,
        .infinite = false,
        .auto_reload = false,
        .loaded = 0,
        .capacity = 0,
        .multiples = 0,
        .projectile = &@as([31]u8, @splat('P')),
        .ammo = &@as([31]u8, @splat('A')),
    };
}
