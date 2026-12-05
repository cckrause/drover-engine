//! The audio runtime: the mounted sound archives, the registrations a level
//! made, and the requests that turn into playing instances.
//!
//! A registration is matched by name against a 13-byte field that is not
//! terminated for longer names, so two sounds whose names share that prefix
//! are the same registration as far as this layer is concerned.
//!
//! Three things are kept apart: registrations (who asked for a sound),
//! loaded sounds (a sound file's samples, read on first play) and playing
//! instances (in the engine). Both tables have a fixed size and hand out
//! retired entries again. A loaded sound goes when its registration does,
//! or at the level's end if the level read it; neither happens while
//! anything still plays it.

const std = @import("std");

const bits = @import("../util/bits.zig");
const FixedList = @import("../util/fixed_list.zig").FixedList;

const lab = @import("../assets/lab.zig");
const level = @import("../assets/level.zig");
const campaign = @import("../campaign.zig");
const title = @import("../game/title.zig");
const ResourceStore = @import("../platform/ResourceStore.zig");
const GameFiles = @import("../platform/GameFiles.zig");
const camera = @import("../render/backends/software/camera.zig");
const scene = @import("../render/scene.zig");
const fixtures = @import("../testing/fixtures.zig");
const ambient_module = @import("ambient.zig");
const asset = @import("asset.zig");
const sound = @import("engine.zig");
const music = @import("music.zig");
const occlusion = @import("occlusion.zig");
const Archive = ResourceStore.Archive;
pub const Request = @import("request.zig").Request;

pub const Registration = struct {
    name: []const u8,
    resource_type: u32 = 0x57415644,
    priority: u8 = 64,
    flags: sound.Flags = .{ .effects = true },
    registered_at: u32,
    volume: u8 = 127,
};

pub const World = struct {
    level: *const level.Level,
    scene: *const scene.Scene,
    angles: *const camera.Angles,
    listener_sector: usize,
    listener_eye: level.Vec3,
    visibility: ?*occlusion.Cache = null,
};

/// One entry per sound file in the shipped sound archives: OLSFX.LAB has 239
/// and OLTAUNT.LAB 1,236; the system archive and the patches have none. A
/// name is registered at most once at a time, so this many registrations
/// can only be in use if every sound file is. Names no archive holds take an
/// entry too and share that room, since no level comes near using every
/// file. A test checks the shipped archives.
pub const max_sounds = 239 + 1236;

pub const TooManySounds = error{TooManySounds};

pub const References = struct { count: i32 = 1, active: bool = true, stop_all_instances: u32 = 0 };

/// Set by the output device: lets go of every voice it is playing, so no
/// voice reads a loaded sound after it is gone.
pub const Mixer = struct {
    context: *anyopaque,
    stopAll: *const fn (context: *anyopaque) void,
};

/// The tables' storage, made once when the runtime opens.
pub const Tables = struct {
    registrations: [max_sounds]Registration,
    registration_refs: [max_sounds]References,
    registration_names: [max_sounds]lab.NameBuffer,
    /// Registrations in use, oldest first; lookups walk them in this order.
    next: [max_sounds]?u16,
    previous: [max_sounds]?u16,
    free_registrations: [max_sounds]u16,
    waves: [max_sounds]asset.Wave,
    names: [max_sounds][]const u8,
    resource_names: [max_sounds]lab.NameBuffer,
    resource_flags: [max_sounds]sound.Flags,
    registration_ids: [max_sounds]u32,
    lifetimes: [max_sounds]ResourceStore.Lifetime,
    free_resources: [max_sounds]u16,
};

