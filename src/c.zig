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

/// Used for the compilation pipeline of a Vacite program.
pub const Compile = ToCType(vacite.Compile);
/// Used for reporting diagnostics during Vacite compilation.
pub const Diagnostics = ToCType(vacite.Diagnostics);
/// Stores the data of a declared symbol.
pub const Symbol = ToCType(vacite.Compile.Symbol);
/// The bytecode virtual machine.
pub const Vm = ToCType(vacite.Vm);
/// A runtime value in a `vac_Vm`.
pub const Value = ToCType(vacite.Vm.Value);
/// A function a function contained in `vac_Vm`.
pub const Func = ToCType(vacite.Vm.Value.Func);
/// Represents a reference to a type during compilation.
pub const Type = u32;

/// A string storing its length and is not guaranteed to be null terminated.
pub const String = extern struct {
    len: usize,
    ptr: [*]const c_char,

    pub fn toSlice(s: String) []const u8 {
        return @ptrCast(s.ptr[0..s.len]);
    }

    pub fn fromSlice(slice: []const u8) String {
        return .{
            .len = slice.len,
            .ptr = @ptrCast(slice.ptr),
        };
    }
};

/// A null terminated string storing its length.
pub const ZString = extern struct {
    len: usize,
    ptr: [*:0]const c_char,

    pub fn toSlice(s: ZString) [:0]const u8 {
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

/// A possible result of some `vac_` functions.
pub const Error = enum(u8) {
    OK = 0,
    PARSE_ERROR,
    SEMA_ERROR,
};

/// Initialises an instance of a `vac_Diagnostics`.
pub export fn vac_diags_init(out: *Diagnostics) void {
    out.asPtr().* = .init(std.heap.c_allocator);
}

/// Deinitialises `vac_Diagnostics`
pub export fn vac_diags_deinit(diags: *Diagnostics) void {
    diags.asPtr().deinit();
}

/// Prints the diagnostics in `diags`
pub export fn vac_diags_print(diags: *Diagnostics, c: *Compile) void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();

    var buf: [256]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(threaded.io(), &buf);
    defer stdout_writer.flush() catch {};
    const writer = &stdout_writer.interface;

    diags.asPtr().reportAll(c.asPtr(), writer) catch {};
}

/// Initialises the `out` `vac_Compile` parameter, with the `diags` diagnostics.
pub export fn vac_init(diags: *Diagnostics, out: *Compile) void {
    vacite.Compile.initInPlace(std.heap.c_allocator, diags.asPtr(), false, out.asPtr());
}

/// Deinitialises and frees memory of a `vac_Compile`.
pub export fn vac_deinit(c: *Compile) void {
    c.asPtr().deinit();
}

/// Parses a `vac_ZString` as Vacite source code.
///
/// Errors:
///  - vac_PARSE_ERROR: an error occured during the parsing.
pub export fn vac_parse(c: *Compile, source: ZString) Error {
    c.asPtr().parse(source.toSlice()) catch |err| switch (err) {
        error.ParseError => return .PARSE_ERROR,
        error.OutOfMemory => std.process.exit(1),
    };
    return .OK;
}

/// Returns a `vac_Symbol` with the `out` parameter, emitting an error if the symbol
/// does not exist.
pub export fn vac_expect_symbol(c: *Compile, symbol: String, out: *Symbol) void {
    out.asPtr().* = c.asPtr().expectSymbol(symbol.toSlice()) catch .nullVal(.none);
}

/// Expects a symbol to be a function of type `(params) -> ret_type`, emitting an
/// error if it is not, returning a `vac_Func`.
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
    ) catch |err| switch (err) {
        error.OutOfMemory => std.process.exit(1),
    });
}

/// Links a function symbol to a C function, emitting an error if it is not a function
/// like the `vac_expect_func` function.
///
/// The `ctx` parameter is a pointer that will be passed to the linked function,
/// allowing you to pass and modify arbitrary data in the linked function.
pub export fn vac_link_func(
    c: *Compile,
    symbol: Symbol,
    func_to_link: *const fn (*Vm, *anyopaque) callconv(.c) void,
    ctx: *anyopaque,
    ret_type: Type,
    num_of_params: u32,
    params: [*]const Type,
) void {
    c.asPtr().linkFunc(
        symbol.to(),
        @ptrCast(func_to_link),
        ctx,
        @fromBackingInt(ret_type),
        @ptrCast(params[0..num_of_params]),
    ) catch |err| switch (err) {
        error.OutOfMemory => std.process.exit(1),
    };
}

/// Gets a symbol, and if it exists, returns `true`, else returns `false`.
pub export fn vac_get_symbol(c: *Compile, symbol: String, out: *Symbol) bool {
    out.asPtr().* = (c.asPtr().getSymbol(symbol.toSlice()) catch |err| switch (err) {
        error.OutOfMemory => std.process.exit(1),
    }) orelse return false;
    return true;
}

/// Takes a `vac_Compile` and converts it to a `vac_Vm`. The `vac_Compile` is recommended
/// to be deinitialised after running this function.
///
/// Errors:
///  - vac_SEMA_ERROR: an error occured during semantic analysis.
pub export fn vac_to_bytecode(c: *Compile, out: *Vm) Error {
    out.asPtr().* = c.asPtr().toBytecode() catch |err| switch (err) {
        error.SemaError => return .SEMA_ERROR,
        error.OutOfMemory => std.process.exit(1),
    };
    return .OK;
}

/// Gets the currently executing function's parameter's value.
///
/// `param_idx`: which parameter to access, 0 indexed.
/// `params_count`: the number of parameters the function has.
pub export fn vac_vm_get_param(vm: *Vm, param_idx: i32, params_count: i32) Value {
    return .from(vm.asPtr().getParam(param_idx, params_count));
}

/// Returns a `vac_String`, assuming `value` is a string.
pub export fn vac_vm_read_str(vm: *Vm, value: Value) String {
    return .fromSlice(vm.asPtr().readString(value.to()));
}

/// Runs a `vac_Vm`, given an entry function `start_fn`.
pub export fn vac_vm_run(vm: *Vm, start_fn: Func) void {
    vm.asPtr().run(start_fn.to()) catch std.process.exit(1);
}

/// Deinitialises a `vac_Vm` instance.
pub export fn vac_vm_deinit(vm: *Vm) void {
    vm.asPtr().deinit();
}
