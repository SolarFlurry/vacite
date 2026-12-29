const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const Compile = @import("Compile.zig");
const Stack = @import("Vm/Stack.zig");

const Vm = @This();
stack: Stack,
// stack: std.ArrayList(usize),
constants: []const *const anyopaque,
arena: std.heap.ArenaAllocator,
gpa: Allocator,
/// instructions
instrs: []const u8,
/// program counter
pc: usize,
/// frame pointer
fp: usize,

pub const Value = extern union {
    int: i64,
    float: f64,
    bool: bool,
    // // a string that is 8 bytes or less. Null terminated if less than 8 bytes
    // small_str: [8]u8,
    heap_obj: *anyopaque,

    pub fn toUsize(val: Value) usize {
        return @as(*const usize, @ptrCast(&val)).*;
    }

    pub fn fromUsize(val: usize) Value {
        return @as(*const Value, @ptrCast(&val)).*;
    }

    pub const StringHeader = struct {
        len: usize,
    };

    pub const Func = union(enum) {
        bytecode: struct {
            offset: u32,
            reg_file_size: u32,
        },
        extern_func: struct {
            c_func: *const fn (*Vm, *anyopaque) callconv(.c) void,
            ctx: *anyopaque,
        },
    };
};

pub const StackFrameHeader = struct {
    callee_pc: usize,
    fp_offset: usize,
};

pub const Opcode = enum(u8) {
    // instrs
    load_int_imm,
    load_constant,
    load_true,
    load_false,

    load_from_reg,
    store_to_reg,

    int_add_imm,
    int_sub_imm,
    int_mul_imm,
    int_div_imm,
    int_add,
    int_sub,
    int_mul,
    int_div,

    int_negate,

    int_equal,
    int_greater,
    int_greater_or_equal,
    int_less,
    int_less_or_equal,

    bool_not,

    func_return,

    jump_if_false,
    jump,
    call,

    // widths
    width16,
    width32,
    width64,

    pub fn isWidth(opcode: Opcode) bool {
        return opcode == .width16 or opcode == .width32 or opcode == .width64;
    }

    pub fn asInstr(opcode: Opcode) Instr {
        return @fromBackingInt(@intCast(@backingInt(opcode)));
    }

    pub fn asByte(opcode: Opcode) u8 {
        return @backingInt(opcode);
    }

    pub const Instr = instr: {
        const type_info = @typeInfo(Opcode).@"enum";

        var i: usize = 0;
        var field_names: [type_info.field_names.len][]const u8 = undefined;
        var field_values: [type_info.field_values.len]type_info.tag_type = undefined;
        for (type_info.field_names, type_info.field_values) |field_name, field_value| {
            if (@field(Opcode, field_name).isWidth()) {
                continue;
            }

            field_names[i] = field_name;
            field_values[i] = field_value;
            i += 1;
        }

        break :instr @Enum(
            type_info.tag_type,
            type_info.mode,
            field_names[0..i],
            field_values[0..i],
        );
    };
};

pub fn init(
    arena: std.heap.ArenaAllocator,
    gpa: Allocator,
    instrs: []const u8,
    constants: []const *const anyopaque,
) error{OutOfMemory}!Vm {
    return .{
        .pc = 0,
        .stack = try .init(),
        .arena = arena,
        .gpa = gpa,
        .instrs = instrs,
        .constants = constants,
        .fp = 0,
    };
}

pub fn deinit(s: *Vm) void {
    s.stack.deinit();
    s.arena.deinit();
    s.gpa.free(s.instrs);
    s.gpa.free(s.constants);
}

pub fn readString(s: *Vm, value: Value) []const u8 {
    _ = s;
    const str_ptr: [*]align(@alignOf(Value.StringHeader)) const u8 = @ptrCast(@alignCast(value.heap_obj));
    const str_header: *const Value.StringHeader = @ptrCast(str_ptr);
    return str_ptr[@sizeOf(Value.StringHeader) .. @sizeOf(Value.StringHeader) + str_header.len];
}

