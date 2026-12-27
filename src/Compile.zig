const std = @import("std");
const Arena = std.heap.ArenaAllocator;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
pub const Error = Allocator.Error;

const debug = @import("debug.zig");
const Diagnostics = @import("Diagnostics.zig");
const Diagnostic = Diagnostics.Diagnostic;
const vacite = @import("root.zig");
const Ast = vacite.Ast;
const Vm = vacite.Vm;
const Parser = vacite.Parser;
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;
const Span = vacite.Lexer.Span;
const Token = vacite.Lexer.Token;
const Opcode = Vm.Opcode;

const Compile = @This();

diags: Diagnostics,
ast: Ast,
gpa: Allocator,
/// The allocator used to store the scopes
scope_arena: Arena,
/// The allocator used to store constant Bytecode and strings
constants_arena: Arena,
/// The array of pointers to constants allocated in `constants_arena`
constants: std.ArrayList(?*const anyopaque),
/// The in progress bytecode emitted
bytecode: std.ArrayList(u8),
/// The types constructed during the analysis phase.
types: std.MultiArrayList(Type),
/// Extra data associated with types
types_extra: std.ArrayList(u32),
/// An array of all the namespaces generated during this phase
namespaces: std.ArrayList(Namespace),
/// Functions to generate bytecode for.
queued_functions: std.MultiArrayList(struct {
    symbol: *DeclSymbol,
    scope: *Scope,
}),
allocated_regs: u7,
stack_size: u7,
should_print_bytecode: bool,
last_emitted: struct {
    instr: Opcode.Instr,
} = .{
    .instr = .call,
},

pub const UnresolvedSymbol = union(enum) {
    analysed: DeclSymbol,
    non_analysed: struct {
        decl_node: Node.Index,
        parent_scope: *Scope,
    },
    /// This decl is currently under analysic. Used to find recursive references
    analysing: Node.Index,

    /// Returns `null` if there is a circular reference
    pub fn toDeclSymbol(symbol: UnresolvedSymbol, c: *Compile) Error!?DeclSymbol {
        switch (symbol) {
            .analysed => |d| return d,
            .non_analysed => |d| return try c.genDecl(d.parent_scope, d.decl_node),
            .analysing => {
                // TODO: make better circular reference error message
                try c.emitError(.{ .direct_msg = "Circular reference" }, c.ast.nodeSpan(symbol.analysing));
                return null;
            },
        }
    }
};

pub const DeclSymbol = struct {
    symbol: Symbol,
    decl_node: Node.Index,
};

pub const Symbol = struct {
    value: Value,
    type: Type.Ref,
    is_mutable: bool,

    /// used when returning a symbol after an error
    pub const null_val: Symbol = .{
        .value = undefined,
        .type = .poison,
        .is_mutable = false,
    };

    pub fn init(ref: Type.Ref, value: Value) Symbol {
        return .{
            .is_mutable = false,
            .value = value,
            .type = ref,
        };
    }

    pub fn atomicType(ref: Type.Ref) Symbol {
        return .init(.type, .typeVal(ref));
    }

    pub const Value = union(enum) {
        reg: i8,
        type: Type.Ref,
        int: i32,
        bool: bool,
        /// index into constants array, such as a function or string
        constant: u32,

        pub fn typeVal(ref: Type.Ref) Value {
            return .{ .type = ref };
        }

        pub fn isCompVal(value: Value) bool {
            return value != .reg;
        }
    };
};

pub const Type = union(enum(u8)) {
    func: struct {
        return_type: Ref,
        params: Range,
    },
    @"struct": struct {
        namespace: Namespace.Index,
    },

    pub const Ref = enum(u32) {
        int,
        real,
        bool,
        str,
        type,
        // the absence of a value
        void,
        // a type that will never exist (i.e the result of a return)
        noreturn,
        // an error type, will never appear in runtime code
        poison,
        _,

        pub const static_len = @typeInfo(Ref).@"enum".field_names.len;

        pub fn fromIdx(index: usize) Ref {
            return @fromBackingInt(@intCast(index + static_len));
        }

        /// assumes `isIdx() == true`
        pub fn toIdx(ref: Ref) usize {
            return @backingInt(ref) - static_len;
        }

        pub fn isIdx(ref: Ref) bool {
            return @backingInt(ref) >= static_len;
        }

        pub fn fmt(ref: Ref, c: *const Compile) Formatter {
            return .{
                .item = ref,
                .ctx = c,
            };
        }

        pub const Formatter = struct {
            item: Ref,
            ctx: *const Compile,

            pub fn format(f: Formatter, writer: *std.Io.Writer) std.Io.Writer.Error!void {
                const c = f.ctx;
                switch (f.item) {
                    .int => try writer.writeAll("int"),
                    .real => try writer.writeAll("real"),
                    .bool => try writer.writeAll("bool"),
                    .str => try writer.writeAll("str"),
                    .type => try writer.writeAll("type"),
                    .void => try writer.writeAll("void"),
                    .noreturn => try writer.writeAll("noreturn"),
                    .poison => try writer.writeAll("poison"),
                    _ => |idx| switch (c.getType(idx)) {
                        .func => |func| {
                            try writer.writeByte('(');
                            for (c.extraDataSlice(func.params, Type.Ref), 0..) |param_type, i| {
                                if (i > 0) try writer.writeAll(", ");
                                try param_type.fmt(c).format(writer);
                            }
                            try writer.print(") -> {f}", .{func.return_type.fmt(c)});
                        },
                        else => try writer.writeAll("(unknown)"),
                    },
                }
            }
        };
    };

    /// an index into `types_extra`
    pub const ExtraIndex = enum(u32) { _ };

    pub const Range = struct {
        start: ExtraIndex,
        end: ExtraIndex,

        pub fn len(range: Range) u32 {
            return @backingInt(range.end) - @backingInt(range.start);
        }
    };
};

pub const Namespace = struct {
    decls: std.StringHashMapUnmanaged(UnresolvedSymbol),

    pub const Index = enum(u32) {
        top,
        _,

        pub fn addSymbol(s: Index, c: *Compile, name: []const u8, symbol: Symbol) Allocator.Error!void {
            const namespace = c.getNamespace(s);
            try namespace.decls.put(c.gpa, name, symbol);
        }
    };
};

