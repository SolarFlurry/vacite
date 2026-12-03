// TODO: Remove this file and move it over to cli/debug.zig

const std = @import("std");

const print = @import("pretty_print.zig").print;
const Vm = @import("Vm.zig");
const BytecodeArray = Vm.BytecodeArray;
const Opcode = Vm.Opcode;

pub fn debugBytecode(s: []const u8, instrs_offset: usize) !void {
    var buffer: [64]u8 = undefined;
    const debug_writer = std.debug.lockStderr(&buffer);
    defer std.debug.unlockStderr();
    const writer = &debug_writer.file_writer.interface;

    var i: usize = instrs_offset;
    var was_last_noop = false;

    while (i < s.len) {
        var opcode: Opcode = @fromBackingInt(@intCast(s[i]));

        if (opcode == .no_op) {
            if (!was_last_noop) {
                try writer.print("{d: >4} | ", .{i});
                was_last_noop = true;
            }

            try writer.print("{x:0>2} ", .{@backingInt(opcode)});
            i += 1;
            continue;
        }

        if (was_last_noop) {
            try writer.writeByte('\n');
            was_last_noop = false;
        }

        try writer.print("{d: >4} | ", .{i});

        const width: u8 = switch (opcode) {
            .width16 => 2,
            .width32 => 3,
            .width64 => 4,
            else => 1,
        };

        if (width > 1) {
            i += 1;
            try writer.print("{x:0>2} ", .{@backingInt(opcode)});
            opcode = @fromBackingInt(@intCast(s[i]));
        }

        const instr = opcode.asInstr();
        const instr_length = getInstrLength(instr, width);

        for (0..instr_length) |byte_offset| {
            try writer.print("{x:0>2} ", .{s[i + byte_offset]});
        }
        try writer.splatBytesAll("   ", 11 - instr_length - @as(usize, (if (width > 1) 1 else 0)));

        switch (width) {
            inline 1...4 => |w| {
                try writer.writeAll(.{ "", "w16_", "w32_", "w64_" }[w - 1]);

                switch (instr) {
                    .no_op => unreachable,
                    .load_true => try writer.print("ldtr : acc = true", .{}),
                    .load_false => try writer.print("ldfs : acc = false", .{}),
                    .load_int_imm => try writer.print("ldia : acc = {d}", .{readUint(s, i + 1, w)}),
                    .load_constant => try writer.print("ldca : acc = c{d}", .{readUint(s, i + 1, w)}),
                    .store_to_reg => try writer.print("star : r{d} = acc", .{readUint(s, i + 1, w)}),
                    .load_from_reg => try writer.print("ldra : acc = r{d}", .{readUint(s, i + 1, w)}),
                    .jump => try writer.print("jump -> {d:1}", .{readInt(s, i + 1, w)}),
                    .jump_if_false => try writer.print("jif : if (!acc) jump -> {d:1}", .{readInt(s, i + 1, w)}),
                    .call => try writer.writeAll("call"),
                    .func_return => try writer.writeAll("ret"),
                    .int_add_imm => try writer.print("iaddi : acc += {d}", .{readUint(s, i + 1, w)}),
                    .int_sub_imm => try writer.print("isubi : acc -= {d}", .{readUint(s, i + 1, w)}),
                    .int_mul_imm => try writer.print("imuli : acc *= {d}", .{readUint(s, i + 1, w)}),
                    .int_div_imm => try writer.print("idivi : acc /= {d}", .{readUint(s, i + 1, w)}),
                    .int_add => try writer.print("iadd : acc += r{d}", .{readUint(s, i + 1, w)}),
                    .int_sub => try writer.print("isub : acc -= r{d}", .{readUint(s, i + 1, w)}),
                    .int_mul => try writer.print("imul : acc *= r{d}", .{readUint(s, i + 1, w)}),
                    .int_div => try writer.print("idiv : acc /= r{d}", .{readUint(s, i + 1, w)}),
                    .int_negate => try writer.print("ineg : acc = -acc", .{}),
                    .int_equal => try writer.print("ieql : acc = (acc == r{d})", .{readUint(s, i + 1, w)}),
                    .int_greater => try writer.print("igt : acc = (acc > r{d})", .{readUint(s, i + 1, w)}),
                    .int_greater_or_equal => try writer.print("igte : acc = (acc >= r{d})", .{readUint(s, i + 1, w)}),
                    .int_less => try writer.print("ilt : acc = (acc < r{d})", .{readUint(s, i + 1, w)}),
                    .int_less_or_equal => try writer.print("ilte : acc = (acc <= r{d})", .{readUint(s, i + 1, w)}),
                    .bool_not => try writer.print("lnot : acc = !acc", .{}),
                    .str_write => try writer.writeAll("write"),
                }
            },
            else => unreachable,
        }

        try writer.writeByte('\n');

        i += instr_length;
    }
}

fn getInstrLength(instr: Opcode.Instr, width: u8) usize {
    switch (instr) {
        .no_op,
        .str_write,
        .func_return,
        .call,
        .load_true,
        .load_false,
        .int_negate,
        .bool_not,
        => return 1,
        .load_int_imm,
        .load_constant,
        .store_to_reg,
        .load_from_reg,
        .int_add_imm,
        .int_sub_imm,
        .int_mul_imm,
        .int_div_imm,
        .int_add,
        .int_sub,
        .int_mul,
        .int_div,
        .int_equal,
        .int_greater,
        .int_greater_or_equal,
        .int_less,
        .int_less_or_equal,
        .jump,
        .jump_if_false,
        => return 1 + (@as(usize, 1) << @intCast(width - 1)),
    }
}

fn readSInt(
    comptime signedness: std.lang.Signedness,
    bytes: []const u8,
    start: usize,
    comptime int_width: u8,
) @Int(signedness, 1 << int_width + 2) {
    return std.mem.readInt(@Int(signedness, 1 << int_width + 2), @ptrCast(bytes[start .. start + int_width]), .native);
}

fn readUint(bytes: []const u8, start: usize, comptime int_width: u8) @Int(.unsigned, 1 << int_width + 2) {
    return readSInt(.unsigned, bytes, start, int_width);
}
fn readInt(bytes: []const u8, start: usize, comptime int_width: u8) @Int(.signed, 1 << int_width + 2) {
    return readSInt(.signed, bytes, start, int_width);
}

fn opOneImm(
    name: []const u8,
    s: []const u8,
    writer: *std.Io.Writer,
    i: usize,
    comptime width: u8,
) !void {
    const immediate = readUint(s, i + 1, width);

    try writer.print("{s} #{d}", .{ name, immediate });
}

fn opOneReg(
    name: []const u8,
    s: []const u8,
    writer: *std.Io.Writer,
    i: usize,
    comptime width: u8,
) !void {
    const reg = readUint(s, i + 1, width);

    try writer.print("{s} r{d}", .{ name, reg });
}
