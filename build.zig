const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const strip = b.option(bool, "strip", "Strip the resultant Vacite binary") orelse false;
    const name = b.option([]const u8, "name", "The name of the binary") orelse "vacite";

    const vacite_mod = b.addModule("vacite", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });

    const vacite_cli_mod = b.createModule(.{
        .root_source_file = b.path("cli/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });

    vacite_cli_mod.addImport("vacite", vacite_mod);

    const vacite_cli_exe = b.addExecutable(.{
        .name = name,
        .root_module = vacite_cli_mod,
    });

    b.installArtifact(vacite_cli_exe);

    const vacite_cli_run = b.addRunArtifact(vacite_cli_exe);

    const vacite_cli_check = b.addExecutable(.{
        .name = "vacite",
        .root_module = vacite_cli_mod,
    });

    const vacite_cli_test_exe = b.addTest(.{
        .name = "vacite",
        .root_module = vacite_cli_mod,
    });
    const vacite_cli_test = b.addRunArtifact(vacite_cli_test_exe);

    vacite_cli_run.addPassthruArgs();

    const run_step = b.step("run", "Run the resulting binary");
    run_step.dependOn(&vacite_cli_run.step);

    const check_step = b.step("check", "Check step for ZLS");
    check_step.dependOn(&vacite_cli_check.step);

    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&vacite_cli_test.step);
}