pub const Scope = struct {
    kind: Kind,

    pub const Kind = enum {
        /// the Root scope
        root,
        /// a LocalVar scope
        local_var,
        /// a Container
        container,
    };

    pub const builtins: std.StaticStringMap(Symbol) = .initComptime(.{
        .{ "int", Symbol.atomicType(.int) },
        .{ "real", Symbol.atomicType(.real) },
        .{ "bool", Symbol.atomicType(.bool) },
        .{ "str", Symbol.atomicType(.str) },
        .{ "type", Symbol.atomicType(.type) },
        .{ "void", Symbol.atomicType(.void) },
        .{ "true", Symbol.init(.bool, .{ .bool = true }) },
        .{ "false", Symbol.init(.bool, .{ .bool = false }) },
    });

    /// used for local var declarations as well as
    /// function parameters
    pub const LocalVar = struct {
        pub const base_kind: Kind = .local_var;

        base: Scope = .{ .kind = .local_var },
        parent: *Scope,
        /// the identifier string
        ident: []const u8,
        symbol: Symbol,
        decl_node: Node.OptionalIndex,
    };

    pub const Container = struct {
        pub const base_kind: Kind = .container;

        base: Scope = .{ .kind = .container },
        parent: *Scope,
        /// the index of the namespace in `@This().namespaces`
        namespace: Namespace.Index,
    };

    pub const Root = struct {
        pub const base_kind: Kind = .root;
        base: Scope = .{ .kind = .root },
    };

    fn cast(base: *Scope, comptime T: type) *T {
        assert(base.kind == T.base_kind);

        return @alignCast(@fieldParentPtr("base", base));
    }

    pub fn parent(base: *Scope) ?*Scope {
        return switch (base.kind) {
            .root => null,
            .local_var => base.cast(LocalVar).parent,
            .container => base.cast(Container).parent,
        };
    }

    pub fn getSymbol(base: *Scope, c: *Compile, ident: []const u8) Error!?Symbol {
        const symbol, _ = try base.getSymbolAndDeclNode(c, ident) orelse return null;
        return symbol;
    }

    pub fn getSymbolAndDeclNode(base: *Scope, c: *Compile, ident: []const u8) Error!?struct { Symbol, Node.OptionalIndex } {
        var maybe_scope: ?*Scope = base;

        if (builtins.get(ident)) |symbol| {
            return .{ symbol, .none };
        }

        while (maybe_scope) |scope| : (maybe_scope = scope.parent()) {
            switch (scope.kind) {
                .root => return null,
                .local_var => {
                    const local_var = scope.cast(LocalVar);
                    if (std.mem.eql(u8, ident, local_var.ident)) {
                        return .{ local_var.symbol, local_var.decl_node };
                    }
                },
                .container => {
                    const container = scope.cast(Container);

                    const unresolved_symbol = c.getNamespace(container.namespace).decls.get(ident) orelse continue;
                    const decl_symbol = try unresolved_symbol.toDeclSymbol(c) orelse return .{ .null_val, .none };

                    return .{ decl_symbol.symbol, decl_symbol.decl_node.toOptional() };
                },
            }
        }

        return null;
    }
};

pub fn init(
    gpa: Allocator,
    should_print_bytecode: bool,
) Compile {
    var result: Compile = undefined;
    initInPlace(gpa, should_print_bytecode, &result);

    return result;
}

pub fn initInPlace(
    gpa: Allocator,
    should_print_bytecode: bool,
    out: *Compile,
) void {
    const scope_arena: Arena = .init(std.heap.page_allocator);
    const constants_arena: Arena = .init(std.heap.page_allocator);

    out.* = .{
        .ast = .init,
        .gpa = gpa,
        .diags = .init(),
        .scope_arena = scope_arena,
        .constants_arena = constants_arena,
        .stack_size = 0,
        .allocated_regs = 0,
        .bytecode = .empty,
        .types = .empty,
        .types_extra = .empty,
        .namespaces = .empty,
        .constants = .empty,
        .queued_functions = .empty,
        .should_print_bytecode = should_print_bytecode,
    };
}

pub fn deinit(c: *Compile) void {
    c.types.deinit(c.gpa);
    c.bytecode.deinit(c.gpa);
    c.constants.deinit(c.gpa);
    c.types_extra.deinit(c.gpa);
    c.diags.deinit(c.gpa);
    c.queued_functions.deinit(c.gpa);

    c.ast.deinit(c.gpa);

    for (c.namespaces.items) |*namespace| {
        namespace.decls.deinit(c.gpa);
    }
    c.namespaces.deinit(c.gpa);
}

pub fn parse(compile: *Compile, source: [:0]const u8) (Parser.Error || Error)!void {
    compile.ast.source = source;
    compile.ast = try .parse(compile.gpa, source, &compile.diags);
    try compile.genBytecode();
}

/// Must be called after `parse`. It is recommended to call `deinit` right after
/// this as `compile` is not used in `Vm`
pub fn toBytecode(c: *Compile) error{ SemaError, OutOfMemory }!Vm {
    // The queued functions could be appended to while we are iterating it, so we must
    // check on every iteration instead of getting the amount to iterate at the start.
    var i: u32 = 0;
    while (true) : (i += 1) {
        if (i >= c.queued_functions.len) break;

        const decl_symbol = c.queued_functions.items(.symbol)[i];
        const node = decl_symbol.decl_node;
        const node_data = c.ast.getNode(node);

        if (node_data.kind == .extern_func_decl) {
            const constant = c.constants.items[decl_symbol.symbol.value.constant];
            if (constant == null) {
                try c.emitError(
                    .{ .unlinked_extern_func = decl_symbol.decl_node },
                    c.ast.nodeSpan(decl_symbol.decl_node),
                );
            }
            continue;
        }

        assert(node_data.kind == .func_decl);
        try c.genFuncBody(c.queued_functions.items(.scope)[i], decl_symbol.*);
    }

    // add an extra 8 padding bytes to ensure the `Vm.readBytes` function does not read out of bounds
    _ = try c.bytecode.addManyAsSlice(c.gpa, 8);

    const gpa = c.gpa;
    if (c.diags.errors.len > 0) return error.SemaError;

    const vm: Vm = .{
        .arena = c.constants_arena,
        .constants = @ptrCast(try c.constants.toOwnedSlice(gpa)),
        .gpa = gpa,
        .stack = .empty,
        .instrs = try c.bytecode.toOwnedSlice(gpa),
        .fp = 0,
        .pc = 0,
        .acc = undefined,
    };

    errdefer {
        gpa.free(vm.constants);
        gpa.free(vm.instrs);
    }

    return vm;
}

pub fn reportDiags(c: *Compile, writer: *std.Io.Writer) error{ WriteFailed, OutOfMemory }!void {
    try c.diags.reportAll(c, writer);
}

pub fn expectSymbol(c: *Compile, ident: []const u8) Error!DeclSymbol {
    return try c.getSymbol(ident) orelse {
        try c.emitError(
            .{ .direct_msg = try c.diags.arena.allocator().print("No '{s}' variable or declaration found", .{
                ident,
            }) },
            .{ .start = 0, .end = 0 },
        );
        return .{
            .symbol = .null_val,
            .decl_node = undefined,
        };
    };
}

pub fn getSymbol(c: *Compile, ident: []const u8) Error!?DeclSymbol {
    var root_scope: Scope.Root = .{};
    var top_scope: Scope.Container = .{
        .parent = &root_scope.base,
        .namespace = .top,
    };

    const symbol, const maybe_decl_node = try top_scope.base.getSymbolAndDeclNode(c, ident) orelse return null;
    if (maybe_decl_node.toOptional()) |decl_node| {
        return .{ .symbol = symbol, .decl_node = decl_node };
    }

    return null;
}

pub fn expectSymbolType(c: *Compile, symbol: DeclSymbol, expect_type: Type.Ref) Error!bool {
    if (!c.typesEql(symbol.symbol.type, expect_type)) {
        try c.emitError(
            .{ .expected_type = .{
                .expected = expect_type,
                .found = symbol.symbol.type,
            } },
            c.ast.nodeSpan(symbol.decl_node),
        );
        return false;
    }
    return true;
}

pub fn expectSymbolFunc(
    c: *Compile,
    symbol: DeclSymbol,
    ret_type: Type.Ref,
    param_types: []const Type.Ref,
) Error!bool {
    if (symbol.symbol.type == .poison) return true;
    if (!try c.expectSymbolType(symbol, try c.funcType(ret_type, param_types))) return false;

    return true;
}

pub fn linkFunc(
    c: *Compile,
    symbol: DeclSymbol,
    linkeeFunc: *const fn (*Vm, *anyopaque) callconv(.c) void,
    ctx: ?*anyopaque,
    ret_type: Type.Ref,
    param_types: []const Type.Ref,
) Error!void {
    if (symbol.symbol.type == .poison) return;
    if (!try c.expectSymbolFunc(symbol, ret_type, param_types)) return;
    if (c.ast.getNode(symbol.decl_node).kind != .extern_func_decl) {
        try c.emitError(
            .{ .direct_msg = "Function was expected to be extern" },
            c.ast.nodeSpan(symbol.decl_node),
        );
        return;
    }

    const func = try c.constants_arena.allocator().create(Vm.Value.Func);
    func.* = .{ .extern_func = .{
        .c_func = linkeeFunc,
        .ctx = ctx orelse undefined,
    } };

    c.constants.items[symbol.symbol.value.constant] = func;
}

