const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Native test and CLI runner
    const exe = b.addExecutable(.{
        .name = "realgar",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(exe);

    // Bare-metal x86_64 freestanding kernel ELF image
    const kernel_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .freestanding,
        .abi = .none,
        // The kernel never enables or saves the vector registers.
        .cpu_features_sub = std.Target.x86.featureSet(&.{ .mmx, .sse, .sse2, .avx, .avx2, .x87 }),
        .cpu_features_add = std.Target.x86.featureSet(&.{.soft_float}),
    });

    const kernel = b.addExecutable(.{
        .name = "realgar.elf",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kernel.zig"),
            .target = kernel_target,
            .optimize = .ReleaseSmall,
            // An exception would overwrite data below the stack pointer.
            .red_zone = false,
        }),
    });
    kernel.setLinkerScript(b.path("linker.ld"));
    b.installArtifact(kernel);

    // Test runner
    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);

    // Frame allocator benchmark (always ReleaseFast).
    const bench = b.addExecutable(.{
        .name = "pmm-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/pmm_bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "realgar", .module = b.createModule(.{
                .root_source_file = b.path("src/main.zig"),
                .target = target,
                .optimize = .ReleaseFast,
            }) }},
        }),
    });
    const run_bench = b.addRunArtifact(bench);
    const bench_step = b.step("bench", "Benchmark the physical frame allocator (ReleaseFast)");
    bench_step.dependOn(&run_bench.step);

    // Validate the multiboot headers of the freshly linked kernel image with the
    // host inspector; the step fails if no loadable multiboot2 header is found.
    const inspect_kernel = b.addRunArtifact(exe);
    inspect_kernel.addArg("inspect");
    inspect_kernel.addArtifactArg(kernel);
    inspect_kernel.expectExitCode(0);
    const inspect_step = b.step("inspect", "Check the kernel ELF for a loadable multiboot2 header");
    inspect_step.dependOn(&inspect_kernel.step);
}