pub fn pushStackFrame(s: *Vm, func_data: Value.Func, fp_offset: usize) std.mem.Allocator.Error!void {
    if (func_data == .extern_func) return;
    const stack_frame: StackFrameHeader = .{
        .callee_pc = s.pc,
        .fp_offset = fp_offset,
    };

    const new_fp: u32 = @intCast(s.fp + fp_offset);
    s.stack.ensureLen(new_fp + 2 + func_data.bytecode.reg_file_size) catch return error.OutOfMemory;

    s.fp = new_fp;

    s.stack.items[s.fp] = stack_frame.callee_pc;
    s.stack.items[s.fp + 1] = stack_frame.fp_offset;

    s.pc = func_data.bytecode.offset;
}

pub fn currentStackFrame(s: *Vm) StackFrameHeader {
    return .{
        .callee_pc = s.stack.items[s.fp],
        .fp_offset = s.stack.items[s.fp + 1],
    };
}

pub fn getParam(s: *Vm, param_idx: isize, total_params: isize) Value {
    return s.getReg(param_idx - total_params - 2);
}

pub fn getReg(s: *Vm, reg: isize) Value {
    const start: isize = @intCast(s.fp + 2);
    return .fromUsize(s.stack.items[@intCast(start + reg)]);
}

pub fn setReg(s: *Vm, reg: isize, value: Value) void {
    const start: isize = @intCast(s.fp + 2);
    s.stack.items[@intCast(start + reg)] = value.toUsize();
}

fn readInstr(s: *Vm) Opcode {
    const result: Opcode = @fromBackingInt(s.instrs[s.pc]);
    s.pc += 1;
    return result;
}

/// currently only works for little endian
fn readBytes(s: *Vm, comptime T: type, width: u8) T {
    const raw = std.mem.readInt(u64, s.instrs[s.pc..][0..8], .native);

    const byte_len = @as(usize, 1) << @intCast(width - 1);
    s.pc += byte_len;

    const bit_len: u7 = @as(u7, 8) << @intCast(width - 1);
    const shift: u6 = @intCast(64 - bit_len);

    const type_info = @typeInfo(T);
    assert(type_info == .int);

    if (comptime type_info.int.signedness == .signed) {
        // double shift to sign extend
        const shifted = @as(i64, @bitCast(raw << shift)) >> shift;
        return @intCast(shifted);
    } else {
        // double shift to zero out unused bits
        const shifted = (raw << shift) >> shift;
        return @intCast(shifted);
    }
}

