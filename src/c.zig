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

        pub fn to(self: Self) T {
            return @constCast(&self).asPtr().*;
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
pub const Func = ToCType(vacite.Vm.Value.Func);
pub const Type = u32;
pub const String = extern struct {
    len: usize,
    ptr: [*:0]const c_char,

    pub fn toSlice(s: String) [:0]const u8 {
        return @ptrCast(s.ptr[0..s.len]);
    }
};

pub const BuiltinTypes = enum(u32) {
    const Ref = vacite.Compile.Type.Ref;

    Type_INT = @backingInt(Ref.int),
    Type_REAL = @backingInt(Ref.real),
    Type_BOOL = @backingInt(Ref.bool),
    Type_STR = @backingInt(Ref.str),
    Type_TYPE = @backingInt(Ref.type),
    Type_VOID = @backingInt(Ref.void),
    Type_NORETURN = @backingInt(Ref.noreturn),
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
    c.asPtr().parse(source.toSlice()) catch |err| switch (err) {
        error.ParseError => return .PARSE_ERROR,
        error.OutOfMemory => std.process.exit(1),
    };
    return .OK;
}

pub export fn vac_expect_symbol(c: *Compile, symbol: String, out: *Symbol) void {
    out.asPtr().* = c.asPtr().expectSymbol(symbol.toSlice()) catch .nullVal(.none);
}

pub export fn vac_expect_func(
    c: *Compile,
    symbol: Symbol,
    ret_type: Type,
    num_of_params: u32,
    params: [*]const Type,
) Func {
    return .from(c.asPtr().expectSymbolFunc(
        symbol.to(),
        @fromBackingInt(ret_type),
        @ptrCast(params[0..num_of_params]),
    ) catch undefined);
}

pub export fn vac_get_symbol(c: *Compile, symbol: String, out: *Symbol) bool {
    out.asPtr().* = (c.asPtr().getSymbol(symbol.toSlice()) catch |err| switch (err) {
        error.OutOfMemory => std.process.exit(1),
    }) orelse return false;
    return true;
}

pub export fn vac_to_bytecode(c: *Compile, out: *Vm) Error {
    out.asPtr().* = c.asPtr().toBytecode() catch |err| switch (err) {
        error.SemaError => return .SEMA_ERROR,
        error.OutOfMemory => std.process.exit(1),
    };
    return .OK;
}

pub export fn vac_vm_run(vm: *Vm, start_fn: Func) void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();

    var buf: [256]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(threaded.io(), &buf);
    defer stdout_writer.flush() catch {};
    const writer = &stdout_writer.interface;

    vm.asPtr().run(writer, start_fn.to()) catch std.process.exit(1);
}

pub export fn vac_vm_deinit(vm: *Vm) void {
    vm.asPtr().deinit();
}
