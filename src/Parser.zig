const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const Ast = @import("Ast.zig");
const TokenIndex = Ast.TokenIndex;
const Node = Ast.Node;
const ExtraIndex = Ast.ExtraIndex;
const ExtraRange = Ast.ExtraRange;
const Diagnostics = @import("Diagnostics.zig");
const Lexer = @import("Lexer.zig");
const Token = Lexer.Token;
const Span = Lexer.Span;

const Parser = @This();
gpa: Allocator,
source: [:0]const u8,
tokens: Ast.TokenList.Slice,
scratch: std.ArrayList(Node.Index),
extra_data: std.ArrayList(u32),
tok_i: TokenIndex,
nodes: Ast.NodeList,
diagnostics: *Diagnostics,

pub const TokenSet = struct {
    const BackingInt = @Int(.unsigned, blk: {
        const type_info = @typeInfo(Token.Tag).@"enum";
        break :blk type_info.field_names.len;
    });

    set: BackingInt,

    pub fn init(tags: []const Token.Tag) TokenSet {
        var acc: TokenSet = .{ .set = 0 };
        for (tags) |tag| {
            acc.set |= 1 << @backingInt(tag);
        }
        return acc;
    }

    pub fn contains(set: TokenSet, needle: Token.Tag) bool {
        return set.set & (@as(BackingInt, @intCast(1)) << @backingInt(needle)) > 0;
    }
};

const tok_sets = struct {
    pub const decl_start: TokenSet = .init(&.{ .keyword_let, .keyword_func });
    pub const expr_start: TokenSet = .init(&.{
        .identifier,
        .int_literal,
        .string_literal,
        .keyword_if,
        .keyword_for,
    });
};

pub const Error = error{ParseError} || Allocator.Error;

fn failError(p: *Parser, data: Diagnostics.Diagnostic.Data, span: Span) Error {
    @branchHint(.cold);
    try p.resilientError(data, span);
    return error.ParseError;
}

fn failToken(p: *Parser, data: Diagnostics.Diagnostic.Data, tok_i: TokenIndex) Error {
    @branchHint(.cold);
    return p.failError(data, p.tokenSpan(tok_i));
}

/// only returns error.ParseError if the current token is `.eof`
fn resilientError(p: *Parser, data: Diagnostics.Diagnostic.Data, span: Span) Error!void {
    @branchHint(.cold);
    try p.diagnostics.errors.append(p.gpa, .{
        .span = span,
        .data = data,
    });
    if (p.tokenTag(p.tok_i) == .eof) return error.ParseError;
}

pub fn parseRoot(p: *Parser) Error!void {
    try p.nodes.append(p.gpa, .{
        .data = .{ .node = @fromBackingInt(@intCast(0)) },
        .main_token = p.tok_i,
        .kind = .root,
    });

    const decls = try p.parseContainerMembers();
    p.nodes.items(.data)[0] = .{ .extra_range = decls };
}

fn nextToken(p: *Parser) TokenIndex {
    const result = p.tok_i;
    p.tok_i += 1;
    return result;
}

fn tokenTag(p: *const Parser, tok: TokenIndex) Token.Tag {
    return p.tokens.get(tok).tag;
}

fn tokenSpan(p: *const Parser, tok: TokenIndex) Span {
    return p.tokens.get(tok).loc;
}

fn expectToken(p: *Parser, expected: Lexer.Token.Tag) Error!TokenIndex {
    if (p.tokens.get(p.tok_i).tag != expected) {
        return p.failToken(.{ .expected_token = .{
            .expected = expected,
            .unexpected = p.tokenTag(p.tok_i),
        } }, p.tok_i);
    }
    return p.nextToken();
}

fn eatToken(p: *Parser, expected: Token.Tag) ?TokenIndex {
    if (p.tokenTag(p.tok_i) != expected) return null;
    return p.nextToken();
}

fn eatTokens(p: *Parser, tokens: []const Token.Tag) ?TokenIndex {
    const next_tokens = p.tokens.items(.tag)[p.tok_i..];
    if (!std.mem.startsWith(Token.Tag, next_tokens, tokens)) return null;
    const result = p.tok_i;
    p.tok_i += @intCast(tokens.len);
    return result;
}

