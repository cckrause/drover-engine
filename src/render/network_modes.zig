//! Flag, Tag and chicken games inside a level.
//!
//! The host decides everything from what it sees itself: which player stands
//! on a flag, who touches whom, who brought a flag home. No other machine
//! asks for a capture or claims one, so there is nothing to cheat with. The
//! other machines copy the host's state: they put the same flags on the
//! ground, colour the same players and show the same texts.

const std = @import("std");

const ActorKind = @import("../actor_flags.zig").ActorKind;
const level_module = @import("../assets/level.zig");
const messages_module = @import("../assets/messages.zig");
const campaign = @import("../campaign.zig");
const item_spawn = @import("../enemy/item_spawn.zig");
const database_module = @import("../network/database.zig");
const contract = @import("../network/driver.zig");
const message = @import("../network/message.zig");
const mode_state = @import("../network/mode_state.zig");
const no_start = @import("../network/server.zig").no_start;
const collision = @import("../player/collision.zig");
const inventory = @import("../player/inventory.zig");
const network_actors = @import("network_actors.zig");
const network_level = @import("network_level.zig");
const FixedList = @import("../util/fixed_list.zig").FixedList;
const ModeState = mode_state.ModeState;
const Thing = mode_state.Thing;
const Placed = mode_state.Placed;
const Vec3 = level_module.Vec3;

/// How much closer than touching still counts, as for every pickup.
const reach = 1.0;

/// "It" cannot change hands again this soon after the last time.
const tag_pause_ms = 5000;

const carried_things = [_]Thing{ .red_flag, .blue_flag, .chicken };
const flags = [_]Thing{ .red_flag, .blue_flag };

/// What a level remembers for these games besides the shared state.
pub const LevelState = struct {
    /// The carried items, read once and kept for the level.
    items: [carried_things.len]?inventory.Definition = @splat(null),
    /// Where each carrier was last seen, for when it dies or leaves.
    last_place: [carried_things.len]?Place = @splat(null),
    /// Whether the red and the blue flag stand at their base.
    at_home: [flags.len]bool = @splat(false),
    tagged_at: ?u32 = null,
    team_text_shown: bool = false,
};

const Place = struct { position: Vec3, sector: usize };

/// A living player somewhere in the level.
const Body = struct {
    client: u8,
    team: u4,
    place: Place,
    radius: f32,
    height: f32,
};

const Bodies = FixedList(Body, error{TooManyPlayers});
const BodyBuffer = [contract.max_players]Body;

/// Runs once in every level pass, after the messages.
pub fn step(session: anytype) !void {
    if (!session.game_type.isNetwork()) return;

    if (session.router.own_client == 1 and session.server_enabled) try decide(session);

    try showPlayers(session);
    try carryOwn(session);
}

/// Takes over the host's state and tells the player what changed.
pub fn receive(session: anytype, bytes: []const u8) !void {
    const new = try ModeState.read(bytes, session.mode, session.level.sectors.len);
    const old = session.database.modes;

    if (session.router.own_client != 1) try copyThings(session, &old, &new);

    session.database.modes = new;
    try announce(session, &old, &new);
}

fn decide(session: anytype) !void {
    if (!session.startup.server.started) return;

    var buffer: BodyBuffer = undefined;
    var bodies = Bodies.init(&buffer);
    try livingPlayers(session, &bodies);

    const changed = switch (session.mode) {
        mode_state.capture_the_flag => try decideFlags(session, bodies.items),
        mode_state.tag => decideTag(session, bodies.items),
        mode_state.chicken => try decideChicken(session, bodies.items),
        else => false,
    };

    rememberCarriers(session, bodies.items);

    if (changed) try session.startup.sendModes();
}

fn livingPlayers(session: anytype, bodies: *Bodies) !void {
    if (session.network_player_bound and !session.stand_in and session.inventory.health > 0) {
        const player = &session.player;

        try bodies.append(.{
            .client = @intCast(session.router.own_client),
            .team = (try network_level.actorEntity(session)).team,
            .place = .{ .position = player.position, .sector = player.sector },
            .radius = player.radius,
            .height = player.body_height,
        });
    }

    for (session.remote_players.items) |remote| {
        const actor = session.actor_slots[remote.source] orelse continue;
        if (actor.flags.dead or actor.secondary_flags.waiting_for_start) continue;

        try bodies.append(.{
            .client = message.client(session.actor_numbers[remote.source]),
            .team = actor.secondary_flags.team,
            .place = .{ .position = actor.position, .sector = actor.sector },
            .radius = actor.collision_radius,
            .height = actor.height,
        });
    }
}

