const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const Ast = @import("Ast.zig");
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;
const debug = @import("debug.zig");
const Diagnostics = @import("Diagnostics.zig");
const Diagnostic = Diagnostics.Diagnostic;
const Lexer = @import("Lexer.zig");
const Span = Lexer.Span;
const Token = Lexer.Token;
const Vm = @import("Vm.zig");
const Opcode = Vm.Opcode;

pub const Error = Allocator.Error || error{ GenError, WriteFailed };

const Self = @This();

gpa: Allocator,
/// the allocator used to store the scopes
scope_arena: Allocator,
/// the allocator used to store constant Bytecode and strings
constants_arena: Allocator,
/// the array of pointers to constants allocated in `constants_arena`
constants: std.ArrayList(*const anyopaque),
/// the index into `constants` of the entry point function
entry_fn: ?usize,
/// the in progress bytecode emitted
bytecode: std.ArrayList(u8),
/// the types constructed
types: std.MultiArrayList(Type),
/// extra data associated with types
types_extra: std.ArrayList(u32),
/// an array of all the namespaces generated during this phase
namespaces: std.ArrayList(Namespace),
allocated_regs: u7,
stack_size: u7,
should_print_bytecode: bool,
last_emitted: struct {
    instr: Opcode.Instr,
    idx: u32,
} = .{
    .instr = .call,
    .idx = 0,
},
ast: *const Ast,
diagnositcs: *Diagnostics,

pub const SizedInt = union(enum) {
    i8: i8,
    i16: i16,
    i32: i32,
    i64: i64,

    pub fn fromTok(bgen: *const Self, tok_i: TokenIndex) SizedInt {
        const token_str = bgen.ast.tokenString(tok_i);

        // if the lexer correctly tokenises, then the string should be a valid integer (unless overflow)
        const int = std.fmt.parseInt(i64, token_str, 10) catch unreachable;
        return if (std.math.cast(i8, int)) |i8_val| .{
            .i8 = i8_val,
        } else if (std.math.cast(i16, int)) |i16_val| .{
            .i16 = i16_val,
        } else if (std.math.cast(i32, int)) |i32_val| .{
            .i32 = i32_val,
        } else .{
            .i64 = int,
        };
    }
};

pub const CompVal = union(enum) {
    type: Type.Ref,
    int: SizedInt,
    bool: bool,
    /// index into constants array, such as a function or string
    constant: u32,

    pub fn typeVal(ref: Type.Ref) CompVal {
        return .{ .type = ref };
    }
};

pub const DeclSymbol = union(enum) {
    analysed: Symbol,
    non_analysed: Node.Index,
    /// This decl is currently under analysis. Used to find recursive references
    analysing: Node.Index,

    /// assumes `decl_symbol` is not `.analysing`
    pub fn toSymbol(decl_symbol: DeclSymbol, bgen: *Self, scope: *Scope) Error!?Symbol {
        switch (decl_symbol) {
            .analysed => |d| return d,
            .non_analysed => |d| return try bgen.genDecl(scope, d),
            .analysing => unreachable,
        }
    }
};