/// The registration of a loaded sound that has gone.
pub const retired = std.math.maxInt(u32);

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    tables: *Tables,
    archives: [3]Archive,
    /// Where the mounted sound archives lie.
    directory: []const u8,
    directory_buffer: [std.fs.max_path_bytes]u8 = undefined,
    music_directory: []const u8,
    music_directory_buffer: [std.fs.max_path_bytes]u8 = undefined,
    engine: sound.Engine = .{ .effects_volume = 58, .speech_volume = 58 },
    /// Loaded sounds, by number. A gone entry keeps its place, with the
    /// registration `retired` and no name, until it is handed out again.
    waves: FixedList(asset.Wave, TooManySounds),
    names: FixedList([]const u8, TooManySounds),
    resource_flags: FixedList(sound.Flags, TooManySounds),
    registration_ids: FixedList(u32, TooManySounds),
    free_resource_count: usize = 0,
    /// Registrations by number, retired ones included until they are reused.
    registrations: FixedList(Registration, TooManySounds),
    registration_refs: FixedList(References, TooManySounds),
    first_registration: ?u16 = null,
    last_registration: ?u16 = null,
    free_registration_count: usize = 0,
    instance_registrations: [sound.instance_count]?u32 = @splat(null),
    startup_registered: bool = false,
    doors_registered: bool = false,
    default_pickup_registration: ?u32 = null,
    /// The open level's memory, from `beginLevel` until `endLevel`: its sight
    /// lines, music script, ambient sounds and looping sounds live there. Its
    /// owner gives it back all at once, so the runtime never frees from it.
    level_memory: ?std.mem.Allocator = null,
    loops: std.AutoHashMapUnmanaged(usize, Handle) = .empty,
    visibility: ?occlusion.Cache = null,
    script: ?music.Script = null,
    music_resources: ?Archive = null,
    music_name: []const u8 = "",
    music_name_buffer: lab.NameBuffer = undefined,
    player: ?music.Player = null,
    music_track: ?MusicTrack = null,
    music_generation: u64 = 0,
    music_deadline: ?u32 = null,
    music_pause_depth: u32 = 0,
    music_pause_remaining: ?u32 = null,
    /// Said once that the disc images were added without their track lists.
    told_no_music: bool = false,
    ambient: ?ambient_module.Scheduler = null,
    ambient_resources: []u32 = &.{},
    mixer: ?Mixer = null,

    const Handle = struct { id: u32, generation: u64 };

    pub fn open(
        a: std.mem.Allocator,
        data_path: []const u8,
        system: Archive,
    ) !*Runtime {
        const self = try create(a, undefined);
        errdefer self.deinit();

        const directory = std.fs.path.dirname(data_path) orelse ".";
        if (directory.len > self.music_directory_buffer.len) return error.NameTooLong;

        @memcpy(self.music_directory_buffer[0..directory.len], directory);
        self.music_directory = self.music_directory_buffer[0..directory.len];

        try self.mountSounds(data_path, system);

        return self;
    }

    /// A runtime with the given archives and nothing mounted by it; tests
    /// use it directly.
    pub fn create(a: std.mem.Allocator, archives: [3]Archive) !*Runtime {
        const self = try a.create(Runtime);
        errdefer a.destroy(self);
        const tables = try a.create(Tables);

        self.* = .{
            .allocator = a,
            .tables = tables,
            .archives = archives,
            .directory = "",
            .music_directory = "",
            .waves = .init(&tables.waves),
            .names = .init(&tables.names),
            .resource_flags = .init(&tables.resource_flags),
            .registration_ids = .init(&tables.registration_ids),
            .registrations = .init(&tables.registrations),
            .registration_refs = .init(&tables.registration_refs),
        };

        return self;
    }

    pub fn remount(self: *Runtime, data_path: []const u8, system: Archive) !void {
        if (self.visibility != null or self.script != null) return error.AudioLevelAlreadyLoaded;

        try self.mountSounds(data_path, system);
    }

    /// Mounts the sound archives that sit next to `data_path`. Samples kept
    /// from the archives mounted before stay valid until their lifetime ends.
    fn mountSounds(self: *Runtime, data_path: []const u8, system: Archive) !void {
        const directory = std.fs.path.dirname(data_path) orelse ".";
        if (directory.len > self.directory_buffer.len) return error.NameTooLong;

        const slots = [_]ResourceStore.Slot{ .sounds_1, .sounds_2 };

        self.archives[0] = system;

        for (title.current.sound_archives, slots, self.archives[1..]) |name, slot, *archive| {
            var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const path = std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ directory, name }) catch
                return error.NameTooLong;

            system.store.mount(slot, path) catch |err| {
                std.log.err("cannot load sound archive {s}: {s}", .{ path, @errorName(err) });
                return err;
            };

            archive.* = system.store.archive(slot);
        }

        @memcpy(self.directory_buffer[0..directory.len], directory);
        self.directory = self.directory_buffer[0..directory.len];
    }

    /// Reads the samples menus play with no level open, for the whole run.
    pub fn readRunSounds(self: *const Runtime, names: []const []const u8) !void {
        for (names) |name| {
            const archive = try self.soundArchive(name) orelse return error.SoundResourceNotFound;

            _ = try archive.keep(name, asset.resource_type, .run);
        }
    }

    pub fn deinit(self: *Runtime) void {
        self.endLevel();
        self.allocator.destroy(self.tables);
        self.allocator.destroy(self);
    }

    pub fn register(self: *Runtime, name: []const u8) !u32 {
        return self.registerAt(name, 0x57415644, 64, 0);
    }

    pub fn declare(
        self: *Runtime,
        name: []const u8,
        resource_type: u32,
        priority: u8,
        now: u32,
    ) !u32 {
        if (resource_type != 0x57415644) return error.UnsupportedSoundResourceType;
        if (name.len == 0) return error.UnsupportedSoundName;
        if (name.len > lab.max_name_len) return error.NameTooLong;

        var walk = self.inUse();

        while (walk.next()) |id| if (try self.nameMatches(
            self.registrations.items[id].name,
            name,
        )) {
            self.registration_refs.items[id].count +%= 1;
            return id;
        };

        const id: u32 = if (self.free_registration_count > 0) reuse: {
            self.free_registration_count -= 1;
            break :reuse self.tables.free_registrations[self.free_registration_count];
        } else fresh: {
            try self.registrations.append(undefined);
            try self.registration_refs.append(undefined);
            break :fresh @intCast(self.registrations.items.len - 1);
        };

        const stored = self.tables.registration_names[id][0..name.len];

        @memcpy(stored, name);

        self.registrations.items[id] = .{
            .name = stored,
            .resource_type = resource_type,
            .priority = priority,
            .registered_at = now,
        };

        self.registration_refs.items[id] = .{};

        self.linkRegistration(@intCast(id));

        return id;
    }

    /// The registrations in use, oldest first.
    pub fn inUse(self: *const Runtime) InUse {
        return .{ .runtime = self, .cursor = self.first_registration };
    }

    pub const InUse = struct {
        runtime: *const Runtime,
        cursor: ?u16,

        pub fn next(self: *InUse) ?u32 {
            const id = self.cursor orelse return null;
            self.cursor = self.runtime.tables.next[id];

            return id;
        }
    };

    fn linkRegistration(self: *Runtime, id: u16) void {
        self.tables.next[id] = null;
        self.tables.previous[id] = self.last_registration;

        if (self.last_registration) |last| self.tables.next[last] = id else self.first_registration = id;

        self.last_registration = id;
    }

    fn unlinkRegistration(self: *Runtime, id: u16) void {
        const next = self.tables.next[id];
        const previous = self.tables.previous[id];

        if (previous) |value| self.tables.next[value] = next else self.first_registration = next;
        if (next) |value| self.tables.previous[value] = previous else self.last_registration = previous;
    }

    pub fn soundStartsWith(self: *const Runtime, prefix: []const u8) !bool {
        for (self.archives) |archive| {
            var buffer: [2]Archive = undefined;

            for (archive.patches(
                &buffer,
            )) |patch| if (try archiveStartsWith(patch, prefix)) return true;

            if (try archiveStartsWith(archive, prefix)) return true;
        }

        return false;
    }

    pub fn lookup(self: *const Runtime, name: []const u8) ?u32 {
        var walk = self.inUse();

        while (walk.next()) |id| if (std.ascii.eqlIgnoreCase(
            self.registrations.items[id].name,
            name,
        )) return id;

        return null;
    }

    pub fn replaceDefaultPickup(self: *Runtime, name: []const u8, now: u32) !u32 {
        if (self.default_pickup_registration) |previous| {
            self.releaseRegistration(previous);
            self.default_pickup_registration = null;
        }

        const id = try self.declare(name, 0x57415644, 64, now);
        self.default_pickup_registration = id;

        return id;
    }

    /// Retires the registration once nothing holds or plays it, and with it
    /// the sounds loaded for it. Both entries are handed out again later.
    pub fn releaseRegistration(self: *Runtime, id: u32) void {
        const refs = &self.registration_refs.items[id];
        if (!refs.active) return;

        refs.count -%= 1;
        if (refs.count != 0) return;
        if (self.instanceCount(id) != 0) return;

        for (self.engine.voices) |voice| if (voice.active and voice.asset < self.registration_ids.items.len and
            self.registration_ids.items[voice.asset] == id) return;

        refs.active = false;
        self.unlinkRegistration(@intCast(id));

        self.tables.free_registrations[self.free_registration_count] = @intCast(id);
        self.free_registration_count += 1;

        for (self.registration_ids.items, 0..) |owner, resource| if (owner == id) self.retireResource(resource);
    }

    pub fn allocateInstance(self: *Runtime, registration: u32) ?u32 {
        const id = self.engine.allocateInstance() orelse return null;
        self.instance_registrations[id] = registration;

        return id;
    }

    pub fn instanceCount(self: *const Runtime, registration: u32) u32 {
        var count = self.registration_refs.items[registration].stop_all_instances;

        for (self.engine.allocated, self.instance_registrations) |allocated, owner| if (allocated and owner == registration) {
            count +%= 1;
        };

        return count;
    }

    pub fn stopAll(self: *Runtime) void {
        for (self.engine.allocated, self.instance_registrations) |allocated, owner| if (allocated) {
            if (owner) |registration| self.registration_refs.items[registration].stop_all_instances +%= 1;
        };
        self.engine.stopAll();
    }

    pub fn registerAt(
        self: *Runtime,
        name: []const u8,
        resource_type: u32,
        priority: u8,
        now: u32,
    ) !u32 {
        var name_buffer: lab.NameBuffer = undefined;
        const native_name = if (std.fs.path.extension(
            name,
        ).len == 0) try lab.printName(&name_buffer, "{s}.wav", .{name}) else name;

        const registration = self.lookup(
            native_name,
        ) orelse try self.declare(native_name, resource_type, priority, now);

        const wanted = native_name;

        for (self.names.items, 0..) |stored, i| if (self.registration_ids.items[i] == registration and std.ascii.eqlIgnoreCase(stored, wanted)) return @intCast(i);

        const archive = try self.soundArchive(wanted) orelse return error.SoundResourceNotFound;
        // Samples loaded while a level is open belong to it and go when it ends.
        const lifetime = levelLifetime(archive);
        const wave = try asset.decode(try archive.keep(wanted, asset.resource_type, lifetime));

        const resource: usize = if (self.free_resource_count > 0) reuse: {
            self.free_resource_count -= 1;
            break :reuse self.tables.free_resources[self.free_resource_count];
        } else fresh: {
            try self.waves.append(undefined);

            self.names.append(undefined) catch unreachable;
            self.resource_flags.append(undefined) catch unreachable;
            self.registration_ids.append(undefined) catch unreachable;
            break :fresh self.waves.items.len - 1;
        };

        const stored = self.tables.resource_names[resource][0..wanted.len];

        @memcpy(stored, wanted);

        self.names.items[resource] = stored;
        self.waves.items[resource] = wave;
        self.resource_flags.items[resource] = self.registrations.items[registration].flags;
        self.registration_ids.items[resource] = registration;
        self.tables.lifetimes[resource] = lifetime;

        return @intCast(resource);
    }

    fn retireResource(self: *Runtime, resource: usize) void {
        std.debug.assert(self.registration_ids.items[resource] != retired);

        for (self.engine.voices) |voice| std.debug.assert(!voice.active or voice.asset != resource);

        self.registration_ids.items[resource] = retired;
        self.names.items[resource] = "";
        self.waves.items[resource] = undefined;
        self.tables.free_resources[self.free_resource_count] = @intCast(resource);
        self.free_resource_count += 1;
    }

    /// Starts the level's sounds; what they need comes from `level_memory`,
    /// which must outlive `endLevel`.
    pub fn beginLevel(
        self: *Runtime,
        level_memory: std.mem.Allocator,
        geometry: *const level.Level,
        resources: Archive,
        now: u32,
    ) !void {
        if (self.visibility != null or self.script != null or self.level_memory != null)
            return error.AudioLevelAlreadyLoaded;

        self.level_memory = level_memory;
        self.visibility = try occlusion.Cache.init(level_memory, geometry);
        self.music_resources = resources;
        self.music_name = geometry.music;
        if (geometry.music.len == 0) return;

        const file = try self.musicScript(resources, geometry.music) orelse return;
        defer file.release();

        self.script = try music.Script.parse(level_memory, file.bytes);
        self.player = .{ .script = &self.script.? };

        try self.selectMusic(try self.player.?.start(), now);
    }

    pub fn restoreMusic(self: *Runtime, name: []const u8, cue: i32, now: u32) !void {
        const resources = self.music_resources orelse return error.MusicLevelNotLoaded;
        const memory = self.level_memory orelse return error.MusicLevelNotLoaded;
        const file = try self.musicScript(resources, name) orelse return error.ResourceNotFound;
        defer file.release();

        self.script = null;
        self.player = null;
        self.script = try music.Script.parse(memory, file.bytes);
        if (name.len > self.music_name_buffer.len) return error.NameTooLong;

        @memcpy(self.music_name_buffer[0..name.len], name);

        self.music_name = self.music_name_buffer[0..name.len];
        self.player = .{ .script = &self.script.? };

        try self.selectMusic(try self.player.?.restore(cue), now);
    }

    /// Borrows the music script until it is parsed.
    fn musicScript(self: *const Runtime, resources: Archive, name: []const u8) !?ResourceStore.Borrowed {
        for ([_]Archive{ resources, self.archives[0] }) |archive| {
            return archive.borrow(name, 0x4d534342) catch |err| switch (err) {
                error.ResourceNotFound => continue,
                else => return err,
            };
        }

        return null;
    }

    pub fn endLevel(self: *Runtime) void {
        if (self.player) |*player| player.stop();

        self.player = null;

        if (self.music_track) |track| track.close();

        self.music_track = null;
        self.music_deadline = null;
        self.music_pause_remaining = null;
        self.music_pause_depth = 0;
        self.music_generation +%= 1;

        self.stopAll();

        // What the level took goes back with the level's memory.
        self.level_memory = null;
        self.loops = .empty;
        self.visibility = null;
        self.script = null;
        self.music_resources = null;
        self.music_name = "";
        self.ambient = null;
        self.ambient_resources = &.{};
        self.dropLevelSamples();
    }

    /// Forgets the sounds the level loaded, whose bytes go when the level's
    /// resources do. Everything was stopped first, and the device lets go of
    /// its voices here, before those bytes can be reused.
    fn dropLevelSamples(self: *Runtime) void {
        if (self.mixer) |mixer| mixer.stopAll(mixer.context);

        for (self.registration_ids.items, 0..) |owner, resource| {
            if (owner != retired and self.tables.lifetimes[resource] == .level) self.retireResource(
                resource,
            );
        }
    }

    pub fn pauseMusic(self: *Runtime, now: u32) void {
        if (self.music_pause_depth == 0) {
            if (self.music_deadline) |deadline| self.music_pause_remaining = deadline -% now;
        }
        self.music_pause_depth +%= 1;
    }

    pub fn resumeMusic(self: *Runtime, now: u32) void {
        if (self.music_pause_depth == 0) return;

        self.music_pause_depth -= 1;

        if (self.music_pause_depth == 0) {
            if (self.music_pause_remaining) |remaining| self.music_deadline = remaining +% now +% 1000;
            self.music_pause_remaining = null;
        }
    }

    pub fn musicPaused(self: *const Runtime) bool {
        return self.music_pause_remaining != null;
    }

    pub fn advanceMusic(self: *Runtime, now: u32) !void {
        if (self.musicPaused()) return;
        if (self.music_deadline) |deadline| if (music.due(deadline, now)) {
            try self.selectMusic(try self.player.?.finished(), now);
        };
    }

    pub fn musicStarted(self: *Runtime, now: u32) void {
        if (self.music_track) |track| {
            const duration = music.completionDelay(@intCast(track.sectors()));
            self.music_deadline = now +% duration;
            if (self.musicPaused()) self.music_pause_remaining = duration;
        }
    }

    pub fn beginAmbient(
        self: *Runtime,
        geometry: *const level.Level,
        objects: *const level.Objects,
        difficulty: campaign.Difficulty,
    ) !void {
        if (self.ambient != null) return error.AmbientAlreadyInitialized;

        const memory = self.level_memory orelse return error.AudioLevelNotLoaded;
        const scheduler = try ambient_module.Scheduler.init(
            memory,
            geometry,
            objects,
            difficulty,
        );

        const resources = try memory.alloc(u32, scheduler.sources.len);

        for (scheduler.sources, resources) |source, *resource| resource.* = try self.register(
            source.basename,
        );

        self.ambient = scheduler;
        self.ambient_resources = resources;
    }

    pub fn beginEmptyAmbient(self: *Runtime) !void {
        if (self.ambient != null) return error.AmbientAlreadyInitialized;
        self.ambient = .{ .sources = &.{}, .actions = &.{} };
        self.ambient_resources = &.{};
    }

    pub fn advanceAmbient(self: *Runtime, now: u32, listener_layer: f32) !void {
        const scheduler = if (self.ambient) |*value| value else return error.AmbientNotInitialized;

        for (try scheduler.poll(now, listener_layer)) |action| switch (action.kind) {
            .start => {
                const resource = self.ambient_resources[action.source];
                const source = &scheduler.sources[action.source];
                const registration = self.registration_ids.items[resource];
                const id = self.allocateInstance(registration) orelse {
                    source.handle = 0;
                    source.entered = false;
                    continue;
                };

                source.handle = id;

                const record = self.registrations.items[registration];
                var params = source.params();

                params.flags = bits.with(
                    record.flags,
                    .{ .spatial = true, .loop = true, .ambient = true },
                );

                params.priority = @bitCast(record.priority);
                params.volume = @bitCast(record.volume);
                _ = try self.engine.admit(
                    id,
                    resource,
                    self.waves.items[resource].sample_rate,
                    params,
                    now,
                );
            },
            .stop => {
                self.engine.stop(action.handle);
            },
        };
    }

    pub fn play(self: *Runtime, request: Request, world: ?World, now: u32) anyerror!?u32 {
        if (request.mode == .loop and request.source == null) return error.MissingSoundInstanceOwner;

        const current_listener = self.engine.listener;

        if (request.listener) |listener| self.engine.listener = listener;

        defer self.engine.listener = current_listener;

        if (request.mode == .stop or request.mode == .update) {
            const key = request.source orelse return error.MissingSoundInstanceOwner;
            const handle = self.loops.get(key) orelse {
                if (request.mode == .stop) return null;
                var retry = request;
                retry.mode = .loop;
                return self.play(retry, world, now);
            };

            if (request.mode == .stop) {
                if (self.engine.find(
                    handle.id,
                )) |voice| if (voice.generation == handle.generation) self.engine.stop(handle.id);

                _ = self.loops.remove(key);
                return null;
            }

            const voice = self.engine.find(handle.id) orelse return null;
            if (voice.generation != handle.generation) return null;

            const position = request.position orelse return error.MissingSoundPosition;
            var params = voice.params;

            params.position = .{ position.x, position.y, position.z };
            try self.engine.adjust(handle.id, params);
            return handle.id;
        }

        const priority = request.priority orelse 64;
        if (priority < -128 or priority > 127) return error.InvalidAudioPriority;

        const resource = self.registerAt(
            request.basename,
            0x57415644,
            @bitCast(@as(i8, @intCast(priority))),
            now,
        ) catch |err| switch (err) {
            error.SoundResourceNotFound => return null,
            else => return err,
        };

        var volume = request.volume orelse 127;
        const flags = request.flags orelse sound.RequestFlags.default;

        if (!request.occlusion_applied) if (request.sector) |sector| {
            const context = world orelse return error.MissingAudioWorld;
            const position = request.position orelse return error.MissingSoundPosition;
            const cache = context.visibility orelse (if (self.visibility) |*value| value else return error.MissingAudioWorld);

            volume = try cache.volume(
                context.level,
                context.scene,
                context.angles,
                sector,
                context.listener_sector,
                position,
                context.listener_eye,
                volume,
                flags,
                now,
            );
        };

        if (volume < -128 or volume > 127) return error.InvalidAudioVolume;

        var params = try sound.gameParams(
            @intCast(priority),
            @intCast(volume),
            flags,
            if (request.position) |p| .{ p.x, p.y, p.z } else null,
        );

        params.flags = bits.with(params.flags, self.resource_flags.items[resource]);
        params.flags = bits.with(
            params.flags,
            self.registrations.items[self.registration_ids.items[resource]].flags,
        );

        for (self.ambient_resources) |registered| if (registered == resource) {
            params.flags.loop = true;
            break;
        };

        const instance_id = self.allocateInstance(
            self.registration_ids.items[resource],
        ) orelse return null;

        const id = try self.engine.admit(
            instance_id,
            resource,
            self.waves.items[resource].sample_rate,
            params,
            now,
        );

        if (request.mode == .loop) {
            const key = request.source orelse return error.MissingSoundInstanceOwner;

            const memory = self.level_memory orelse return error.LoopingSoundWithoutLevel;

            if (id) |instance| try self.loops.put(
                memory,
                key,
                .{ .id = instance, .generation = self.engine.find(instance).?.generation },
            ) else _ = self.loops.remove(key);
        }

        return id;
    }

    fn nameMatches(self: *const Runtime, registered: []const u8, requested: []const u8) !bool {
        return nativeNameMatches(registered, requested) catch |err| {
            if (try self.soundArchive(
                registered,
            ) != null or try self.soundArchive(requested) != null) return err;

            return false;
        };
    }

    fn soundArchive(self: *const Runtime, name: []const u8) !?Archive {
        for (self.archives) |archive| {
            if (try archive.contains(name, asset.resource_type)) return archive;
        }

        return null;
    }

    fn archiveStartsWith(archive: Archive, prefix: []const u8) !bool {
        var entries = archive.directory().iterator();

        while (try entries.next()) |entry| {
            if (entry.resource_type != 0 and entry.resource_type != asset.resource_type) continue;
            if (std.ascii.startsWithIgnoreCase(entry.name, prefix)) return true;
        }

        return false;
    }

    fn selectMusic(self: *Runtime, track: ?music.Track, now: u32) !void {
        var opened: ?MusicTrack = null;
        var deadline: ?u32 = null;

        if (track) |selected| {
            opened = try self.openMusic(selected);

            if (opened) |picked| deadline = now +% music.completionDelay(@intCast(picked.sectors()));
        }

        if (self.music_track) |old| old.close();

        self.music_track = opened;
        self.music_generation +%= 1;
        self.music_deadline = deadline;
        self.music_pause_remaining = null;
    }

    /// The CD track `selected` names, or null when the game runs from disc
    /// images that came without their track lists and so has no music.
    fn openMusic(self: *Runtime, selected: music.Track) !?MusicTrack {
        const disc: []const u8 = if (std.ascii.eqlIgnoreCase(selected.disc(), "OUTLAWS_1"))
            "../AUDIO"
        else if (std.ascii.eqlIgnoreCase(selected.disc(), "OUTLAWS_2"))
            "../../OUTLAWS_CD2/AUDIO"
        else
            return error.UnsupportedMusicDisc;

        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(
            &path_buffer,
            "{s}/{s}/TRACK{d:0>2}.WAV",
            .{ self.music_directory, disc, selected.number },
        ) catch return error.NameTooLong;

        return MusicTrack.open(&self.archives[0].store.files, path) catch |err| switch (err) {
            error.DiscImageHasNoMusic => {
                if (!self.told_no_music) std.log.warn(
                    "no CD music: the disc images were added without their .mds or .cue files",
                    .{},
                );

                self.told_no_music = true;
                return null;
            },
            else => {
                std.log.err(
                    "cannot load music track {s}: {s}; the ripped audio tracks belong next to the game data",
                    .{ path, @errorName(err) },
                );

                return err;
            },
        };
    }
};