fn expectClosingToken(p: *Parser, closing: Token.Tag, prev: TokenIndex) Error!TokenIndex {
    return p.eatToken(closing) orelse return p.failToken(.{ .expected_closing = .{
        .expected = closing,
        .prev = prev,
    } }, p.tok_i);
}

fn addNode(p: *Parser, elem: Ast.Node) Allocator.Error!Node.Index {
    const result: Node.Index = @fromBackingInt(@intCast(p.nodes.len));
    try p.nodes.append(p.gpa, elem);
    return result;
}

fn reserveNode(p: *Parser) Allocator.Error!usize {
    try p.nodes.resize(p.gpa, p.nodes.len + 1);
    return p.nodes.len - 1;
}

fn setNode(p: *Parser, idx: usize, node: Node) Node.Index {
    p.nodes.set(idx, node);
    return @fromBackingInt(@intCast(idx));
}

fn currentExtraIndex(p: *Parser) ExtraIndex {
    return @fromBackingInt(@intCast(p.extra_data.items.len));
}

fn addExtraStruct(p: *Parser, value: anytype) Allocator.Error!ExtraIndex {
    const type_info = @typeInfo(@TypeOf(value)).@"struct";

    const result = p.extra_data.items.len;

    inline for (type_info.field_names) |field_name| {
        _ = try p.addExtra(@field(value, field_name));
    }

    return @fromBackingInt(@intCast(result));
}

fn addExtra(p: *Parser, value: anytype) Allocator.Error!ExtraIndex {
    const extra: u32 = switch (@TypeOf(value)) {
        ExtraIndex,
        Node.Index,
        Node.OptionalIndex,
        => @backingInt(value),
        TokenIndex,
        => value,
        else => @compileError("not acceptable type for extra"),
    };

    try p.extra_data.append(p.gpa, extra);
    return @fromBackingInt(@intCast(p.extra_data.items.len - 1));
}

fn listToSpan(p: *Parser, nodes: []const Node.Index) Allocator.Error!ExtraRange {
    try p.extra_data.appendSlice(p.gpa, @ptrCast(nodes));
    return .{
        .start = @fromBackingInt(@intCast(p.extra_data.items.len - nodes.len)),
        .end = @fromBackingInt(@intCast(p.extra_data.items.len)),
    };
}

fn parseContainerMembers(p: *Parser) Error!ExtraRange {
    const scratch_top = p.scratch.items.len;
    defer p.scratch.shrinkRetainingCapacity(scratch_top);

    while (true) {
        const node = switch (p.tokenTag(p.tok_i)) {
            .keyword_func,
            .keyword_extern,
            .keyword_let,
            .keyword_var,
            => try p.parseDecl(),
            .eof, .r_brace => break,
            else => return p.failToken(.{ .expected_decl = p.tokenTag(p.tok_i) }, p.tok_i),
        };

        if (p.tokenTag(p.tok_i) == .semicolon or p.tokenTag(p.tok_i - 1) != .r_brace) {
            _ = p.eatToken(.semicolon) orelse {
                const tok_span = p.tokenSpan(p.tok_i - 1);
                const err_span: Span = .{
                    .start = tok_span.end,
                    .end = tok_span.end,
                };

                return p.failError(.{ .expected_token = .{
                    .unexpected = p.tokenTag(p.tok_i),
                    .expected = .semicolon,
                } }, err_span);
            };
        }

        try p.scratch.append(p.gpa, node);
    }

    return p.listToSpan(p.scratch.items[scratch_top..]);
}

fn parseDecl(p: *Parser) Error!Node.Index {
    switch (p.tokenTag(p.tok_i)) {
        .keyword_extern,
        .keyword_func,
        => return p.parseFuncDecl(),
        .keyword_let,
        .keyword_var,
        => return p.parseVarDecl(),
        else => {
            return p.failToken(.{ .expected_decl = p.tokenTag(p.tok_i) }, p.tok_i);
        },
    }
}

