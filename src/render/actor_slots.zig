//! A level session's actor slots: one fixed set, the same size for every
//! level. A level's own objects take the first slots, in object order, and
//! keep them for the whole level. Actors made during play take the rest.
//!
//! A slot made during play goes back on the free list once its actor is gone
//! and nothing points at it any more, so spawning and removing actors never
//! takes more memory. Actors made during play still run in the order they
//! were made, whatever slot they got; `Made` keeps that order.

const std = @import("std");

const level = @import("../assets/level.zig");
const blood = @import("../enemy/blood.zig");
const dynamic = @import("../enemy/dynamic.zig");
const inventory = @import("../player/inventory.zig");
const target = @import("../player/target.zig");
const projectile = @import("../projectile/runtime.zig");
const actor_links = @import("actor_links.zig");
const max_level_sectors = @import("backends/software/world.zig").max_level_sectors;
const Actor = @import("objects.zig").Actor;
const CorpsePool = @import("../enemy/lifecycle.zig").CorpsePool;
const ImpactState = @import("../enemy/impact.zig").State;

/// The original grows its actor pool without a limit, so the count is added
/// up from what can exist at once.
pub const capacity = level_actors + corpses + bullet_marks + unlimited_actors;

/// A level's objects and what they can leave behind: one dropped item per
/// enemy and each generator's MAX_GENERATEES. CANYON is the most of any
/// shipped level, with 655 objects and 99 enemies; a test checks them all.
pub const level_actors = 655 + 99;

/// Both keep a fixed number; the oldest goes when a new one comes.
pub const corpses = @typeInfo(@FieldType(CorpsePool, "actors")).array.len;
pub const bullet_marks = @typeInfo(@FieldType(ImpactState, "marks")).array.len;

/// TODO: Nothing in the original or the data limits blood, sparks, smoke,
/// fragments, bubbles, shots in flight, thrown items left lying around or
/// items dropped in network games. The most the test suite has in use at
/// once is 229 (the weapon pellet impact test), counting slots of removed
/// actors that wait for the next frame. Twice that leaves room for fights
/// busier than any test, like the session queues. Check it against custom
/// maps too.
pub const unlimited_actors = 2 * 229;

/// Every per-actor array a session keeps, all indexed by slot. Lives inside
/// the session, which stays at one address for its whole life.
pub const Storage = struct {
    actors: [capacity]?Actor,
    /// The live actors packed together for drawing and collision.
    drawn: [capacity]Actor,
    transformed: [capacity]level.Vec3,
    drawn_index: [capacity]?usize,
    removed: [capacity]bool,
    targets: [capacity]?target.Target,
    pickups: [capacity]?inventory.Pickup,
    projectiles: [capacity]?projectile.State,
    next_update: [capacity]i32,
    numbers: [capacity]u32,
    blood: [capacity]?blood.State,
    general: [capacity]?blood.State,
    splash: [capacity]?dynamic.SplashState,
    links: [capacity]actor_links.Node,
    /// The first actor in each sector.
    sector_heads: [max_level_sectors]?usize,
};

/// The slots made during play that are in use, in the order they were
/// made, and the ones free to hand out again.
pub const Made = struct {
    first: ?usize = null,
    last: ?usize = null,
    next: [capacity]?usize = undefined,
    previous: [capacity]?usize = undefined,
    listed: [capacity]bool = @splat(false),
    free: [capacity]usize = undefined,
    free_count: usize = 0,

    /// Puts `slot` at the end of the made order.
    pub fn append(self: *Made, slot: usize) void {
        std.debug.assert(slot < capacity);
        std.debug.assert(!self.listed[slot]);

        self.listed[slot] = true;
        self.next[slot] = null;
        self.previous[slot] = self.last;

        if (self.last) |last| self.next[last] = slot else self.first = slot;

        self.last = slot;
    }

    pub fn after(self: *const Made, slot: usize) ?usize {
        std.debug.assert(self.listed[slot]);

        return self.next[slot];
    }

    pub fn before(self: *const Made, slot: usize) ?usize {
        std.debug.assert(self.listed[slot]);

        return self.previous[slot];
    }

    /// The slot freed most recently, if any.
    pub fn takeFree(self: *Made) ?usize {
        if (self.free_count == 0) return null;

        self.free_count -= 1;
        const slot = self.free[self.free_count];

        std.debug.assert(!self.listed[slot]);

        return slot;
    }

    /// Takes `slot` out of the made order and onto the free list. Only call
    /// this between frames: a walk over the made order keeps the next slot
    /// it will visit, and that slot must stay listed.
    pub fn release(self: *Made, slot: usize) void {
        std.debug.assert(self.listed[slot]);
        std.debug.assert(self.free_count < capacity);

        if (self.previous[slot]) |previous| self.next[previous] = self.next[slot] else self.first = self.next[slot];

        if (self.next[slot]) |following| self.previous[following] = self.previous[slot] else self.last = self.previous[slot];

        self.listed[slot] = false;
        self.free[self.free_count] = slot;
        self.free_count += 1;
    }
};

