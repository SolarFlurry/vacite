const std = @import("std");

pub const Graphic = enum {
    reset,
    bold,
    dim,
    italic,
    underline,
    // colors
    black,
    red,
    green,
    yellow,
    blue,
    magenta,
    cyan,
    white,

    pub fn toCode(g: Graphic) []const u8 {
        return switch (g) {
            .reset => "0",
            .bold => "1",
            .dim => "2",
            .italic => "3",
            .underline => "4",
            .black => "30",
            .red => "31",
            .green => "32",
            .yellow => "33",
            .blue => "34",
            .magenta => "35",
            .cyan => "36",
            .white => "37",
        };
    }
};

pub fn allocPrint(
    a: std.mem.Allocator,
    comptime fmt: []const u8,
    args: anytype,
) std.mem.Allocator.Error![]u8 {
    var aw = try std.Io.Writer.Allocating.initCapacity(a, fmt.len);
    defer aw.deinit();

    const writer = &aw.writer;

    print(writer, fmt, args) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return aw.toOwnedSlice();
}

/// Zig's standard `print` but with ANSI formats!!
/// Most of this code is copied from the `std.Io.Writer.print` function
/// graphics:
///  <0> reset
///  <B> bold
///  <d> dim
///  <i> italics
///  <u> underline
/// colors:
///  <k> black
///  <r> red
///  <g> green
///  <y> yellow
///  <b> blue
///  <m> magenta
///  <c> cyan
///  <w> white
/// special:
///  <!> get a Graphic from the `args`
///
///  You can chain them together like so:
///   <Br> bold red
///   <id> italic dim
///
///  You can also chain together <!>:
///   <!!> 2 args
///   <b!!> bold 2 args
pub fn print(w: *std.Io.Writer, comptime fmt: []const u8, args: anytype) std.Io.Writer.Error!void {
    const assert = std.debug.assert;

    const ArgsType = @TypeOf(args);
    const args_type_info = @typeInfo(ArgsType);
    if (args_type_info != .@"struct") {
        @compileError("expected tuple or struct argument, found " ++ @typeName(ArgsType));
    }

    const field_names = args_type_info.@"struct".field_names;
    const max_format_args = @typeInfo(std.fmt.ArgSetType).int.bits;
    if (field_names.len > max_format_args) {
        @compileError("32 arguments max are supported per format call");
    }

    @setEvalBranchQuota(@as(comptime_int, fmt.len) * 1000); // NOTE: We're upcasting as 16-bit usize overflows.
    comptime var arg_state: std.fmt.ArgState = .{ .args_len = field_names.len };
    comptime var i = 0;
    comptime var literal: []const u8 = "";
    inline while (true) {
        const start_index = i;

        inline while (i < fmt.len) {
            switch (fmt[i]) {
                '{', '}', '<', '>' => break,
                else => i += 1,
            }
        }

        comptime var end_index = i;
        comptime var unescape_brace = false;

        // Handle {{, }}, << and >>, those are un-escaped as single braces
        if (i + 1 < fmt.len and fmt[i + 1] == fmt[i]) {
            unescape_brace = true;
            // Make the first brace part of the literal...
            end_index += 1;
            // ...and skip both
            i += 2;
        }

        literal = literal ++ fmt[start_index..end_index];

        // We've already skipped the other brace, restart the loop
        if (unescape_brace) continue;

        // Write out the literal
        if (literal.len != 0 and (i >= fmt.len or fmt[i] != '<')) {
            try w.writeAll(literal);
            literal = "";
        }

        if (i >= fmt.len) break;

        const brace_kind = fmt[i];
        const opposite_brace_kind = switch (brace_kind) {
            '{' => '}',
            '<' => '>',
            else => '?',
        };

        if (fmt[i] == '}') {
            @compileError("missing opening {");
        }
        if (fmt[i] == '>') {
            @compileError("missing opening <");
        }

        // Get past the { or <
        comptime assert(fmt[i] == '{' or fmt[i] == '<');
        i += 1;

        const fmt_begin = i;
        // Find the closing brace
        inline while (i < fmt.len and fmt[i] != opposite_brace_kind) i += 1;

        const fmt_end = i;

        if (i >= fmt.len) {
            @compileError(std.fmt.comptimePrint("missing closing {c}", .{opposite_brace_kind}));
        }

        // Get past the } or >
        comptime assert(fmt[i] == opposite_brace_kind);
        i += 1;

        if (brace_kind == '<') {
            literal = literal ++ "\x1b[";
            inline for (fmt[fmt_begin..fmt_end], 1..) |c, j| loop: {
                if (j > 0) literal = literal ++ ";";
                if (c == '!') {
                    const arg_pos = comptime arg_state.nextArg(null) orelse @compileError("too few arguments");
                    const value: Graphic = @field(args, field_names[arg_pos]);
                    try w.writeAll(literal);
                    try w.writeAll(value.toCode());
                    literal = "";
                    break :loop;
                }

                literal = literal ++ switch (c) {
                    '0' => "0",
                    'B' => "1",
                    'd' => "2",
                    'i' => "3",
                    'u' => '4',
                    'k' => "30",
                    'r' => "31",
                    'g' => "32",
                    'y' => "33",
                    'b' => "34",
                    'm' => "35",
                    'c' => "36",
                    'w' => "37",
                    '!' => blk: {
                        const arg_pos = comptime arg_state.nextArg(null) orelse @compileError("too few arguments");
                        const value: Graphic = @field(args, field_names[arg_pos]);
                        break :blk value.toCode();
                    },
                    else => @compileError(std.fmt.comptimePrint("unknown ANSI format '{c}'", .{c})),
                };
            }
            literal = literal ++ "m";
            continue;
        }

        const placeholder_array = fmt[fmt_begin..fmt_end].*;
        const placeholder = comptime std.fmt.Placeholder.parse(&placeholder_array);
        const arg_pos = comptime switch (placeholder.arg) {
            .none => null,
            .number => |pos| pos,
            .named => |arg_name| std.meta.fieldIndex(ArgsType, arg_name) orelse
                @compileError("no argument with name '" ++ arg_name ++ "'"),
        };

        const width = switch (placeholder.width) {
            .none => null,
            .number => |v| v,
            .named => |arg_name| blk: {
                const arg_i = comptime std.meta.fieldIndex(ArgsType, arg_name) orelse
                    @compileError("no argument with name '" ++ arg_name ++ "'");
                _ = comptime arg_state.nextArg(arg_i) orelse @compileError("too few arguments");
                break :blk @field(args, arg_name);
            },
        };

        const precision = switch (placeholder.precision) {
            .none => null,
            .number => |v| v,
            .named => |arg_name| blk: {
                const arg_i = comptime std.meta.fieldIndex(ArgsType, arg_name) orelse
                    @compileError("no argument with name '" ++ arg_name ++ "'");
                _ = comptime arg_state.nextArg(arg_i) orelse @compileError("too few arguments");
                break :blk @field(args, arg_name);
            },
        };

        const arg_to_print = comptime arg_state.nextArg(arg_pos) orelse
            @compileError("too few arguments");

        try w.printValue(
            placeholder.specifier_arg,
            .{
                .fill = placeholder.fill,
                .alignment = placeholder.alignment,
                .width = width,
                .precision = precision,
            },
            @field(args, field_names[arg_to_print]),
            std.options.fmt_max_depth,
        );
    }

    if (comptime arg_state.hasUnusedArgs()) {
        const missing_count = arg_state.args_len - @popCount(arg_state.used_args);
        switch (missing_count) {
            0 => unreachable,
            1 => @compileError("unused argument in '" ++ fmt ++ "'"),
            else => @compileError(std.fmt.comptimePrint("{d}", .{missing_count}) ++ " unused arguments in '" ++ fmt ++ "'"),
        }
    }
}
