const std = @import("std");

const Ast = @import("Ast.zig");
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;
const Compile = @import("Compile.zig");
const Symbol = Compile.Symbol;
const Type = Compile.Type;
const Lexer = @import("Lexer.zig");
const Token = Lexer.Token;
const Span = Lexer.Span;
const pretty_print = @import("pretty_print.zig");
const print = pretty_print.print;
const printA = pretty_print.allocPrint;

const Diagnostics = @This();
errors: std.MultiArrayList(Diagnostic),
warnings: std.MultiArrayList(Diagnostic),
arena: std.heap.ArenaAllocator,

pub fn init() Diagnostics {
    return .{
        .arena = .init(std.heap.page_allocator),
        .errors = .empty,
        .warnings = .empty,
    };
}

pub fn deinit(s: *Diagnostics, gpa: std.mem.Allocator) void {
    s.errors.deinit(gpa);
    s.warnings.deinit(gpa);
    s.arena.deinit();
}

fn tokenString(ast: *const Ast, tok: Ast.TokenIndex) []const u8 {
    if (ast.tokenTag(tok) == .eof) return "\x1b[3;34m(eof)\x1b[0;33m";
    return ast.tokenString(tok);
}

pub const Diagnostic = struct {
    span: Span,
    data: Data,

    pub const Kind = enum {
        @"error",
        warning,
    };

    pub const Label = struct {
        message: []const u8,
        span: Span,
    };

    pub const Data = union(enum(u8)) {
        direct_msg: []const u8,
        unexpected_token: Ast.TokenIndex,
        expected_token: struct {
            unexpected: Token.Tag,
            expected: Token.Tag,
        },
        expected_expr: Token.Tag,
        expected_decl: Token.Tag,
        expected_closing: struct {
            expected: Token.Tag,
            prev: TokenIndex,
        },
        expected_after_period: Token.Tag,
        incompatible_op_types: struct {
            lhs: Node.Index,
            lhs_type: Type.Ref,
            rhs: Node.Index,
            rhs_type: Type.Ref,
        },
        incompatible_return_types: struct {
            expected: Type.Ref,
            return_type_node: Node.Index,
            found: Type.Ref,
        },
        incompatible_if_branch_types: struct {
            then: Node.Index,
            then_type: Type.Ref,
            @"else": Node.Index,
            else_type: Type.Ref,
        },
        expected_type: struct {
            expected: Type.Ref,
            found: Type.Ref,
        },
        expected_type_because: struct {
            expected: Type.Ref,
            because: Node.Index,
            found: Type.Ref,
        },
        expected_fn_type: struct {
            found: Type.Ref,
        },
        name_defined_multiple_times: struct {
            name_tok: TokenIndex,
            prev_def: Node.OptionalIndex,
        },
        non_void_implicit_return: struct {
            return_type_node: Node.Index,
            return_type: Type.Ref,
        },
        expected_n_args: struct {
            expected: u32,
            found: u32,
        },
        unused_expr_result: struct {
            unused_expr_type: Type.Ref,
        },
        undeclared_ident: TokenIndex,
        assign_to_constant: struct {
            variable_token: TokenIndex,
            decl_node: Node.OptionalIndex,
        },
        unlinked_extern_func: Node.Index,
    };

    pub fn write(
        s: *const Diagnostic,
        arena: std.mem.Allocator,
        c: *const Compile,
        writer: *std.Io.Writer,
        kind: Diagnostic.Kind,
    ) error{ WriteFailed, OutOfMemory }!void {
        const ast = &c.ast;

        var labels_buffer: [4]Label = undefined;
        var labels: std.ArrayList(Label) = .initBuffer(&labels_buffer);

        const g: pretty_print.Graphic = switch (kind) {
            .@"error" => .red,
            .warning => .yellow,
        };

        switch (kind) {
            .@"error" => try print(writer, "<!B>[Error]<0> ", .{g}),
            .warning => try print(writer, "<!B>[Warning]<0> ", .{g}),
        }

        switch (s.data) {
            .direct_msg => |d| try print(writer, "{s}\n", .{d}),
            .unexpected_token => |d| try print(writer, "Unexpected <y>'{s}'<0>\n", .{tokenString(ast, d)}),
            .expected_token => |d| try print(writer, "Expected {s}, got {s}\n", .{ d.expected.describe(), d.unexpected.describe() }),
            .expected_expr => |d| try print(writer, "Expected an expression, got {s}\n", .{d.describe()}),
            .expected_decl => |d| try print(writer, "Expected a declaration, got {s}\n", .{d.describe()}),
            .expected_after_period => |d| try print(writer, "Expected an identifier, got {s}\n", .{d.describe()}),
            .expected_closing => |d| {
                try print(writer, "Expected matching closing {s}\n", .{d.expected.describe()});

                labels.appendAssumeCapacity(.{
                    .message = try arena.print("Expected {s} here", .{d.expected.describe()}),
                    .span = s.span,
                });

                labels.appendAssumeCapacity(.{
                    .message = try arena.print("The previous matching {s}", .{ast.tokenTag(d.prev).describe()}),
                    .span = ast.tokenSpan(d.prev),
                });
            },
            .incompatible_op_types => |d| {
                const lhs_type_fmt = d.lhs_type.fmt(c);
                const rhs_type_fmt = d.rhs_type.fmt(c);

                try print(writer, "Incompatible types <!>{f}<0> and <!>{f}<0>\n", .{ g, lhs_type_fmt, g, rhs_type_fmt });

                const lhs_span = ast.nodeSpan(d.lhs);
                const rhs_span = ast.nodeSpan(d.rhs);

                labels.appendAssumeCapacity(.{
                    .message = try printA(arena, "LHS has type <!>{f}<0>", .{ g, lhs_type_fmt }),
                    .span = lhs_span,
                });

                labels.appendAssumeCapacity(.{
                    .message = try printA(arena, "RHS has type <!>{f}<0>", .{ g, rhs_type_fmt }),
                    .span = rhs_span,
                });
            },
            .expected_type => |d| {
                try print(writer, "Expected type <!>{f}<0>, found <!>{f}<0>\n", .{ g, d.expected.fmt(c), g, d.found.fmt(c) });

                labels.appendAssumeCapacity(.{
                    .message = try printA(arena, "This value has type <!>{f}<0>", .{ g, d.found.fmt(c) }),
                    .span = s.span,
                });
            },
            .incompatible_return_types => |d| {
                const expected_fmt = d.expected.fmt(c);
                const found_fmt = d.found.fmt(c);

                try print(writer, "Incompatible return types <!>{f}<0> and <!>{f}<0>\n", .{ g, expected_fmt, g, found_fmt });

                labels.appendAssumeCapacity(.{
                    .message = try printA(arena, "Return type is <!>{f}<0>", .{ g, expected_fmt }),
                    .span = ast.nodeSpan(d.return_type_node),
                });

                labels.appendAssumeCapacity(.{
                    .message = try printA(arena, "Return value has type <!>{f}<0>", .{ g, found_fmt }),
                    .span = s.span,
                });
            },
            .incompatible_if_branch_types => |d| {
                const then_fmt = d.then_type.fmt(c);
                const else_fmt = d.else_type.fmt(c);

                try print(writer, "`if` and `else` have incompatible types <!>{f}<0> and <!>{f}<0>\n", .{ g, then_fmt, g, else_fmt });

                labels.appendAssumeCapacity(.{
                    .message = try printA(arena, "Incompatible branches of this `if`", .{}),
                    .span = s.span,
                });

                labels.appendAssumeCapacity(.{
                    .message = try printA(arena, "`if` branch has type <!>{f}<0>", .{ g, then_fmt }),
                    .span = ast.nodeSpan(d.then),
                });

                labels.appendAssumeCapacity(.{
                    .message = try printA(arena, "`else` branch has type <!>{f}<0>", .{ g, else_fmt }),
                    .span = ast.nodeSpan(d.@"else"),
                });
            },
            .expected_type_because => |d| {
                const expected_fmt = d.expected.fmt(c);
                const found_fmt = d.found.fmt(c);

                try print(writer, "Expected type <!>{f}<0>, found <!>{f}<0>\n", .{ g, expected_fmt, g, found_fmt });

                labels.appendAssumeCapacity(.{
                    .message = try printA(arena, "Expected <!>{f}<0> due to this", .{ g, expected_fmt }),
                    .span = ast.nodeSpan(d.because),
                });

                labels.appendAssumeCapacity(.{
                    .message = try printA(arena, "This has type <!>{f}<0>", .{ g, found_fmt }),
                    .span = s.span,
                });
            },
            .expected_fn_type => |d| {
                const found_fmt = d.found.fmt(c);

                try print(writer, "Expected a function, got value of type <!>{f}<0>\n", .{ g, found_fmt });

                labels.appendAssumeCapacity(.{
                    .message = try printA(arena, "Value has type <!>{f}<0>", .{ g, found_fmt }),
                    .span = s.span,
                });
            },
            .name_defined_multiple_times => |d| {
                const ident = ast.tokenString(d.name_tok);

                try print(writer, "Name <!>`{s}`<0> defined multiple times\n", .{ g, ident });

                if (d.prev_def.toOptional()) |prev_def| {
                    labels.appendAssumeCapacity(.{
                        .message = "First defined here",
                        .span = ast.nodeSpan(prev_def),
                    });
                }
                labels.appendAssumeCapacity(.{
                    .message = "Defined here again",
                    .span = s.span,
                });
            },
            .non_void_implicit_return => |d| {
                const return_type_fmt = d.return_type.fmt(c);
                try print(writer, "Function with non-void return type <!>{f}<0> implicitly returns\n", .{ g, return_type_fmt });

                labels.appendAssumeCapacity(.{
                    .message = try printA(arena, "Return type is <!>{f}<0>", .{ g, return_type_fmt }),
                    .span = ast.nodeSpan(d.return_type_node),
                });
                labels.appendAssumeCapacity(.{
                    .message = "Function declared here",
                    .span = s.span,
                });
            },
            .expected_n_args => |d| {
                try print(writer, "Expected <!>{d}<0> argument{s}, found <!>{d}<0>\n", .{
                    g,
                    d.expected,
                    if (d.expected != 1) "s" else "",
                    g,
                    d.found,
                });

                labels.appendAssumeCapacity(.{
                    .message = try printA(arena, "This function expects <!>{d}<0> argument{s}", .{
                        g,
                        d.expected,
                        if (d.expected != 1) "s" else "",
                    }),
                    .span = s.span,
                });
            },
            .unused_expr_result => |d| try print(writer, "Unused result of expression of type <!>{f}<0>\n", .{ g, d.unused_expr_type.fmt(c) }),
            .undeclared_ident => |d| try print(writer, "Use of undeclared identifier <!>{s}<0>\n", .{ g, c.ast.tokenString(d) }),
            .assign_to_constant => |d| {
                try print(writer, "Cannot assign to constant variable\n", .{});

                labels.appendAssumeCapacity(.{
                    .message = try printA(arena, "Assignment to constant variable <!>{s}<0>", .{
                        g, ast.tokenString(d.variable_token),
                    }),
                    .span = s.span,
                });

                if (d.decl_node.toOptional()) |decl_node| {
                    labels.appendAssumeCapacity(.{
                        .message = "Variable declared here",
                        .span = ast.nodeSpan(decl_node),
                    });
                }
            },
            .unlinked_extern_func => {
                try print(writer, "An extern func is unlinked\n", .{});

                labels.appendAssumeCapacity(.{
                    .message = "Function declared here",
                    .span = s.span,
                });
            },
        }

        if (labels.items.len == 0) {
            labels.appendAssumeCapacity(.{
                .span = s.span,
                .message = if (kind == .@"error") "Error occurred here" else "Warning occurred here",
            });
        }

        std.mem.sort(Label, labels.items, {}, struct {
            pub fn inner(_: void, a: Label, b: Label) bool {
                return a.span.start < b.span.start;
            }
        }.inner);

        // find the largest line of the labels
        var largest_line: usize = 0;
        for (labels.items) |label| {
            const line_span = ast.getLine(label.span);
            const line_num = std.mem.countScalar(u8, ast.source[0..line_span.start], '\n') + 1;
            if (line_num > largest_line) largest_line = line_num;
        }

        const diag_line_span = ast.getLine(s.span);
        const diag_line_num = std.mem.countScalar(u8, ast.source[0..diag_line_span.start], '\n') + 1;
        const diag_column_num = s.span.start - diag_line_span.start + 1;
        const num_of_digits = std.math.log10_int(largest_line) + 1;

        try print(writer, "<d>", .{});
        for (0..num_of_digits + 2) |_| try writer.writeAll("─");

        try print(writer, "┬┄<0> <b>{s}:{d}:{d}<0>\n", .{
            "program",
            diag_line_num,
            diag_column_num,
        });

        // An example diagnostic:
        //
        //[Error] Incompatible return types int and str
        //────┬┄ program.vac:27:8
        // 19 │ /// This function computes the `n`th Fibonacci number
        //    │ ──────────────────────────┬──────────────────────────
        //    │                           ╰┄ This doc comment is evil
        // 20 │ func fib(n int) int {
        //    │                 ─┬─
        //    ┆                  ╰┄ Return type is int
        // 27 │ return "42";
        //    │        ─┬──
        //    │         ╰┄ Return value has type str

        var i: usize = 0;
        while (i < labels.items.len) {
            const label = labels.items[i];

            // calculate label metadata
            const group_line_span = ast.getLine(label.span);

            var group_end = i + 1;
            while (group_end < labels.items.len) : (group_end += 1) {
                const line_span = ast.getLine(labels.items[group_end].span);
                if (group_line_span.start != line_span.start) break;
            }

            const is_last_group = group_end == labels.items.len;

            const group = labels.items[i..group_end];

            const group_line = std.mem.countScalar(u8, ast.source[0..group_line_span.start], '\n') + 1;
            const group_line_digits = std.math.log10_int(group_line);

            for (0..num_of_digits - group_line_digits) |_| try writer.writeByte(' ');
            try print(writer, "{d} <d>│<0> ", .{group_line});

            // print the alternating red and white of the line source
            var cursor = group_line_span.start;
            for (group) |g_label| {
                const start = @max(g_label.span.start, cursor);
                const end = @min(@max(g_label.span.end, start), group_line_span.end);
                try writer.writeAll(ast.source[cursor..start]);
                try print(writer, "<!>{s}<0>", .{ g, ast.source[start..end] });
                cursor = end;
            }
            try print(writer, "{s}\n", .{ast.source[cursor..group_line_span.end]});

            // print all the pointers to the source
            try writer.splatByteAll(' ', num_of_digits + 2);
            try print(writer, "<d>│<0> <!>", .{g});

            var col_cursor: usize = 0;
            for (group) |g_label| {
                const col = g_label.span.start - group_line_span.start;
                const span_len = g_label.span.end - g_label.span.start;
                try writer.splatByteAll(' ', col - col_cursor);

                col_cursor += col + span_len;

                const middle = (span_len) / 2;
                if (span_len <= 1) {
                    try writer.writeAll("▲");
                } else for (0..span_len) |j| {
                    if (j == middle) {
                        try writer.writeAll("┬");
                        continue;
                    }
                    try writer.writeAll("─");
                }
            }
            try print(writer, "<0>\n", .{});

            const is_next_line_consecutive = blk: {
                if (is_last_group) break :blk true;

                const next_label_span = labels.items[group_end].span;
                const next_line = group_line + std.mem.countScalar(
                    u8,
                    ast.source[group_line_span.end..next_label_span.start],
                    '\n',
                );

                break :blk (group_line + 1 == next_line);
            };

            // print the label tails
            var k = group.len;
            while (k > 0) {
                k -= 1;

                try writer.splatByteAll(' ', num_of_digits + 2);
                if (is_next_line_consecutive) {
                    try print(writer, "<d>│<0> ", .{});
                } else {
                    try print(writer, "<d>┆<0> ", .{});
                }

                // draw vertical drops for labels to the left (0..k), then `╰┄` for label k
                var drop_col: usize = 0;
                for (0..k) |left_idx| {
                    const left_lbl = group[left_idx];
                    const left_mid = (left_lbl.span.start - group_line_span.start) +
                        ((left_lbl.span.end - left_lbl.span.start) / 2);
                    if (left_mid >= drop_col) {
                        try writer.splatByteAll(' ', left_mid - drop_col);
                        try print(writer, "<!>│<0>", .{g});
                        drop_col = left_mid + 1;
                    }
                }

                const curr_lbl = group[k];
                const curr_mid = (curr_lbl.span.start - group_line_span.start) +
                    ((curr_lbl.span.end - curr_lbl.span.start) / 2);
                if (curr_mid >= drop_col) {
                    try writer.splatByteAll(' ', curr_mid - drop_col);
                }
                try print(writer, "<!>╰┄<0> {s}\n", .{ g, curr_lbl.message });
            }

            i = group_end;
        }
    }
};

fn reportDiags(
    diags: std.MultiArrayList(Diagnostic).Slice,
    arena: std.mem.Allocator,
    writer: *std.Io.Writer,
    compile: *const Compile,
    kind: Diagnostic.Kind,
) error{ WriteFailed, OutOfMemory }!void {
    for (0..diags.len) |i| {
        const diag = diags.get(i);
        try diag.write(arena, compile, writer, kind);
        try writer.writeByte('\n');
    }
}

pub fn reportAll(s: *Diagnostics, compile: *const Compile, writer: *std.Io.Writer) error{ WriteFailed, OutOfMemory }!void {
    try reportDiags(s.errors.slice(), s.arena.allocator(), writer, compile, .@"error");
    try reportDiags(s.warnings.slice(), s.arena.allocator(), writer, compile, .warning);
}