/// A ripped CD track: only its header is read when it is picked; the output
/// device reads the samples a piece at a time while it plays.
pub const MusicTrack = struct {
    file: GameFiles.File,
    /// Where the samples start in the file, and how many bytes they take.
    start: u64,
    len: u64,

    pub const sector_bytes = 2352;

    /// A ripped `.WAV` track in a folder, or a track of a disc image, which
    /// is raw samples with no header.
    pub fn open(files: *const GameFiles, path: []const u8) !MusicTrack {
        const file = try files.open(path);
        errdefer file.close();

        if (file.isRawAudio()) return .{ .file = file, .start = 0, .len = try file.length() };

        var header: [12]u8 = undefined;
        if (try readFolder(file, 0, &header) != header.len) return error.TruncatedWave;
        if (!std.mem.eql(u8, header[0..4], "RIFF") or !std.mem.eql(u8, header[8..12], "WAVE"))
            return error.UnsupportedAudioFormat;

        const end = @as(u64, std.mem.readInt(u32, header[4..8], .little)) + 8;
        if (end > try file.length()) return error.TruncatedWave;

        var format: ?asset.Wave = null;
        var cursor: u64 = header.len;

        // A plain walk over the chunks: the tracks are ripped files, not game data.
        while (cursor + 8 <= end) {
            var chunk: [8]u8 = undefined;
            if (try readFolder(file, cursor, &chunk) != chunk.len) return error.TruncatedWave;

            const size: u64 = std.mem.readInt(u32, chunk[4..8], .little);
            const start = cursor + chunk.len;
            if (size > end - start) return error.TruncatedWave;

            if (std.mem.eql(u8, chunk[0..4], "fmt ")) {
                var payload: [16]u8 = undefined;
                if (size < payload.len) return error.InvalidWaveFormat;
                if (try readFolder(file, start, &payload) != payload.len) return error.TruncatedWave;

                format = try asset.parseFormat(&payload);
            } else if (std.mem.eql(u8, chunk[0..4], "data")) {
                const wave = format orelse return error.MissingWaveFormat;

                if (wave.channels != 2 or wave.sample_rate != 44100 or wave.bits_per_sample != 16 or
                    size % sector_bytes != 0) return error.InvalidCdAudioTrack;

                return .{ .file = file, .start = start, .len = size };
            }

            cursor = start + size + (size & 1);
        }

        return error.MissingWaveData;
    }

    /// A read from a `.WAV` in a folder, which needs no sector buffer.
    fn readFolder(file: GameFiles.File, offset: u64, dest: []u8) !usize {
        std.debug.assert(file.place == .folder);

        return file.read(offset, dest, &.{});
    }

    pub fn close(self: MusicTrack) void {
        self.file.close();
    }

    pub fn sectors(self: MusicTrack) u64 {
        return self.len / sector_bytes;
    }

    /// Reads samples from `offset` bytes into the track; fewer than asked
    /// only at its end. Runs on the audio device's thread.
    pub fn read(self: MusicTrack, offset: u64, buffer: []u8) !usize {
        if (offset >= self.len) return 0;

        const count: usize = @intCast(@min(buffer.len, self.len - offset));
        if (try self.file.read(self.start + offset, buffer[0..count], &.{}) != count)
            return error.TruncatedWave;

        return count;
    }
};