fn parseVarDecl(p: *Parser) Error!Node.Index {
    const decl_token = p.nextToken();
    assert(p.tokenTag(decl_token) == .keyword_let or p.tokenTag(decl_token) == .keyword_var);

    _ = try p.expectToken(.identifier);

    var type_expr: Node.OptionalIndex = .none;

    if (p.tokenTag(p.tok_i) != .equal) {
        type_expr = .fromOptional(try p.parseTypeExpr());
    }

    _ = try p.expectToken(.equal);
    const initial_value = try p.expectExpr();

    return p.addNode(.{
        .kind = .var_decl,
        .main_token = decl_token,
        .data = .{ .node_and_opt = .{ initial_value, type_expr } },
    });
}

fn parseFuncDecl(p: *Parser) Error!Node.Index {
    const maybe_extern_token = p.eatToken(.keyword_extern);
    const func_token = try p.expectToken(.keyword_func);

    const func_node_idx = try p.reserveNode();

    _ = p.eatToken(.identifier);
    const lparen_tok = try p.expectToken(.l_paren);

    const params = try p.parseParamList();

    _ = try p.expectClosingToken(.r_paren, lparen_tok);

    const return_type = try p.parseTypeExpr() orelse return p.failError(.{
        .expected_expr = p.tokenTag(p.tok_i),
    }, p.tokenSpan(p.tok_i));

    const func_proto = p.setNode(func_node_idx, .{
        .kind = .func_proto,
        .main_token = func_token,
        .data = .{ .node_and_extra = .{
            .node = return_type,
            .extra = try p.addExtraStruct(params),
        } },
    });

    if (maybe_extern_token) |extern_token| {
        const block = try p.parseBlock();
        if (block != null) {
            const block_token = p.nodes.items(.main_token)[@backingInt(block.?)];
            try p.resilientError(
                .{ .direct_msg = "Extern functions cannot have a body" },
                p.tokenSpan(block_token),
            );
        }
        return p.addNode(.{
            .kind = .extern_func_decl,
            .main_token = extern_token,
            .data = .{ .node = func_proto },
        });
    }

    const block = try p.parseBlock() orelse return p.failToken(
        .{ .expected_token = .{
            .unexpected = p.tokenTag(p.tok_i),
            .expected = .l_brace,
        } },
        p.tok_i,
    );

    return p.addNode(.{
        .main_token = func_token,
        .data = .{ .node_and_node = .{
            func_proto,
            block,
        } },
        .kind = .func_decl,
    });
}

fn parseParamList(p: *Parser) Error!ExtraRange {
    const scratch_top = p.scratch.items.len;
    defer p.scratch.shrinkRetainingCapacity(scratch_top);

    while (true) {
        switch (p.tokenTag(p.tok_i)) {
            .eof, .r_paren => break,
            else => {},
        }

        _ = try p.expectToken(.identifier);
        const type_node = try p.expectTypeExpr();

        if (p.tokenTag(p.tok_i) != .r_paren) {
            _ = try p.expectToken(.comma);
        }

        try p.scratch.append(p.gpa, type_node);
    }

    return p.listToSpan(p.scratch.items[scratch_top..]);
}

const OperInfo = struct {
    prec: Prec,

    const Prec = enum(u8) {
        bottom,

        comparison,
        arithmetic_sum,
        arithmetic_prod,

        top,

        pub fn cmp(lhs: Prec, rhs: Prec) std.math.Order {
            return std.math.order(@backingInt(lhs), @backingInt(rhs));
        }
    };
};

const oper_table = std.enums.directEnumArrayDefault(Token.Tag, OperInfo, .{ .prec = .bottom }, 0, .{
    .plus = .{ .prec = .arithmetic_sum },
    .minus = .{ .prec = .arithmetic_sum },
    .asterisk = .{ .prec = .arithmetic_prod },
    .slash = .{ .prec = .arithmetic_prod },
    .equal_equal = .{ .prec = .comparison },
    .l_arrow = .{ .prec = .comparison },
    .l_arrow_equal = .{ .prec = .comparison },
    .r_arrow = .{ .prec = .comparison },
    .r_arrow_equal = .{ .prec = .comparison },
});

fn expectAssignExpr(p: *Parser) Error!Node.Index {
    const lhs = try p.expectExpr();
    switch (p.tokenTag(p.tok_i)) {
        .equal,
        .plus_equal,
        .minus_equal,
        .asterisk_equal,
        .slash_equal,
        => {
            const op = p.nextToken();
            const rhs = try p.expectExpr();
            return p.addNode(.{
                .main_token = op,
                .kind = .assign_op,
                .data = .{ .node_and_node = .{ lhs, rhs } },
            });
        },
        else => return lhs,
    }
}

