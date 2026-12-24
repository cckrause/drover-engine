const std = @import("std");

const memory_profiles = @import("src/memory/profiles.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const macos = target.result.os.tag == .macos;
    const brew_prefix = if (target.result.cpu.arch == .aarch64) "/opt/homebrew" else "/usr/local";
    const sdl_prefix = b.option(
        []const u8,
        "sdl-prefix",
        "SDL2 installation prefix",
    ) orelse brew_prefix;

    const engine = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const options = b.addOptions();
    const memory_profile = b.option(
        memory_profiles.Profile,
        "memory-profile",
        "Memory profile: original_pc (fixed, for players) or development (growing)",
    ) orelse .original_pc;

    options.addOption([]const u8, "memory_profile", @tagName(memory_profile));
    const mission = b.option(
        enum { hideout, town, train, canyon },
        "mission",
        "Skip the menus and start this campaign mission",
    );

    options.addOption(?[]const u8, "mission", if (mission) |selected| @tagName(selected) else null);
    engine.addOptions("build_options", options);

    // The installer, whose disc image reader the game also reads from.
    const asset_installer = b.createModule(.{
        .root_source_file = b.path("modules/asset_installer/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    addMemoryChecks(b, target, optimize, options, asset_installer);
    const bench_tests = addRenderBench(b, target, options, asset_installer);
    addWeb(b, optimize, options, memory_profile, brew_prefix);

    engine.addImport("asset_installer", asset_installer);

    if (macos) {
        // The installer puts up its own window, which needs AppKit and a web view.
        engine.linkFramework("Cocoa", .{});
        engine.linkFramework("WebKit", .{});
        engine.linkSystemLibrary("objc", .{});
    }

    addSdl(b, engine, sdl_prefix);
    addEnet(b, engine);

    const exe = b.addExecutable(.{ .name = "drover", .root_module = engine });
    const run = if (macos) macosBundle(b, exe) else plainInstall(b, exe);

    run.step.dependOn(b.getInstallStep());

    run.addPassthruArgs();

    b.step("run", "Run the game").dependOn(&run.step);

    const test_filter = b.option(
        []const u8,
        "test-filter",
        "Run only tests whose names contain this text",
    );

    const filters = if (test_filter) |f| b.dupeStrings(&.{f}) else &.{};

    const tests = b.addTest(.{ .filters = filters, .root_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });

    const test_step = b.step("test", "Run the engine tests");

    tests.root_module.addOptions("build_options", options);
    tests.root_module.addImport("asset_installer", asset_installer);
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(bench_tests);

    const installer_tests = b.addTest(.{ .root_module = asset_installer });
    const run_installer_tests = b.addRunArtifact(installer_tests);

    run_installer_tests.setCwd(b.path("."));
    b.step(
        "test-installer",
        "Test the asset installer against installed discs",
    ).dependOn(&run_installer_tests.step);

    test_step.dependOn(&run_installer_tests.step);

    const download_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("modules/asset_installer/src/download_test.zig"),
        .target = target,
        .optimize = optimize,
    }) });

    b.step(
        "test-installer-download",
        "Download and validate the public demo",
    ).dependOn(&b.addRunArtifact(download_tests).step);

    if (macos) {
        const native_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("modules/asset_installer/src/native_test.zig"),
            .target = target,
            .optimize = optimize,
        }) });

        native_tests.root_module.linkFramework("Cocoa", .{});
        native_tests.root_module.linkFramework("WebKit", .{});
        native_tests.root_module.linkSystemLibrary("objc", .{});
        b.step(
            "test-installer-native",
            "Exercise the installer window and demo replay",
        ).dependOn(&b.addRunArtifact(native_tests).step);
    }

    // Audio goes through SDL's dummy device, so this needs no sound hardware.
    const audio_tests = b.addTest(.{ .filters = filters, .root_module = b.createModule(.{
        .root_source_file = b.path("src/audio_host_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });

    addSdl(b, audio_tests.root_module, sdl_prefix);
    audio_tests.root_module.addOptions("build_options", options);
    audio_tests.root_module.addImport("asset_installer", asset_installer);
    b.step(
        "test-audio",
        "Play game audio through SDL's dummy device",
    ).dependOn(&b.addRunArtifact(audio_tests).step);

    // The window in the small heap, through SDL's dummy video driver. Its own
    // program, as SDL keeps the heap's hooks in place until it exits; the
    // filter leaves out the tests of the files it imports.
    const window_tests = b.addTest(.{ .filters = b.dupeStrings(&.{
        test_filter orelse "within the small heap",
    }), .root_module = b.createModule(.{
        .root_source_file = b.path("src/window_host_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });

    addSdl(b, window_tests.root_module, sdl_prefix);
    window_tests.root_module.addOptions("build_options", options);
    window_tests.root_module.addImport("asset_installer", asset_installer);
    b.step(
        "test-window",
        "Start the window within the small heap through SDL's dummy video driver",
    ).dependOn(&b.addRunArtifact(window_tests).step);

    const network_step = b.step(
        "test-network",
        "Run two sessions against each other (opens local UDP ports)",
    );

    const network_tests = b.addTest(.{ .filters = filters, .root_module = b.createModule(.{
        .root_source_file = b.path("src/network_host_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });

    addEnet(b, network_tests.root_module);
    network_tests.root_module.addOptions("build_options", options);
    network_tests.root_module.addImport("asset_installer", asset_installer);
    network_step.dependOn(&b.addRunArtifact(network_tests).step);

    // A host and a joining game in one process; the engine tests its root
    // imports pull in run under `test`.
    const join_tests = b.addTest(.{ .filters = b.dupeStrings(&.{
        test_filter orelse "two games on local UDP",
    }), .root_module = b.createModule(.{
        .root_source_file = b.path("src/network_join_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });

    addEnet(b, join_tests.root_module);
    join_tests.root_module.addOptions("build_options", options);
    join_tests.root_module.addImport("asset_installer", asset_installer);
    network_step.dependOn(&b.addRunArtifact(join_tests).step);
}

/// `zig build bench`: times the software renderer on the spots in
/// bench/spots.json and checks each frame against its golden snapshot.
/// Always a release build, whatever -Doptimize says: debug timings mean nothing.
/// Returns the step that runs the bench's own tests, for `zig build test`.
fn addRenderBench(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    options: *std.Build.Step.Options,
    asset_installer: *std.Build.Module,
) *std.Build.Step {
    const engine_parts = b.createModule(.{
        .root_source_file = b.path("src/bench_parts.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });

    engine_parts.addOptions("build_options", options);
    engine_parts.addImport("asset_installer", asset_installer);

    const bench = b.addExecutable(.{ .name = "render-bench", .root_module = b.createModule(.{
        .root_source_file = b.path("bench/render_bench.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .imports = &.{.{ .name = "drover_parts", .module = engine_parts }},
    }) });

    const run = b.addRunArtifact(bench);

    run.setCwd(b.path("."));
    run.addPassthruArgs();
    b.step("bench", "Time the software renderer and check its frames against golden snapshots").dependOn(&run.step);

    // The bench's own checks: options, manifest, baseline and verdict.
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("bench/render_bench.zig"),
        .target = target,
        .imports = &.{.{ .name = "drover_parts", .module = engine_parts }},
    }) });

    const run_tests = b.addRunArtifact(tests);

    b.step("test-bench", "Test the render bench's options, manifest and baseline checks").dependOn(&run_tests.step);

    return &run_tests.step;
}

fn addMemoryChecks(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    options: *std.Build.Step.Options,
    asset_installer: *std.Build.Module,
) void {
    const check = b.addObject(.{ .name = "memory-check", .root_module = b.createModule(.{
        .root_source_file = b.path("src/memory_check.zig"),
        .target = target,
        .optimize = optimize,
    }) });

    check.root_module.addOptions("build_options", options);
    check.root_module.addImport("asset_installer", asset_installer);
    b.step(
        "check-memory",
        "Check the target's memory layout and that its deepest stack fits, without SDL or execution",
    ).dependOn(&check.step);

    const report = b.addExecutable(.{ .name = "memory-report", .root_module = b.createModule(.{
        .root_source_file = b.path("src/memory_report.zig"),
        .target = target,
        .optimize = optimize,
    }) });

    report.root_module.addOptions("build_options", options);
    report.root_module.addImport("asset_installer", asset_installer);

    b.step(
        "memory-report",
        "Print the selected profile, target-sized storage and the block's deepest stack",
    ).dependOn(&b.addRunArtifact(report).step);
}

/// Links SDL2 and gives `module` its translated headers as `sdl_c`.
/// Builds the engine for the browser: Zig compiles it to a library for
/// wasm32-emscripten, and emcc links it with emscripten's SDL2 into
/// `zig-out/web/drover.{js,wasm}`. There is no network driver in the browser.
fn addWeb(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    options: *std.Build.Step.Options,
    memory_profile: memory_profiles.Profile,
    brew_prefix: []const u8,
) void {
    const web_step = b.step(
        "web",
        "Build the browser version (needs emscripten; see -Demscripten)",
    );

    const serve_step = b.step(
        "run-wasm-dev",
        "Build the browser version and serve it on http://127.0.0.1:8000",
    );

    serve_step.dependOn(web_step);

    const emscripten = findEmscripten(b, brew_prefix) orelse {
        web_step.dependOn(&b.addFail(
            "web needs emscripten: install it with Homebrew, set EMSDK or pass -Demscripten=<folder with emcc>",
        ).step);

        return;
    };

    const limits = memory_profiles.get(memory_profile);

    if (limits.setting != .fixed) {
        web_step.dependOn(
            &b.addFail("web needs a fixed memory profile; the browser page does not grow").step,
        );

        return;
    }

    const target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .emscripten });
    const sysroot = b.pathJoin(&.{ emscripten, "cache", "sysroot", "include" });
    const engine = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    engine.addOptions("build_options", options);
    engine.addImport("asset_installer", b.createModule(.{
        .root_source_file = b.path("modules/asset_installer/src/root.zig"),
        .target = target,
        .optimize = optimize,
    }));

    const headers = b.addTranslateC(.{
        .root_source_file = b.path("src/platform/sdl.h"),
        .target = target,
        .optimize = optimize,
    });

    headers.addSystemIncludePath(.{ .cwd_relative = sysroot });
    headers.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sysroot, "SDL2" }) });
    engine.addImport("sdl_c", headers.createModule());

    const library = b.addLibrary(.{ .linkage = .static, .name = "drover", .root_module = engine });

    // The engine's 80-bit float math needs Zig's soft-float routines, which
    // emscripten's runtime does not have.
    library.bundle_compiler_rt = true;
    const link = b.addSystemCommand(&.{b.pathJoin(&.{ emscripten, "emcc" })});

    link.addArtifactArg(library);
    link.addArg("--js-library");
    link.addFileArg(b.path("web/js/drover_lib.js"));
    link.addArgs(&.{
        "-sUSE_SDL=2",
        "-sASYNCIFY",
        "-sFORCE_FILESYSTEM",
        "-lidbfs.js",
        // The page mounts the storage folder and puts chosen files in place.
        "-sEXPORTED_RUNTIME_METHODS=FS,IDBFS,addRunDependency,removeRunDependency",
        b.fmt("-sSTACK_SIZE={d}", .{web_stack_bytes}),
        b.fmt("-sASYNCIFY_STACK_SIZE={d}", .{web_asyncify_stack_bytes}),
        b.fmt("-sINITIAL_MEMORY={d}", .{webMemoryBytes(limits.heap_bytes)}),
        if (optimize == .debug) "-O0" else "-O2",
        // Function names in the browser's stack traces.
        "--profiling-funcs",
        "-o",
    });

    const script = link.addOutputFileArg("drover.js");

    // The finished page in one folder, so it can be installed and served.
    const site = b.addWriteFiles();

    _ = site.addCopyDirectory(script.dirname(), "", .{});
    _ = site.addCopyFile(b.path("web/index.html"), "index.html");
    _ = site.addCopyFile(b.path("web/js/page.js"), "js/page.js");

    web_step.dependOn(&b.addInstallDirectory(.{
        .source_dir = site.getDirectory(),
        .install_dir = .prefix,
        .install_subdir = "web",
    }).step);

    addWebServer(b, serve_step, site.getDirectory());
}

/// The emscripten folder: -Demscripten, else the one under $EMSDK, else
/// Homebrew's when it is installed.
fn findEmscripten(b: *std.Build, brew_prefix: []const u8) ?[]const u8 {
    if (b.option(
        []const u8,
        "emscripten",
        "emscripten folder holding emcc and cache/sysroot (default: $EMSDK/upstream/emscripten, then Homebrew's)",
    )) |folder| return folder;

    if (b.graph.environ_map.get(
        "EMSDK",
    )) |emsdk| return b.pathJoin(&.{ emsdk, "upstream", "emscripten" });

    const brew = b.pathJoin(&.{ brew_prefix, "opt", "emscripten", "libexec" });

    std.Io.Dir.cwd().access(b.graph.io, b.pathJoin(&.{ brew, "emcc" }), .{}) catch return null;

    return brew;
}

/// Serves the page on this machine only, until stopped with Ctrl+C.
fn addWebServer(b: *std.Build, serve_step: *std.Build.Step, site: std.Build.LazyPath) void {
    const serve = b.addSystemCommand(&.{
        "python3", "-m",        "http.server", "8000",
        "--bind",  "127.0.0.1", "--directory",
    });

    serve.addDirectoryArg(site);
    serve_step.dependOn(&serve.step);
}

/// The browser's stack for the game's main loop, the same as a macOS main
/// thread gets.
const web_stack_bytes = 8 << 20;

/// Where Asyncify keeps the paused call chain while the browser runs. The
/// engine's waits sit deep inside menus, movies and level frames.
const web_asyncify_stack_bytes = 1 << 20;

/// emscripten's own memory beyond the stack and the game's heap: program
/// data, its allocator's bookkeeping and Asyncify's saved call chain.
const web_room_bytes = 16 << 20;

/// The page's whole memory, fixed for its lifetime: the game's heap (block
/// and small heap) plus the stack and emscripten's room, in whole 64 KiB
/// wasm pages.
fn webMemoryBytes(heap_bytes: u64) u64 {
    const wasm_page = 64 << 10;

    return std.mem.alignForward(u64, heap_bytes + web_stack_bytes + web_room_bytes, wasm_page);
}

fn addSdl(b: *std.Build, module: *std.Build.Module, prefix: []const u8) void {
    const include: std.Build.LazyPath = .{ .cwd_relative = b.fmt("{s}/include/SDL2", .{prefix}) };
    const headers = b.addTranslateC(.{
        .root_source_file = b.path("src/platform/sdl.h"),
        .target = module.resolved_target.?,
        .optimize = module.optimize.?,
    });

    headers.addIncludePath(include);
    module.addImport("sdl_c", headers.createModule());
    module.addIncludePath(include);
    module.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/lib", .{prefix}) });
    module.addRPath(.{ .cwd_relative = b.fmt("{s}/lib", .{prefix}) });
    module.linkSystemLibrary("SDL2", .{ .use_pkg_config = .no });

    // The game asks macOS whether its window is out of sight.
    if (module.resolved_target.?.result.os.tag == .macos) module.linkSystemLibrary("objc", .{});
}

/// ENet is compiled into the program rather than linked as a library, so the
/// network driver has no runtime dependency to install.
fn addEnet(b: *std.Build, module: *std.Build.Module) void {
    const headers = b.addTranslateC(.{
        .root_source_file = b.path("vendor/enet/enet.h"),
        .target = module.resolved_target.?,
        .optimize = module.optimize.?,
    });

    module.addImport("enet_c", headers.createModule());
    module.addIncludePath(b.path("vendor/enet"));
    module.addCSourceFile(.{ .file = b.path("vendor/enet/enet.c") });

    if (module.resolved_target.?.result.os.tag == .windows) {
        module.linkSystemLibrary("ws2_32", .{});
        module.linkSystemLibrary("winmm", .{});
    }
}

fn plainInstall(b: *std.Build, exe: *std.Build.Step.Compile) *std.Build.Step.Run {
    b.installArtifact(exe);

    return b.addRunArtifact(exe);
}

/// macOS wants an application bundle, otherwise the window has no menu bar and
/// the installer's web view refuses to open.
fn macosBundle(b: *std.Build, exe: *std.Build.Step.Compile) *std.Build.Step.Run {
    const contents = "Drover.app/Contents";
    const install_exe = b.addInstallArtifact(
        exe,
        .{ .dest_dir = .{ .override = .{ .custom = contents ++ "/MacOS" } } },
    );

    b.getInstallStep().dependOn(&install_exe.step);
    const plist = b.addWriteFiles().add("Info.plist",
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\  <key>CFBundleExecutable</key><string>drover</string>
        \\  <key>CFBundleIdentifier</key><string>local.drover.engine</string>
        \\  <key>CFBundleName</key><string>Drover</string>
        \\  <key>CFBundlePackageType</key><string>APPL</string>
        \\  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
        \\  <key>NSHighResolutionCapable</key><true/>
        \\</dict>
        \\</plist>
        \\
    );

    b.getInstallStep().dependOn(&b.addInstallFile(plist, contents ++ "/Info.plist").step);

    return b.addRunFile(.{ .relative = .{
        .base = .install_prefix,
        .sub_path = contents ++ "/MacOS/drover",
    } });
}
