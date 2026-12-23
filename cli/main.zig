const std = @import("std");

const vacite = @import("vacite");
const Diagnostics = vacite.Diagnostics;
const print = vacite.pretty_print.print;
const Vm = vacite.Vm;
const Opcode = Vm.Opcode;
const Compile = vacite.Compile;

const args_parser = @import("args_parser.zig");
const debug = @import("debug.zig");

const DebugFlags = packed struct {
    tokens: bool = false,
    ast: bool = false,
    bytecode: bool = false,
    _: u5 = undefined,
};

fn parseDbg(in: []const u8) error{UnknownDebugFlag}!DebugFlags {
    var flags: DebugFlags = .{};
    for (in) |c| {
        switch (c) {
            't' => flags.tokens = true,
            'a' => flags.ast = true,
            'b' => flags.bytecode = true,
            else => return error.UnknownDebugFlag,
        }
    }
    return flags;
}

pub fn main(init: std.process.Init) u8 {
    const arena = init.arena.allocator();

    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const writer = &stdout.interface;
    defer writer.flush() catch {};

    const tree = comptime args_parser.parseParams(
        \\<file>          : Runs the Vacite program in <file>
        \\--help -h       : Print help and exit
        \\--version -v    : Print version and exit
        \\run <file>      : Runs the Vacite program in <file>
        \\ --debug <dbg>  : Output debug information
        \\ --help -h 
        \\fmt <file>      : Applies standardised formatting to <file>
        \\ --help -h
        \\
    );

    const helpString = comptime tree.helpString("vacite");

    var diag: args_parser.Diagnostics = undefined;

    const res = tree.parse(.{
        .file = args_parser.parsers.string,
        .dbg = parseDbg,
    }, init.minimal.args, arena, &diag) catch |err| {
        switch (err) {
            error.LoneSingleDash => cliError(writer, "Unexpected argument: <r>{s}<0>", .{diag.offender}),
            error.SingleDashLong => cliError(writer, "Single dash on a long form option: <r>{s}<0>", .{diag.offender}),
            error.UnexpectedArg => cliError(writer, "Extra argument: <r>{s}<0>", .{diag.offender}),
            error.UnknownOption => cliError(writer, "Unknown option: <r>{s}<0>", .{diag.offender}),
            error.UnknownDebugFlag => cliError(writer, "Unknown debug flag: <r>{s}<0>, expected combination of <g>t<0>, <g>a<0> or <g>b<0>", .{diag.offender}),
            error.NotEnoughArgs => {
                writer.writeAll(helpString) catch {};
                writer.writeByte('\n') catch {};
                cliError(writer, "Not enough arguments", .{});
            },
            else => {},
        }
        return 1;
    };

    switch (res.cmd) {
        .run => |run_cmd| {
            if (run_cmd.opts.help) {
                writer.writeAll("Imagine the help for the `run` command here\n") catch {};
                return 0;
            }
            return run(
                arena,
                init.gpa,
                init.io,
                writer,
                run_cmd.pos_args.@"0",
                run_cmd.opts.debug orelse .{},
            ) catch |err| switch (err) {
                error.WriteFailed => 0,
                else => 1,
            };
        },
        .fmt => cliError(writer, "fmt command not implemented yet", .{}),
        .none => {
            if (res.opts.version) {
                writer.writeAll("0.0.1\n") catch {};
                return 0;
            }
            // both the case of no options and `help` should print help
            writer.writeAll(helpString) catch {};
        },
        .pos_args => |pos_args| return run(arena, init.gpa, init.io, writer, pos_args.@"0", .{}) catch |err| switch (err) {
            error.WriteFailed => 0,
            else => return 1,
        },
    }

    return 0;
}

fn cliError(writer: *std.Io.Writer, comptime fmt: []const u8, args: anytype) void {
    print(writer, "<rB>[Error]<0> " ++ fmt ++ "\n", args) catch {};
}

fn builtinPrint(vm: *Vm, writer: *std.Io.Writer) callconv(.c) void {
    const arg0 = vm.getParam(0, 1);
    const str = vm.readString(arg0);

    writer.writeAll(str) catch {};
    writer.flush() catch {};
}

fn run(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    writer: *std.Io.Writer,
    file_path: []const u8,
    debug_flags: DebugFlags,
) !u8 {
    const file = std.Io.Dir.cwd().openFile(
        io,
        file_path,
        .{ .mode = .read_only, .allow_directory = false },
    ) catch |err| {
        switch (err) {
            error.BadPathName => cliError(writer, "Invalid path name: <r>{s}<0>", .{file_path}),
            error.IsDir => cliError(writer, "Is a directory: <r>{s}<0>", .{file_path}),
            error.PermissionDenied => cliError(writer, "Permission denied: <r>{s}<0>", .{file_path}),
            error.FileNotFound => cliError(writer, "File not found: <r>{s}<0>", .{file_path}),
            else => cliError(writer, "Failed to open file: <r>{s}<0>", .{file_path}),
        }
        return 1;
    };
    defer file.close(io);

    const stat = try file.stat(io);
    const file_contents = try arena.allocSentinel(u8, stat.size, 0);

    _ = try file.readPositionalAll(io, file_contents, 0);

    var vm, const start_fn = blk: {
        var compile: Compile = .init(gpa, debug_flags.bytecode);
        defer compile.deinit();
        defer compile.reportDiags(writer) catch {};

        compile.parse(file_contents) catch |err| {
            if (err != error.ParseError) return err;
            return 1;
        };

        if (debug_flags.tokens) try debug.debugTokens(&compile.ast);
        if (debug_flags.ast) try debug.debugAst(&compile.ast);

        if (try compile.getSymbol("print")) |print_func| {
            try compile.linkFunc(print_func, @ptrCast(&builtinPrint), writer, .void, &.{.str});
        }

        const main_func = try compile.expectSymbol("main");
        const start_fn = try compile.expectSymbolFunc(main_func, .void, &.{});

        const vm = compile.toBytecode() catch |err| {
            if (err != error.SemaError) return err;
            return 1;
        };

        break :blk .{ vm, start_fn };
    };
    try writer.flush();

    defer vm.deinit();

    try vm.run(start_fn);

    return 0;
}