pub fn emitError(c: *Compile, data: Diagnostic.Data, span: Span) Error!void {
    try c.diags.errors.append(c.gpa, .{ .data = data, .span = span });
}

pub fn emitWarning(c: *Compile, data: Diagnostic.Data, span: Span) Error!void {
    try c.diags.warnings.append(c.gpa, .{ .data = data, .span = span });
}

pub fn typesEql(c: *Compile, a: Type.Ref, b: Type.Ref) bool {
    if (a == .poison or b == .poison) return true;
    if (a == b) return true;

    if (a.isIdx() and b.isIdx()) {
        const a_data = c.getType(a);
        const b_data = c.getType(b);

        if (@backingInt(a_data) != @backingInt(b_data)) return false;

        switch (a_data) {
            .func => |a_func| {
                const b_func = b_data.func;
                if (a_func.params.len() != b_func.params.len()) return false;
                if (!c.typesEql(a_func.return_type, b_func.return_type)) return false;

                for (
                    c.extraDataSlice(a_func.params, Type.Ref),
                    c.extraDataSlice(b_func.params, Type.Ref),
                ) |a_param, b_param| {
                    if (!c.typesEql(a_param, b_param)) return false;
                }

                return true;
            },
            else => {},
        }
    }

    return false;
}

pub fn funcType(c: *Compile, ret_type: Type.Ref, params_slice: []const Type.Ref) Allocator.Error!Type.Ref {
    const params_start, const params = try c.reserveExtra(@intCast(params_slice.len));

    for (params_slice, 0..) |param_type, i| _ = c.setExtra(params_start + i, param_type);

    return c.addType(.{ .func = .{
        .return_type = ret_type,
        .params = params,
    } });
}

fn addExtraStruct(c: *Compile, value: anytype) Allocator.Error!Type.ExtraIndex {
    const type_info = @typeInfo(@TypeOf(value)).@"struct";

    const result = c.types_extra.items.len;

    inline for (type_info.field_names) |field_name| {
        _ = try c.addExtra(@field(value, field_name));
    }

    return @fromBackingInt(@intCast(result));
}

/// returns the starting index into the reserved space and the range of that area
fn reserveExtra(c: *Compile, amount: u32) Allocator.Error!struct { u32, Type.Range } {
    const result: u32 = @intCast(c.types_extra.items.len);
    _ = try c.types_extra.addManyAsSlice(c.gpa, amount);
    return .{
        result,
        .{ .start = @fromBackingInt(result), .end = @fromBackingInt(result + amount) },
    };
}

fn setExtra(c: *Compile, idx: usize, value: anytype) Type.ExtraIndex {
    c.types_extra.items[idx] = switch (@TypeOf(value)) {
        Type.ExtraIndex,
        Type.Ref,
        => @backingInt(value),
        TokenIndex,
        => value,
        else => @compileError("not acceptable type for extra"),
    };
    return @fromBackingInt(@intCast(c.types_extra.items.len - 1));
}

fn addExtra(c: *Compile, value: anytype) Allocator.Error!Type.ExtraIndex {
    _ = try c.types_extra.addOne(c.gpa);
    return c.setExtra(c.types_extra.items.len - 1, value);
}

fn extraDataSlice(c: *const Compile, range: Type.Range, T: type) []T {
    return @ptrCast(c.types_extra.items[@backingInt(range.start)..@backingInt(range.end)]);
}

fn addNamespace(c: *Compile, namespace: Namespace) Allocator.Error!Namespace.Index {
    const result = c.namespaces.items.len;
    try c.namespaces.append(c.gpa, namespace);
    return @fromBackingInt(@intCast(result));
}

fn getNamespace(c: *Compile, idx: Namespace.Index) *Namespace {
    return &c.namespaces.items[@backingInt(idx)];
}

const ReturnInfo = union(enum) {
    return_not_expected: void,
    info: struct {
        return_type: Type.Ref,
        return_type_node: Node.Index,
    },
};

/// represents some result of a block, such as a do {...} or a for {...} etc.
const BlockResult = struct {
    kind: enum {
        @"for",
        do,
    },
    result_type: Type.Ref,
    out_address: u32,
};

fn getType(c: *const Compile, t: Type.Ref) Type {
    assert(t.isIdx());
    return c.types.get(@backingInt(t) - Type.Ref.static_len);
}

fn addType(c: *Compile, t: Type) error{OutOfMemory}!Type.Ref {
    const result = c.types.len;
    try c.types.append(c.gpa, t);
    return .fromIdx(result);
}

/// returns the Least Upper Bound type between two types, asserting compatability
fn commonType(c: *Compile, a: Type.Ref, b: Type.Ref) Type.Ref {
    // TODO: non-atomic LUB types
    if (a == .poison or b == .poison) return .poison;
    if (a == .noreturn) return b;
    if (b == .noreturn) return a;

    if (c.typesEql(a, b)) return a;

    if (a == .real and b == .int or
        b == .real and a == .int)
    {
        return .real;
    }

    // The types are not compatible
    unreachable;
}

/// checks if two types can coerce into the same type
fn typesCompat(c: *Compile, a: Type.Ref, b: Type.Ref) bool {
    // TODO: non-atomic type compatability
    if (a == .poison or b == .poison) return true;
    if (a == .noreturn or b == .noreturn) return true;
    if (c.typesEql(a, b)) return true;

    if (a == .real and b == .int or
        b == .real and a == .int)
    {
        return true;
    }

    return false;
}

fn addScope(c: *Compile, comptime T: type, scope: T) Allocator.Error!*Scope {
    const scope_ptr = try c.scope_arena.allocator().create(T);
    scope_ptr.* = scope;
    return &scope_ptr.base;
}

fn emitOpWithWidth(c: *Compile, width: Opcode, op: Opcode.Instr) Error!void {
    c.last_emitted = .{
        .instr = op,
    };
    try c.bytecode.append(c.gpa, @backingInt(width));
    try c.emitOp(op);
}

fn emitOp(c: *Compile, op: Opcode.Instr) Error!void {
    c.last_emitted = .{
        .instr = op,
    };
    try c.bytecode.append(c.gpa, @backingInt(op));
}

const Jump = struct {
    patch_idx: u32,
    instr_idx: u32,
};

fn emitJumpTo(c: *Compile, op: Opcode.Instr, loc: usize) Error!void {
    const current: i64 = @intCast(c.bytecode.items.len);
    const to_idx: i64 = @intCast(loc);
    const relative: i16 = @intCast(to_idx - current);

    try c.emitOpWithWidth(.width16, op);
    try c.emitVal(relative);
}

fn emitPatchedJump(c: *Compile, op: Opcode.Instr) Error!Jump {
    const current_idx = c.bytecode.items.len;

    try c.emitOpWithWidth(.width16, op);

    const patch_idx = c.bytecode.items.len;
    _ = try c.bytecode.addManyAsArray(c.gpa, 2);

    return .{
        .patch_idx = @intCast(patch_idx),
        .instr_idx = @intCast(current_idx),
    };
}

fn patchJump(c: *Compile, jump: Jump) void {
    const current: i64 = @intCast(c.bytecode.items.len);
    const jump_instr: i64 = @intCast(jump.instr_idx);
    const relative: i16 = @intCast(current - jump_instr);

    @memcpy(c.bytecode.items[jump.patch_idx .. jump.patch_idx + 2], std.mem.asBytes(&relative));
}