fn decideFlags(session: anytype, bodies: []const Body) !bool {
    const server = &session.startup.server;
    if (server.red_start == no_start) return false;

    const state = &server.modes;
    var changed = try placeBases(session);

    if (try dropLost(session, bodies)) changed = true;

    for (flags, &session.modes.at_home) |flag, *home| {
        if (state.carrier(flag) != 0 or present(session, state.get(flag))) continue;

        try putHome(session, flag, home);
        changed = true;
    }

    for (bodies) |body| {
        if (body.team != 1 and body.team != 2) continue;
        if (try touchFlags(session, body)) changed = true;
        if (try bringHome(session, body)) changed = true;
    }

    return changed;
}

fn placeBases(session: anytype) !bool {
    const server = &session.startup.server;
    var changed = false;

    for ([_]Thing{ .red_base, .blue_base }, [_]u32{ server.red_start, server.blue_start }) |base, start| {
        if (present(session, server.modes.get(base))) continue;

        try put(session, base, try startPlace(session, server.starts[start]));
        changed = true;
    }

    return changed;
}

/// A player's own flag goes back to its base; the other team's flag is
/// picked up.
fn touchFlags(session: anytype, body: Body) !bool {
    const state = &session.startup.server.modes;
    var changed = false;

    for (flags, &session.modes.at_home) |flag, *home| {
        if (state.carrier(flag) != 0) continue;

        const own = flag.team() == body.team;
        if (own and home.*) continue;
        if (!try standsOn(session, body, flag)) continue;

        if (own) {
            try putHome(session, flag, home);
        } else {
            try take(session, flag);
            state.setCarrier(flag, body.client);
            home.* = false;
        }

        changed = true;
    }

    return changed;
}

/// The point for a team: a player carrying the other team's flag reaches its
/// own base while its own flag is there.
fn bringHome(session: anytype, body: Body) !bool {
    const startup = session.startup;
    const state = &startup.server.modes;
    const own: usize = body.team - 1;
    const other = flags[1 - own];

    if (state.carrier(other) != body.client or !session.modes.at_home[own]) return false;
    if (!try standsOn(session, body, flags[own].base().?)) return false;

    try putHome(session, other, &session.modes.at_home[1 - own]);

    startup.router.team_points[body.team] +|= 1;

    try commentEveryone(session, if (body.team == 1) capture_text_red else capture_text_blue);
    try startup.sendScores();

    return true;
}

fn decideTag(session: anytype, bodies: []const Body) bool {
    const state = &session.startup.server.modes;
    const now = session.animation_time;

    if (state.it == 0 or session.router.clients[state.it].player == null) {
        const old = state.it;
        state.it = if (bodies.len == 0) 0 else bodies[random(session, bodies.len)].client;

        if (state.it != 0) session.modes.tagged_at = now;

        return state.it != old;
    }

    if (session.modes.tagged_at) |last| if (now -% last < tag_pause_ms) return false;

    const it = for (bodies) |body| {
        if (body.client == state.it) break body;
    } else return false;

    for (bodies) |body| {
        if (body.client == it.client or !near(it, body.place.position, body.radius, body.height)) continue;
        if (!(wayClear(session, it, body.place.position) catch false)) continue;

        state.it = body.client;
        session.modes.tagged_at = now;

        return true;
    }

    return false;
}

fn decideChicken(session: anytype, bodies: []const Body) !bool {
    const server = &session.startup.server;
    const state = &server.modes;
    var changed = try dropLost(session, bodies);

    if (state.chicken != 0) return changed;

    if (!present(session, state.get(.chicken))) {
        if (server.start_count == 0) return changed;

        const start = server.starts[random(session, server.start_count)];
        try put(session, .chicken, try startPlace(session, start));
        changed = true;
    }

    for (bodies) |body| {
        if (!try standsOn(session, body, .chicken)) continue;

        try take(session, .chicken);
        state.chicken = body.client;

        return true;
    }

    return changed;
}

/// Whatever a dead or departed player carried falls where it was last seen.
fn dropLost(session: anytype, bodies: []const Body) !bool {
    const state = &session.startup.server.modes;
    var changed = false;

    for (carried_things, session.modes.last_place) |thing, last| {
        const carrier = state.carrier(thing);
        if (carrier == 0 or find(bodies, carrier) != null) continue;

        state.setCarrier(thing, 0);
        changed = true;

        // Without a last place it is put back like a thing that got lost.
        if (last) |place| try put(session, thing, place);
    }

    return changed;
}

fn rememberCarriers(session: anytype, bodies: []const Body) void {
    const state = &session.startup.server.modes;

    for (carried_things, &session.modes.last_place) |thing, *last| {
        const body = find(bodies, state.carrier(thing));
        last.* = if (body) |found| found.place else null;
    }
}

fn find(bodies: []const Body, client: u8) ?Body {
    for (bodies) |body| if (body.client == client) return body;

    return null;
}

fn startPlace(session: anytype, start: message.Start) !Place {
    const spawn = try level_module.Spawn.fromStart(&session.level, start);

    return .{ .position = spawn.position, .sector = spawn.sector };
}