fn expectExpr(p: *Parser) Error!Node.Index {
    return try p.parseExpr() orelse return p.failToken(
        .{ .expected_expr = p.tokenTag(p.tok_i) },
        p.tok_i,
    );
}

fn parseExpr(p: *Parser) Error!?Node.Index {
    return p.parseExprPrecedence(.bottom);
}

fn parseExprPrecedence(p: *Parser, min_prec: OperInfo.Prec) Error!?Node.Index {
    var node = try p.parsePrefixExpr() orelse return null;

    while (true) {
        const tok_tag = p.tokenTag(p.tok_i);
        const info = oper_table[@backingInt(tok_tag)];

        const rel = info.prec.cmp(min_prec);

        if (rel == .lt or rel == .eq) break;

        const oper_token = p.nextToken();

        const rhs = try p.parseExprPrecedence(info.prec) orelse return null;

        node = try p.addNode(.{
            .kind = .infix_op,
            .main_token = oper_token,
            .data = .{ .node_and_node = .{ node, rhs } },
        });
    }

    return node;
}

fn parsePrefixExpr(p: *Parser) Error!?Node.Index {
    switch (p.tokenTag(p.tok_i)) {
        .minus,
        .bang,
        => {},
        else => return p.parsePrimaryExpr(),
    }

    return try p.addNode(.{
        .main_token = p.nextToken(),
        .kind = .prefix_op,
        .data = .{ .node = try p.expectPrefixExpr() },
    });
}

fn expectPrefixExpr(p: *Parser) Error!Node.Index {
    return try p.parsePrefixExpr() orelse return p.failToken(.{ .expected_expr = p.tokenTag(p.tok_i) }, p.tok_i);
}

fn parsePrimaryExpr(p: *Parser) Error!?Node.Index {
    return switch (p.tokenTag(p.tok_i)) {
        .keyword_return => try p.addNode(.{
            .main_token = p.nextToken(),
            .kind = .@"return",
            .data = .{ .opt = .fromOptional(try p.parseExpr()) },
        }),
        else => p.parseTypeExpr(),
    };
}

fn expectTypeExpr(p: *Parser) Error!Node.Index {
    return try p.parseTypeExpr() orelse return p.failToken(
        .{ .expected_expr = p.tokenTag(p.tok_i) },
        p.tok_i,
    );
}

fn parseTypeExpr(p: *Parser) Error!?Node.Index {
    return p.parseSuffixExpr();
}

fn parseSuffixExpr(p: *Parser) Error!?Node.Index {
    var operand = try p.parsePrimaryTypeExpr() orelse return null;
    while (true) {
        const expr = switch (p.tokenTag(p.tok_i)) {
            .l_brack => @panic("index not implemented yet"),
            .l_paren => blk: {
                const token = p.tok_i;

                const exprs = try p.parseFuncCallList();
                const extra = try p.addExtraStruct(exprs);

                break :blk try p.addNode(.{
                    .data = .{ .node_and_extra = .{
                        .node = operand,
                        .extra = extra,
                    } },
                    .kind = .func_call,
                    .main_token = token,
                });
            },
            .period => blk: {
                const period_token = p.nextToken();
                const next_token = p.tokenTag(p.tok_i);
                switch (next_token) {
                    .identifier => {
                        p.tok_i += 1;
                        break :blk try p.addNode(.{
                            .main_token = period_token,
                            .kind = .member_access,
                            .data = .{ .node = operand },
                        });
                    },
                    else => return p.failError(.{ .expected_after_period = next_token }, p.tokenSpan(p.tok_i)),
                }
            },
            else => break,
        };

        operand = expr;
    }

    return operand;
}