fn allocReg(c: *Compile) i8 {
    const result = c.allocated_regs;
    c.allocated_regs += 1;
    if (c.allocated_regs > c.stack_size) c.stack_size = c.allocated_regs;
    return result;
}

fn emitVal(c: *Compile, value: anytype) Error!void {
    // std.debug.print("Emit val: {any}\n", .{value});
    try c.bytecode.appendSlice(c.gpa, std.mem.asBytes(&value));
}

fn intFromToken(c: *Compile, tok_i: TokenIndex) Error!i64 {
    const token_str = c.ast.tokenString(tok_i);

    // if the lexer correctly tokenises, then the string should be a valid integer (unless overflow)
    return std.fmt.parseInt(i64, token_str, 10) catch unreachable;
}

fn emitIntInstr(c: *Compile, instr: Opcode.Instr, int: i64) Error!void {
    if (std.math.cast(i8, int)) |i8_val| {
        try c.emitOp(instr);
        try c.emitVal(i8_val);
    } else if (std.math.cast(i16, int)) |i16_val| {
        try c.emitOpWithWidth(.width16, instr);
        try c.emitVal(i16_val);
    } else if (std.math.cast(i32, int)) |i32_val| {
        try c.emitOpWithWidth(.width32, instr);
        try c.emitVal(i32_val);
    } else {
        try c.emitOpWithWidth(.width64, instr);
        try c.emitVal(int);
    }
}

/// creates the Vm.Value.Func and pushes it to the constants array
fn createBytecode(c: *Compile, offset: usize, stack_size: usize) Error!u32 {
    const bytecode = try c.constants_arena.create(Vm.Value.Func);

    bytecode.* = .{ .bytecode_offset = offset, .reg_file_size = stack_size };

    const result = c.constants.items.len;
    try c.constants.append(c.gpa, bytecode);

    return @intCast(result);
}

pub fn genBytecode(c: *Compile) Error!void {
    const root_node = c.ast.getNode(.root);

    const root_scope = try c.scope_arena.allocator().create(Scope.Root);
    root_scope.* = .{};

    const namespace = try c.genContainerDecls(&root_scope.base, root_node.data.extra_range);
    // the root namespace should be the first one added
    assert(namespace == .top);
}

/// The `scope` parameter must outlive the caller; ie it must be heap allocated.
pub fn genContainerDecls(c: *Compile, scope: *Scope, decls: Ast.ExtraRange) Error!Namespace.Index {
    const namespace = try c.addNamespace(.{
        .decls = .empty,
    });

    const decls_map = &c.getNamespace(namespace).decls;
    try decls_map.ensureTotalCapacity(c.gpa, decls.len());

    const container_scope = try c.scope_arena.allocator().create(Scope.Container);
    container_scope.* = .{
        .parent = scope,
        .namespace = namespace,
    };

    // lock pointers as we have allocated enough space for all decls
    decls_map.lockPointers();
    defer decls_map.unlockPointers();

    // do the first forward pass before generating the declarations
    for (c.ast.extraDataSlice(decls, Node.Index)) |decl_node| {
        const decl = c.ast.getNode(decl_node);
        assert(decl.kind == .var_decl or decl.kind == .func_decl or decl.kind == .extern_func_decl);

        const ident = switch (decl.kind) {
            .var_decl, .func_decl => c.ast.tokenString(decl.main_token + 1),
            .extern_func_decl => c.ast.tokenString(decl.main_token + 2),
            else => unreachable,
        };
        const slot = decls_map.getOrPutAssumeCapacity(ident);
        if (slot.found_existing) {
            try c.emitError(.{ .name_defined_multiple_times = .{
                .name_tok = decl.main_token + 1,
                .prev_def = slot.value_ptr.non_analysed.decl_node.toOptional(),
            } }, c.ast.tokenSpan(decl.main_token + 1));

            continue;
        }

        slot.value_ptr.* = .{ .non_analysed = .{
            .parent_scope = &container_scope.base,
            .decl_node = decl_node,
        } };
    }

    return namespace;
}

fn genDecl(c: *Compile, scope: *Scope, decl: Node.Index) Error!DeclSymbol {
    const node = c.ast.getNode(decl);
    switch (node.kind) {
        .extern_func_decl, .func_decl => return c.genFuncDecl(scope, decl),
        .var_decl => return c.genContainerVarDecl(scope, decl),
        else => unreachable,
    }
}

fn genFuncDecl(c: *Compile, scope: *Scope, node: Node.Index) Error!DeclSymbol {
    assert(scope.kind == .container);

    const constant: u32 = @intCast(c.constants.items.len);
    try c.constants.append(c.gpa, null);

    const decl = c.ast.getNode(node);
    const proto = c.ast.getNode(if (decl.kind == .extern_func_decl) decl.data.node else decl.data.node_and_node.@"0");

    const container = scope.cast(Scope.Container);
    const slot = c.getNamespace(container.namespace)
        .decls
        .getOrPutAssumeCapacity(c.ast.tokenString(proto.main_token + 1));

    const return_type = try c.genTypeExpr(scope, proto.data.node_and_extra.node);

    const params_range = c.ast.extraData(proto.data.node_and_extra.extra, Ast.ExtraRange);
    const params_num = params_range.len();
    const params_start, const params = try c.reserveExtra(params_num);

    for (c.ast.extraDataSlice(params_range, Node.Index), 0..) |param_type_node, i| {
        const param_type = try c.genTypeExpr(scope, param_type_node);
        _ = c.setExtra(params_start + i, param_type);
    }

    const decl_symbol: DeclSymbol = .{
        .symbol = .{
            .is_mutable = false,
            .value = .{ .constant = constant },
            .type = try c.addType(.{
                .func = .{
                    .return_type = return_type,
                    .params = params,
                },
            }),
        },
        .decl_node = node,
    };

    slot.value_ptr.* = .{ .analysed = decl_symbol };

    try c.queued_functions.append(c.gpa, .{
        .symbol = &slot.value_ptr.analysed,
        .scope = scope,
    });

    return decl_symbol;
}

fn genExternFuncDecl(c: *Compile, scope: *Scope, symbol: DeclSymbol) Error!void {
    assert(scope.kind == .container);
    const decl = c.ast.getNode(symbol.decl_node);
    assert(decl.kind == .extern_func_decl);

    const container = scope.cast(Scope.Container);

    const slot = c.getNamespace(container.namespace)
        .decls
        .getOrPutAssumeCapacity(c.ast.tokenString(decl.main_token + 2));

    if (slot.value_ptr.* != .analysed) _ = try c.genFuncProto(scope, decl.data.node);
    assert(slot.value_ptr.* == .analysed);

    slot.value_ptr.analysed.decl_node = symbol.decl_node;

    const func = try c.constants_arena.allocator().create(Vm.Value.Func);
    func.* = .{ .extern_func = undefined };
    c.constants.items[slot.value_ptr.analysed.symbol.value.constant] = @ptrCast(func);
    return;
}

