//! This file generates the C Header files from `src/c.zig` to `include/vacite.h`
//! TODO: get the type sizes accurate on 32-bit systems

const std = @import("std");
const c = @import("c_api");

const TypeEntry = struct { type, []const u8 };
const empty_type_map = struct {
    pub fn get(comptime _: type) ?[]const u8 {
        return null;
    }
};

fn TypeStringMap(comptime entries: []const TypeEntry) type {
    // Catch duplicate types at compile time.
    comptime {
        for (entries, 0..) |a, i| {
            for (entries[i + 1 ..]) |b| {
                if (a.@"0" == b.@"0") {
                    @compileError("duplicate type in TypeMap: " ++ @typeName(a.T));
                }
            }
        }
    }

    return struct {
        pub fn get(comptime T: type) ?[]const u8 {
            inline for (entries) |entry| {
                if (entry.@"0" == T) return entry.@"1";
            }
            return null;
        }
    };
}

pub fn typeFmt(
    comptime T: type,
    comptime TypeMap: type,
    inner_decl: []const u8,
    arena: std.mem.Allocator,
) TypeFmt(TypeMap, T) {
    return .{
        .inner_decl = inner_decl,
        .arena = arena,
    };
}

fn TypeFmt(comptime TypeMap: type, comptime T: type) type {
    return struct {
        inner_decl: []const u8,
        arena: std.mem.Allocator,

        pub fn format(fmt: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
            fmt.print(writer) catch return error.WriteFailed;
        }

        fn printAtomicType(fmt: @This(), type_name: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            if (fmt.inner_decl.len == 0) {
                try writer.writeAll(type_name);
                return;
            }
            try writer.print("{s} {s}", .{ type_name, fmt.inner_decl });
        }

        fn print(fmt: @This(), writer: *std.Io.Writer) error{ OutOfMemory, WriteFailed }!void {
            switch (T) {
                usize => try fmt.printAtomicType("size_t", writer),
                isize => try fmt.printAtomicType("ptrdiff_t", writer),
                c_char => try fmt.printAtomicType("char", writer),
                c_int => try fmt.printAtomicType("int", writer),
                anyopaque => try fmt.printAtomicType("void", writer),
                else => {
                    const type_info = @typeInfo(T);
                    switch (type_info) {
                        .int => |int| {
                            try writer.print("{s}int{d}_t {s}", .{
                                if (int.signedness == .signed) "" else "u",
                                int.bits,
                                fmt.inner_decl,
                            });
                            return;
                        },
                        .pointer => |pointer| {
                            try typeFmt(pointer.child, TypeMap, try fmt.arena.print("{s}*{s}", .{
                                if (pointer.attrs.@"const" and @typeInfo(pointer.child) != .@"fn") "const " else "",
                                fmt.inner_decl,
                            }), fmt.arena).format(writer);
                        },
                        .@"fn" => |func| {
                            try writer.print("{f} ({s})(", .{
                                typeFmt(func.return_type.?, TypeMap, "", fmt.arena),
                                fmt.inner_decl,
                            });

                            inline for (func.param_types, 0..) |param_type, i| {
                                if (i > 0) try writer.writeAll(", ");
                                try typeFmt(param_type.?, TypeMap, "", fmt.arena).format(writer);
                            }
                            try writer.writeByte(')');
                        },
                        else => try fmt.printAtomicType((TypeMap.get(T) orelse @typeName(T)), writer),
                    }
                },
            }
        }
    };
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const file = try std.Io.Dir.cwd().createFile(init.io, "include/vacite.h", .{});

    var writer_buf: [256]u8 = undefined;
    var file_writer = file.writer(init.io, &writer_buf);
    defer file_writer.flush() catch {};

    const writer = &file_writer.interface;

    try writer.writeAll(
        \\#ifndef VACITE_H
        \\#define VACITE_H
        \\
        \\#include <stdint.h>
        \\#include <stddef.h>
        \\#include <stdbool.h>
        \\
        \\#define vac_STR(cstr) (vac_String){.len = sizeof("" cstr "")-1, .ptr = cstr}
        \\#define vac_ZSTR(cstr) (vac_ZString){.len = sizeof("" cstr "")-1, .ptr = cstr}
        \\
    );

    var ast = try std.zig.Ast.parse(init.gpa, @embedFile("c_api"), .{});
    defer ast.deinit(init.gpa);
    const decl_names = @typeInfo(c).@"struct".decl_names;

    var decls_map: std.StringHashMap(std.zig.Ast.Node.Index) = .init(init.gpa);
    defer decls_map.deinit();

    for (ast.rootDecls()) |node| {
        switch (ast.nodeTag(node)) {
            .fn_decl,
            .global_var_decl,
            .local_var_decl,
            .simple_var_decl,
            => try decls_map.put(ast.tokenSlice(ast.nodeMainToken(node) + 1), node),
            else => {},
        }
    }

    const type_map = blk: {
        comptime var entries: []const TypeEntry = &.{};

        inline for (decl_names) |decl_name| {
            const decl = @field(c, decl_name);
            if (@TypeOf(decl) != type) continue;
            const type_info = @typeInfo(decl);

            const name = "vac_" ++ decl_name;
            entries = entries ++ .{.{ decl, name }};

            const decl_node = decls_map.get(decl_name).?;

            const first_tok = ast.firstToken(decl_node);
            var doc_start = first_tok;

            while (doc_start > 0 and ast.tokenTag(doc_start - 1) == .doc_comment) doc_start -= 1;
            for (doc_start..first_tok) |doc_comment| {
                const doc_str = ast.tokenSlice(@intCast(doc_comment));
                try writer.print("\n//{s}", .{doc_str["///".len..]});
            }

            if (type_info == .@"enum") {
                try writer.print("\ntypedef enum {s} : {f}{{\n", .{
                    name,
                    typeFmt(type_info.@"enum".tag_type, empty_type_map, "", arena),
                });
                inline for (
                    type_info.@"enum".field_names,
                    type_info.@"enum".field_values,
                    0..,
                ) |field_name, field_value, i| {
                    if (i > 0) try writer.writeAll(",\n");
                    try writer.print("    vac_{s} = {d}", .{ field_name, field_value });
                }
                try writer.print("\n}} {s};\n", .{name});
                continue;
            }

            if (type_info != .@"struct" or type_info.@"struct".layout != .@"extern") {
                try writer.print("\ntypedef {f};\n", .{
                    typeFmt(decl, empty_type_map, name, arena),
                });
                continue;
            }

            try writer.print("\ntypedef struct {s} {{\n", .{name});

            if (std.mem.startsWith(u8, @typeName(decl), "c.ToCType(")) {
                try writer.print("    alignas({d}) uint8_t raw[{d}];\n", .{ @alignOf(decl), @sizeOf(decl) });
            } else {
                const struct_info = type_info.@"struct";
                inline for (
                    struct_info.field_names,
                    struct_info.field_types,
                ) |field_name, field_type| {
                    try writer.print("    {f};\n", .{typeFmt(
                        field_type,
                        empty_type_map,
                        field_name,
                        arena,
                    )});
                }
            }
            try writer.print("}} {s};\n", .{name});
        }

        break :blk TypeStringMap(entries);
    };

    inline for (@typeInfo(c).@"struct".decl_names) |decl_name| {
        const decl = @field(c, decl_name);
        if (@TypeOf(decl) == type) continue;

        const type_info = @typeInfo(@TypeOf(decl));
        if (type_info != .@"fn") continue;

        const decl_node = decls_map.get(decl_name).?;
        std.debug.assert(ast.nodeTag(decl_node) == .fn_decl);
        const fn_proto_node = ast.nodeData(decl_node).node_and_node.@"0";
        var buf: [1]std.zig.Ast.Node.Index = undefined;
        const fn_proto = ast.fullFnProto(&buf, fn_proto_node).?;

        const first_tok = ast.firstToken(decl_node);
        var doc_start = first_tok;

        while (doc_start > 0 and ast.tokenTag(doc_start - 1) == .doc_comment) doc_start -= 1;
        for (doc_start..first_tok) |doc_comment| {
            const doc_str = ast.tokenSlice(@intCast(doc_comment));
            try writer.print("\n//{s}", .{doc_str["///".len..]});
        }

        try writer.print("\n{f} {s}(", .{
            typeFmt(type_info.@"fn".return_type.?, type_map, "", arena),
            decl_name,
        });

        var it = fn_proto.iterate(&ast);
        inline for (type_info.@"fn".param_types, 0..) |param_type, i| {
            const param = it.next().?;
            if (i > 0) try writer.writeAll(", ");
            try typeFmt(param_type.?, type_map, if (param.name_token) |name_token| ast.tokenSlice(name_token) else "", arena).format(writer);
        }

        try writer.writeAll(");\n");
    }

    try writer.writeAll("\n#endif\n");

    return 0;
}