/// Assumes that `start_fn` is a function. Assert that with `Compile.expectSymbolFunc`.
pub fn run(s: *Vm, start_func: Compile.Symbol) std.mem.Allocator.Error!void {
    var buf: [256]u8 = undefined;
    var stderr = std.debug.lockStderr(&buf);
    defer std.debug.unlockStderr();
    const writer = &stderr.file_writer.interface;

    var acc: Value = undefined;

    const start_func_ptr: *const Value.Func = @ptrCast(@alignCast(s.constants[start_func.value.constant]));
    try s.pushStackFrame(start_func_ptr.*, 0);

    while (true) {
        const start_pc = s.pc;
        const opcode = s.readInstr();

        const width: u8 = switch (opcode) {
            .width16 => 2,
            .width32 => 3,
            .width64 => 4,
            else => 1,
        };

        const instr: Opcode.Instr = if (opcode.isWidth())
            s.readInstr().asInstr()
        else
            opcode.asInstr();

        switch (instr) {
            .load_int_imm => acc = .{ .int = s.readBytes(i64, width) },
            .load_constant => acc = .{ .heap_obj = @constCast(s.constants[s.readBytes(usize, width)]) },
            .load_true => acc = .{ .bool = true },
            .load_false => acc = .{ .bool = false },

            .store_to_reg => {
                const reg = s.readBytes(isize, width);
                s.setReg(reg, acc);
            },
            .load_from_reg => {
                const reg = s.readBytes(isize, width);
                acc = s.getReg(reg);
            },
            .int_add_imm => acc.int = acc.int + s.readBytes(i64, width),
            .int_sub_imm => acc.int = acc.int - s.readBytes(i64, width),
            .int_mul_imm => acc.int = acc.int * s.readBytes(i64, width),
            .int_div_imm => acc.int = @divTrunc(acc.int, s.readBytes(i64, width)),
            .int_add => {
                const reg = s.readBytes(isize, width);
                acc.int = acc.int + s.getReg(reg).int;
            },
            .int_sub => {
                const reg = s.readBytes(isize, width);
                acc.int = acc.int - s.getReg(reg).int;
            },
            .int_mul => {
                const reg = s.readBytes(isize, width);
                acc.int = acc.int * s.getReg(reg).int;
            },
            .int_div => {
                const reg = s.readBytes(isize, width);
                acc.int = @divTrunc(acc.int, s.getReg(reg).int);
            },

            .int_negate => acc.int = -acc.int,

            .int_equal => {
                const reg = s.readBytes(isize, width);
                const result = acc.int == s.getReg(reg).int;
                acc = .{ .bool = result };
            },
            .int_greater => {
                const reg = s.readBytes(isize, width);
                const result = acc.int > s.getReg(reg).int;
                acc = .{ .bool = result };
            },
            .int_greater_or_equal => {
                const reg = s.readBytes(isize, width);
                const result = acc.int >= s.getReg(reg).int;
                acc = .{ .bool = result };
            },
            .int_less => {
                const reg = s.readBytes(isize, width);
                const result = acc.int < s.getReg(reg).int;
                acc = .{ .bool = result };
            },
            .int_less_or_equal => {
                const reg = s.readBytes(isize, width);
                const result = acc.int <= s.getReg(reg).int;
                acc = .{ .bool = result };
            },

            .bool_not => acc.bool = !acc.bool,

            .func_return => {
                writer.writeAll("returned: ") catch {};

                const bytes = std.mem.asBytes(&acc);

                for (bytes) |byte| writer.print("{x:0>2} ", .{byte}) catch {};
                writer.writeAll("  ") catch {};
                for (bytes) |byte| if (byte >= 21 and byte <= 126) writer.writeByte(byte) catch {} else writer.writeByte('.') catch {};
                writer.writeByte('\n') catch {};

                const stack_frame = s.currentStackFrame();

                if (s.fp == 0) return;

                s.pc = stack_frame.callee_pc;
                s.fp -= stack_frame.fp_offset;
            },

            .jump_if_false => {
                const offset = s.readBytes(isize, width);
                if (!acc.bool) {
                    // a zig trick to add an isize to a usize because of the
                    // annoying integer rules of zig
                    s.pc = start_pc;
                    s.pc +%= @bitCast(offset);
                }
            },
            .jump => {
                const offset = s.readBytes(isize, width);
                // ditto
                s.pc = start_pc;
                s.pc +%= @bitCast(offset);
            },
            .call => {
                const fp_offset = s.readBytes(u64, width);
                const func_ptr: [*]const u8 = @ptrCast(acc.heap_obj);
                const func = std.mem.bytesAsValue(Value.Func, func_ptr);

                if (func.* == .extern_func) {
                    s.fp += fp_offset;
                    s.stack.items.len = s.fp;
                    func.extern_func.c_func(s, func.extern_func.ctx);
                    s.fp -= fp_offset;
                } else try s.pushStackFrame(func.*, fp_offset);
            },

            // else => {
            //     try writer.print("Error: Instruction not supported: '{s}' at index {d}\n", .{ @tagName(instr), stack_frame.pc });
            //     return;
            // },
        }
    }
}
