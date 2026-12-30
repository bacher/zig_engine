const std = @import("std");
const Translator = @import("translate_c").Translator;

pub fn build(b: *std.Build) void {
    const test_filter = b.option([]const u8, "test-filter", "Run only tests whose names contain this substring");
    const test_filters: []const []const u8 = if (test_filter) |filter| &.{filter} else &.{};
    // Standard target options allows the person running `zig build` to choose
    // what target to build for. Here we do not override the defaults, which
    // means any target is allowed, and the default is native. Other options
    // for restricting supported target set are available.
    const target = b.standardTargetOptions(.{});

    // Standard optimization options allow the person running `zig build` to select
    // between Debug, ReleaseSafe, ReleaseFast, and ReleaseSmall. Here we do not
    // set a preferred release mode, allowing the user to decide how to optimize.
    const optimize = b.standardOptimizeOption(.{});

    const persistence_c: Translator = .init(b.dependency("translate_c", .{}), .{
        .c_source_file = b.path("src/voxel_app/persistence/libc.h"),
        .target = target,
        .optimize = optimize,
    });

    // Compile out cumulative renderer counters unless explicitly requested.
    // Test artifacts always collect them for their lifecycle assertions.
    const engine_options = b.addOptions();
    engine_options.addOption(bool, "blueprint_render_stats", b.option(bool, "blueprint-render-stats", "Collect blueprint renderer counters in applications and benchmarks") orelse false);
    const engine_options_module = engine_options.createModule();

    // Each application compiles an engine module with its own static topology.
    const engine_lib = createEngineLibrary(b, target, optimize, "engine", "src/demo_app/engine_config.zig");
    const voxel_engine_lib = createEngineLibrary(b, target, optimize, "engine_wrapped", "src/voxel_app/engine_config.zig");
    const engines = [_]*std.Build.Step.Compile{ engine_lib, voxel_engine_lib };
    for (engines) |library| {
        library.root_module.addImport("engine_options", engine_options_module);
        b.installArtifact(library);
    }

    // debug app

    const demo_exe = b.addExecutable(.{
        .name = "zig_engine_demo_app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/demo_app/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    demo_exe.root_module.linkLibrary(engine_lib);
    demo_exe.root_module.addImport("engine", engine_lib.root_module);

    // voxel app

    const voxel_exe = b.addExecutable(.{
        .name = "zig_engine_voxel_app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    voxel_exe.root_module.linkLibrary(voxel_engine_lib);
    voxel_exe.root_module.addImport("engine", voxel_engine_lib.root_module);
    voxel_exe.root_module.addImport("persistence_c", persistence_c.mod);

    // Deps start

    const zglfw = b.dependency("zglfw", .{
        .target = target,
        .optimize = optimize,
    });
    for (engines) |library| library.root_module.addImport("zglfw", zglfw.module("root"));
    for (engines) |library| library.root_module.linkLibrary(zglfw.artifact("glfw"));

    for (engines) |library| @import("zgpu").addLibraryPathsTo(library);
    const zgpu = b.dependency("zgpu", .{
        .target = target,
        .optimize = optimize,
    });
    for (engines) |library| library.root_module.addImport("zgpu", zgpu.module("root"));
    for (engines) |library| library.root_module.linkLibrary(zgpu.artifact("zdawn"));

    const zgui = b.dependency("zgui", .{
        .target = target,
        .optimize = optimize,
        .backend = .glfw_wgpu,
    });
    for (engines) |library| library.root_module.addImport("zgui", zgui.module("root"));
    for (engines) |library| library.root_module.linkLibrary(zgui.artifact("imgui"));

    const zmath = b.dependency("zmath", .{
        .target = target,
        .optimize = optimize,
    });
    for (engines) |library| library.root_module.addImport("zmath", zmath.module("root"));
    demo_exe.root_module.addImport("zmath", zmath.module("root"));
    voxel_exe.root_module.addImport("zmath", zmath.module("root"));

    const zstbi = b.dependency("zstbi", .{
        .target = target,
        .optimize = optimize,
    });
    for (engines) |library| library.root_module.addImport("zstbi", zstbi.module("root"));

    // GLTF loader
    const gltf_loader_module = b.dependency("gltf_loader", .{
        .target = target,
        .optimize = optimize,
    }).module("root");
    gltf_loader_module.addImport("zstbi", zstbi.module("root"));

    for (engines) |library| library.root_module.addImport("gltf_loader", gltf_loader_module);
    demo_exe.root_module.addImport("gltf_loader", gltf_loader_module);
    voxel_exe.root_module.addImport("gltf_loader", gltf_loader_module);

    // Local modules

    const debug_module = b.addModule("debug", .{
        .root_source_file = b.path("src/modules/debug/debug.zig"),
    });
    debug_module.addImport("zmath", zmath.module("root"));
    for (engines) |library| library.root_module.addImport("debug", debug_module);
    demo_exe.root_module.addImport("debug", debug_module);
    voxel_exe.root_module.addImport("debug", debug_module);

    // Deps end

    const content_path_name = "content";
    const install_content_step = b.addInstallDirectory(.{
        .source_dir = b.path(content_path_name),
        .install_dir = .{ .custom = "" },
        .install_subdir = b.pathJoin(&.{ "bin", content_path_name }),
    });

    // Demo app options
    const exe_options = b.addOptions();
    demo_exe.root_module.addOptions("build_options", exe_options);
    exe_options.addOption([]const u8, "content_dir", content_path_name);
    demo_exe.step.dependOn(&install_content_step.step);

    // Voxel app options
    const voxel_exe_options = b.addOptions();
    voxel_exe.root_module.addOptions("build_options", voxel_exe_options);
    voxel_exe_options.addOption([]const u8, "content_dir", content_path_name);
    voxel_exe.step.dependOn(&install_content_step.step);

    // This declares intent for the executable to be installed into the
    // standard location when the user invokes the "install" step (the default
    // step when running `zig build`).
    b.installArtifact(demo_exe);
    b.installArtifact(voxel_exe);

    // This *creates* a Run step in the build graph, to be executed when another
    // step is evaluated that depends on it. The next line below will establish
    // such a dependency.
    const run_cmd = b.addRunArtifact(demo_exe);
    const run_voxel_cmd = b.addRunArtifact(voxel_exe);
    run_voxel_cmd.addPassthruArgs();

    // By making the run step depend on the install step, it will be run from the
    // installation directory rather than directly from within the cache directory.
    // This is not necessary, however, if the application depends on other installed
    // files, this ensures they will be present and in the expected location.
    run_cmd.step.dependOn(b.getInstallStep());
    run_voxel_cmd.step.dependOn(b.getInstallStep());

    // This allows the user to pass arguments to the application in the build
    // command itself, like this: `zig build run -- arg1 arg2 etc`
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run the demo app");
    run_step.dependOn(&run_cmd.step);

    const run_voxel_step = b.step("run_voxel", "Run the voxel app");
    run_voxel_step.dependOn(&run_voxel_cmd.step);

    const persistence_benchmark = b.addExecutable(.{
        .name = "persistence-benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/persistence_benchmark.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    persistence_benchmark.root_module.linkLibrary(voxel_engine_lib);
    persistence_benchmark.root_module.addImport("engine", voxel_engine_lib.root_module);
    persistence_benchmark.root_module.addImport("persistence_c", persistence_c.mod);
    const persistence_run = b.addRunArtifact(persistence_benchmark);
    persistence_run.addPassthruArgs();
    b.step("bench-persistence", "Measure bounded capture, WAL, and compaction on a new disposable world").dependOn(&persistence_run.step);

    const placement_benchmark = b.addExecutable(.{
        .name = "block-placement-benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/block_placement_benchmark.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    placement_benchmark.root_module.linkLibrary(voxel_engine_lib);
    placement_benchmark.root_module.addImport("engine", voxel_engine_lib.root_module);
    placement_benchmark.root_module.addImport("persistence_c", persistence_c.mod);
    const benchmark_step = b.step("bench-placement", "Benchmark structural validation beside a 200-block plank building");
    benchmark_step.dependOn(&b.addRunArtifact(placement_benchmark).step);

    const outline_benchmark = b.addExecutable(.{
        .name = "block-outline-benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/block_outline_benchmark.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    outline_benchmark.root_module.linkLibrary(voxel_engine_lib);
    outline_benchmark.root_module.addImport("engine", voxel_engine_lib.root_module);
    outline_benchmark.root_module.addImport("persistence_c", persistence_c.mod);
    const outline_benchmark_step = b.step("bench-outlines", "Measure outline instance preparation and individual versus instanced CPU command encoding");
    outline_benchmark_step.dependOn(&b.addRunArtifact(outline_benchmark).step);

    const exe_unit_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = demo_exe.root_module,
    });
    exe_unit_tests.root_module.addImport("zmath", zmath.module("root"));

    const voxel_exe_unit_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = voxel_exe.root_module,
    });

    const world_unit_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/world.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    world_unit_tests.root_module.linkLibrary(voxel_engine_lib);
    world_unit_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    world_unit_tests.root_module.addImport("persistence_c", persistence_c.mod);
    world_unit_tests.root_module.addImport("zmath", zmath.module("root"));
    b.step("test-world", "Run chunk, road, timer, and optimistic world tests without the application lifecycle").dependOn(&b.addRunArtifact(world_unit_tests).step);

    const food_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/food.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_food_tests = b.addRunArtifact(food_tests);
    b.step("test-food", "Run exact food accounting and shipment tests").dependOn(&run_food_tests.step);

    const food_authority_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/food_authority_tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    food_authority_tests.root_module.linkLibrary(voxel_engine_lib);
    food_authority_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    food_authority_tests.root_module.addImport("persistence_c", persistence_c.mod);
    const run_food_authority_tests = b.addRunArtifact(food_authority_tests);
    b.step("test-food-payment", "Run local food coverage, payment, availability and food turn tests").dependOn(&run_food_authority_tests.step);

    const food_freight_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/food_freight.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    food_freight_tests.root_module.linkLibrary(voxel_engine_lib);
    food_freight_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    food_freight_tests.root_module.addImport("persistence_c", persistence_c.mod);
    const run_food_freight_tests = b.addRunArtifact(food_freight_tests);
    b.step("test-food-freight", "Run food freight routes, economic retries and balancing tests").dependOn(&run_food_freight_tests.step);

    const gatherer_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/gatherer_state.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_gatherer_tests = b.addRunArtifact(gatherer_tests);
    b.step("test-gatherers", "Run isolated gatherer climate, progress and scheduling tests").dependOn(&run_gatherer_tests.step);

    const blueprint_unit_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/blueprint.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    blueprint_unit_tests.root_module.linkLibrary(voxel_engine_lib);
    blueprint_unit_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    blueprint_unit_tests.root_module.addImport("persistence_c", persistence_c.mod);
    b.step("test-blueprint", "Run isolated blueprint compilation and bounded fulfillment tests").dependOn(&b.addRunArtifact(blueprint_unit_tests).step);

    const warehouse_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/warehouse_state.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    warehouse_tests.root_module.linkLibrary(voxel_engine_lib);
    warehouse_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    warehouse_tests.root_module.addImport("persistence_c", persistence_c.mod);
    const run_warehouse_tests = b.addRunArtifact(warehouse_tests);
    b.step("test-warehouse", "Run warehouse layout, recognition, claims, inventory and accepted delivery tests").dependOn(&run_warehouse_tests.step);

    const quarry_supply_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/quarry_supply.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    quarry_supply_tests.root_module.linkLibrary(voxel_engine_lib);
    quarry_supply_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    quarry_supply_tests.root_module.addImport("persistence_c", persistence_c.mod);
    const run_quarry_supply_tests = b.addRunArtifact(quarry_supply_tests);
    b.step("test-quarry-supply", "Run whole-quarry supply geometry and current destination selection tests").dependOn(&run_quarry_supply_tests.step);

    const quarry_scheduler_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/quarry_scheduler.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    quarry_scheduler_tests.root_module.linkLibrary(voxel_engine_lib);
    quarry_scheduler_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    quarry_scheduler_tests.root_module.addImport("persistence_c", persistence_c.mod);
    const run_quarry_scheduler_tests = b.addRunArtifact(quarry_scheduler_tests);
    b.step("test-quarry-scheduler", "Run bounded event-driven quarry opportunity and fairness tests").dependOn(&run_quarry_scheduler_tests.step);

    const warehouse_haul_scheduler_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/warehouse_haul_scheduler.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    warehouse_haul_scheduler_tests.root_module.linkLibrary(voxel_engine_lib);
    warehouse_haul_scheduler_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    warehouse_haul_scheduler_tests.root_module.addImport("persistence_c", persistence_c.mod);
    const run_warehouse_haul_scheduler_tests = b.addRunArtifact(warehouse_haul_scheduler_tests);
    b.step("test-warehouse-haul-scheduler", "Run bounded retained warehouse redistribution matching tests").dependOn(&run_warehouse_haul_scheduler_tests.step);

    const construction_scheduler_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/construction_scheduler.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    construction_scheduler_tests.root_module.linkLibrary(voxel_engine_lib);
    construction_scheduler_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    construction_scheduler_tests.root_module.addImport("persistence_c", persistence_c.mod);
    const run_construction_scheduler_tests = b.addRunArtifact(construction_scheduler_tests);
    b.step("test-construction-scheduler", "Run event-driven construction matching, wake and fairness tests").dependOn(&run_construction_scheduler_tests.step);

    const direct_workbench_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/direct_workbench_deliveries_tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    direct_workbench_tests.root_module.linkLibrary(voxel_engine_lib);
    direct_workbench_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    direct_workbench_tests.root_module.addImport("persistence_c", persistence_c.mod);
    const run_direct_workbench_tests = b.addRunArtifact(direct_workbench_tests);
    b.step("test-direct-workbench", "Run direct workbench geometry, discovery, rotation and allocation tests").dependOn(&run_direct_workbench_tests.step);

    const warehouse_client_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/warehouse_client.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    warehouse_client_tests.root_module.linkLibrary(voxel_engine_lib);
    warehouse_client_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    warehouse_client_tests.root_module.addImport("persistence_c", persistence_c.mod);
    const run_warehouse_client_tests = b.addRunArtifact(warehouse_client_tests);
    b.step("test-warehouse-client", "Run warehouse subscription, prediction and logical collision tests").dependOn(&run_warehouse_client_tests.step);

    const regional_job_client_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/regional_job_client.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    regional_job_client_tests.root_module.linkLibrary(voxel_engine_lib);
    regional_job_client_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    regional_job_client_tests.root_module.addImport("persistence_c", persistence_c.mod);
    const run_regional_job_client_tests = b.addRunArtifact(regional_job_client_tests);
    b.step("test-quarry-observation", "Run regional job membership, recovery and client replica tests").dependOn(&run_regional_job_client_tests.step);
    b.step("test-regional-observation", "Run shared quarry/construction regional observation tests").dependOn(&run_regional_job_client_tests.step);

    const quarry_publication_benchmark = b.addTest(.{
        .filters = &.{"regional quarry publication scale benchmark"},
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/quarry_publication_benchmark.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    quarry_publication_benchmark.root_module.linkLibrary(voxel_engine_lib);
    quarry_publication_benchmark.root_module.addImport("engine", voxel_engine_lib.root_module);
    quarry_publication_benchmark.root_module.addImport("persistence_c", persistence_c.mod);
    quarry_publication_benchmark.root_module.addImport("zmath", zmath.module("root"));
    const run_quarry_publication_benchmark = b.addRunArtifact(quarry_publication_benchmark);
    run_quarry_publication_benchmark.has_side_effects = true; // Timings must execute on every invocation.
    b.step("bench-quarry-publication", "Measure bounded dense regional joins, holes and client deltas (ReleaseFast; synthetic)").dependOn(&run_quarry_publication_benchmark.step);

    const cargo_transit_benchmark = b.addTest(.{
        .filters = &.{"cargo transit index scale benchmark"},
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/cargo_transit_benchmark.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    cargo_transit_benchmark.root_module.linkLibrary(voxel_engine_lib);
    cargo_transit_benchmark.root_module.addImport("engine", voxel_engine_lib.root_module);
    cargo_transit_benchmark.root_module.addImport("persistence_c", persistence_c.mod);
    const run_cargo_transit_benchmark = b.addRunArtifact(cargo_transit_benchmark);
    run_cargo_transit_benchmark.has_side_effects = true;
    b.step("bench-cargo-transit", "Measure mixed 100k worldwide cargo indexing, 5km routes and middle-only CPU preparation (ReleaseFast; synthetic)").dependOn(&run_cargo_transit_benchmark.step);

    const packed_geometry_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/packed_geometry.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    packed_geometry_tests.root_module.linkLibrary(voxel_engine_lib);
    packed_geometry_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    packed_geometry_tests.root_module.addImport("persistence_c", persistence_c.mod);
    const run_packed_geometry_tests = b.addRunArtifact(packed_geometry_tests);
    b.step("test-packed-geometry", "Run packed cargo external-face, marker and auxiliary-source tests").dependOn(&run_packed_geometry_tests.step);

    const packed_benchmark = b.addExecutable(.{
        .name = "packed-geometry-benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/packed_geometry_benchmark.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    packed_benchmark.root_module.linkLibrary(voxel_engine_lib);
    packed_benchmark.root_module.addImport("engine", voxel_engine_lib.root_module);
    packed_benchmark.root_module.addImport("persistence_c", persistence_c.mod);
    b.step("bench-packed-geometry", "Measure observed and unobserved warehouse presentation source work").dependOn(&b.addRunArtifact(packed_benchmark).step);

    const construction_client_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/construction_client.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    construction_client_tests.root_module.linkLibrary(voxel_engine_lib);
    construction_client_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    construction_client_tests.root_module.addImport("persistence_c", persistence_c.mod);
    const run_construction_client_tests = b.addRunArtifact(construction_client_tests);
    b.step("test-construction-client", "Run construction stream, discovery and render readiness tests").dependOn(&run_construction_client_tests.step);

    const construction_geometry_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/construction_geometry.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    construction_geometry_tests.root_module.linkLibrary(voxel_engine_lib);
    construction_geometry_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    construction_geometry_tests.root_module.addImport("persistence_c", persistence_c.mod);
    construction_geometry_tests.root_module.addImport("zmath", zmath.module("root"));
    const run_construction_geometry_tests = b.addRunArtifact(construction_geometry_tests);
    b.step("test-construction-geometry", "Run culled construction geometry and boundary tests").dependOn(&run_construction_geometry_tests.step);

    const blueprint_ui_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/blueprint_tool.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    blueprint_ui_tests.root_module.linkLibrary(voxel_engine_lib);
    blueprint_ui_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    blueprint_ui_tests.root_module.addImport("persistence_c", persistence_c.mod);
    b.step("test-blueprint-ui", "Run blueprint controller, selection, input, and capture worker lifecycle tests").dependOn(&b.addRunArtifact(blueprint_ui_tests).step);

    const blueprint_admission_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/blueprint_admission.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    blueprint_admission_tests.root_module.linkLibrary(voxel_engine_lib);
    blueprint_admission_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    blueprint_admission_tests.root_module.addImport("persistence_c", persistence_c.mod);
    b.step("test-blueprint-admission", "Run detached blueprint destination admission and publication tests").dependOn(&b.addRunArtifact(blueprint_admission_tests).step);

    const blueprint_service_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/blueprint_service_tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    blueprint_service_tests.root_module.linkLibrary(voxel_engine_lib);
    blueprint_service_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    blueprint_service_tests.root_module.addImport("persistence_c", persistence_c.mod);
    blueprint_service_tests.root_module.addImport("zmath", zmath.module("root"));
    const run_blueprint_service_tests = b.addRunArtifact(blueprint_service_tests);
    b.step("test-blueprint-service", "Run blueprint authority, inventory, transaction, and restart tests").dependOn(&run_blueprint_service_tests.step);

    const world_service_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/world_data_service.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    world_service_tests.root_module.linkLibrary(voxel_engine_lib);
    world_service_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    world_service_tests.root_module.addImport("persistence_c", persistence_c.mod);
    world_service_tests.root_module.addImport("zmath", zmath.module("root"));
    b.step("test-world-service", "Run authority tests directly, including filtered internal regressions").dependOn(&b.addRunArtifact(world_service_tests).step);

    const extraction_save_benchmark = b.addTest(.{
        .filters = &.{"extraction zone save and reopen benchmark"},
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/extraction_zone_save_benchmark.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    extraction_save_benchmark.root_module.linkLibrary(voxel_engine_lib);
    extraction_save_benchmark.root_module.addImport("engine", voxel_engine_lib.root_module);
    extraction_save_benchmark.root_module.addImport("persistence_c", persistence_c.mod);
    extraction_save_benchmark.root_module.addImport("zmath", zmath.module("root"));
    b.step("bench-extraction-save", "Measure single-edit saves and recovery at several extraction-zone sizes (use ReleaseFast)").dependOn(&b.addRunArtifact(extraction_save_benchmark).step);

    const quarry_workload_options = b.addOptions();
    quarry_workload_options.addOption(u32, "sites", b.option(u32, "quarry-sites", "Number of real quarry/warehouse pairs in the opt-in workload") orelse 16);
    quarry_workload_options.addOption(usize, "active_limit", b.option(usize, "quarry-active-limit", "Benchmark-only active delivery cap; 0 uses the shipping limit") orelse 0);
    quarry_workload_options.addOption(usize, "image_bytes", b.option(usize, "quarry-image-bytes", "Benchmark-only warehouse image cap; 0 uses the shipping limit") orelse 0);
    quarry_workload_options.addOption([]const u8, "pattern", b.option([]const u8, "quarry-pattern", "Workload geometry: dense, dispersed, long, or pinned") orelse "dense");
    quarry_workload_options.addOption([]const u8, "observers", b.option([]const u8, "quarry-observers", "Regional workload consumers: none, active, or slow") orelse "none");
    quarry_workload_options.addOption(u32, "clients", b.option(u32, "quarry-clients", "Number of regional consumers when enabled") orelse 1);
    quarry_workload_options.addOption(u32, "observer_sites", b.option(u32, "quarry-observer-sites", "First adjacent sites observed per client; 0 observes all sites") orelse 0);
    quarry_workload_options.addOption(u64, "report_ms", b.option(u64, "quarry-report-ms", "Optional simulation-time interval for sampled progress output; 0 disables it") orelse 0);
    quarry_workload_options.addOption(u64, "full_sample_ms", b.option(u64, "quarry-full-sample-ms", "Full cargo/source validation period; 0 validates every sample") orelse 0);
    quarry_workload_options.addOption(u64, "warmup_ms", b.option(u64, "quarry-warmup-ms", "Benchmark-only causal warmup in simulation time before turnover measurement") orelse 0);
    quarry_workload_options.addOption(u64, "stagger_ms", b.option(u64, "quarry-stagger-ms", "Spread ordinary quarry enables across this warmup interval; 0 retains the synchronized fill") orelse 0);
    quarry_workload_options.addOption(u64, "duration_ms", b.option(u64, "quarry-duration-ms", "Turnover duration in common simulation milliseconds") orelse 120_000);
    quarry_workload_options.addOption(u32, "step_ms", b.option(u32, "quarry-step-ms", "Controlled clock step / realtime sampling interval") orelse 1_000);
    quarry_workload_options.addOption(u32, "client_period_ms", b.option(u32, "quarry-client-period-ms", "Common-time interval between offered ordinary client edits") orelse 1_000);
    quarry_workload_options.addOption(u32, "client_burst", b.option(u32, "quarry-client-burst", "Additional initial client edits, including Busy retries") orelse 0);
    quarry_workload_options.addOption(u64, "seed", b.option(u64, "quarry-seed", "Reproducible flat-world floor seed") orelse 0x51_4d_2026);
    quarry_workload_options.addOption(bool, "realtime", b.option(bool, "quarry-realtime", "Use the ordinary independent live 1x clock driver") orelse false);
    quarry_workload_options.addOption(u64, "pressure_ms", b.option(u64, "quarry-pressure-ms", "Test-only runnable-capacity constraint in awake wall milliseconds; 0 disables") orelse 0);
    quarry_workload_options.addOption(bool, "pressure_before_fill", b.option(bool, "quarry-pressure-before-fill", "Start the test-only runnable constraint before initial admission rather than turnover") orelse false);
    quarry_workload_options.addOption(bool, "suite", b.option(bool, "quarry-suite", "Sweep 1/16/64/128 sites, geometry, retention and observers") orelse false);
    const quarry_workload_benchmark = b.addTest(.{
        .filters = &.{"quarry simulation workload benchmark"},
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/quarry_workload_benchmark.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    quarry_workload_benchmark.root_module.addOptions("quarry_workload_options", quarry_workload_options);
    quarry_workload_benchmark.root_module.linkLibrary(voxel_engine_lib);
    quarry_workload_benchmark.root_module.addImport("engine", voxel_engine_lib.root_module);
    quarry_workload_benchmark.root_module.addImport("persistence_c", persistence_c.mod);
    quarry_workload_benchmark.root_module.addImport("zmath", zmath.module("root"));
    const run_quarry_workload_benchmark = b.addRunArtifact(quarry_workload_benchmark);
    run_quarry_workload_benchmark.has_side_effects = true; // A benchmark must not replay cached test output.
    b.step("bench-quarry-workload", "Measure automatic quarry service work with explicit optional probe limits (ReleaseFast; see docs/validation/quarry-workload.md)").dependOn(&run_quarry_workload_benchmark.step);

    const tree_workload_options = b.addOptions();
    const tree_rounds = b.option(usize, "tree-workload-rounds", "Positive number of rounds per forest workload case") orelse 3;
    tree_workload_options.addOption(usize, "rounds", tree_rounds);
    const tree_workload_benchmark = b.addTest(.{
        .name = "tree-workload-benchmark",
        .filters = &.{"forest authority workload benchmark"},
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/tree_workload_benchmark.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    tree_workload_benchmark.root_module.addOptions("tree_workload_options", tree_workload_options);
    tree_workload_benchmark.root_module.linkLibrary(voxel_engine_lib);
    tree_workload_benchmark.root_module.addImport("engine", voxel_engine_lib.root_module);
    tree_workload_benchmark.root_module.addImport("persistence_c", persistence_c.mod);
    tree_workload_benchmark.root_module.addImport("zmath", zmath.module("root"));
    const run_tree_workload_benchmark = b.addRunArtifact(tree_workload_benchmark);
    run_tree_workload_benchmark.stdio = .inherit;
    run_tree_workload_benchmark.has_side_effects = true;
    const tree_workload_step = b.step("bench-tree-workload", "Measure forest simulation, food contention, and save/reload (see docs/validation/tree-workload.md)");
    if (tree_rounds == 0) {
        tree_workload_step.dependOn(&b.addFail("-Dtree-workload-rounds must be positive").step);
    } else {
        tree_workload_step.dependOn(&run_tree_workload_benchmark.step);
    }

    const food_workload_benchmark = b.addTest(.{
        .name = "food-workload-benchmark",
        .filters = &.{"food simulation workload benchmark"},
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/food_workload_benchmark.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    food_workload_benchmark.root_module.linkLibrary(voxel_engine_lib);
    food_workload_benchmark.root_module.addImport("engine", voxel_engine_lib.root_module);
    food_workload_benchmark.root_module.addImport("persistence_c", persistence_c.mod);
    food_workload_benchmark.root_module.addImport("zmath", zmath.module("root"));
    const run_food_workload_benchmark = b.addRunArtifact(food_workload_benchmark);
    run_food_workload_benchmark.has_side_effects = true;
    b.step("bench-food-workload", "Measure food scheduling, publication and persistence (ReleaseFast; see docs/food-workloads.md)").dependOn(&run_food_workload_benchmark.step);

    const direct_workload_options = b.addOptions();
    direct_workload_options.addOption(usize, "count", b.option(usize, "direct-workload-size", "Run one direct-delivery size (0 runs the full matrix)") orelse 0);
    direct_workload_options.addOption(u32, "live_competing_ms", b.option(u32, "direct-workload-live-competing-ms", "Run only the 500-pair live competing scenario for this duration") orelse 0);
    direct_workload_options.addOption(u32, "observed_followup_ms", b.option(u32, "direct-workload-observed-followup-ms", "Run only the observed 500-pair competing cut with this follow-up wall-clock limit") orelse 0);
    const direct_workload_benchmark = b.addTest(.{
        .name = "direct-delivery-workload-benchmark",
        .filters = &.{"direct delivery service workload benchmark"},
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/direct_delivery_workload_benchmark.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    direct_workload_benchmark.root_module.addOptions("direct_workload_options", direct_workload_options);
    direct_workload_benchmark.root_module.linkLibrary(voxel_engine_lib);
    direct_workload_benchmark.root_module.addImport("engine", voxel_engine_lib.root_module);
    direct_workload_benchmark.root_module.addImport("persistence_c", persistence_c.mod);
    direct_workload_benchmark.root_module.addImport("zmath", zmath.module("root"));
    const run_direct_workload_benchmark = b.addRunArtifact(direct_workload_benchmark);
    run_direct_workload_benchmark.stdio = .inherit; // Stream measurements as each case finishes.
    b.step("bench-direct-workload", "Measure direct workbench delivery workloads (ReleaseFast; see docs/validation/direct-delivery-workloads.md)").dependOn(&run_direct_workload_benchmark.step);

    const food_workload_tests = b.addTest(.{
        .name = "food-workload-tests",
        .filters = &.{"food workload regression"},
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/food_workload_benchmark.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    food_workload_tests.root_module.linkLibrary(voxel_engine_lib);
    food_workload_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    food_workload_tests.root_module.addImport("persistence_c", persistence_c.mod);
    food_workload_tests.root_module.addImport("zmath", zmath.module("root"));
    b.step("test-food-workload", "Run the headless food authority acceptance scenario").dependOn(&b.addRunArtifact(food_workload_tests).step);

    const quarry_workload_tests = b.addTest(.{
        .filters = &.{"quarry workload regression"},
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/quarry_workload_benchmark.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    quarry_workload_tests.root_module.addOptions("quarry_workload_options", quarry_workload_options);
    quarry_workload_tests.root_module.linkLibrary(voxel_engine_lib);
    quarry_workload_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    quarry_workload_tests.root_module.addImport("persistence_c", persistence_c.mod);
    quarry_workload_tests.root_module.addImport("zmath", zmath.module("root"));
    b.step("test-quarry-workload", "Run fast clock/capture/geometry regressions for the opt-in workload harness").dependOn(&b.addRunArtifact(quarry_workload_tests).step);

    const generated_support_benchmark = b.addTest(.{
        .name = "generated-support-benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/world_data_service.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .filters = &.{"cold blueprint support"},
    });
    generated_support_benchmark.root_module.linkLibrary(voxel_engine_lib);
    generated_support_benchmark.root_module.addImport("engine", voxel_engine_lib.root_module);
    generated_support_benchmark.root_module.addImport("persistence_c", persistence_c.mod);
    generated_support_benchmark.root_module.addImport("zmath", zmath.module("root"));
    b.step("bench-generated-support", "Compare repeated blueprint fills with nonresident natural support and bounded caching").dependOn(&b.addRunArtifact(generated_support_benchmark).step);

    const pending_command_benchmark = b.addTest(.{
        .name = "pending-command-benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/pending_command_benchmark.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .filters = &.{"retained command queue benchmark"},
    });
    const pending_command_benchmark_options = b.addOptions();
    pending_command_benchmark_options.addOption(bool, "enabled", true);
    pending_command_benchmark.root_module.addOptions("benchmark_options", pending_command_benchmark_options);
    pending_command_benchmark.root_module.linkLibrary(voxel_engine_lib);
    pending_command_benchmark.root_module.addImport("engine", voxel_engine_lib.root_module);
    pending_command_benchmark.root_module.addImport("persistence_c", persistence_c.mod);
    pending_command_benchmark.root_module.addImport("zmath", zmath.module("root"));
    b.step("bench-pending-commands", "Compare retained-command ArrayList and deque overhead (use ReleaseFast)").dependOn(&b.addRunArtifact(pending_command_benchmark).step);

    const command_submission_benchmark = b.addTest(.{
        .name = "command-submission-benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/command_submission_benchmark.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .filters = &.{"bounded command submission benchmark"},
    });
    command_submission_benchmark.root_module.addOptions("benchmark_options", pending_command_benchmark_options);
    command_submission_benchmark.root_module.linkLibrary(voxel_engine_lib);
    command_submission_benchmark.root_module.addImport("engine", voxel_engine_lib.root_module);
    command_submission_benchmark.root_module.addImport("persistence_c", persistence_c.mod);
    command_submission_benchmark.root_module.addImport("zmath", zmath.module("root"));
    b.step("bench-command-submission", "Compare single and bounded batch endpoint submission (use ReleaseFast)").dependOn(&b.addRunArtifact(command_submission_benchmark).step);

    const blueprint_benchmark = b.addExecutable(.{
        .name = "blueprint-benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/blueprint_benchmark.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    blueprint_benchmark.root_module.linkLibrary(voxel_engine_lib);
    blueprint_benchmark.root_module.addImport("engine", voxel_engine_lib.root_module);
    blueprint_benchmark.root_module.addImport("persistence_c", persistence_c.mod);
    const blueprint_benchmark_run = b.addRunArtifact(blueprint_benchmark);
    blueprint_benchmark_run.addPassthruArgs();
    b.step("bench-blueprint", "Measure detached blueprint compilation and working allocations").dependOn(&blueprint_benchmark_run.step);

    const capture_unit_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/persistence_capture_tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    capture_unit_tests.root_module.linkLibrary(voxel_engine_lib);
    capture_unit_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    capture_unit_tests.root_module.addImport("persistence_c", persistence_c.mod);
    capture_unit_tests.root_module.addImport("zmath", zmath.module("root"));
    b.step("test-capture", "Run capture concurrency and storage lifecycle tests without application startup").dependOn(&b.addRunArtifact(capture_unit_tests).step);

    const engine_utils_unit_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/engine/utils.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zmath", .module = zmath.module("root") },
                .{ .name = "debug", .module = debug_module },
            },
        }),
    });

    const dynamic_slot_buffer_manager_unit_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/engine/voxel/DynamicSlotBufferManager.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const voxel_utils_unit_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/engine/voxel/voxel_utils.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const slot_buffer_manager_unit_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/engine/voxel/SlotBufferManager.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_exe_unit_tests = b.addRunArtifact(exe_unit_tests);
    const voxel_grid_unit_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/engine/voxel_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "engine_config", .module = voxel_engine_lib.root_module.import_table.get("engine_config").? },
                .{ .name = "zgpu", .module = zgpu.module("root") },
                .{ .name = "zmath", .module = zmath.module("root") },
            },
        }),
    });
    @import("zgpu").addLibraryPathsTo(voxel_grid_unit_tests);
    voxel_grid_unit_tests.root_module.linkLibrary(zgpu.artifact("zdawn"));
    const run_voxel_grid_unit_tests = b.addRunArtifact(voxel_grid_unit_tests);
    const run_voxel_exe_unit_tests = b.addRunArtifact(voxel_exe_unit_tests);
    b.step("test-app", "Run voxel client and application integration tests").dependOn(&run_voxel_exe_unit_tests.step);
    const run_engine_utils_unit_tests = b.addRunArtifact(engine_utils_unit_tests);
    const run_dynamic_slot_buffer_manager_unit_tests = b.addRunArtifact(dynamic_slot_buffer_manager_unit_tests);
    const run_voxel_utils_unit_tests = b.addRunArtifact(voxel_utils_unit_tests);
    const run_slot_buffer_manager_unit_tests = b.addRunArtifact(slot_buffer_manager_unit_tests);

    const test_step = b.step("test", "Run unit tests for both application wrapping modes");
    test_step.dependOn(&run_food_tests.step);
    test_step.dependOn(&run_food_authority_tests.step);
    test_step.dependOn(&run_gatherer_tests.step);
    test_step.dependOn(&run_construction_client_tests.step);
    test_step.dependOn(&run_construction_geometry_tests.step);
    test_step.dependOn(&run_blueprint_service_tests.step);
    test_step.dependOn(&run_warehouse_tests.step);
    test_step.dependOn(&run_quarry_supply_tests.step);
    test_step.dependOn(&run_quarry_scheduler_tests.step);
    test_step.dependOn(&run_warehouse_haul_scheduler_tests.step);
    test_step.dependOn(&run_construction_scheduler_tests.step);
    test_step.dependOn(&run_direct_workbench_tests.step);
    test_step.dependOn(&run_warehouse_client_tests.step);
    test_step.dependOn(&run_regional_job_client_tests.step);
    test_step.dependOn(&run_packed_geometry_tests.step);
    const generation_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/generation_tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    generation_tests.root_module.linkLibrary(voxel_engine_lib);
    generation_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    generation_tests.root_module.addImport("persistence_c", persistence_c.mod);
    generation_tests.root_module.addImport("zmath", zmath.module("root"));
    const run_generation_tests = b.addRunArtifact(generation_tests);
    b.step("test-generation", "Validate generation, topology, failure traces, and regeneration").dependOn(&run_generation_tests.step);
    test_step.dependOn(&run_generation_tests.step);

    const generation_tools = [_]struct { name: []const u8, source: []const u8, description: []const u8 }{
        .{ .name = "generation-map", .source = "src/voxel_app/generation_map.zig", .description = "Export reproducible generation overview maps and seed diagnostics" },
        .{ .name = "benchmark-generation", .source = "src/voxel_app/generation_benchmark.zig", .description = "Measure cached and repeated cold-column regeneration" },
    };
    for (generation_tools) |tool| {
        const executable = b.addExecutable(.{
            .name = tool.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(tool.source),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        executable.root_module.linkLibrary(voxel_engine_lib);
        executable.root_module.addImport("engine", voxel_engine_lib.root_module);
        executable.root_module.addImport("persistence_c", persistence_c.mod);
        executable.root_module.addImport("zmath", zmath.module("root"));
        const run = b.addRunArtifact(executable);
        run.addPassthruArgs();
        b.step(tool.name, tool.description).dependOn(&run.step);
    }
    const persistence_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voxel_app/persistence_tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    persistence_tests.root_module.addImport("engine", voxel_engine_lib.root_module);
    persistence_tests.root_module.addImport("persistence_c", persistence_c.mod);
    const run_persistence_tests = b.addRunArtifact(persistence_tests);
    b.step("test-persistence", "Run CPU persistence format, storage, and launch tests").dependOn(&run_persistence_tests.step);
    test_step.dependOn(&run_persistence_tests.step);
    const blueprint_visual_benchmark = b.addExecutable(.{
        .name = "blueprint-visual-benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/engine/blueprint_visual_benchmark.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "engine_options", .module = engine_options_module },
                .{ .name = "engine_config", .module = voxel_engine_lib.root_module.import_table.get("engine_config").? },
                .{ .name = "zgpu", .module = zgpu.module("root") },
                .{ .name = "zglfw", .module = zglfw.module("root") },
                .{ .name = "zgui", .module = zgui.module("root") },
                .{ .name = "zstbi", .module = zstbi.module("root") },
                .{ .name = "gltf_loader", .module = gltf_loader_module },
                .{ .name = "zmath", .module = zmath.module("root") },
                .{ .name = "debug", .module = debug_module },
            },
        }),
    });
    @import("zgpu").addLibraryPathsTo(blueprint_visual_benchmark);
    blueprint_visual_benchmark.root_module.linkLibrary(voxel_engine_lib);
    const run_blueprint_visual_benchmark = b.addRunArtifact(blueprint_visual_benchmark);
    run_blueprint_visual_benchmark.addPassthruArgs();
    b.step("bench-blueprint-visual-gpu", "Measure offscreen miniature packing, uploads, encoding and serialized completion waits").dependOn(&run_blueprint_visual_benchmark.step);

    const gpu_test_step = b.step("test-gpu", "Validate world pipelines and coordinate arithmetic for both compiled wrapping modes with headless Dawn");
    const render_test_step = b.step("test-render", "Run CPU coordinate, scene visibility and hierarchy tests for both wrapping modes");
    const shadow_benchmark_step = b.step("bench-shadow-culling", "Compare full-map and slice-rectangle shadow caster queries in ReleaseFast");
    const object_visibility_benchmark_step = b.step("bench-object-visibility", "Compare ReleaseFast flat and sparse ordinary-object visibility for both topologies");
    for (engines) |library| {
        const engine_config = library.root_module.import_table.get("engine_config").?;
        const object_visibility_benchmark = b.addExecutable(.{
            .name = b.fmt("object-visibility-{s}", .{library.name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/engine/object_visibility_benchmark.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "engine_config", .module = engine_config },
                    .{ .name = "zmath", .module = zmath.module("root") },
                    .{ .name = "debug", .module = debug_module },
                },
            }),
        });
        const shadow_run = b.addRunArtifact(object_visibility_benchmark);
        shadow_run.addArg("--shadows");
        shadow_benchmark_step.dependOn(&shadow_run.step);
        object_visibility_benchmark_step.dependOn(&b.addRunArtifact(object_visibility_benchmark).step);
        const render_coordinates_tests = b.addTest(.{
            .filters = test_filters,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/engine/render_coordinates_tests.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "engine_config", .module = engine_config },
                    .{ .name = "zmath", .module = zmath.module("root") },
                    .{ .name = "debug", .module = debug_module },
                },
            }),
        });
        const run_render_coordinates_tests = b.addRunArtifact(render_coordinates_tests);
        test_step.dependOn(&run_render_coordinates_tests.step);
        render_test_step.dependOn(&run_render_coordinates_tests.step);
        const hierarchy_tests = b.addTest(.{ .filters = test_filters, .root_module = library.root_module });
        const run_hierarchy_tests = b.addRunArtifact(hierarchy_tests);
        test_step.dependOn(&run_hierarchy_tests.step);
        render_test_step.dependOn(&run_hierarchy_tests.step);

        // GPU checks are explicit so CPU tests work without a graphics adapter.
        const world_shader_tests = b.addTest(.{
            .filters = test_filters,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/engine/world_shader_tests.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "engine_options", .module = engine_options_module },
                    .{ .name = "engine_config", .module = engine_config },
                    .{ .name = "zgpu", .module = zgpu.module("root") },
                    .{ .name = "zglfw", .module = zglfw.module("root") },
                    .{ .name = "zgui", .module = zgui.module("root") },
                    .{ .name = "zstbi", .module = zstbi.module("root") },
                    .{ .name = "gltf_loader", .module = gltf_loader_module },
                    .{ .name = "zmath", .module = zmath.module("root") },
                    .{ .name = "debug", .module = debug_module },
                },
            }),
        });
        @import("zgpu").addLibraryPathsTo(world_shader_tests);
        world_shader_tests.root_module.linkLibrary(library);
        gpu_test_step.dependOn(&b.addRunArtifact(world_shader_tests).step);
    }
    test_step.dependOn(&run_voxel_grid_unit_tests.step);
    test_step.dependOn(&run_exe_unit_tests.step);
    test_step.dependOn(&run_voxel_exe_unit_tests.step);
    test_step.dependOn(&run_engine_utils_unit_tests.step);
    test_step.dependOn(&run_dynamic_slot_buffer_manager_unit_tests.step);
    test_step.dependOn(&run_voxel_utils_unit_tests.step);
    test_step.dependOn(&run_slot_buffer_manager_unit_tests.step);
}

/// Inject application topology into the engine itself, including its library/test roots.
fn createEngineLibrary(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    name: []const u8,
    config_path: []const u8,
) *std.Build.Step.Compile {
    const engine_config = b.createModule(.{ .root_source_file = b.path(config_path) });
    return b.addLibrary(.{
        .linkage = .static,
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/engine/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "engine_config", .module = engine_config }},
        }),
    });
}