fn genFuncBody(c: *Compile, scope: *Scope, symbol: DeclSymbol) Error!void {
    // TODO: lazy function bytecode generation and analysis. its causing namespace bugs.
    assert(scope.kind == .container);

    const stack_size_before = c.stack_size;
    defer c.stack_size = stack_size_before;

    const decl = c.ast.getNode(symbol.decl_node);
    assert(decl.kind == .func_decl);

    const ident = c.ast.tokenString(decl.main_token + 1);
    const func_proto = c.ast.getNode(decl.data.node_and_node.@"0");

    const func_type = c.getType(symbol.symbol.type);
    assert(func_type == .func);

    const params_num = func_type.func.params.len();
    var new_scope = scope;

    var tok_i = func_proto.main_token + 3;
    for (c.extraDataSlice(func_type.func.params, Type.Ref), 0..) |param_type, i| {
        const param_reg: i8 = -(@sizeOf(Vm.StackFrameHeader) / @sizeOf(usize) + @as(i8, @intCast(params_num - i)));

        const local_scope = try c.scope_arena.allocator().create(Scope.LocalVar);

        local_scope.* = .{
            .decl_node = symbol.decl_node.toOptional(),
            .ident = c.ast.tokenString(tok_i),
            .parent = new_scope,
            .symbol = .{
                .is_mutable = false,
                .type = param_type,
                .value = .{ .reg = param_reg },
            },
        };

        new_scope = &local_scope.base;

        while (true) {
            switch (c.ast.tokenTag(tok_i)) {
                .eof, .r_paren, .comma => break,
                else => {},
            }
            tok_i += 1;
        }
        tok_i += 1;
    }

    const constant = symbol.symbol.value.constant;
    const bytecode_offset: u32 = @intCast(c.bytecode.items.len);

    const return_info: ReturnInfo = .{ .info = .{
        .return_type = func_type.func.return_type,
        .return_type_node = func_proto.data.node_and_extra.node,
    } };

    const body_type = try c.genBlock(new_scope, decl.data.node_and_node.@"1", &return_info);
    if (!c.typesEql(body_type, .noreturn)) {
        if (c.typesEql(func_type.func.return_type, .void)) {
            try c.emitOp(.func_return);
        } else {
            try c.emitError(
                .{ .non_void_implicit_return = .{
                    .return_type = func_type.func.return_type,
                    .return_type_node = func_proto.data.node_and_extra.node,
                } },
                c.ast.nodeSpan(symbol.decl_node),
            );
        }
    }

    if (c.last_emitted.instr != .func_return) try c.emitOp(.func_return);

    if (c.should_print_bytecode) {
        std.debug.print("func \"{s}\" ({d} regs):\n", .{ ident, c.stack_size - stack_size_before });
        debug.debugBytecode(
            c.bytecode.items,
            bytecode_offset,
        ) catch {};

        std.debug.print("\n", .{});
    }

    const bytecode_ptr = try c.constants_arena.allocator().create(Vm.Value.Func);
    bytecode_ptr.* = .{ .bytecode = .{
        .offset = bytecode_offset,
        .reg_file_size = c.stack_size - stack_size_before,
    } };

    c.constants.items[constant] = bytecode_ptr;
}

fn genContainerVarDecl(c: *Compile, scope: *Scope, node: Node.Index) Error!DeclSymbol {
    assert(scope.kind == .container);

    const decl = c.ast.getNode(node);

    if (c.ast.tokenTag(decl.main_token) != .keyword_let) @panic("Container level mutable variables not implemented");

    const container = scope.cast(Scope.Container);
    const slot = c.getNamespace(container.namespace)
        .decls
        .getOrPutAssumeCapacity(c.ast.tokenString(decl.main_token + 1));

    if (slot.value_ptr.* == .analysed) return slot.value_ptr.analysed;

    slot.value_ptr.* = .{ .analysing = node };

    const initial_type, const value = try c.genCompExpr(scope, decl.data.node_and_opt.@"0");
    var var_type = initial_type;

    if (decl.data.node_and_opt.@"1".toOptional()) |type_expr| {
        const specified_type = try c.genTypeExpr(scope, type_expr);

        var_type = specified_type;

        if (!c.typesEql(specified_type, initial_type)) {
            try c.emitError(
                .{ .expected_type_because = .{
                    .expected = specified_type,
                    .because = type_expr,
                    .found = initial_type,
                } },
                c.ast.nodeSpan(decl.data.node_and_opt.@"0"),
            );
        }
    }

    const decl_symbol: DeclSymbol = .{
        .symbol = .{
            .is_mutable = false,
            .value = value,
            .type = var_type,
        },
        .decl_node = node,
    };

    slot.value_ptr.* = .{ .analysed = decl_symbol };
    return decl_symbol;
}

fn genLocalVarDecl(c: *Compile, scope: *Scope, decl: Node.Index, return_info: *const ReturnInfo) Error!*Scope {
    const node = c.ast.getNode(decl);

    const var_reg = c.allocReg();

    const initial_type = try c.genExpr(scope, return_info, node.data.node_and_opt.@"0");
    var var_type = initial_type;

    if (node.data.node_and_opt.@"1".toOptional()) |type_expr| {
        const specified_type = try c.genTypeExpr(scope, type_expr);

        var_type = specified_type;

        if (!c.typesEql(specified_type, initial_type)) {
            try c.emitError(
                .{ .expected_type_because = .{
                    .expected = specified_type,
                    .because = type_expr,
                    .found = initial_type,
                } },
                c.ast.nodeSpan(node.data.node_and_opt.@"0"),
            );
        }
    }

    try c.emitOp(.store_to_reg);
    try c.emitVal(var_reg);

    return c.addScope(Scope.LocalVar, .{
        .parent = scope,
        .decl_node = decl.toOptional(),
        .ident = c.ast.tokenString(node.main_token + 1),
        .symbol = .{
            .is_mutable = c.ast.tokenTag(node.main_token) == .keyword_var,
            .type = var_type,
            .value = .{ .reg = var_reg },
        },
    });
}

fn genBlock(c: *Compile, base: *Scope, block: Node.Index, return_info: *const ReturnInfo) Error!Type.Ref {
    const node = c.ast.getNode(block);

    var scope = base;

    const start_regs = c.allocated_regs;
    defer c.allocated_regs = start_regs;

    const stmts = c.ast.extraDataSlice(node.data.extra_range, Node.Index);

    for (stmts, 0..) |stmt, i| {
        const stmt_node = c.ast.getNode(stmt);
        switch (stmt_node.kind) {
            .var_decl => scope = try c.genLocalVarDecl(scope, stmt, return_info),
            else => {
                const expr_type = try c.genExpr(scope, return_info, stmt);
                if (c.typesEql(expr_type, .noreturn)) {
                    if (i < stmts.len - 1) {
                        try c.emitWarning(
                            .{ .direct_msg = "Unreachable code" },
                            c.ast.nodeSpan(stmts[i + 1]),
                        );
                    }
                    return .noreturn;
                }

                if (!c.typesEql(expr_type, .void)) {
                    try c.emitWarning(.{ .unused_expr_result = .{
                        .unused_expr_type = expr_type,
                    } }, c.ast.nodeSpan(stmt));
                }
            },
        }
    }

    return .void;
}

fn genTypeExpr(c: *Compile, scope: *Scope, expr: Node.Index) Error!Type.Ref {
    const val_type, const val = try c.genCompExpr(scope, expr);

    if (!c.typesEql(val_type, .type)) {
        try c.emitError(
            .{ .expected_type = .{
                .expected = .type,
                .found = val_type,
            } },
            c.ast.nodeSpan(expr),
        );
        return .poison;
    }

    return val.type;
}

/// Generates a value as a compile time known value and errors if it cannot be
/// known easily.
/// This function also applies to types as values.
fn genCompExpr(c: *Compile, scope: *Scope, expr: Node.Index) Error!struct { Type.Ref, Symbol.Value } {
    const expr_type, const maybe_val = try c.genMaybeCompExpr(scope, &.return_not_expected, expr);
    if (maybe_val) |val| {
        return .{ expr_type, val };
    }

    if (expr_type == .poison) return .{ .poison, undefined };

    try c.emitError(
        .{ .direct_msg = "This expression cannot be evaluated at compile time" },
        c.ast.nodeSpan(expr),
    );
    return .{ .poison, undefined };
}

