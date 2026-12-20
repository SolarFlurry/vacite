# Vacite

A statically typed compile-time analysed scripting and config language, inspired by Lua and Zig.

## Why statically typed?

Most scripting languages are dynamically typed, with no way to enforce static typing. Dynamic types
are the default, and it takes effort to specify types, such as having to use comments in Lua. This
is a huge footgun, as almost always you will know exactly the shape of your data.

Vacite attempts to fix this with an approach similar to TypeScript, as well as all systems
languages, where all values have to have a definite type.

This removes a huge number of bugs, as type errors are now checked at compile time, and not at
runtime where bugs could go unidentified easily. This also has the side effect of making the
language more performant, as types do not need to be constantly checked during runtime.

## Quickstart

```sh
# fetch the Vacite library
zig fetch --save git+https://github.com/SolarFlurry/vacite.git
```

### Zig API

Add this to the `build.zig`:

```zig
const vacite = b.dependency("vacite", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("vacite", vacite.module("vacite"));
```

Further documentation on the API here: TODO

### C API

Add the following to the `build.zig`:

```zig
const vacite = b.dependency("vacite", .{ .target = target, .optimize = optimize });

const vacite_lib = b.addLibrary(.{
    .name = "vacite",
    .root_module = vacite.module("c"),
});
exe.root_module.linkLibrary(vacite_lib);

exe.root_module.addCSourceFiles(.{
    .files = &.{ ... },
    .flags = &.{"-std=c23"},
});
```

Make sure `vacite.h` is in the include path.

Minimal working example:

```c
#include <vacite.h>
#include <stdio.h>

void builtin_print(vac_Vm *vm, void*) {
    vac_Value arg0 = vac_vm_get_param(vm, 0, 1);
    vac_String string = vac_vm_read_str(vm, arg0);
    printf("%.*s", (int)string.len, string.ptr);
}

int main() {
    // Initialise compiler and diagnostics
    vac_Diagnostics diags;
    vac_Compile c;
    vac_diags_init(&diags);
    vac_init(&diags, &c);

    // Parse source code
    if (vac_parse(&c, vac_ZSTR(
        "extern func print(text str) void;\n"
        "func main() void { print(\"Hello, World!\n\")}\n"
    )) != vac_OK) goto fail;

    // Link builtin functions and bind entry point
    vac_Symbol print_sym;
    if (vac_get_symbol(&c, vac_STR("print"), &print_sym)) {
        vac_link_func(&c, print_sym, builtin_print, NULL, vac_Type_VOID, 1, (vac_Type[]){vac_Type_STR});
    }
    vac_Symbol main_sym;
    vac_expect_symbol(&c, vac_STR("main"), &main_sym);
    vac_Func main_func = vac_expect_func(&c, main_sym, vac_Type_VOID, 0, NULL);

    // Compile to bytecode
    vac_Vm vm;
    if (vac_to_bytecode(&c, &vm) != vac_OK) goto fail;
    vac_deinit(&c);
    vac_diags_deinit(&diags);

    // Execute the bytecode
    vac_vm_run(&vm, main_func);
    vac_vm_deinit(&vm);
    return 0;

fail:
    vac_diags_print(&diags, &c);
    vac_deinit(&c);
    vac_diags_deinit(&diags);
    return 1;
}
```

## Building from source

Dependencies:
- [Zig](https://ziglang.org) toolchain v0.17.x

Clone this repository locally, then build:

```sh
git clone https://github.com/SolarFlurry/vacite.git
zig build
```

The output will be in `zig-out/bin/vacite`

To build with release:

```sh
zig build --release=fast
```

Start with the [language overview](./docs/overview.md).
