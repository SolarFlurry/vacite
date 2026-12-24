const std = @import("std");
const Allocator = std.mem.Allocator;

const Diagnostics = @import("Diagnostics.zig");
const Lexer = @import("Lexer.zig");
const Token = Lexer.Token;
const Span = Lexer.Span;
const Parser = @import("Parser.zig");
const print = @import("pretty_print.zig").print;
const Vm = @import("Vm.zig");
const BytecodeArray = Vm.BytecodeArray;

const Ast = @This();

source: [:0]const u8,
nodes: NodeList.Slice,
tokens: TokenList.Slice,
extra_data: []u32,

pub const init: Ast = .{
    .source = "",
    .nodes = .empty,
    .tokens = .empty,
    .extra_data = &.{},
};

pub const TokenList = std.MultiArrayList(Token);
pub const TokenIndex = u32;

pub const ExtraIndex = enum(u32) { _ };
pub const ExtraRange = struct {
    start: ExtraIndex,
    end: ExtraIndex,

    pub fn len(range: ExtraRange) u32 {
        return @backingInt(range.end) - @backingInt(range.start);
    }
};

pub const NodeList = std.MultiArrayList(Node);

pub const Node = struct {
    kind: Kind,
    data: Data,
    main_token: TokenIndex,

    pub const Kind = enum {
        /// an extra_range of all decls
        root,
        /// main_token: `func`
        /// data: node_and_node
        ///   node: func_proto
        ///   opt: block
        func_decl,
        /// extern func name(param1 T, param2 Q) R
        ///
        /// main_token: `extern`
        /// data: node
        ///   node: func_proto
        extern_func_decl,
        /// main_token: `func`
        /// data: node_and_extra
        ///   node: the return type expr
        ///   extra: points to an `ExtraRange` of the param type expressions
        func_proto,
        /// var ident = initial
        /// let ident Type = initial
        ///
        /// main_token: `let` or `var`
        /// data: node_and_opt
        ///   node: the initial expression
        ///   opt: the optional type expression
        var_decl,
        identifier,
        int_literal,
        string_literal,
        /// main_token: operator
        /// data: node_and_node
        ///    0: lhs
        ///    1: rhs
        infix_op,
        /// main_token: operator
        /// data: node
        prefix_op,
        /// a = b
        /// a += b
        ///
        /// main_token: operator
        /// data: node_and_node
        ///    0: lvalue
        ///    1: rvalue
        assign_op,
        /// a.ident
        ///
        /// main_token: `.`
        /// data: node
        ///    the lhs
        member_access,
        /// { stmts; }
        ///
        /// main_token: `{`
        /// data: extra_range
        ///    points to the statements
        block,
        /// return
        /// return expr
        ///
        /// main_token: `return`
        /// data: opt
        ///    optional return value
        @"return",
        /// f(...)
        ///
        /// main_token: `(`
        /// data: node_and_extra
        ///    node: the function
        ///    extra: points to ExtraRange of the parameters
        func_call,
        /// if cond { ... }
        /// if (cond) then expr
        ///
        /// main_token: `if`
        /// data: node_and_node
        ///    0: condition
        ///    1: then_expr
        @"if",
        /// if cond { ... } else b
        /// if cond then a else b
        ///
        /// main_token: `if`
        /// data: node_and_extra
        ///    node: condition
        ///    extra: IfElse
        if_else,
        /// for {...}
        /// for: a
        ///
        /// A for expression with no condition, loops forever until a break.
        ///
        /// main_token: `for`
        /// data: node
        forever,
        /// for cond {...}
        /// for cond: a
        ///
        /// A for expression with a condition
        ///
        /// main_token: `for`
        /// data: node_and_node
        ///    0: the condition
        ///    1: the body
        for_cond,
        /// for cond {...} else {...}
        ///
        /// A for expression with a condition and else
        ///
        /// main_token: `for`
        /// data: node_and_extra
        ///    node: condition
        ///    extra: ForCondElse
        for_cond_else,
        /// for cond; post {...} else {...}
        ///
        /// A for expression with a pre and post statement
        ///
        /// main_token: `for`
        /// data: node_and_extra
        ///    node: condition
        ///    extra: For
        @"for",
        /// namespace { ... }
        ///
        /// A namespace expression.
        ///
        /// main_token: `{`
        /// data: extra_range
        ///    points to the declarations
        namespace,
        /// { field1 = a, field2 = b }
        ///
        /// An array initialisation expression.
        ///
        /// main_token: `{`
        /// data: extra_range
        ///    points to a []Node.Index of the expressions
        struct_init,
        /// { a, b }
        ///
        /// An array initialisation expression.
        ///
        /// main_token: `{`
        /// data: extra_range
        ///    points to a []Node.Index of the expressions
        array_init,
        /// &{ field1 A, field2 B, ... }
        ///
        /// A struct type expression.
        ///
        /// main_token: `&`
        /// data: extra_range
        ///    points to a []Node.Index of the type expressions
        struct_type,
        /// |{ variant1 A, variant2 B, ... }
        ///
        /// A union type expression.
        ///
        /// main_token: `|`
        /// data: extra_range
        ///    points to a []Node.Index of the type expressions
        union_type,
        /// &(A, B, ...)
        ///
        /// A tuple type expression.
        ///
        /// main_token: `&`
        /// data: extra_range
        ///    points to a []Node.Index of the type expressions
        tuple_type,
    };

    pub const Data = union {
        node: Index,
        opt: OptionalIndex,
        node_and_node: struct { Index, Index },
        node_and_opt: struct { Index, OptionalIndex },
        node_and_extra: struct {
            node: Index,
            extra: ExtraIndex,
        },
        extra_range: ExtraRange,
    };

    pub const Index = enum(u32) {
        root = 0,
        _,

        pub fn toOptional(index: Index) OptionalIndex {
            return @fromBackingInt(@backingInt(index));
        }
    };

    pub const OptionalIndex = enum(u32) {
        root = 0,
        none = std.math.maxInt(u32),
        _,

        pub fn toOptional(optional: OptionalIndex) ?Index {
            if (optional == .none) return null;
            return @fromBackingInt(@backingInt(optional));
        }

        pub fn fromOptional(value: ?Index) OptionalIndex {
            if (value) |index| return index.toOptional();
            return .none;
        }
    };

    pub const Param = struct {
        ident: TokenIndex,
        type: Node.Index,
    };

    pub const IfElse = struct {
        then_expr: Node.Index,
        else_expr: Node.Index,
    };

    pub const ForCondElse = struct {
        body: Node.Index,
        @"else": Node.Index,
    };

    pub const For = struct {
        body: Node.Index,
        /// an assignExpr
        post: Node.Index,
        @"else": Node.OptionalIndex,
    };
};