pub fn nativeNameMatches(registered: []const u8, requested: []const u8) !bool {
    if (registered.len < 13) return std.ascii.eqlIgnoreCase(registered, requested);

    const count = @min(requested.len, 13);
    if (!std.ascii.eqlIgnoreCase(registered[0..count], requested[0..count])) return false;
    if (requested.len < 13) return false;

    return error.UnresolvedOriginalSoundNameTail;
}

fn levelLifetime(archive: Archive) ResourceStore.Lifetime {
    return if (archive.store.levelOpen()) .level else .run;
}

test "sound ownership frees only an unreferenced registration without instances" {
    const a = std.testing.allocator;
    const bytes = std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "testdata/sound-lifetime-reference.json",
        a,
        .limited(1024 * 1024),
    ) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };

    defer a.free(bytes);
    const Operation = struct {
        op: []const u8,
        name: []const u8,
        priority: u8 = 0,
        now: u32 = 0,
    };

    const Snapshot = struct {
        name: []const u8,
        priority: u8,
        registered_at: u32,
        references: i32,
        instances: u32,
    };

    const Corpus = struct {
        executable_sha256: []const u8,
        results_sha256: []const u8,
        cases: []struct {
            operations: []Operation,
            snapshots: [][]Snapshot,
            defaults: []?[]const u8,
        },
    };

    const parsed = try std.json.parseFromSlice(Corpus, a, bytes, .{});
    defer parsed.deinit();

    try std.testing.expectEqualStrings(
        "d2946541c007d5cf72f13c5b049e5a822768c064b6a1ebdb791881b187d44a4f",
        parsed.value.executable_sha256,
    );

    try std.testing.expectEqualStrings(
        "5c8aa903e8c9c00a9cabd62765417bc32f4fc1e3cc16138361b5a76efc086c68",
        parsed.value.results_sha256,
    );

    for (parsed.value.cases) |case| {
        const runtime = try Runtime.create(a, undefined);
        defer runtime.deinit();

        var instance: u32 = 0;

        for (case.operations, case.snapshots, case.defaults) |op, expected, default| {
            if (std.mem.eql(u8, op.op, "declare")) {
                _ = try runtime.declare(op.name, 0x57415644, op.priority, op.now);
            } else if (std.mem.eql(u8, op.op, "replace")) {
                _ = try runtime.replaceDefaultPickup(op.name, op.now);
            } else if (std.mem.eql(u8, op.op, "release")) {
                runtime.releaseRegistration(runtime.lookup(op.name).?);
            } else if (std.mem.eql(u8, op.op, "allocate")) {
                instance = runtime.allocateInstance(runtime.lookup(op.name).?).?;
            } else if (std.mem.eql(
                u8,
                op.op,
                "stop",
            )) runtime.engine.stop(instance) else return error.InvalidReferenceOperation;

            var position: usize = 0;

            var walk = runtime.inUse();

            while (walk.next()) |id| {
                const record = runtime.registrations.items[id];
                const refs = runtime.registration_refs.items[id];
                var instances: u32 = 0;

                for (runtime.engine.allocated, runtime.instance_registrations) |allocated, registration| if (allocated and registration == id) {
                    instances += 1;
                };

                try std.testing.expect(position < expected.len);
                try std.testing.expectEqualDeep(
                    expected[position],
                    Snapshot{
                        .name = record.name,
                        .priority = record.priority,
                        .registered_at = record.registered_at,
                        .references = refs.count,
                        .instances = instances,
                    },
                );

                position += 1;
            }

            try std.testing.expectEqual(expected.len, position);
            const default_name = if (runtime.default_pickup_registration) |id| runtime.registrations.items[id].name else null;
            try std.testing.expectEqualDeep(default, default_name);
        }
    }
}