/// Walks slots in the order their actors were made: the level's own objects
/// by slot, then actors made during play. Actors made after the walk starts
/// are left out, like a loop over the slots there were when it began.
pub const Order = struct {
    made: ?*const Made,
    level_count: usize,
    next_level: usize = 0,
    cursor: ?usize,
    last: ?usize,

    pub fn init(made: *const Made, level_count: usize) Order {
        std.debug.assert(level_count <= capacity);
        std.debug.assert((made.first == null) == (made.last == null));

        return .{
            .made = made,
            .level_count = level_count,
            .cursor = made.first,
            .last = made.last,
        };
    }

    /// Slots 0 up to `count` by number, for actor lists with no made order.
    pub fn byNumber(count: usize) Order {
        return .{ .made = null, .level_count = count, .cursor = null, .last = null };
    }

    pub fn next(self: *Order) ?usize {
        if (self.next_level < self.level_count) {
            self.next_level += 1;

            return self.next_level - 1;
        }

        const slot = self.cursor orelse return null;

        self.cursor = if (slot == self.last) null else self.made.?.after(slot);

        return slot;
    }
};

test "freed slots come back last-freed first and keep the made order" {
    var made: Made = .{};

    for ([_]usize{ 4, 5, 6, 7 }) |slot| made.append(slot);

    made.release(5);
    made.release(7);

    try std.testing.expectEqual(@as(?usize, 7), made.takeFree());

    made.append(7);

    try std.testing.expectEqual(@as(?usize, 5), made.takeFree());
    try std.testing.expectEqual(@as(?usize, null), made.takeFree());

    made.append(5);

    var order: [4]usize = undefined;
    var count: usize = 0;
    var cursor = made.first;

    while (cursor) |slot| : (cursor = made.after(slot)) {
        order[count] = slot;
        count += 1;
    }

    try std.testing.expectEqualSlices(usize, &.{ 4, 6, 7, 5 }, order[0..count]);
    try std.testing.expectEqual(@as(?usize, 7), made.before(5));
    try std.testing.expectEqual(@as(?usize, null), made.before(4));
}

test "releasing the only slot empties the made order" {
    var made: Made = .{};

    made.append(3);
    made.release(3);

    try std.testing.expectEqual(@as(?usize, null), made.first);
    try std.testing.expectEqual(@as(?usize, null), made.last);
    try std.testing.expectEqual(@as(usize, 1), made.free_count);
}

test "walking slots gives level slots by number, then made order, and leaves out later actors" {
    var made: Made = .{};

    for ([_]usize{ 4, 5, 6 }) |slot| made.append(slot);

    made.release(4);
    made.append(made.takeFree().?);

    var walk = Order.init(&made, 3);

    made.append(7);

    var order: [8]usize = undefined;
    var count: usize = 0;

    while (walk.next()) |slot| : (count += 1) order[count] = slot;

    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2, 5, 6, 4 }, order[0..count]);

    var numbered = Order.byNumber(2);

    try std.testing.expectEqual(@as(?usize, 0), numbered.next());
    try std.testing.expectEqual(@as(?usize, 1), numbered.next());
    try std.testing.expectEqual(@as(?usize, null), numbered.next());
}