fn parseFuncCallList(p: *Parser) Error!ExtraRange {
    _ = p.eatToken(.l_paren);

    const scratch_top = p.scratch.items.len;
    defer p.scratch.shrinkRetainingCapacity(scratch_top);

    while (p.tokenTag(p.tok_i) != .r_paren and p.tokenTag(p.tok_i) != .eof) {
        try p.scratch.append(p.gpa, try p.parseExpr() orelse return error.ParseError);

        if (p.tokenTag(p.tok_i) != .r_paren) _ = try p.expectToken(.comma);
    }

    _ = try p.expectToken(.r_paren);
    return try p.listToSpan(p.scratch.items[scratch_top..]);
}

fn parsePrimaryTypeExpr(p: *Parser) Error!?Node.Index {
    const node_kind: Node.Kind = switch (p.tokenTag(p.tok_i)) {
        .identifier => .identifier,
        .int_literal => .int_literal,
        .string_literal => .string_literal,
        .l_paren => {
            const l_paren_tok = p.nextToken();

            const expr = try p.parseExpr() orelse return p.failToken(
                .{ .expected_expr = p.tokenTag(p.tok_i) },
                p.tok_i,
            );
            _ = try p.expectClosingToken(.r_paren, l_paren_tok);
            return expr;
        },
        .l_brace => return try p.parseLBraceExpr(),
        .keyword_if => return try p.parseIfExpr(),
        .keyword_for => return try p.parseForExpr(),
        .keyword_namespace => return try p.expectNamespaceExpr(),
        else => return null,
    };

    return try p.addNode(.{
        .main_token = p.nextToken(),
        .kind = node_kind,
        .data = undefined,
    });
}

/// parses an expression of form { a, b } or { a = x, b = y }, and not a namespace
fn parseLBraceExpr(p: *Parser) Error!Node.Index {
    const lbrace_token = p.eatToken(.l_brace) orelse unreachable;

    const scratch_top = p.scratch.items.len;
    defer p.scratch.shrinkRetainingCapacity(scratch_top);

    const expr = try p.reserveNode();

    if (p.eatTokens(&.{ .identifier, .equal })) |_| {
        try p.scratch.append(p.gpa, try p.expectTypeExpr());
        while (true) {
            switch (p.tokenTag(p.tok_i)) {
                .comma => p.tok_i += 1,
                .r_brace => {
                    p.tok_i += 1;
                    break;
                },
                else => _ = try p.expectClosingToken(.r_brace, lbrace_token),
            }
            if (p.eatToken(.r_brace)) |_| break;
            if (p.eatTokens(&.{ .identifier, .equal }) == null) return p.failToken(
                .{ .direct_msg = "Expected field initialiser" },
                p.tok_i,
            );
            try p.scratch.append(p.gpa, try p.expectTypeExpr());
        }

        return p.setNode(expr, .{
            .kind = .struct_init,
            .main_token = lbrace_token,
            .data = .{ .extra_range = try p.listToSpan(p.scratch.items[scratch_top..]) },
        });
    }

    while (true) {
        switch (p.tokenTag(p.tok_i)) {
            .comma => p.tok_i += 1,
            .r_brace => {
                p.tok_i += 1;
                break;
            },
            else => _ = try p.expectClosingToken(.r_brace, lbrace_token),
        }
        if (p.eatToken(.r_brace)) |_| break;
        try p.scratch.append(p.gpa, try p.expectTypeExpr());
    }

    return p.setNode(expr, .{
        .kind = .array_init,
        .main_token = lbrace_token,
        .data = .{ .extra_range = try p.listToSpan(p.scratch.items[scratch_top..]) },
    });
}

fn expectNamespaceExpr(p: *Parser) Error!Node.Index {
    const namespace_token = p.eatToken(.keyword_namespace) orelse unreachable;
    const lbrace_token = try p.expectToken(.l_brace);

    const node = try p.reserveNode();
    const decls = try p.parseContainerMembers();

    _ = try p.expectClosingToken(.r_brace, lbrace_token);

    return p.setNode(node, .{
        .main_token = namespace_token,
        .kind = .namespace,
        .data = .{ .extra_range = decls },
    });
}

/// parses the `: expr` or `{...}` of an `if`, `for` or `case`
/// e.g `if cond: expr` or `for cond {...}`
fn parseControlBody(p: *Parser) Error!Node.Index {
    const colon_or_lbrace = p.tokenTag(p.tok_i);
    if (colon_or_lbrace == .l_brace) {
        return try p.parseBlock() orelse unreachable;
    } else {
        _ = try p.expectToken(.colon);
        return try p.expectAssignExpr();
    }
}

