// TODO: Remove this file and move it over to cli/debug.zig

const std = @import("std");

const print = @import("pretty_print.zig").print;
const Vm = @import("Vm.zig");
const BytecodeArray = Vm.BytecodeArray;
const Opcode = Vm.Opcode;

fn reg(bytes: []const u8, start: usize, comptime int_width: u8) Reg {
    return .{ .inner = readInt(bytes, start, int_width) };
}

const Reg = struct {
    inner: isize,

    pub fn format(
        self: Reg,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        if (self.inner < 0) {
            try writer.print("a{d}", .{@abs(self.inner) - @sizeOf(Vm.StackFrameHeader) / @sizeOf(usize) - 1});
            return;
        }
        try writer.print("r{d}", .{self.inner});
    }
};

pub fn debugBytecode(s: []const u8, instrs_offset: usize) !void {
    var buffer: [64]u8 = undefined;
    const debug_writer = std.debug.lockStderr(&buffer);
    defer std.debug.unlockStderr();
    const writer = &debug_writer.file_writer.interface;

    var i: usize = instrs_offset;

    while (i < s.len) {
        try writer.print("{d: >4} | ", .{i});

        var opcode: Opcode = @fromBackingInt(@intCast(s[i]));
        const width: u8 = switch (opcode) {
            .width16 => 2,
            .width32 => 3,
            .width64 => 4,
            else => 1,
        };

        if (width > 1) {
            i += 1;
            opcode = @fromBackingInt(@intCast(s[i]));
        }

        const instr = opcode.asInstr();
        const instr_length = getInstrLength(instr, width);

        for (0..instr_length) |byte_offset| {
            try writer.print("{x:0>2} ", .{s[i + byte_offset]});
        }
        try writer.splatBytesAll("   ", 10 - instr_length);

        switch (width) {
            inline 1...4 => |w| {
                try writer.writeAll(.{ "", "w16_", "w32_", "w64_" }[w - 1]);

                switch (instr) {
                    .load_true => try writer.print("ldtr : acc = true", .{}),
                    .load_false => try writer.print("ldfs : acc = false", .{}),
                    .load_int_imm => try writer.print("ldia : acc = {d}", .{readUint(s, i + 1, w)}),
                    .load_constant => try writer.print("ldca : acc = c{d}", .{readUint(s, i + 1, w)}),
                    .store_to_reg => try writer.print("star : {f} = acc", .{reg(s, i + 1, w)}),
                    .load_from_reg => try writer.print("ldra : acc = {f}", .{reg(s, i + 1, w)}),
                    .jump => try writer.print("jump -> {d:1}", .{readInt(s, i + 1, w)}),
                    .jump_if_false => try writer.print("jif : if (!acc) jump -> {d:1}", .{readInt(s, i + 1, w)}),
                    .call => try writer.print("call -> acc(..{f})", .{reg(s, i + 1, w)}),
                    .func_return => try writer.writeAll("ret"),
                    .int_add_imm => try writer.print("iaddi : acc += {d}", .{readUint(s, i + 1, w)}),
                    .int_sub_imm => try writer.print("isubi : acc -= {d}", .{readUint(s, i + 1, w)}),
                    .int_mul_imm => try writer.print("imuli : acc *= {d}", .{readUint(s, i + 1, w)}),
                    .int_div_imm => try writer.print("idivi : acc /= {d}", .{readUint(s, i + 1, w)}),
                    .int_add => try writer.print("iadd : acc += {f}", .{reg(s, i + 1, w)}),
                    .int_sub => try writer.print("isub : acc -= {f}", .{reg(s, i + 1, w)}),
                    .int_mul => try writer.print("imul : acc *= {f}", .{reg(s, i + 1, w)}),
                    .int_div => try writer.print("idiv : acc /= {f}", .{reg(s, i + 1, w)}),
                    .int_negate => try writer.print("ineg : acc = -acc", .{}),
                    .int_equal => try writer.print("ieql : acc = (acc == {f})", .{reg(s, i + 1, w)}),
                    .int_greater => try writer.print("igt : acc = (acc > {f})", .{reg(s, i + 1, w)}),
                    .int_greater_or_equal => try writer.print("igte : acc = (acc >= {f})", .{reg(s, i + 1, w)}),
                    .int_less => try writer.print("ilt : acc = (acc < {f})", .{reg(s, i + 1, w)}),
                    .int_less_or_equal => try writer.print("ilte : acc = (acc <= {f})", .{reg(s, i + 1, w)}),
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
        .str_write,
        .func_return,
        .load_true,
        .load_false,
        .int_negate,
        .bool_not,
        => return 1,
        .call,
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
