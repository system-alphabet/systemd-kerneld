const std = @import("std");

pub fn build(b: *std.Build) void {
    b.reference_trace = 20;
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The pinned dependency releases do not declare standard target options of
    // their own, so they are built with the host defaults.
    const yazap = b.dependency("yazap", .{}).module("yazap");
    const ansi_term = b.dependency("ansi_term", .{}).module("ansi_term");

    // zig-varlink is vendored: the upstream project has no release that
    // supports Zig 0.14, only a partial 0.15 port, so the 0.13 source is
    // vendored with the builtin type renaming that Zig 0.14 requires.
    const scanner = b.addExecutable(.{
        .name = "varlink-scanner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("vendor/zig-varlink/src/scanner.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const service_generated = b.addRunArtifact(scanner);
    service_generated.addFileArg(b.path("vendor/zig-varlink/org.varlink.service.varlink"));
    const service_file = service_generated.addOutputFileArg("orgVarlinkService.zig");
    const service_module = b.createModule(.{ .root_source_file = service_file });

    const varlink = b.addModule("varlink", .{
        .root_source_file = b.path("vendor/zig-varlink/src/varlink.zig"),
        .imports = &.{
            .{ .name = "orgVarlinkService", .module = service_module },
        },
    });

    // journalz is vendored at the last revision that supports Zig 0.14. Its
    // only local patch is an optional socket path for KERNELD_RUN_ROOT.
    const journalz = b.createModule(.{
        .root_source_file = b.path("vendor/journalz/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const lib = b.addModule("lib", .{
        .root_source_file = b.path("src/lib/lib.zig"),
        .imports = &.{
            .{ .name = "ansi_term", .module = ansi_term },
        },
    });

    const pager = b.addModule("libpager", .{
        .root_source_file = b.path("src/libpager/root.zig"),
    });

    const kernel_interface = b.createModule(.{
        .root_source_file = b.path("src/lib/ipc/generated/org.systemd.kerneld.zig"),
    });

    const daemon = b.addExecutable(.{
        .name = "systemd-kerneld",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/systemd-kerneld/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    daemon.root_module.addImport("lib", lib);
    daemon.root_module.addImport("varlink", varlink);
    daemon.root_module.addImport("kernelInterface", kernel_interface);
    daemon.root_module.addImport("journalz", journalz);
    daemon.root_module.addImport("ansi_term", ansi_term);
    b.installArtifact(daemon);

    const ctl = b.addExecutable(.{
        .name = "kernelctl",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kernelctl/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    ctl.root_module.addImport("lib", lib);
    ctl.root_module.addImport("libpager", pager);
    ctl.root_module.addImport("yazap", yazap);
    ctl.root_module.addImport("ansi_term", ansi_term);
    ctl.root_module.addImport("varlink", varlink);
    ctl.root_module.addImport("kernelInterface", kernel_interface);
    b.installArtifact(ctl);

    const unit_source = "conf";
    const share = b.addInstallDirectory(.{
        .source_dir = b.path(unit_source),
        .install_dir = .prefix,
        .install_subdir = "share/systemd-kerneld",
    });
    b.getInstallStep().dependOn(&share.step);

    const unit_tests = b.addTest(.{
        .name = "unit-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    unit_tests.root_module.addImport("lib", lib);
    unit_tests.root_module.addImport("libpager", pager);
    unit_tests.root_module.addImport("varlink", varlink);
    unit_tests.root_module.addImport("kernelInterface", kernel_interface);
    unit_tests.root_module.addImport("yazap", yazap);
    unit_tests.root_module.addImport("ansi_term", ansi_term);
    unit_tests.root_module.addImport("journalz", journalz);
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit and fixture tests");
    test_step.dependOn(&run_unit_tests.step);

    const integration_tests = b.addTest(.{
        .name = "integration-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    integration_tests.root_module.addImport("varlink", varlink);
    integration_tests.root_module.addImport("kernelInterface", kernel_interface);
    const run_integration = b.addRunArtifact(integration_tests);
    run_integration.setCwd(b.path("."));
    // The test drives the installed binaries from zig-out/bin.
    run_integration.step.dependOn(b.getInstallStep());
    const integration_step = b.step("integration", "Run varlink round-trip tests");
    integration_step.dependOn(&run_integration.step);

    const generate = b.step("generate", "Regenerate the varlink bindings");
    const generate_run = b.addRunArtifact(scanner);
    generate_run.addFileArg(b.path("interfaces/org.systemd.kerneld.varlink"));
    generate_run.addArg("src/lib/ipc/generated/org.systemd.kerneld.zig");
    generate_run.setCwd(b.path("."));
    generate.dependOn(&generate_run.step);
}