fn parseIfExpr(p: *Parser) Error!?Node.Index {
    const if_tok = p.eatToken(.keyword_if) orelse return null;
    const cond_expr = try p.expectExpr();

    const then_expr = try p.parseControlBody();

    _ = p.eatToken(.keyword_else) orelse {
        return try p.addNode(.{
            .main_token = if_tok,
            .kind = .@"if",
            .data = .{ .node_and_node = .{ cond_expr, then_expr } },
        });
    };

    const else_expr = try p.parseControlBody();

    return try p.addNode(.{
        .main_token = if_tok,
        .kind = .if_else,
        .data = .{ .node_and_extra = .{
            .node = cond_expr,
            .extra = try p.addExtraStruct(Node.IfElse{
                .then_expr = then_expr,
                .else_expr = else_expr,
            }),
        } },
    });
}

fn parseBlock(p: *Parser) Error!?Node.Index {
    const start_token = p.eatToken(.l_brace) orelse return null;

    const scratch_top = p.scratch.items.len;
    defer p.scratch.shrinkRetainingCapacity(scratch_top);

    while (true) {
        const node = switch (p.tokenTag(p.tok_i)) {
            .r_brace => break,
            .keyword_let,
            .keyword_var,
            => try p.parseVarDecl(),
            .eof => return p.failToken(.{ .expected_closing = .{
                .expected = .r_brace,
                .prev = start_token,
            } }, p.tok_i),
            else => try p.expectAssignExpr(),
        };

        try p.scratch.append(p.gpa, node);

        if (p.tokenTag(p.tok_i) == .semicolon or p.tokenTag(p.tok_i - 1) != .r_brace) {
            _ = p.eatToken(.semicolon) orelse {
                const tok_span = p.tokenSpan(p.tok_i - 1);
                const err_span: Span = .{
                    .start = tok_span.end,
                    .end = tok_span.end,
                };

                return p.failError(.{ .expected_token = .{
                    .unexpected = p.tokenTag(p.tok_i),
                    .expected = .semicolon,
                } }, err_span);
            };
        }
    }

    _ = try p.expectToken(.r_brace);

    return try p.addNode(.{
        .kind = .block,
        .main_token = start_token,
        .data = .{ .extra_range = try p.listToSpan(p.scratch.items[scratch_top..]) },
    });
}

fn parseForExpr(p: *Parser) Error!Node.Index {
    const for_token = p.eatToken(.keyword_for) orelse unreachable;

    if (p.tokenTag(p.tok_i) == .l_brace or p.tokenTag(p.tok_i) == .colon) {
        const body = try p.parseControlBody();
        return p.addNode(.{
            .kind = .forever,
            .main_token = for_token,
            .data = .{ .node = body },
        });
    }

    const cond = try p.expectExpr();

    const maybe_post_expr: ?Node.Index =
        if (p.eatToken(.semicolon)) |_|
            try p.expectAssignExpr()
        else
            null;

    const body = try p.parseControlBody();

    const maybe_else_body: ?Node.Index = if (p.eatToken(.keyword_else)) |_|
        try p.parseControlBody()
    else
        null;

    if (maybe_post_expr) |post_expr| {
        return p.addNode(.{
            .main_token = for_token,
            .kind = .@"for",
            .data = .{ .node_and_extra = .{
                .node = cond,
                .extra = try p.addExtraStruct(Node.For{
                    .body = body,
                    .post = post_expr,
                    .@"else" = .fromOptional(maybe_else_body),
                }),
            } },
        });
    }

    if (maybe_else_body) |else_body| {
        return p.addNode(.{
            .main_token = for_token,
            .kind = .for_cond_else,
            .data = .{ .node_and_extra = .{
                .node = cond,
                .extra = try p.addExtraStruct(Node.ForCondElse{
                    .body = body,
                    .@"else" = else_body,
                }),
            } },
        });
    }

    return p.addNode(.{
        .main_token = for_token,
        .kind = .for_cond,
        .data = .{ .node_and_node = .{
            .@"0" = cond,
            .@"1" = body,
        } },
    });
}