pub const Symbol = struct {
    value: Value,
    type: Type.Ref,
    is_mutable: bool,
    decl_node: Node.OptionalIndex,

    /// used when returning a symbol after an error
    pub fn nullVal(decl_node: Node.OptionalIndex) Symbol {
        return .{
            .value = undefined,
            .type = .poison,
            .is_mutable = false,
            .decl_node = decl_node,
        };
    }

    pub fn init(ref: Type.Ref, value: Value, decl_node: Node.OptionalIndex) Symbol {
        return .{
            .is_mutable = false,
            .value = value,
            .type = ref,
            .decl_node = decl_node,
        };
    }

    pub fn atomicType(ref: Type.Ref) Symbol {
        return .init(.type, .typeVal(ref), .none);
    }

    pub const Value = union(enum) {
        /// allocated register
        reg: i8,
        /// the variable compiles to a single instruction
        instr: Vm.Opcode.Instr,
        /// holds a compile time known value
        comp_value: CompVal,

        pub fn typeVal(ref: Type.Ref) Value {
            return .{ .comp_value = .typeVal(ref) };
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

        pub fn toString(t: Ref) []const u8 {
            switch (t) {
                .int => return "int",
                .real => return "real",
                .bool => return "bool",
                .str => return "str",
                .type => return "type",
                .void => return "void",
                .noreturn => return "noreturn",
                .poison => return "poison",
                else => return "(unknown)",
            }
        }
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
    decls: std.StringHashMapUnmanaged(DeclSymbol),

    pub const Index = enum(u32) {
        top,
        _,

        pub fn addSymbol(s: Index, bgen: *Self, name: []const u8, symbol: Symbol) Allocator.Error!void {
            const namespace = bgen.getNamespace(s);
            try namespace.decls.put(bgen.gpa, name, symbol);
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
        .{ "true", Symbol.init(.bool, .{ .instr = .load_true }, .none) },
        .{ "false", Symbol.init(.bool, .{ .instr = .load_false }, .none) },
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

    pub fn getSymbol(base: *Scope, bgen: *Self, ident: []const u8) Error!?Symbol {
        var maybe_scope: ?*Scope = base;

        if (builtins.get(ident)) |symbol| {
            return symbol;
        }

        while (maybe_scope) |scope| {
            switch (scope.kind) {
                .root => return null,
                .local_var => {
                    const local_var = scope.cast(LocalVar);
                    if (std.mem.eql(u8, ident, local_var.ident)) {
                        return local_var.symbol;
                    }
                },
                .container => {
                    const container = scope.cast(Container);
                    // constcast as we are returning an immutable value and never mutating it in between
                    const decl_symbol = bgen.getNamespace(container.namespace).decls.get(ident) orelse return null;
                    if (decl_symbol == .analysing) {
                        // TODO: make better circular reference error message
                        try bgen.emitError(.{ .direct_msg = "Circular reference" }, bgen.ast.nodeSpan(decl_symbol.analysing));
                        return .nullVal(decl_symbol.analysing.toOptional());
                    }
                    return decl_symbol.toSymbol(bgen, scope);
                },
            }

            maybe_scope = scope.parent();
        }

        return null;
    }
};

fn addExtraStruct(s: *Self, value: anytype) Allocator.Error!Type.ExtraIndex {
    const type_info = @typeInfo(@TypeOf(value)).@"struct";

    const result = s.types_extra.items.len;

    inline for (type_info.field_names) |field_name| {
        _ = try s.addExtra(@field(value, field_name));
    }

    return @fromBackingInt(@intCast(result));
}

/// returns the starting index into the reserved space and the range of that area
fn reserveExtra(s: *Self, amount: u32) Allocator.Error!struct { u32, Type.Range } {
    const result: u32 = @intCast(s.types_extra.items.len);
    _ = try s.types_extra.addManyAsSlice(s.gpa, amount);
    return .{
        result,
        .{ .start = @fromBackingInt(result), .end = @fromBackingInt(result + amount) },
    };
}

fn setExtra(s: *Self, idx: usize, value: anytype) Type.ExtraIndex {
    s.types_extra.items[idx] = switch (@TypeOf(value)) {
        Type.ExtraIndex,
        Type.Ref,
        => @backingInt(value),
        TokenIndex,
        => value,
        else => @compileError("not acceptable type for extra"),
    };
    return @fromBackingInt(@intCast(s.types_extra.items.len - 1));
}

fn addExtra(s: *Self, value: anytype) Allocator.Error!Type.ExtraIndex {
    _ = try s.types_extra.addOne(s.gpa);
    return s.setExtra(s.types_extra.items.len - 1, value);
}

fn extraDataSlice(s: *Self, range: Type.Range, T: type) []T {
    return @ptrCast(s.types_extra.items[@backingInt(range.start)..@backingInt(range.end)]);
}

fn addNamespace(s: *Self, namespace: Namespace) Allocator.Error!Namespace.Index {
    const result = s.namespaces.items.len;
    try s.namespaces.append(s.gpa, namespace);
    return @fromBackingInt(@intCast(result));
}

fn getNamespace(s: *Self, idx: Namespace.Index) *Namespace {
    return &s.namespaces.items[@backingInt(idx)];
}

pub fn init(
    ast: *const Ast,
    gpa: Allocator,
    constants_arena: Allocator,
    scope_arena: Allocator,
    diagnostics: *Diagnostics,
    should_print_bytecode: bool,
) Self {
    return .{
        .stack_size = 0,
        .entry_fn = null,
        .allocated_regs = 0,
        .bytecode = .empty,
        .types = .empty,
        .types_extra = .empty,
        .namespaces = .empty,
        .gpa = gpa,
        .constants = .empty,
        .constants_arena = constants_arena,
        .scope_arena = scope_arena,
        .ast = ast,
        .diagnositcs = diagnostics,
        .should_print_bytecode = should_print_bytecode,
    };
}

pub fn deinitNamespaces(s: *Self) void {
    for (s.namespaces.items) |*namespace| {
        namespace.decls.deinit(s.gpa);
    }
    s.namespaces.deinit(s.gpa);
}

const ReturnInfo = struct {
    return_type: Type.Ref,
    return_type_node: Node.Index,

    pub const dummy: ReturnInfo = .{
        .return_type = .poison,
        .return_type_node = undefined,
    };
};

fn getType(s: *Self, t: Type.Ref) Type {
    assert(t.isIdx());
    return s.types.get(@backingInt(t) - Type.Ref.static_len);
}

fn addType(s: *Self, t: Type) error{OutOfMemory}!Type.Ref {
    const result = s.types.len;
    try s.types.append(s.gpa, t);
    return .fromIdx(result);
}

fn typesEql(s: *Self, a: Type.Ref, b: Type.Ref) bool {
    if (a == .poison or b == .poison) return true;
    if (a.isIdx() and b.isIdx()) {
        const a_data = s.getType(a);
        const b_data = s.getType(b);

        // TODO: non-atomic type equality
        _ = a_data;
        _ = b_data;
    }
    return a == b;
}

/// returns the Least Upper Bound type between two types, asserting compatability
fn commonType(s: *Self, a: Type.Ref, b: Type.Ref) Type.Ref {
    // TODO: non-atomic LUB types
    if (a == .poison or b == .poison) return .poison;
    if (a == .noreturn) return b;
    if (b == .noreturn) return a;

    if (s.typesEql(a, b)) return a;

    if (a == .real and b == .int or
        b == .real and a == .int)
    {
        return .real;
    }

    unreachable;
}

/// checks if two types can coerce into the same type
fn typesCompat(s: *Self, a: Type.Ref, b: Type.Ref) bool {
    // TODO: non-atomic type compatability
    if (a == .poison or b == .poison) return true;
    if (a == .noreturn or b == .noreturn) return true;
    if (s.typesEql(a, b)) return true;

    if (a == .real and b == .int or
        b == .real and a == .int)
    {
        return true;
    }

    return false;
}

fn emitError(s: *Self, data: Diagnostic.Data, span: Span) Error!void {
    try s.diagnositcs.add(.{ .level = .@"error", .data = data, .span = span });
}

fn addScope(s: *Self, comptime T: type, scope: T) Allocator.Error!*Scope {
    const scope_ptr = try s.scope_arena.create(T);
    scope_ptr.* = scope;
    return &scope_ptr.base;
}

fn emitOpWithWidth(s: *Self, width: Opcode, op: Opcode.Instr) Error!void {
    s.last_emitted = .{
        .instr = op,
        .idx = @intCast(s.bytecode.items.len),
    };
    try s.bytecode.append(s.gpa, @backingInt(width));
    try s.emitOp(op);
}

fn emitOp(s: *Self, op: Opcode.Instr) Error!void {
    s.last_emitted = .{
        .instr = op,
        .idx = @intCast(s.bytecode.items.len),
    };
    try s.bytecode.append(s.gpa, @backingInt(op));
}

const Jump = struct {
    patch_idx: u32,
    instr_idx: u32,
};

fn emitJumpTo(s: *Self, op: Opcode.Instr, loc: usize) Error!void {
    const current: i64 = @intCast(s.bytecode.items.len);
    const to_idx: i64 = @intCast(loc);
    const relative: i16 = @intCast(to_idx - current);

    try s.emitOpWithWidth(.width16, op);
    try s.emitVal(relative);
}

fn emitPatchedJump(s: *Self, op: Opcode.Instr) Error!Jump {
    const current_idx = s.bytecode.items.len;

    try s.emitOpWithWidth(.width16, op);

    const patch_idx = s.bytecode.items.len;
    _ = try s.bytecode.addManyAsArray(s.gpa, 2);

    return .{
        .patch_idx = @intCast(patch_idx),
        .instr_idx = @intCast(current_idx),
    };
}

fn patchJump(s: *Self, jump: Jump) void {
    const current: i64 = @intCast(s.bytecode.items.len);
    const jump_instr: i64 = @intCast(jump.instr_idx);
    const relative: i16 = @intCast(current - jump_instr);

    @memcpy(s.bytecode.items[jump.patch_idx .. jump.patch_idx + 2], std.mem.asBytes(&relative));
}

fn allocReg(s: *Self) i8 {
    const result = s.allocated_regs;
    s.allocated_regs += 1;
    if (s.allocated_regs > s.stack_size) s.stack_size = s.allocated_regs;
    return result;
}

fn emitVal(s: *Self, value: anytype) Error!void {
    // std.debug.print("Emit val: {any}\n", .{value});
    try s.bytecode.appendSlice(s.gpa, std.mem.asBytes(&value));
}

fn emitIntInstrFromToken(s: *Self, instr: Opcode.Instr, tok_i: TokenIndex) Error!void {
    const token_str = s.ast.tokenString(tok_i);

    // if the lexer correctly tokenises, then the string should be a valid integer (unless overflow)
    const int = std.fmt.parseInt(i64, token_str, 10) catch unreachable;
    if (std.math.cast(i8, int)) |i8_val| {
        try s.emitOp(instr);
        try s.emitVal(i8_val);
    } else if (std.math.cast(i16, int)) |i16_val| {
        try s.emitOpWithWidth(.width16, instr);
        try s.emitVal(i16_val);
    } else if (std.math.cast(i32, int)) |i32_val| {
        try s.emitOpWithWidth(.width32, instr);
        try s.emitVal(i32_val);
    } else {
        try s.emitOpWithWidth(.width64, instr);
        try s.emitVal(int);
    }
}

fn emitIntValInstr(s: *Self, instr: Opcode.Instr, int: SizedInt) Error!void {
    switch (int) {
        .i8 => |i8_val| {
            try s.emitOp(instr);
            try s.emitVal(i8_val);
        },
        .i16 => |i16_val| {
            try s.emitOpWithWidth(.width16, instr);
            try s.emitVal(i16_val);
        },
        .i32 => |i32_val| {
            try s.emitOpWithWidth(.width32, instr);
            try s.emitVal(i32_val);
        },
        .i64 => |i64_val| {
            try s.emitOpWithWidth(.width64, instr);
            try s.emitVal(i64_val);
        },
    }
}

/// creates the Vm.Value.Func and pushes it to the constants array
fn createBytecode(s: *Self, offset: usize, stack_size: usize) Error!u32 {
    const bytecode = try s.constants_arena.create(Vm.Value.Func);

    bytecode.* = .{ .bytecode_offset = offset, .reg_file_size = stack_size };

    const result = s.constants.items.len;
    try s.constants.append(s.gpa, bytecode);

    return @intCast(result);
}

pub fn genBytecode(s: *Self) Error!void {
    const root_node = s.ast.getNode(.root);

    var root_scope: Scope.Root = .{};

    const namespace = try s.genContainerDecls(&root_scope.base, root_node.data.extra_range);
    // the root namespace should be the first one added
    assert(namespace == .top);

    // add an extra 8 padding bytes to ensure the `Vm.readBytes` function does not read out of bounds
    _ = try s.bytecode.addManyAsSlice(s.gpa, 8);

    if (s.diagnositcs.diagnostics.len > 0) return error.GenError;
}

pub fn genContainerDecls(s: *Self, scope: *Scope, decls: Ast.ExtraRange) Error!Namespace.Index {
    const namespace = try s.addNamespace(.{
        .decls = .empty,
    });

    const decls_map = &s.getNamespace(namespace).decls;
    try decls_map.ensureTotalCapacity(s.gpa, decls.len());

    var container_scope: Scope.Container = .{
        .parent = scope,
        .namespace = namespace,
    };

    // lock pointers as we have allocated enough space for all decls
    decls_map.lockPointers();
    defer decls_map.unlockPointers();

    // do the first forward pass before generating the declarations
    for (s.ast.extraDataSlice(decls, Node.Index)) |decl_node| {
        const decl = s.ast.getNode(decl_node);
        assert(decl.kind == .var_decl or decl.kind == .func_decl);

        const ident = s.ast.tokenString(decl.main_token + 1);
        const slot = decls_map.getOrPutAssumeCapacity(ident);
        if (slot.found_existing) {
            try s.emitError(.{ .name_defined_multiple_times = .{
                .name_tok = decl.main_token + 1,
                .prev_def = slot.value_ptr.non_analysed.toOptional(),
            } }, s.ast.tokenSpan(decl.main_token + 1));

            continue;
        }

        slot.value_ptr.* = .{ .non_analysed = decl_node };
    }

    for (s.ast.extraDataSlice(decls, Node.Index)) |decl_node| {
        const decl = s.ast.getNode(decl_node);
        if (decl.kind == .func_decl) {
            try s.genFuncBody(&container_scope.base, decl_node);
        }
    }

    return namespace;
}

fn genDecl(s: *Self, scope: *Scope, decl: Node.Index) Error!Symbol {
    const node = s.ast.getNode(decl);
    switch (node.kind) {
        .func_decl => return s.genFuncProto(scope, s.ast.getNode(decl).data.node_and_node.@"0"),
        .var_decl => return s.genContainerVarDecl(scope, decl),
        else => unreachable,
    }
}

fn genFuncProto(s: *Self, scope: *Scope, node: Node.Index) Error!Symbol {
    assert(scope.kind == .container);

    const constant: u32 = @intCast(s.constants.items.len);
    _ = try s.constants.addOne(s.gpa);

    const proto = s.ast.getNode(node);

    const container = scope.cast(Scope.Container);
    const slot = s.getNamespace(container.namespace)
        .decls
        .getOrPutAssumeCapacity(s.ast.tokenString(proto.main_token + 1));

    const return_type = try s.genTypeExpr(scope, proto.data.node_and_extra.node);

    const params_range = s.ast.extraData(proto.data.node_and_extra.extra, Ast.ExtraRange);
    const num_of_params = params_range.len();
    const params_start, const params = try s.reserveExtra(num_of_params);

    for (s.ast.extraDataSlice(params_range, Node.Index), 0..) |param_type_node, i| {
        const param_type = try s.genTypeExpr(scope, param_type_node);
        _ = s.setExtra(params_start + i, param_type);
    }

    const symbol: Symbol = .{
        .is_mutable = false,
        .value = .{ .comp_value = .{ .constant = constant } },
        .decl_node = node.toOptional(),
        .type = try s.addType(.{
            .func = .{
                .return_type = return_type,
                .params = params,
            },
        }),
    };

    slot.value_ptr.* = .{ .analysed = symbol };

    return symbol;
}

fn genFuncBody(s: *Self, scope: *Scope, node: Node.Index) Error!void {
    assert(scope.kind == .container);

    const before_stack_size = s.stack_size;
    defer s.stack_size = before_stack_size;

    const decl = s.ast.getNode(node);
    assert(decl.kind == .func_decl);

    const func_proto = s.ast.getNode(decl.data.node_and_node.@"0");

    const container = scope.cast(Scope.Container);
    const slot = s.getNamespace(container.namespace)
        .decls
        .getOrPutAssumeCapacity(s.ast.tokenString(decl.main_token + 1));

    if (slot.value_ptr.* != .analysed) _ = try s.genFuncProto(scope, decl.data.node_and_node.@"0");
    assert(slot.value_ptr.* == .analysed);

    const func_type = s.getType(slot.value_ptr.analysed.type);
    assert(func_type == .func);

    const num_of_params = func_type.func.params.len();
    var new_scope = scope;

    var tok_i = func_proto.main_token + 3;
    for (s.extraDataSlice(func_type.func.params, Type.Ref), 0..) |param_type, i| {
        const param_reg: i8 = -(@sizeOf(Vm.StackFrameHeader) / @sizeOf(usize) + @as(i8, @intCast(num_of_params - i)));

        const local_scope = try s.scope_arena.create(Scope.LocalVar);

        local_scope.* = .{
            .ident = s.ast.tokenString(tok_i),
            .parent = new_scope,
            .symbol = .{
                .is_mutable = false,
                .decl_node = .none,
                .type = param_type,
                .value = .{ .reg = param_reg },
            },
        };

        new_scope = &local_scope.base;

        while (true) {
            switch (s.ast.tokenTag(tok_i)) {
                .eof, .r_paren, .comma => break,
                else => {},
            }
            tok_i += 1;
        }
        tok_i += 1;
    }

    const constant = slot.value_ptr.analysed.value.comp_value.constant;
    const bytecode_offset = s.bytecode.items.len;

    const return_info: ReturnInfo = .{
        .return_type = func_type.func.return_type,
        .return_type_node = func_proto.data.node_and_extra.node,
    };

    const body_type = try s.genBlock(new_scope, decl.data.node_and_node.@"1", &return_info);
    if (!s.typesEql(body_type, .noreturn)) {
        if (s.typesEql(func_type.func.return_type, .void)) {
            try s.emitOp(.func_return);
        } else {
            try s.emitError(
                .{ .non_void_implicit_return = .{
                    .return_type = func_type.func.return_type,
                    .return_type_node = func_proto.data.node_and_extra.node,
                } },
                s.ast.nodeSpan(node),
            );
        }
    }

    if (s.last_emitted.instr != .func_return) try s.emitOp(.func_return);

    const ident = s.ast.tokenString(decl.main_token + 1);
    const is_main_func = std.mem.eql(u8, "main", ident);

    if (s.should_print_bytecode) {
        if (is_main_func) std.debug.print("entry ", .{});
        std.debug.print("func \"{s}\":\n", .{ident});

        try debug.debugBytecode(
            s.bytecode.items,
            bytecode_offset,
        );

        std.debug.print("\n", .{});
    }

    if (is_main_func) s.entry_fn = constant;

    const bytecode_ptr = try s.constants_arena.create(Vm.Value.Func);
    bytecode_ptr.* = .{
        .bytecode_offset = bytecode_offset,
        .reg_file_size = s.stack_size - before_stack_size,
    };

    s.constants.items[constant] = bytecode_ptr;
}

fn genContainerVarDecl(s: *Self, scope: *Scope, node: Node.Index) Error!Symbol {
    assert(scope.kind == .container);

    const decl = s.ast.getNode(node);

    if (s.ast.tokenTag(decl.main_token) != .keyword_let) @panic("Container level mutable variables not implemented");

    const container = scope.cast(Scope.Container);
    const slot = s.getNamespace(container.namespace)
        .decls
        .getOrPutAssumeCapacity(s.ast.tokenString(decl.main_token + 1));

    if (slot.value_ptr.* == .analysed) return slot.value_ptr.analysed;

    slot.value_ptr.* = .{ .analysing = node };

    const initial_type, const value = try s.genCompExpr(scope, decl.data.node_and_opt.@"0");
    var var_type = initial_type;

    if (decl.data.node_and_opt.@"1".toOptional()) |type_expr| {
        const specified_type = try s.genTypeExpr(scope, type_expr);

        var_type = specified_type;

        if (!s.typesEql(specified_type, initial_type)) {
            try s.emitError(
                .{ .expected_type_because = .{
                    .expected = specified_type,
                    .because = type_expr,
                    .found = initial_type,
                } },
                s.ast.nodeSpan(decl.data.node_and_opt.@"0"),
            );
        }
    }

    const symbol: Symbol = .{
        .is_mutable = false,
        .value = .{ .comp_value = value },
        .decl_node = node.toOptional(),
        .type = var_type,
    };

    slot.value_ptr.* = .{ .analysed = symbol };
    return symbol;
}

fn genLocalVarDecl(s: *Self, scope: *Scope, decl: Node.Index, return_info: *const ReturnInfo) Error!*Scope {
    const node = s.ast.getNode(decl);

    const var_reg = s.allocReg();

    const initial_type = try s.genExpr(scope, node.data.node_and_opt.@"0", return_info);
    var var_type = initial_type;

    if (node.data.node_and_opt.@"1".toOptional()) |type_expr| {
        const specified_type = try s.genTypeExpr(scope, type_expr);

        var_type = specified_type;

        if (!s.typesEql(specified_type, initial_type)) {
            try s.emitError(
                .{ .expected_type_because = .{
                    .expected = specified_type,
                    .because = type_expr,
                    .found = initial_type,
                } },
                s.ast.nodeSpan(node.data.node_and_opt.@"0"),
            );
        }
    }

    try s.emitOp(.store_to_reg);
    try s.emitVal(var_reg);

    return s.addScope(Scope.LocalVar, .{
        .parent = scope,
        .ident = s.ast.tokenString(node.main_token + 1),
        .symbol = .{
            .is_mutable = s.ast.tokenTag(node.main_token) == .keyword_var,
            .type = var_type,
            .value = .{ .reg = var_reg },
            .decl_node = decl.toOptional(),
        },
    });
}

fn genBlock(s: *Self, base: *Scope, block: Node.Index, return_info: *const ReturnInfo) Error!Type.Ref {
    const node = s.ast.getNode(block);

    var scope = base;

    const start_regs = s.allocated_regs;
    defer s.allocated_regs = start_regs;

    const stmts = s.ast.extraDataSlice(node.data.extra_range, Node.Index);

    for (stmts) |stmt| {
        const stmt_node = s.ast.getNode(stmt);
        switch (stmt_node.kind) {
            .var_decl => scope = try s.genLocalVarDecl(scope, stmt, return_info),
            else => {
                const expr_type = try s.genExpr(scope, stmt, return_info);
                if (s.typesEql(expr_type, .noreturn)) {
                    return .noreturn;
                }

                if (!s.typesEql(expr_type, .void)) {
                    // TODO: add a warning diagnostic when result of expression is unused
                }
            },
        }
    }

    return .void;
}

fn genTypeExpr(s: *Self, scope: *Scope, expr: Node.Index) Error!Type.Ref {
    const val_type, const val = try s.genCompExpr(scope, expr);

    if (!s.typesEql(val_type, .type)) {
        try s.emitError(
            .{ .expected_type = .{
                .expected = .type,
                .found = val_type,
            } },
            s.ast.nodeSpan(expr),
        );
        return .poison;
    }

    return val.type;
}

/// Generates a value as a compile time known value and errors if it cannot be
/// known easily.
/// This function also applies to types as values.
fn genCompExpr(s: *Self, scope: *Scope, expr: Node.Index) Error!struct { Type.Ref, CompVal } {
    const node = s.ast.getNode(expr);

    switch (node.kind) {
        .identifier => {
            const token_name = s.ast.tokenString(node.main_token);

            const symbol = try scope.getSymbol(s, token_name) orelse {
                try s.emitError(
                    .{ .direct_msg = "Use of undeclared identifier" },
                    s.ast.tokenSpan(node.main_token),
                );
                return .{ .poison, undefined };
            };

            if (symbol.value != .comp_value) {}

            return .{ symbol.type, symbol.value.comp_value };
        },
        .int_literal => return .{
            .int,
            .{ .int = .fromTok(s, node.main_token) },
        },
        .struct_type => {
            const namespace = try s.genContainerDecls(scope, node.data.extra_range);

            return .{
                .type,
                .typeVal(try s.addType(.{ .@"struct" = .{
                    .namespace = namespace,
                } })),
            };
        },
        else => {
            try s.emitError(
                .{ .direct_msg = "compile time expression not implemented" },
                s.ast.nodeSpan(expr),
            );
            return .{ .poison, undefined };
        },
    }
}

/// returns the type of the expression
fn genExpr(s: *Self, scope: *Scope, expr: Node.Index, return_info: *const ReturnInfo) Error!Type.Ref {
    const node = s.ast.getNode(expr);
    return switch (node.kind) {
        .assign_op => {
            try s.genAssignment(scope, return_info, expr);
            return .void;
        },
        .infix_op => try s.genBinOp(scope, node, return_info),
        .prefix_op => try s.genUnOp(scope, return_info, expr),
        .member_access => {
            const lhs_type = try s.genExpr(scope, node.data.node_and_tok.node, return_info);
            _ = lhs_type;
            @panic("Runtime member access not implemented yet");
        },
        .forever => try s.genFor(scope, return_info, .none, node.data.node, .none),
        .for_cond => try s.genFor(
            scope,
            return_info,
            node.data.node_and_node.@"0".toOptional(),
            node.data.node_and_node.@"1",
            .none,
        ),
        .@"for" => blk: {
            const for_data = s.ast.extraData(node.data.node_and_extra.extra, Node.For);
            break :blk try s.genFor(
                scope,
                return_info,
                node.data.node_and_extra.node.toOptional(),
                for_data.body,
                for_data.@"else",
            );
        },
        .for_cond_else,
        => @panic("For with else not implemented yet"),
        .struct_type => return .type,
        .int_literal => try s.genInt(node),
        .identifier => {
            const token = s.ast.tokens.get(node.main_token);
            const name = s.ast.source[token.loc.start..token.loc.end];

            const symbol = try scope.getSymbol(s, name) orelse {
                try s.emitError(
                    .{ .direct_msg = "Use of undeclared identifier" },
                    s.ast.tokenSpan(node.main_token),
                );
                return .poison;
            };

            switch (symbol.value) {
                .reg => |reg| {
                    try s.emitOp(.load_from_reg);
                    try s.emitVal(reg);
                },
                .instr => |instr| {
                    try s.emitOp(instr);
                },
                .comp_value => |val| switch (val) {
                    .constant => |constant| {
                        try s.emitOpWithWidth(.width32, .load_constant);
                        try s.emitVal(constant);
                    },
                    .int => try s.emitIntValInstr(.load_int_imm, val.int),
                    .bool => if (val.bool) {
                        try s.emitOp(.load_true);
                    } else {
                        try s.emitOp(.load_false);
                    },
                    .type => {
                        try s.emitError(.{
                            .direct_msg = "Usage of type as runtime value",
                        }, s.ast.tokenSpan(node.main_token));
                        return .poison;
                    },
                },
            }
            return symbol.type;
        },
        .block => try s.genBlock(scope, expr, return_info),
        .string_literal => {
            const token_string = s.ast.tokenString(node.main_token);
            assert(token_string.len >= 2);
            assert(token_string[0] == '"');
            assert(token_string[token_string.len - 1] == '"');

            const string_splice = token_string[1 .. token_string.len - 1];

            const string_ptr = try s.constants_arena.alignedAlloc(
                u8,
                .fromByteUnits(@alignOf(Vm.Value.StringHeader)),
                @sizeOf(Vm.Value.StringHeader) + string_splice.len,
            );
            const string_header: *Vm.Value.StringHeader = @ptrCast(string_ptr);

            string_header.len = string_splice.len;
            @memcpy(string_ptr[@sizeOf(usize)..], string_splice);

            const string_constant: u64 = @intCast(s.constants.items.len);
            try s.constants.append(s.gpa, string_ptr.ptr);

            try s.emitOpWithWidth(.width64, .load_constant);
            try s.emitVal(string_constant);

            return .str;
        },
        .func_call => return s.genFuncCall(scope, return_info, expr),
        .@"return" => try s.genReturn(scope, expr, return_info),
        .@"if" => return s.genIfSimple(scope, return_info, expr),
        .if_else => return s.genIfElse(scope, return_info, expr),
        .var_decl,
        .func_decl,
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

fn genBinOp(s: *Self, scope: *Scope, node: Node, return_info: *const ReturnInfo) Error!Type.Ref {
    const start_regs = s.allocated_regs;
    const token = s.ast.tokenTag(node.main_token);

    const op_kind, const op = op_kind_map[@backingInt(token)];
    assert(op_kind != .unknown);

    var lhs_type: Type.Ref = undefined;
    var rhs_type: Type.Ref = undefined;

    const rhs = s.ast.getNode(node.data.node_and_node.@"1");
    if (rhs.kind == .int_literal and op_kind == .arithmetic) {
        // if rhs is literal we can use the imm version instead
        // subtracting 4 to non-imm int op results in imm [`@import("Vm.zig").Opcode`]
        const imm_op: Opcode.Instr = @fromBackingInt(@backingInt(op) - 4);

        lhs_type = try s.genExpr(scope, node.data.node_and_node.@"0", return_info);
        rhs_type = .int;

        try s.emitIntInstrFromToken(imm_op, rhs.main_token);
    } else {
        rhs_type = try s.genExpr(scope, node.data.node_and_node.@"1", return_info);
        try s.emitOp(.store_to_reg);
        const rhs_reg = s.allocReg();
        try s.emitVal(rhs_reg);

        lhs_type = try s.genExpr(scope, node.data.node_and_node.@"0", return_info);

        try s.emitOp(op);
        try s.emitVal(rhs_reg);
    }

    s.allocated_regs = start_regs;

    if (!s.typesCompat(lhs_type, .int) or !s.typesCompat(rhs_type, .int)) {
        try s.emitError(
            .{ .incompatible_op_types = .{
                .lhs = node.data.node_and_node.@"0",
                .lhs_type = lhs_type,
                .rhs = node.data.node_and_node.@"1",
                .rhs_type = rhs_type,
            } },
            s.ast.tokenSpan(node.main_token),
        );

        return .poison;
    }

    return switch (op_kind) {
        .arithmetic => s.commonType(lhs_type, rhs_type),
        .comparison => .bool,
        .unknown => unreachable,
    };
}

fn genUnOp(s: *Self, scope: *Scope, return_info: *const ReturnInfo, node: Node.Index) Error!Type.Ref {
    const un_op = s.ast.getNode(node);

    const operand_type = try s.genExpr(scope, un_op.data.node, return_info);

    switch (s.ast.tokenTag(un_op.main_token)) {
        .minus => {
            if (!s.typesEql(operand_type, .int)) {
                try s.emitError(
                    .{ .expected_type = .{ .expected = .int, .found = operand_type } },
                    s.ast.nodeSpan(un_op.data.node),
                );
            }
            try s.emitOp(.int_negate);
            return .int;
        },
        .bang => {
            if (!s.typesEql(operand_type, .bool)) {
                try s.emitError(
                    .{ .expected_type = .{ .expected = .bool, .found = operand_type } },
                    s.ast.nodeSpan(un_op.data.node),
                );
            }
            try s.emitOp(.bool_not);
            return .bool;
        },
        else => unreachable,
    }
}

fn genInt(s: *Self, node: Node) Error!Type.Ref {
    try s.emitIntInstrFromToken(.load_int_imm, node.main_token);

    return .int;
}

/// returns:
///   - the type of the lvalue
///   - the register location
fn genLvalExpr(s: *Self, scope: *Scope, node: Node.Index) Error!struct { Type.Ref, i8 } {
    const lvalue = s.ast.getNode(node);
    switch (lvalue.kind) {
        .func_decl,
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
        => {
            try s.emitError(
                .{ .direct_msg = "Invalid left-hand side of assignment" },
                s.ast.nodeSpan(node),
            );
            return .{ .poison, 0 };
        },

        .member_access => @panic("member access lvalue not implemented yet"),

        .identifier => {
            const ident = s.ast.tokenString(lvalue.main_token);
            const symbol = try scope.getSymbol(s, ident) orelse {
                try s.emitError(
                    .{ .direct_msg = "Use of undeclared identifier" },
                    s.ast.nodeSpan(node),
                );
                return .{ .poison, 0 };
            };

            if (!symbol.is_mutable) {
                try s.emitError(
                    .{ .direct_msg = "Cannot assign to constant" },
                    s.ast.nodeSpan(node),
                );
                return .{ .poison, 0 };
            }

            if (symbol.value != .reg) {
                try s.emitError(
                    .{ .direct_msg = "Cannot assign to non-runtime value" },
                    s.ast.nodeSpan(node),
                );
                return .{ .poison, 0 };
            }

            return .{ symbol.type, symbol.value.reg };
        },
    }
}

fn genFuncCall(s: *Self, scope: *Scope, return_info: *const ReturnInfo, node: Node.Index) Error!Type.Ref {
    const start_regs = s.allocated_regs;
    defer s.allocated_regs = start_regs;

    const func_call = s.ast.getNode(node);

    const func_type = try s.genExpr(scope, func_call.data.node_and_extra.node, return_info);
    if (func_type == .poison) return .poison;

    if (!func_type.isIdx() or s.types.get(func_type.toIdx()) != .func) {
        try s.emitError(
            .{ .expected_fn_type = .{
                .found = func_type,
            } },
            s.ast.nodeSpan(func_call.data.node_and_extra.node),
        );
        return .poison;
    }

    const func_reg = s.allocReg();
    try s.emitOp(.store_to_reg);
    try s.emitVal(func_reg);

    const func_data = s.types.get(func_type.toIdx());

    const args = s.ast.extraData(func_call.data.node_and_extra.extra, Ast.ExtraRange);
    const params = func_data.func.params;

    if (params.len() != args.len()) {
        try s.emitError(
            .{ .expected_n_args = .{
                .expected = func_data.func.params.len(),
                .found = args.len(),
            } },
            s.ast.nodeSpan(func_call.data.node_and_extra.node),
        );
        return .poison;
    }

    for (
        s.ast.extraDataSlice(args, Node.Index),
        s.extraDataSlice(params, Type.Ref),
    ) |arg, param_type| {
        const arg_type = try s.genExpr(scope, arg, return_info);

        if (!s.typesEql(arg_type, param_type)) {
            try s.emitError(
                .{ .expected_type = .{
                    .expected = param_type,
                    .found = arg_type,
                } },
                s.ast.nodeSpan(arg),
            );
        }

        try s.emitOp(.store_to_reg);
        try s.emitVal(@as(i8, s.allocReg()));
    }

    try s.emitOp(.load_from_reg);
    try s.emitVal(func_reg);
    try s.emitOp(.call);
    try s.emitVal(@as(u8, @intCast(s.allocated_regs)) + 2);

    return func_data.func.return_type;
}

fn genAssignment(s: *Self, scope: *Scope, return_info: *const ReturnInfo, node: Node.Index) Error!void {
    const assignment = s.ast.getNode(node);
    const lvalue, const rvalue = assignment.data.node_and_node;

    const rvalue_type = try s.genExpr(scope, rvalue, return_info);
    const lvalue_type, const lvalue_reg = try s.genLvalExpr(scope, lvalue);

    if (!s.typesEql(lvalue_type, rvalue_type)) {
        try s.emitError(
            .{ .expected_type = .{ .expected = lvalue_type, .found = rvalue_type } },
            s.ast.nodeSpan(rvalue),
        );
        return;
    }

    switch (s.ast.tokenTag(assignment.main_token)) {
        .equal => {
            try s.emitOp(.store_to_reg);
            try s.emitVal(lvalue_reg);
        },
        .plus_equal,
        .minus_equal,
        .asterisk_equal,
        .slash_equal,
        => @panic("+=, -=, *= and /= not implemented yet"),

        else => unreachable,
    }
}

fn genReturn(s: *Self, scope: *Scope, node: Node.Index, return_info: *const ReturnInfo) Error!Type.Ref {
    const node_data = s.ast.getNode(node);
    if (node_data.data.opt.toOptional()) |expr| {
        const return_type = try s.genExpr(scope, expr, return_info);

        if (!s.typesCompat(return_type, return_info.return_type)) {
            try s.emitError(
                .{ .incompatible_return_types = .{
                    .expected = return_info.return_type,
                    .return_type_node = return_info.return_type_node,
                    .found = return_type,
                } },
                s.ast.nodeSpan(expr),
            );
        }
    } else {
        if (!s.typesEql(return_info.return_type, .void)) {
            try s.emitError(
                .{ .incompatible_return_types = .{
                    .expected = return_info.return_type,
                    .return_type_node = return_info.return_type_node,
                    .found = .void,
                } },
                s.ast.nodeSpan(node),
            );
        }
    }

    try s.emitOp(.func_return);

    return .noreturn;
}

fn genIfSimple(s: *Self, scope: *Scope, return_info: *const ReturnInfo, node: Node.Index) Error!Type.Ref {
    const if_expr = s.ast.getNode(node);
    const cond_type = try s.genExpr(scope, if_expr.data.node_and_node.@"0", return_info);

    if (!s.typesEql(cond_type, .bool)) {
        try s.emitError(
            .{ .expected_type = .{
                .expected = .bool,
                .found = cond_type,
            } },
            s.ast.nodeSpan(if_expr.data.node_and_node.@"0"),
        );
        return .poison;
    }

    const jump = try s.emitPatchedJump(.jump_if_false);

    _ = try s.genExpr(scope, if_expr.data.node_and_node.@"1", return_info);
    s.patchJump(jump);

    return .void;
}

fn genIfElse(s: *Self, scope: *Scope, return_info: *const ReturnInfo, node: Node.Index) Error!Type.Ref {
    const if_expr = s.ast.getNode(node);
    const cond_type = try s.genExpr(scope, if_expr.data.node_and_extra.node, return_info);

    if (!s.typesEql(cond_type, .bool)) {
        try s.emitError(
            .{ .expected_type = .{
                .expected = .bool,
                .found = cond_type,
            } },
            s.ast.nodeSpan(if_expr.data.node_and_node.@"0"),
        );
        return .poison;
    }

    const else_jump = try s.emitPatchedJump(.jump_if_false);

    const then_else: Node.IfElse = s.ast.extraData(if_expr.data.node_and_extra.extra, Node.IfElse);

    const then_type = try s.genExpr(scope, then_else.then_expr, return_info);
    const out_jump = try s.emitPatchedJump(.jump);

    s.patchJump(else_jump);
    const else_type = try s.genExpr(scope, then_else.else_expr, return_info);

    s.patchJump(out_jump);

    if (!s.typesCompat(then_type, else_type)) {
        try s.emitError(
            .{ .incompatible_if_branch_types = .{
                .then = then_else.then_expr,
                .then_type = then_type,
                .@"else" = then_else.else_expr,
                .else_type = else_type,
            } },
            s.ast.nodeSpan(node),
        );
        return .poison;
    }

    return s.commonType(then_type, else_type);
}

fn genFor(
    s: *Self,
    scope: *Scope,
    return_info: *const ReturnInfo,
    maybe_cond: Node.OptionalIndex,
    body: Node.Index,
    maybe_post: Node.OptionalIndex,
) Error!Type.Ref {
    const loop_lbl = s.bytecode.items.len;
    var out_jump: ?Jump = null;

    if (maybe_cond.toOptional()) |cond| {
        const cond_type = try s.genExpr(scope, cond, return_info);
        if (!s.typesEql(cond_type, .bool)) try s.emitError(
            .{ .expected_type = .{
                .expected = .bool,
                .found = cond_type,
            } },
            s.ast.nodeSpan(cond),
        );
    }

    out_jump = try s.emitPatchedJump(.jump_if_false);

    _ = try s.genExpr(scope, body, return_info);

    if (maybe_post.toOptional()) |post| _ = try s.genAssignment(scope, return_info, post);

    try s.emitJumpTo(.jump, loop_lbl);

    if (out_jump) |jump| s.patchJump(jump);

    return .void;
}