fn emitCompVal(c: *Compile, val: Symbol.Value, node: Node.Index) Error!void {
    switch (val) {
        // A register cannot be a compile-time value
        .reg => unreachable,
        .constant => |constant| {
            try c.emitOpWithWidth(.width32, .load_constant);
            try c.emitVal(constant);
        },
        .int => try c.emitIntInstr(.load_int_imm, val.int),
        .bool => if (val.bool) {
            try c.emitOp(.load_true);
        } else {
            try c.emitOp(.load_false);
        },
        .type => {
            try c.emitError(.{
                .direct_msg = "Usage of type as runtime value",
            }, c.ast.nodeSpan(node));
        },
    }
}

fn genExpr(
    c: *Compile,
    scope: *Scope,
    return_info: *const ReturnInfo,
    expr: Node.Index,
) Error!Type.Ref {
    const type_ref, const maybe_val = try c.genMaybeCompExpr(scope, return_info, expr);
    if (maybe_val) |val| try c.emitCompVal(val, expr);
    return type_ref;
}

/// Returns the type of the expression and a CompVal value if possible.
/// If it does not return a CompVal, it will put the result into the `acc` register.
fn genMaybeCompExpr(
    c: *Compile,
    scope: *Scope,
    return_info: *const ReturnInfo,
    expr: Node.Index,
) Error!struct { Type.Ref, ?Symbol.Value } {
    const node = c.ast.getNode(expr);
    return switch (node.kind) {
        .struct_init,
        .array_init,
        => @panic("init stuff not implemented yet"),
        .tuple_type,
        .struct_type,
        .union_type,
        => @panic("cool types not implemented yet"),
        .namespace => .{ .type, .{ .type = try c.addType(.{ .@"struct" = .{
            .namespace = try c.genContainerDecls(scope, node.data.extra_range),
        } }) } },
        .assign_op => {
            try c.genAssignment(scope, return_info, expr);
            return .{ .void, null };
        },
        .infix_op => try c.genBinOp(scope, node, return_info),
        .prefix_op => try c.genUnOp(scope, return_info, expr),
        .member_access => try c.genMemberAccess(scope, return_info, expr),
        .forever => .{ try c.genFor(scope, return_info, .none, node.data.node, .none), null },
        .for_cond => .{ try c.genFor(
            scope,
            return_info,
            node.data.node_and_node.@"0".toOptional(),
            node.data.node_and_node.@"1",
            .none,
        ), null },
        .@"for" => {
            const for_data = c.ast.extraData(node.data.node_and_extra.extra, Node.For);
            return .{ try c.genFor(
                scope,
                return_info,
                node.data.node_and_extra.node.toOptional(),
                for_data.body,
                for_data.post.toOptional(),
            ), null };
        },
        .for_cond_else,
        => @panic("For with else not implemented yet"),
        .int_literal => .{ .int, .{ .int = @intCast(try c.intFromToken(node.main_token)) } },
        .identifier => try c.genVariable(scope, expr),
        .block => .{ try c.genBlock(scope, expr, return_info), null },
        .string_literal => try c.genStringLiteral(expr),
        .func_call => .{ try c.genFuncCall(scope, return_info, expr), null },
        .@"return" => .{ try c.genReturn(scope, expr, return_info), null },
        .@"if" => try c.genIfSimple(scope, return_info, expr),
        .if_else => .{ try c.genIfElse(scope, return_info, expr), null },
        .var_decl,
        .func_decl,
        .extern_func_decl,
        .func_proto,
        .root,
        => unreachable,
    };
}

const OpKind = enum {
    unknown,
    comparison,
    arithmetic,
};

const op_kind_map = std.enums.directEnumArrayDefault(
    Token.Tag,
    struct { OpKind, Opcode.Instr },
    .{ .unknown, .func_return },
    0,
    .{
        .plus = .{ .arithmetic, .int_add },
        .minus = .{ .arithmetic, .int_sub },
        .asterisk = .{ .arithmetic, .int_mul },
        .slash = .{ .arithmetic, .int_div },
        .equal_equal = .{ .comparison, .int_equal },
        .l_arrow = .{ .comparison, .int_less },
        .l_arrow_equal = .{ .comparison, .int_less_or_equal },
        .r_arrow = .{ .comparison, .int_greater },
        .r_arrow_equal = .{ .comparison, .int_greater_or_equal },
    },
);

fn genBinOp(
    c: *Compile,
    scope: *Scope,
    node: Node,
    return_info: *const ReturnInfo,
) Error!struct { Type.Ref, ?Symbol.Value } {
    const start_regs = c.allocated_regs;
    defer c.allocated_regs = start_regs;
    const token = c.ast.tokenTag(node.main_token);

    const op_kind, const op = op_kind_map[@backingInt(token)];
    assert(op_kind != .unknown);

    const lhs_node, const rhs_node = node.data.node_and_node;

    const rhs_type, const maybe_rhs_val = try c.genMaybeCompExpr(scope, return_info, rhs_node);
    const can_use_imm_op = maybe_rhs_val != null and op_kind == .arithmetic;

    const rhs_reg = if (!can_use_imm_op) blk: {
        if (maybe_rhs_val) |rhs_val| try c.emitCompVal(rhs_val, rhs_node);
        try c.emitOp(.store_to_reg);
        const rhs_reg = c.allocReg();
        try c.emitVal(rhs_reg);
        break :blk rhs_reg;
    } else undefined;

    const lhs_type, const maybe_lhs_val = try c.genMaybeCompExpr(scope, return_info, lhs_node);

    if (!c.typesCompat(lhs_type, .int) or !c.typesCompat(rhs_type, .int)) {
        try c.emitError(
            .{ .incompatible_op_types = .{
                .lhs = node.data.node_and_node.@"0",
                .lhs_type = lhs_type,
                .rhs = node.data.node_and_node.@"1",
                .rhs_type = rhs_type,
            } },
            c.ast.tokenSpan(node.main_token),
        );

        return .{ .poison, null };
    }

    const result_type = switch (op_kind) {
        .arithmetic => c.commonType(lhs_type, rhs_type),
        .comparison => .bool,
        .unknown => unreachable,
    };

    if (maybe_rhs_val != null and maybe_lhs_val != null) {
        const rhs_val = maybe_rhs_val.?;
        const lhs_val = maybe_lhs_val.?;
        return .{
            result_type,
            switch (token) {
                // zig fmt: off
                .plus     => .{ .int = lhs_val.int + rhs_val.int },
                .minus    => .{ .int = lhs_val.int - rhs_val.int },
                .asterisk => .{ .int = lhs_val.int * rhs_val.int },
                .slash    => .{ .int = @divTrunc(lhs_val.int, rhs_val.int) } ,

                .l_arrow  => .{ .bool = lhs_val.int < rhs_val.int },
                .r_arrow  => .{ .bool = lhs_val.int > rhs_val.int },
                .l_arrow_equal => .{ .bool = lhs_val.int <= rhs_val.int },
                .r_arrow_equal => .{ .bool = lhs_val.int >= rhs_val.int },
                .equal_equal   => .{ .bool = lhs_val.int == rhs_val.int },
                // zig fmt: on
                else => std.debug.panic("Operation {s} not implemented yet", .{c.ast.tokenString(node.main_token)}),
            },
        };
    }

    if (can_use_imm_op) {
        // if the rhs is 0 and the operator is plus or minus, we can just return the lhs
        const is_idempotent = maybe_rhs_val.?.int == 0 and (op == .int_add or op == .int_sub);
        if (is_idempotent) {
            return .{ result_type, null };
        }

        // if rhs is comptime-known we can use the imm version instead
        // subtracting 4 to non-imm int op results in imm [`@import("Vm.zig").Opcode`]
        const imm_op: Opcode.Instr = @fromBackingInt(@backingInt(op) - 4);
        try c.emitIntInstr(imm_op, maybe_rhs_val.?.int);
        return .{ result_type, null };
    }

    if (maybe_lhs_val) |lhs_val| try c.emitCompVal(lhs_val, lhs_node);
    try c.emitOp(op);
    try c.emitVal(rhs_reg);

    return .{ result_type, null };
}

