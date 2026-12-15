const std = @import("std");
const vacite = @import("vacite");

const Ast = vacite.Ast;
const Node = Ast.Node;
const print = vacite.pretty_print.print;

pub fn debugAst(s: *const Ast) std.Io.Writer.Error!void {
    const root_node = s.nodes.get(0);
    const decls = s.extraDataSlice(root_node.data.extra_range, Node.Index);

    var buffer: [64]u8 = undefined;
    const debug_writer = std.debug.lockStderr(&buffer);
    defer std.debug.unlockStderr();
    const writer = &debug_writer.file_writer.interface;

    try writer.writeByte('\n');

    for (decls) |decl| {
        try printNode(s, writer, decl, 0);
    }
}

pub fn debugTokens(s: *const Ast) std.Io.Writer.Error!void {
    var buffer: [64]u8 = undefined;
    const debug_writer = std.debug.lockStderr(&buffer);
    defer std.debug.unlockStderr();
    const writer = &debug_writer.file_writer.interface;

    for (0..s.tokens.len) |i| {
        const token = s.tokens.get(i);

        try print(
            writer,
            "<d>.<0c>{s}<0> ->> <y>'{s}'<0>\n",
            .{ @tagName(token.tag), s.source[token.loc.start..token.loc.end] },
        );
    }
}

fn printNode(s: *const Ast, writer: *std.Io.Writer, node_i: Node.Index, indent: u32) std.Io.Writer.Error!void {
    const tab = "  ";

    const node = s.getNode(node_i);
    const data = node.data;

    try writer.splatBytesAll(tab, indent);
    try print(writer, "<d>.<0c>{s}<0>", .{@tagName(node.kind)});

    switch (node.kind) {
        .root => unreachable,
        .infix_op, .assign_op => {
            try print(writer, " <y>'{s}'<0>:\n", .{s.tokenString(node.main_token)});
            try printNode(s, writer, data.node_and_node.@"0", indent + 1);
            try printNode(s, writer, data.node_and_node.@"1", indent + 1);
        },
        .prefix_op => {
            try print(writer, " <y>'{s}'<0>:\n", .{s.tokenString(node.main_token)});
            try printNode(s, writer, data.node, indent + 1);
        },
        .int_literal => {
            const str = s.tokenString(node.main_token);
            try print(writer, " <r>{s}<0>\n", .{str});
        },
        .string_literal => {
            const str = s.tokenString(node.main_token);
            try print(writer, " <g>\"{s}\"<0>\n", .{str});
        },
        .var_decl => {
            const ident = s.tokens.get(node.main_token + 1);
            try print(writer, " `{s}`:\n", .{s.source[ident.loc.start..ident.loc.end]});
            try printNode(s, writer, data.node_and_opt.@"0", indent + 1);
        },
        .@"return" => {
            if (data.opt.toOptional()) |return_expr| {
                try writer.writeAll(":\n");
                try printNode(s, writer, return_expr, indent + 1);
                return;
            }
            try writer.writeByte('\n');
        },
        .@"if" => {
            try writer.writeAll(":\n");
            try printNode(s, writer, data.node_and_node.@"0", indent + 1);
            try printNode(s, writer, data.node_and_node.@"1", indent + 1);
        },
        .if_else => {
            try writer.writeAll(":\n");

            const if_else = s.extraData(data.node_and_extra.extra, Node.IfElse);

            try printNode(s, writer, data.node_and_extra.node, indent + 1);
            try printNode(s, writer, if_else.then_expr, indent + 1);
            try printNode(s, writer, if_else.else_expr, indent + 1);
        },
        .block => {
            try writer.writeAll(":\n");
            const stmts = s.extraDataSlice(data.extra_range, Node.Index);
            for (stmts) |stmt| {
                try printNode(s, writer, stmt, indent + 1);
            }
        },
        .func_proto => {
            try print(writer, ":\n", .{});
            var tok_i = node.main_token + 3;
            for (s.extraDataSlice(s.extraData(
                data.node_and_extra.extra,
                Ast.ExtraRange,
            ), Node.Index)) |param_type| {
                try writer.splatBytesAll(tab, indent + 1);
                try print(writer, "<d>.<0b>param<0> `{s}`:\n", .{s.tokenString(tok_i)});
                try printNode(s, writer, param_type, indent + 2);

                while (true) {
                    switch (s.tokenTag(tok_i)) {
                        .eof, .r_paren, .comma => break,
                        else => {},
                    }
                    tok_i += 1;
                }

                tok_i += 1;
            }

            try printNode(s, writer, data.node_and_extra.node, indent + 1);
        },
        .func_decl => {
            try print(writer, " `{s}`:\n", .{s.tokenString(node.main_token + 1)});
            try printNode(s, writer, data.node_and_node.@"0", indent + 1);
            try printNode(s, writer, data.node_and_node.@"1", indent + 1);
        },
        .extern_func_decl => {
            try print(writer, " `{s}`:\n", .{s.tokenString(node.main_token + 2)});
            try printNode(s, writer, data.node, indent + 1);
        },
        .func_call => {
            try print(writer, ":\n", .{});
            try printNode(s, writer, data.node_and_extra.node, indent + 1);
            for (s.extraDataSlice(s.extraData(
                data.node_and_extra.extra,
                Ast.ExtraRange,
            ), Node.Index)) |arg| {
                try printNode(s, writer, arg, indent + 1);
            }
        },
        .identifier => {
            const ident = s.tokens.get(node.main_token);
            try print(writer, " `{s}`\n", .{s.source[ident.loc.start..ident.loc.end]});
        },
        .forever => {
            try print(writer, ":\n", .{});
            try printNode(s, writer, data.node, indent + 1);
        },
        .for_cond => {
            try print(writer, ":\n", .{});
            try printNode(s, writer, data.node_and_node.@"0", indent + 1);
            try printNode(s, writer, data.node_and_node.@"1", indent + 1);
        },
        .@"for" => {
            const for_data = s.extraData(data.node_and_extra.extra, Node.For);

            try print(writer, ":\n", .{});
            try printNode(s, writer, data.node_and_extra.node, indent + 1);
            try printNode(s, writer, for_data.body, indent + 1);
            try printNode(s, writer, for_data.post, indent + 1);
            if (for_data.@"else".toOptional()) |else_expr| {
                try printNode(s, writer, else_expr, indent + 1);
            }
        },
        .struct_type => {
            try print(writer, ":\n", .{});
            const decls = s.extraDataSlice(data.extra_range, Node.Index);
            for (decls) |decl| {
                try printNode(s, writer, decl, indent + 1);
            }
        },
        else => try writer.writeByte('\n'),
    }
}