fn putHome(session: anytype, flag: Thing, home: *bool) !void {
    const state = &session.startup.server.modes;
    const base = state.get(flag.base().?);

    try take(session, flag);
    state.setCarrier(flag, 0);
    try put(session, flag, .{
        .position = .{ .x = base.position[0], .y = base.position[1], .z = base.position[2] },
        .sector = base.sector,
    });
    home.* = true;
}

fn put(session: anytype, thing: Thing, place: Place) !void {
    var position = place.position;

    // A base stands on the floor; the rest falls there by itself.
    if (thing.base() == null and thing.team() != 0) position.y = try session.scene.floorHeight(
        &session.level,
        place.sector,
        .{ .x = position.x, .z = position.z },
    );

    const source = try item_spawn.spawn(
        session,
        thing.groundItem(),
        .{ .position = position, .sector = place.sector },
    ) orelse return error.MissingModeItem;

    markLocal(session, source);

    session.startup.server.modes.at(thing).* = .{
        .number = session.actor_numbers[source],
        .position = .{ position.x, position.y, position.z },
        .sector = @intCast(place.sector),
    };
}

/// Takes a thing off the ground, if it is there.
fn take(session: anytype, thing: Thing) !void {
    const placed = session.startup.server.modes.at(thing);

    try removeThing(session, placed.*);
    placed.* = .{};
}

fn removeThing(session: anytype, placed: Placed) !void {
    const source = sourceOf(session, placed) orelse return;
    try network_actors.deleteActor(session, source);
}

fn present(session: anytype, placed: Placed) bool {
    return sourceOf(session, placed) != null;
}

fn sourceOf(session: anytype, placed: Placed) ?usize {
    if (placed.number == 0) return null;

    const object = session.database.find(placed.number) orelse return null;

    return switch (object) {
        .actor => |source| if (source < session.actor_slots.len and !session.removed_actors[source]) source else null,
        else => null,
    };
}

/// The state message carries these things, so they never travel as actors.
fn markLocal(session: anytype, source: usize) void {
    const actor = &session.actor_slots[source].?;

    actor.flags.local_only = true;
    actor.flags.changed = true;
    session.syncActor(source);
}

fn standsOn(session: anytype, body: Body, thing: Thing) !bool {
    const placed = session.startup.server.modes.get(thing);
    const actor = session.actor_slots[sourceOf(session, placed) orelse return false].?;

    if (!near(body, actor.position, actor.collision_radius, actor.height)) return false;

    return wayClear(session, body, actor.position);
}

fn near(body: Body, position: Vec3, radius: f32, height: f32) bool {
    const own = body.place.position;
    const x = @as(f64, own.x) - position.x;
    const z = @as(f64, own.z) - position.z;
    const distance = @as(f64, @abs(body.radius)) + @abs(radius) + reach;

    if (x * x + z * z > distance * distance) return false;

    return own.y <= position.y + @abs(height) + reach and position.y <= own.y + @abs(body.height) + reach;
}

/// No wall between a player and what it touches.
fn wayClear(session: anytype, body: Body, position: Vec3) !bool {
    var target = position;

    return collision.pathClear(
        &session.level,
        &session.scene,
        .{ .entries = &.{} },
        body.place.sector,
        @min(body.height, 1.0),
        0.25,
        body.place.position,
        &target,
    );
}

/// The kind of every player, in the level and in the player list.
fn showPlayers(session: anytype) !void {
    const state = &session.database.modes;
    const router = session.router;

    for (session.remote_players.items) |*remote| {
        const actor = if (session.actor_slots[remote.source]) |*value| value else continue;
        const old = actor.secondary_flags;
        if (old.waiting_for_start) continue;

        const client = message.client(session.actor_numbers[remote.source]);
        if (client == 0) continue;

        const kind = state.kind(session.mode, client, old.team, old);

        if (router.clients[client].player) |*player| player.flags = kind;
        if (kind == old) continue;

        actor.secondary_flags = kind;
        remote.tint_due = 0;
        session.syncActor(remote.source);
    }

    if (session.network_player_bound) if (router.clients[router.own_client].player) |*player| {
        player.flags = try network_level.actorEntity(session);
    };
}

/// The flag or the chicken shows in its carrier's inventory.
fn carryOwn(session: anytype) !void {
    const state = &session.database.modes;
    const own: u8 = @truncate(session.router.own_client);
    const playing = session.network_player_bound and !session.stand_in and session.inventory.health > 0;

    for (carried_things, &session.modes.items) |thing, *item| {
        const name = thing.carriedItem().?;
        const slot = session.inventory.find(name);
        const wanted = playing and state.carrier(thing) == own;

        if (!wanted and slot != 0) try session.inventory.remove(slot);
        if (!wanted or slot != 0) continue;

        if (item.* == null) item.* = try inventory.Definition.load(
            session.arena.allocator(),
            &.{ session.object_archive, session.weapon_archive, session.system_archive },
            name,
        );

        _ = try session.inventory.acquire(item.*.?, 0);
    }
}