test "default pickup replacement preserves unresolved name comparisons" {
    const a = std.testing.allocator;
    const name = "TRAINDR2.WAV.WAV";
    var data: [49]u8 = @splat(0);

    @memcpy(data[0..4], "LABN");

    std.mem.writeInt(u32, data[4..8], 0x10000, .little);
    std.mem.writeInt(u32, data[8..12], 1, .little);
    std.mem.writeInt(u32, data[12..16], name.len + 1, .little);
    std.mem.writeInt(u32, data[28..32], 0x57415644, .little);

    @memcpy(data[32..][0..name.len], name);

    const fixtures_module = @import("../testing/fixtures.zig");
    const archive = try fixtures_module.bytesArchive(&data, .system_1);
    defer fixtures_module.closeArchive(archive);
    const empty = try fixtures_module.emptyArchive(.system_1);
    defer fixtures_module.closeArchive(empty);

    for ([_]bool{ true, false }) |shipped| {
        const runtime = try Runtime.create(a, .{ if (shipped) archive else empty, empty, empty });
        defer runtime.deinit();

        _ = try runtime.replaceDefaultPickup(name, 100);

        const replacement = try runtime.replaceDefaultPickup(name, 200);
        try std.testing.expectEqual(
            @as(u32, 200),
            runtime.registrations.items[replacement].registered_at,
        );

        _ = runtime.allocateInstance(replacement).?;

        if (shipped) {
            try std.testing.expectError(
                error.UnresolvedOriginalSoundNameTail,
                runtime.replaceDefaultPickup(name, 300),
            );

            try std.testing.expectEqual(@as(?u32, null), runtime.default_pickup_registration);
        } else {
            const third = try runtime.replaceDefaultPickup(name, 300);

            try std.testing.expect(third != replacement);
            try std.testing.expectEqual(
                @as(u32, 300),
                runtime.registrations.items[third].registered_at,
            );

            try std.testing.expectEqual(@as(?u32, third), runtime.default_pickup_registration);
        }

        try std.testing.expect(runtime.registration_refs.items[replacement].active);
        try std.testing.expectEqual(
            @as(i32, 0),
            runtime.registration_refs.items[replacement].count,
        );
    }
}

