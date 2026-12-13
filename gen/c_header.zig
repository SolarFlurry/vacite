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

pub fn typeFmt(comptime T: type, comptime TypeMap: type) TypeFmt {
    return .{ .T = T, .TypeMap = TypeMap };
}

const TypeFmt = struct {
    TypeMap: type,
    T: type,

    pub fn format(comptime fmt: TypeFmt, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const T = fmt.T;

        switch (T) {
            usize => try writer.writeAll("size_t"),
            isize => try writer.writeAll("ptrdiff_t"),
            c_char => try writer.writeAll("char"),
            c_int => try writer.writeAll("int"),
            else => {
                const type_info = @typeInfo(T);
                switch (type_info) {
                    .int => |int| {
                        try writer.print("{s}int{d}_t", .{
                            if (int.signedness == .signed) "" else "u",
                            int.bits,
                        });
                        return;
                    },
                    .bool => try writer.writeAll("bool"),
                    .pointer => |pointer| {
                        if (pointer.attrs.@"const") try writer.writeAll("const ");
                        try writer.print("{f}*", .{typeFmt(pointer.child, fmt.TypeMap)});
                    },
                    else => try writer.writeAll(fmt.TypeMap.get(T) orelse @typeName(T)),
                }
            },
        }
    }
};

pub fn main(init: std.process.Init) !u8 {
    const file = try std.Io.Dir.cwd().createFile(init.io, "include/vacite.h", .{});

    var writer_buf: [256]u8 = undefined;
    var file_writer = file.writer(init.io, &writer_buf);
    defer file_writer.flush() catch {};

    const writer = &file_writer.interface;

    try writer.writeAll(
        \\#ifndef VACITE_H
        \\#define VACITE_H
        \\
        \\#include <stdlib.h>
        \\
        \\#define vac_STR(cstr) (vac_String){.len = sizeof(cstr)-1, .ptr = cstr}
        \\
    );

    const decl_names = @typeInfo(c).@"struct".decl_names;

    const type_map = blk: {
        comptime var entries: []const TypeEntry = &.{};

        inline for (decl_names) |decl_name| {
            const decl = @field(c, decl_name);
            if (@TypeOf(decl) != type) continue;
            const type_info = @typeInfo(decl);

            const name = "vac_" ++ decl_name;
            entries = entries ++ .{.{ decl, name }};

            if (type_info == .@"enum") {
                try writer.print("\ntypedef enum {s} : {f} {{\n", .{
                    name,
                    typeFmt(type_info.@"enum".tag_type, empty_type_map),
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
                try writer.print("\ntypedef {f} {s};\n", .{
                    typeFmt(decl, empty_type_map),
                    name,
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
                    try writer.print("    {f} {s};\n", .{ typeFmt(field_type, empty_type_map), field_name });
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

        try writer.print("\n{f} {s}(", .{
            typeFmt(type_info.@"fn".return_type.?, type_map),
            decl_name,
        });

        inline for (type_info.@"fn".param_types, 0..) |param_type, i| {
            if (i > 0) try writer.writeAll(", ");
            try typeFmt(param_type.?, type_map).format(writer);
        }

        try writer.writeAll(");\n");
    }

    try writer.writeAll("\n#endif\n");

    return 0;
}