/// Takes the carried things out of a dying player's inventory.
pub fn dropOwn(session: anytype) !void {
    for (carried_things) |thing| {
        const slot = session.inventory.find(thing.carriedItem().?);
        if (slot != 0) try session.inventory.remove(slot);
    }
}

fn copyThings(session: anytype, old: *const ModeState, new: *const ModeState) !void {
    for (mode_state.things(session.mode)) |thing| {
        const before = old.get(thing);
        const after = new.get(thing);

        if (before.number != after.number) try removeThing(session, before);
        if (after.number == 0 or present(session, after)) continue;

        const source = try item_spawn.spawnNumbered(
            session,
            thing.groundItem(),
            .{
                .position = .{ .x = after.position[0], .y = after.position[1], .z = after.position[2] },
                .sector = after.sector,
            },
            after.number,
        ) orelse return error.MissingModeItem;

        markLocal(session, source);
    }
}

const capture_text_blue = "~5120";
const capture_text_red = "~5121";

/// The horn that goes with a team's capture.
pub fn commentSound(raw: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, raw, capture_text_blue)) return "hornblo1.wav";
    if (std.mem.eql(u8, raw, capture_text_red)) return "hornblo4.wav";

    return null;
}

fn commentEveryone(session: anytype, text: []const u8) !void {
    const own = (session.router.own_client & 0xff) << 11;

    try database_module.comment(session.router, text, own);
    try database_module.comment(session.router, text, 0);
}

fn announce(session: anytype, old: *const ModeState, new: *const ModeState) !void {
    const own: u8 = @truncate(session.router.own_client);

    if (new.red_flag != old.red_flag and new.red_flag == own) try say(session, 0x1409, 0, "powerup.wav");
    if (new.blue_flag != old.blue_flag and new.blue_flag == own) try say(session, 0x140a, 0, "powerup.wav");

    if (new.it != old.it and new.it != 0) {
        try say(session, if (new.it == own) 0x329 else 0x32a, new.it, "powerup.wav");
    }

    if (new.chicken != old.chicken) {
        if (new.chicken == own) try say(session, 0x32b, 0, "chicken2.wav") else if (new.chicken == 0)
            try say(session, 0x32d, 0, null)
        else
            try say(session, 0x32c, new.chicken, null);
    }
}

/// Shows one of the game's texts, with a player's name where it asks for one.
fn say(session: anytype, id: u32, client: u8, sound: ?[]const u8) !void {
    const template = messages_module.lookup(session.startup.messages, id) catch |err| switch (err) {
        error.MessageNotFound => return,
        else => return err,
    };

    var buffer: [0x100]u8 = undefined;
    const text = try campaign.printName(template, session.router.clients[client].playerName(), &buffer);
    try session.messages.postComment(text, session.animation_time);

    const basename = sound orelse return;
    const effects = session.active_effects orelse return;

    try effects.append(.{
        .sound = .{ .basename = basename, .priority = 0x40, .volume = 0x7f, .flags = .default },
    });
}

fn random(session: anytype, count: usize) usize {
    std.debug.assert(count > 0);

    const state = &session.enemy_shared.crt_random;
    state.* = state.* *% 0x343fd +% 0x269ec3 +% session.animation_time;

    return ((state.* >> 16) & 0x7fff) % count;
}

/// Whether a living player stands on a start, for the server's choice.
pub fn startOccupied(session: anytype, start: message.Start) bool {
    var buffer: BodyBuffer = undefined;
    var bodies = Bodies.init(&buffer);
    livingPlayers(session, &bodies) catch return false;

    const position: Vec3 = .{ .x = @bitCast(start[1]), .y = @bitCast(start[2]), .z = @bitCast(start[3]) };

    for (bodies.items) |body| if (near(body, position, body.radius, body.height)) return true;

    return false;
}

test "touching needs both the distance and the height" {
    const body: Body = .{
        .client = 3,
        .team = 1,
        .place = .{ .position = .{ .x = 0, .y = 0, .z = 0 }, .sector = 0 },
        .radius = 1.5,
        .height = 6,
    };

    try std.testing.expect(near(body, .{ .x = 3, .y = 0, .z = 0 }, 1, 2));
    try std.testing.expect(!near(body, .{ .x = 4, .y = 0, .z = 0 }, 1, 2));
    try std.testing.expect(near(body, .{ .x = 0, .y = 6.5, .z = 0 }, 1, 2));
    try std.testing.expect(!near(body, .{ .x = 0, .y = 8, .z = 0 }, 1, 2));
}