test "mission popup music pause preserves the reference CD deadline and nested calls" {
    const a = std.testing.allocator;
    const runtime = try Runtime.create(a, undefined);
    defer runtime.deinit();

    runtime.music_deadline = 201882;
    const effect = (try runtime.engine.start(0, 11025, .{ .flags = .{ .effects = true } }, 1000)).?;
    runtime.pauseMusic(6000);

    try std.testing.expectEqual(@as(?u32, 195882), runtime.music_pause_remaining);
    try std.testing.expect(runtime.engine.find(effect).?.playing);

    runtime.pauseMusic(7000);
    try runtime.advanceMusic(300000);

    try std.testing.expectEqual(@as(u64, 0), runtime.music_generation);
    runtime.resumeMusic(299999);
    try std.testing.expect(runtime.musicPaused());
    runtime.resumeMusic(300000);

    try std.testing.expect(!runtime.musicPaused());
    try std.testing.expectEqual(@as(?u32, 496882), runtime.music_deadline);

    runtime.resumeMusic(400000);
    try std.testing.expectEqual(@as(?u32, 496882), runtime.music_deadline);
    runtime.endLevel();

    try std.testing.expect(runtime.engine.find(effect) == null);
    try std.testing.expect(runtime.music_deadline == null);

    runtime.pauseMusic(0);
    runtime.resumeMusic(10000);

    try std.testing.expect(runtime.music_deadline == null);
}

