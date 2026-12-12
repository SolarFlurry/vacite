const std = @import("std");
const vacite = @import("root.zig");

fn ToCType(comptime T: type) type {
    return extern struct {
        raw: [@sizeOf(T)]u8 align(@alignOf(T)),

        const Self = @This();

        pub fn from(value: T) Self {
            var result: Self = undefined;
            result.asPtr().* = value;
            return result;
        }

        pub fn asPtr(self: *Self) *T {
            return @ptrCast(self);
        }
    };
}

pub const Compile = ToCType(vacite.Compile);
pub const Diagnostics = ToCType(vacite.Diagnostics);
pub const Symbol = ToCType(vacite.Compile.Symbol);
pub const Vm = ToCType(vacite.Vm);
pub const String = extern struct {
    len: usize,
    ptr: [*:0]const c_char,

    pub fn toSlice(s: String) [:0]const u8 {
        return @ptrCast(s.ptr[0..s.len]);
    }
};

pub const Error = enum(u8) {
    OK = 0,
    PARSE_ERROR,
    SEMA_ERROR,
};

pub export fn vac_diags_init(out: *Diagnostics) void {
    out.asPtr().* = .init(std.heap.c_allocator);
}

pub export fn vac_diags_deinit(diags: *Diagnostics) void {
    diags.asPtr().deinit();
}

pub export fn vac_diags_print(diags: *Diagnostics, c: *Compile) void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();

    var buf: [256]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(threaded.io(), &buf);
    defer stdout_writer.flush() catch {};
    const writer = &stdout_writer.interface;

    diags.asPtr().reportAll(c.asPtr(), writer) catch {};
}

pub export fn vac_init(diags: *Diagnostics, out: *Compile) void {
    vacite.Compile.initInPlace(std.heap.c_allocator, diags.asPtr(), false, out.asPtr());
}

pub export fn vac_deinit(c: *Compile) void {
    c.asPtr().deinit();
}

pub export fn vac_parse(c: *Compile, source: String) Error {
    c.asPtr().parse(source.toSlice()) catch return .PARSE_ERROR;
    return .OK;
}

pub export fn vac_get_symbol(c: *Compile, symbol: String, out: *Symbol) bool {
    out.asPtr().* = (c.asPtr().getSymbol(symbol.toSlice()) catch return false) orelse return false;
    return true;
}

pub export fn vac_to_bytecode(c: *Compile, out: *Vm) Error {
    out.* = .from(c.asPtr().toBytecode() catch return .SEMA_ERROR);
    return .OK;
}

pub export fn vac_vm_run(vm: *Vm, start_fn: u32) void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();

    var buf: [256]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(threaded.io(), &buf);
    defer stdout_writer.flush() catch {};
    const writer = &stdout_writer.interface;

    vm.asPtr().run(writer, start_fn) catch {};
}

pub export fn vac_vm_deinit(vm: *Vm) void {
    vm.asPtr().deinit();
}
