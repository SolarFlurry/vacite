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

    const c_mod = b.addModule("c", .{
        .root_source_file = b.path("src/c.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    _ = c_mod;

    const vacite_cli_mod = b.createModule(.{
        .root_source_file = b.path("cli/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{.{ .name = "vacite", .module = vacite_mod }},
    });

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

    const vacite_test_exe = b.addTest(.{
        .name = "vacite",
        .root_module = vacite_mod,
    });
    const vacite_test = b.addRunArtifact(vacite_test_exe);

    vacite_cli_run.addPassthruArgs();

    const gen_header = genHeader(b);
    const header_step = b.step("header", "Generate the header files");
    header_step.dependOn(&gen_header.step);

    const run_step = b.step("run", "Run the resulting binary");
    run_step.dependOn(&vacite_cli_run.step);

    const check_step = b.step("check", "Check step for ZLS");
    check_step.dependOn(&vacite_cli_check.step);

    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&vacite_test.step);
}

pub fn genHeader(b: *std.Build) *std.Build.Step.Run {
    const c_mod = b.createModule(.{
        .root_source_file = b.path("src/c.zig"),
        .target = b.graph.host,
        .optimize = .debug,
        .link_libc = true,
    });

    const gen_mod = b.createModule(.{
        .root_source_file = b.path("gen/c_header.zig"),
        .optimize = .debug,
        .target = b.graph.host,
        .imports = &.{.{ .name = "c_api", .module = c_mod }},
    });

    const gen_exe = b.addExecutable(.{
        .name = "gen_header",
        .root_module = gen_mod,
    });

    const gen_exe_run = b.addRunArtifact(gen_exe);
    _ = gen_exe_run.addOutputFileArg2("include/vacite.h", .{});
    return gen_exe_run;
}