test "cancelled campaign starts Hideout ambient with each campaign difficulty" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const path = "inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB";

    inline for (.{ "OUTLAWS.LAB", "OLGEO.LAB", "OLSFX.LAB", "OLTAUNT.LAB" }) |name| {
        std.Io.Dir.cwd().access(
            io,
            "inputs/OUTLAWS_CD1/OUTLAWS/" ++ name,
            .{},
        ) catch |err| switch (err) {
            error.FileNotFound => return error.SkipZigTest,
            else => return err,
        };
    }

    const system = try fixtures.archive(path);

    const resources = try fixtures.archive("inputs/OUTLAWS_CD1/OUTLAWS/OLGEO.LAB");
    var geometry = try level.Level.parse(a, try resources.find("HIDEOUT.LVB", 0));
    defer geometry.deinit();
    var objects = try level.Objects.parse(a, try resources.find("HIDEOUT.OBB", 0));
    defer objects.deinit();

    for ([_]campaign.Difficulty{ .good, .bad, .ugly }) |difficulty| {
        var startup = try campaign.Startup.prepare(a, system, difficulty);
        defer startup.deinit(a);

        try std.testing.expect(startup.currentEvent().?.kind == .movie);
        try startup.finishMovie(true);
        const selected = try startup.selectLevel();

        try std.testing.expect(std.ascii.eqlIgnoreCase(selected.name, "hideout"));
        try std.testing.expectEqual(@as(usize, 1), startup.cancelled_movies);

        const runtime = try Runtime.open(a, path, system);
        defer runtime.deinit();
        var level_memory = std.heap.ArenaAllocator.init(a);
        defer level_memory.deinit();

        runtime.level_memory = level_memory.allocator();

        try runtime.beginAmbient(&geometry, &objects, startup.difficulty);
        try runtime.advanceAmbient(1, geometry.sectors[0].layer);

        try std.testing.expectEqual(@as(usize, 0), runtime.ambient.?.sources.len);
    }
}

test "queued audio uses emission state and retries only never-started loops" {
    const a = std.testing.allocator;
    const path = "inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB";

    const runtime = Runtime.open(
        a,
        path,
        try fixtures.archive(path),
    ) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };

    defer runtime.deinit();
    // Loops live in the level's memory; no level is open here.
    var level_memory = std.heap.ArenaAllocator.init(a);
    defer level_memory.deinit();

    runtime.level_memory = level_memory.allocator();

    try std.testing.expectError(
        error.MissingSoundInstanceOwner,
        runtime.play(.{ .basename = "RIFLOUT", .mode = .loop }, null, 99),
    );

    try std.testing.expectEqual(@as(u32, 0), runtime.engine.next_id);

    const current: sound.Listener = .{};
    var request: Request = .{
        .basename = "RIFLOUT",
        .position = .{ .x = 200, .y = 0, .z = 0 },
        .sector = 0,
        .volume = 63,
        .flags = .{ .loop = true },
        .source = 0,
        .mode = .loop,
        .occlusion_applied = true,
        .listener = .{ .position = .{ 200, 0, 0 } },
    };

    const captured = (try runtime.play(request, null, 100)).?;

    try std.testing.expectEqual(@as(i32, 28), runtime.engine.find(captured).?.effective_volume);
    try std.testing.expectEqual(current, runtime.engine.listener);

    try runtime.engine.updateListener(current);

    try std.testing.expectEqual(@as(i32, 1), runtime.engine.find(captured).?.effective_volume);
    try std.testing.expectEqual(@as(i8, 63), runtime.engine.find(captured).?.params.volume);

    request.source = 1;
    request.listener = current;

    try std.testing.expectEqual(@as(?u32, null), try runtime.play(request, null, 101));
    try std.testing.expect(!runtime.loops.contains(1));

    request.mode = .update;
    request.position = .{ .x = 0, .y = 0, .z = 0 };

    const retry = (try runtime.play(request, null, 102)).?;
    try std.testing.expectEqual(@as(u32, 3), retry);
    runtime.engine.stop(retry);

    try std.testing.expectEqual(@as(?u32, null), try runtime.play(request, null, 103));
    try std.testing.expectEqual(@as(u32, 3), runtime.engine.next_id);

    request.mode = .stop;
    _ = try runtime.play(request, null, 104);

    try std.testing.expect(!runtime.loops.contains(1));
}