fn genUnOp(
    c: *Compile,
    scope: *Scope,
    return_info: *const ReturnInfo,
    node: Node.Index,
) Error!struct { Type.Ref, ?Symbol.Value } {
    const un_op = c.ast.getNode(node);

    const operand_type = try c.genExpr(scope, return_info, un_op.data.node);

    switch (c.ast.tokenTag(un_op.main_token)) {
        .minus => {
            if (!c.typesEql(operand_type, .int)) {
                try c.emitError(
                    .{ .expected_type = .{ .expected = .int, .found = operand_type } },
                    c.ast.nodeSpan(un_op.data.node),
                );
            }
            try c.emitOp(.int_negate);
            return .{ .int, null };
        },
        .bang => {
            if (!c.typesEql(operand_type, .bool)) {
                try c.emitError(
                    .{ .expected_type = .{ .expected = .bool, .found = operand_type } },
                    c.ast.nodeSpan(un_op.data.node),
                );
            }
            try c.emitOp(.bool_not);
            return .{ .bool, null };
        },
        else => unreachable,
    }
}

fn genMemberAccess(
    c: *Compile,
    scope: *Scope,
    return_info: *const ReturnInfo,
    node: Node.Index,
) Error!struct { Type.Ref, ?Symbol.Value } {
    const member_access = c.ast.getNode(node);
    const lhs_type, const maybe_lhs_val = try c.genMaybeCompExpr(scope, return_info, member_access.data.node);

    if (!c.typesEql(lhs_type, .type)) {
        try c.emitError(.{ .expected_type = .{
            .expected = .type,
            .found = lhs_type,
        } }, c.ast.nodeSpan(member_access.data.node));
        return .{ .poison, null };
    }

    const lhs_val = maybe_lhs_val.?; // A type should resolve to a CompVal
    assert(lhs_val == .type);

    const type_data = c.getType(lhs_val.type);
    if (type_data != .@"struct") {
        // TODO: remove placeholder and use an actual diagnostic
        try c.emitError(.{ .direct_msg = "Type <placeholder> is not a namespace" }, c.ast.nodeSpan(node));
        return .{ .poison, null };
    }

    const namespace = c.getNamespace(type_data.@"struct".namespace);
    const member = namespace.decls.get(c.ast.tokenString(member_access.main_token + 1)) orelse {
        // TODO: use an actual diagnostic variant
        try c.emitError(.{ .direct_msg = "Type <placeholder> has no member named <member name>" }, c.ast.nodeSpan(node));
        return .{ .poison, null };
    };
    const member_symbol = try member.toDeclSymbol(c) orelse return .{ .poison, null };
    assert(member_symbol.symbol.value.isCompVal());

    return .{ member_symbol.symbol.type, member_symbol.symbol.value };
}

fn genVariable(c: *Compile, scope: *Scope, node: Node.Index) Error!struct { Type.Ref, ?Symbol.Value } {
    const variable = c.ast.getNode(node);

    const token = c.ast.tokens.get(variable.main_token);
    const name = c.ast.source[token.loc.start..token.loc.end];

    const symbol = try scope.getSymbol(c, name) orelse {
        try c.emitError(
            .{ .undeclared_ident = variable.main_token },
            c.ast.tokenSpan(variable.main_token),
        );
        return .{ .poison, null };
    };

    switch (symbol.value) {
        .reg => |reg| {
            try c.emitOp(.load_from_reg);
            try c.emitVal(reg);
        },
        else => |value| return .{ symbol.type, value },
    }
    return .{ symbol.type, null };
}

fn genStringLiteral(c: *Compile, node: Node.Index) Error!struct { Type.Ref, ?Symbol.Value } {
    const string = c.ast.getNode(node);

    const token_string = c.ast.tokenString(string.main_token);
    assert(token_string.len >= 2);
    assert(token_string[0] == '"');
    assert(token_string[token_string.len - 1] == '"');

    const string_splice = token_string[1 .. token_string.len - 1];

    const string_ptr = try c.constants_arena.allocator().alignedAlloc(
        u8,
        .fromByteUnits(@alignOf(Vm.Value.StringHeader)),
        @sizeOf(Vm.Value.StringHeader) + string_splice.len,
    );
    const string_header: *Vm.Value.StringHeader = @ptrCast(string_ptr);

    string_header.len = string_splice.len;
    @memcpy(string_ptr[@sizeOf(Vm.Value.StringHeader)..], string_splice);

    const string_constant: u32 = @intCast(c.constants.items.len);
    try c.constants.append(c.gpa, string_ptr.ptr);

    return .{ .str, .{ .constant = string_constant } };
}

/// returns:
///   - the type of the lvalue
///   - the register location
fn genLvalExpr(c: *Compile, scope: *Scope, node: Node.Index) Error!struct { Type.Ref, i8 } {
    const lvalue = c.ast.getNode(node);
    switch (lvalue.kind) {
        .func_decl,
        .extern_func_decl,
        .func_proto,
        .root,
        .var_decl,
        => unreachable,

        .@"if",
        .if_else,
        .forever,
        .for_cond,
        .for_cond_else,
        .@"for",
        .@"return",
        .assign_op,
        .block,
        .func_call,
        .int_literal,
        .infix_op,
        .prefix_op,
        .string_literal,
        .struct_type,
        .union_type,
        .tuple_type,
        .namespace,
        .struct_init,
        .array_init,
        => {
            try c.emitError(
                .{ .direct_msg = "Invalid left-hand side of assignment" },
                c.ast.nodeSpan(node),
            );
            return .{ .poison, 0 };
        },
        .member_access => {
            try c.emitError(
                .{ .direct_msg = "Member access lvalue not implemented yet" },
                c.ast.nodeSpan(node),
            );
            return .{ .poison, 0 };
        },

        .identifier => {
            const ident = c.ast.tokenString(lvalue.main_token);
            const symbol, const decl_node = try scope.getSymbolAndDeclNode(c, ident) orelse {
                try c.emitError(
                    .{ .direct_msg = "Use of undeclared identifier" },
                    c.ast.nodeSpan(node),
                );
                return .{ .poison, 0 };
            };

            if (!symbol.is_mutable) {
                try c.emitError(.{ .assign_to_constant = .{
                    .variable_token = lvalue.main_token,
                    .decl_node = decl_node,
                } }, c.ast.nodeSpan(node));
                return .{ .poison, 0 };
            }

            if (symbol.value != .reg) {
                try c.emitError(
                    .{ .direct_msg = "Cannot assign to non-runtime value" },
                    c.ast.nodeSpan(node),
                );
                return .{ .poison, 0 };
            }

            return .{ symbol.type, symbol.value.reg };
        },
    }
}