pub fn getNode(s: *const Ast, node: Node.Index) Node {
    return s.nodes.get(@backingInt(node));
}

pub fn tokenTag(s: *const Ast, token: TokenIndex) Token.Tag {
    return s.tokens.items(.tag)[token];
}

pub fn tokenSpan(s: *const Ast, token: TokenIndex) Span {
    return s.tokens.items(.loc)[token];
}

pub fn tokenString(s: *const Ast, token: TokenIndex) []const u8 {
    const tok = s.tokens.get(token);
    return s.source[tok.loc.start..tok.loc.end];
}

pub fn nodeSpan(s: *const Ast, node: Node.Index) Span {
    if (node == .root) return .{ .start = 0, .end = 0 };
    const data = s.getNode(node);
    return s.tokenSpan(data.main_token);
}

/// returns the `Span` of the first line of an inner `Span`
pub fn getLine(s: *const Ast, span: Span) Span {
    var line_start = span.start;
    var line_end = span.start;
    while (line_start > 0 and s.source[line_start - 1] != '\n') line_start -= 1;
    while (line_end < s.source.len and s.source[line_end] != '\n') line_end += 1;

    return .{ .start = line_start, .end = line_end };
}

/// counts the number of newlines in a span
pub fn countLines(s: *const Ast, span: Span) usize {
    var count: usize = 0;
    for (s.source[span.start..span.end]) |c| {
        if (c == '\n') count += 1;
    }
    return count;
}

pub fn extraData(s: *const Ast, extra: ExtraIndex, comptime T: type) T {
    const info = @typeInfo(T).@"struct";
    var result: T = undefined;
    inline for (info.field_names, info.field_types, 0..) |field_name, field_type, i| {
        @field(result, field_name) = switch (field_type) {
            Node.Index,
            Node.OptionalIndex,
            ExtraIndex,
            => @fromBackingInt(@intCast(s.extra_data[@backingInt(extra) + i])),
            TokenIndex => s.extra_data[@backingInt(extra) + i],
            else => @compileError("unexpected field type: " ++ @typeName(field_type)),
        };
    }
    return result;
}

pub fn extraDataSlice(s: Ast, range: ExtraRange, comptime T: type) []const T {
    return @ptrCast(s.extra_data[@backingInt(range.start)..@backingInt(range.end)]);
}

pub fn parse(
    gpa: Allocator,
    source: [:0]const u8,
    diagnostics: *Diagnostics,
) Parser.Error!Ast {
    var tokens: TokenList = .empty;

    errdefer {
        tokens.deinit(gpa);
    }

    var lexer: Lexer = .init(source);
    while (true) {
        const token = lexer.next();
        try tokens.append(gpa, token);

        if (token.tag == .eof) break;
    }

    var parser: Parser = .{
        .source = source,
        .gpa = gpa,
        .tokens = tokens.toOwnedSlice(),
        .nodes = .empty,
        .tok_i = 0,
        .extra_data = .empty,
        .scratch = .empty,
        .diagnostics = diagnostics,
    };

    defer {
        parser.scratch.deinit(gpa);
    }

    const result = parser.parseRoot();
    var ast: Ast = .{
        .source = source,
        .nodes = parser.nodes.toOwnedSlice(),
        .tokens = parser.tokens,
        .extra_data = try parser.extra_data.toOwnedSlice(gpa),
    };

    errdefer {
        ast.nodes.deinit(gpa);
        ast.tokens.deinit(gpa);
        gpa.free(ast.extra_data);
    }

    try result;

    return ast;
}

pub fn deinit(s: *Ast, gpa: std.mem.Allocator) void {
    gpa.free(s.extra_data);
    s.tokens.deinit(gpa);
    s.nodes.deinit(gpa);
}