test "ambient runtime preserves failed admission and shared resource loop state" {
    const a = std.testing.allocator;
    const path = "inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB";

    const runtime = Runtime.open(
        a,
        path,
        try fixtures.archive(path),
    ) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };

    defer runtime.deinit();
    // Loops live in the level's memory; no level is open here.
    var level_memory = std.heap.ArenaAllocator.init(a);
    defer level_memory.deinit();

    runtime.level_memory = level_memory.allocator();

    const archive = try fixtures.archive("inputs/OUTLAWS_CD1/OUTLAWS/OLGEO.LAB");
    var geometry = try level.Level.parse(a, try archive.find("HIDEOUT.LVB", 0));
    defer geometry.deinit();
    var objects = try level.Objects.parse(a, try archive.find("HIDEOUT.OBB", 0));
    defer objects.deinit();

    geometry.sectors[0].layer = 0;
    objects.entries[0].name = "BELL";
    objects.entries[0].sector_id = geometry.sectors[0].id;
    objects.entries[0].position = .{ .x = 0, .y = 0, .z = 0 };
    objects.entries[0].flags = .{ .sound_only = true };
    objects.entries[0].availability = .{ .difficulties = .{ .bad = true } };

    try runtime.beginAmbient(&geometry, &objects, .bad);
    try std.testing.expectEqual(@as(usize, 1), runtime.ambient.?.sources.len);
    runtime.engine.effects_volume = 0;
    try runtime.advanceAmbient(1, 0);

    try std.testing.expect(runtime.ambient.?.sources[0].entered);
    try std.testing.expectEqual(@as(u32, 1), runtime.ambient.?.sources[0].handle);

    runtime.engine.effects_volume = 58;
    try runtime.advanceAmbient(502, 0);

    try std.testing.expectEqual(@as(u32, 1), runtime.ambient.?.sources[0].handle);
    try std.testing.expectEqual(@as(u32, 1), runtime.engine.next_id);

    try runtime.advanceAmbient(1003, 1);
    try runtime.advanceAmbient(1504, 0);

    const ambient_handle = runtime.ambient.?.sources[0].handle;
    try std.testing.expectEqual(
        @as(u32, 0x10015),
        bits.word(runtime.engine.find(ambient_handle).?.params.flags),
    );

    const second = (try runtime.play(.{ .basename = "BELL" }, null, 1505)).?;
    try std.testing.expect(runtime.engine.find(second).?.params.flags.loop);

    runtime.ambient.?.sources[0].handle = second;
    try runtime.advanceAmbient(2005, 1);

    try std.testing.expect(runtime.engine.find(second) == null);
    try std.testing.expect(!runtime.ambient.?.sources[0].entered);
}

test "the sound tables hold every sound file of the shipped discs" {
    for ([_][]const u8{ "inputs/OUTLAWS_CD1/OUTLAWS/", "inputs/OUTLAWS_CD2/OUTLAWS/" }) |disc| {
        var count: usize = 0;

        for ([_][]const u8{
            title.current.system_archive,
            title.current.sound_archives[0],
            title.current.sound_archives[1],
        }) |name| {
            var path: [std.fs.max_path_bytes]u8 = undefined;
            const archive = try fixtures.archive(
                try std.fmt.bufPrint(&path, "{s}{s}", .{ disc, name }),
            );

            var entries = archive.directory().iterator();

            while (try entries.next()) |entry| {
                if (std.ascii.endsWithIgnoreCase(entry.name, ".wav")) count += 1;
            }
        }

        try std.testing.expectEqual(@as(usize, max_sounds), count);
    }
}

test "retired sound entries are handed out again once nothing plays them" {
    const a = std.testing.allocator;
    const path = "inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB";
    const system = try fixtures.privateArchive(path);
    defer fixtures.closeArchive(system);
    const runtime = try Runtime.open(a, path, system);
    defer runtime.deinit();

    var level_memory = std.heap.ArenaAllocator.init(a);
    defer level_memory.deinit();

    try system.store.beginLevel(.{ .entries = level_memory.allocator(), .items = level_memory.allocator() });
    defer system.store.endLevel();

    const rifle = try runtime.declare("RIFLOUT.WAV", asset.resource_type, 64, 0);
    const rifle_sound = try runtime.registerAt("RIFLOUT.WAV", asset.resource_type, 64, 0);
    const playing = (try runtime.play(.{ .basename = "RIFLOUT" }, null, 1)).?;

    runtime.releaseRegistration(rifle);

    try std.testing.expect(runtime.registration_refs.items[rifle].active);
    try std.testing.expectEqual(rifle, runtime.registration_ids.items[rifle_sound]);

    runtime.engine.stop(playing);
    try std.testing.expectEqual(
        rifle,
        try runtime.declare("RIFLOUT.WAV", asset.resource_type, 64, 2),
    );

    runtime.releaseRegistration(rifle);

    try std.testing.expect(!runtime.registration_refs.items[rifle].active);
    try std.testing.expectEqual(retired, runtime.registration_ids.items[rifle_sound]);
    try std.testing.expectEqual(@as(?u32, null), runtime.lookup("RIFLOUT.WAV"));

    const door = try runtime.declare("DOOR3.WAV", asset.resource_type, 64, 3);
    const door_sound = try runtime.registerAt("DOOR3.WAV", asset.resource_type, 64, 3);

    try std.testing.expectEqual(rifle, door);
    try std.testing.expectEqual(rifle_sound, door_sound);
    try std.testing.expectEqualStrings("DOOR3.WAV", runtime.names.items[door_sound]);
    try std.testing.expectEqual(@as(usize, 1), runtime.registrations.items.len);

    runtime.endLevel();
    system.store.endLevel();

    try std.testing.expectEqual(retired, runtime.registration_ids.items[door_sound]);
    try std.testing.expectEqual(door, runtime.lookup("DOOR3.WAV").?);
}