fn genFuncCall(c: *Compile, scope: *Scope, return_info: *const ReturnInfo, node: Node.Index) Error!Type.Ref {
    const start_regs = c.allocated_regs;
    defer c.allocated_regs = start_regs;

    const func_call = c.ast.getNode(node);

    const func_type = try c.genExpr(scope, return_info, func_call.data.node_and_extra.node);

    if (func_type == .poison) return .poison;

    if (!func_type.isIdx() or c.types.get(func_type.toIdx()) != .func) {
        try c.emitError(
            .{ .expected_fn_type = .{
                .found = func_type,
            } },
            c.ast.nodeSpan(func_call.data.node_and_extra.node),
        );
        return .poison;
    }

    const func_reg = c.allocReg();
    try c.emitOp(.store_to_reg);
    try c.emitVal(func_reg);

    const func_data = c.types.get(func_type.toIdx());

    const args = c.ast.extraData(func_call.data.node_and_extra.extra, Ast.ExtraRange);
    const params = func_data.func.params;

    if (params.len() != args.len()) {
        try c.emitError(
            .{ .expected_n_args = .{
                .expected = func_data.func.params.len(),
                .found = args.len(),
            } },
            c.ast.nodeSpan(func_call.data.node_and_extra.node),
        );
        return .poison;
    }

    for (
        c.ast.extraDataSlice(args, Node.Index),
        c.extraDataSlice(params, Type.Ref),
    ) |arg, param_type| {
        const arg_type = try c.genExpr(scope, return_info, arg);

        if (!c.typesEql(arg_type, param_type)) {
            try c.emitError(
                .{ .expected_type = .{
                    .expected = param_type,
                    .found = arg_type,
                } },
                c.ast.nodeSpan(arg),
            );
        }

        try c.emitOp(.store_to_reg);
        try c.emitVal(@as(i8, c.allocReg()));
    }

    try c.emitOp(.load_from_reg);
    try c.emitVal(func_reg);
    try c.emitOp(.call);
    try c.emitVal(@as(u8, @intCast(c.allocated_regs)) + 2);

    return func_data.func.return_type;
}

fn genAssignment(c: *Compile, scope: *Scope, return_info: *const ReturnInfo, node: Node.Index) Error!void {
    const assignment = c.ast.getNode(node);
    const lvalue, const rvalue = assignment.data.node_and_node;

    const rvalue_type = try c.genExpr(scope, return_info, rvalue);
    const lvalue_type, const lvalue_reg = try c.genLvalExpr(scope, lvalue);

    if (!c.typesEql(lvalue_type, rvalue_type)) {
        try c.emitError(
            .{ .expected_type = .{ .expected = lvalue_type, .found = rvalue_type } },
            c.ast.nodeSpan(rvalue),
        );
        return;
    }

    switch (c.ast.tokenTag(assignment.main_token)) {
        .equal => {
            try c.emitOp(.store_to_reg);
            try c.emitVal(lvalue_reg);
        },
        .plus_equal,
        .minus_equal,
        .asterisk_equal,
        .slash_equal,
        => @panic("+=, -=, *= and /= not implemented yet"),

        else => unreachable,
    }
}

fn genReturn(c: *Compile, scope: *Scope, node: Node.Index, return_info: *const ReturnInfo) Error!Type.Ref {
    const node_data = c.ast.getNode(node);

    if (return_info.* == .return_not_expected) {
        try c.emitError(
            .{ .direct_msg = "Return expression not within a function" },
            c.ast.nodeSpan(node),
        );
        return .poison;
    }

    if (node_data.data.opt.toOptional()) |expr| {
        const return_type = try c.genExpr(scope, return_info, expr);

        if (!c.typesCompat(return_type, return_info.info.return_type)) {
            try c.emitError(
                .{ .incompatible_return_types = .{
                    .expected = return_info.info.return_type,
                    .return_type_node = return_info.info.return_type_node,
                    .found = return_type,
                } },
                c.ast.nodeSpan(expr),
            );
        }
    } else {
        if (!c.typesEql(return_info.info.return_type, .void)) {
            try c.emitError(
                .{ .incompatible_return_types = .{
                    .expected = return_info.info.return_type,
                    .return_type_node = return_info.info.return_type_node,
                    .found = .void,
                } },
                c.ast.nodeSpan(node),
            );
        }
    }

    try c.emitOp(.func_return);

    return .noreturn;
}

fn genIfSimple(
    c: *Compile,
    scope: *Scope,
    return_info: *const ReturnInfo,
    node: Node.Index,
) Error!struct { Type.Ref, ?Symbol.Value } {
    const if_expr = c.ast.getNode(node);
    const cond_type, const maybe_cond_val = try c.genMaybeCompExpr(scope, return_info, if_expr.data.node_and_node.@"0");

    if (!c.typesEql(cond_type, .bool)) {
        try c.emitError(
            .{ .expected_type = .{
                .expected = .bool,
                .found = cond_type,
            } },
            c.ast.nodeSpan(if_expr.data.node_and_node.@"0"),
        );
        return .{ .poison, null };
    }

    if (maybe_cond_val) |cond_val| {
        if (!cond_val.bool) return .{ .void, null };
        _, const val = try c.genMaybeCompExpr(scope, return_info, if_expr.data.node_and_node.@"1");
        return .{ .void, val };
    }

    const jump = try c.emitPatchedJump(.jump_if_false);

    _ = try c.genExpr(scope, return_info, if_expr.data.node_and_node.@"1");
    c.patchJump(jump);

    return .{ .void, null };
}

fn genIfElse(c: *Compile, scope: *Scope, return_info: *const ReturnInfo, node: Node.Index) Error!Type.Ref {
    const if_expr = c.ast.getNode(node);
    const cond_type = try c.genExpr(scope, return_info, if_expr.data.node_and_extra.node);

    if (!c.typesEql(cond_type, .bool)) {
        try c.emitError(
            .{ .expected_type = .{
                .expected = .bool,
                .found = cond_type,
            } },
            c.ast.nodeSpan(if_expr.data.node_and_node.@"0"),
        );
        return .poison;
    }

    const else_jump = try c.emitPatchedJump(.jump_if_false);

    const then_else: Node.IfElse = c.ast.extraData(if_expr.data.node_and_extra.extra, Node.IfElse);

    const then_type = try c.genExpr(scope, return_info, then_else.then_expr);
    const out_jump = try c.emitPatchedJump(.jump);

    c.patchJump(else_jump);
    const else_type = try c.genExpr(scope, return_info, then_else.else_expr);

    c.patchJump(out_jump);

    if (!c.typesCompat(then_type, else_type)) {
        try c.emitError(
            .{ .incompatible_if_branch_types = .{
                .then = then_else.then_expr,
                .then_type = then_type,
                .@"else" = then_else.else_expr,
                .else_type = else_type,
            } },
            c.ast.nodeSpan(node),
        );
        return .poison;
    }

    return c.commonType(then_type, else_type);
}

fn genFor(
    c: *Compile,
    scope: *Scope,
    return_info: *const ReturnInfo,
    maybe_cond: Node.OptionalIndex,
    body: Node.Index,
    maybe_post: Node.OptionalIndex,
) Error!Type.Ref {
    const loop_lbl = c.bytecode.items.len;
    var out_jump: ?Jump = null;

    if (maybe_cond.toOptional()) |cond| {
        const cond_type = try c.genExpr(scope, return_info, cond);
        if (!c.typesEql(cond_type, .bool)) try c.emitError(
            .{ .expected_type = .{
                .expected = .bool,
                .found = cond_type,
            } },
            c.ast.nodeSpan(cond),
        );
    }

    out_jump = try c.emitPatchedJump(.jump_if_false);

    _ = try c.genExpr(scope, return_info, body);

    if (maybe_post.toOptional()) |post| _ = try c.genAssignment(scope, return_info, post);

    try c.emitJumpTo(.jump, loop_lbl);

    if (out_jump) |jump| c.patchJump(jump);

    return .void;
}
