#ifndef VACITE_H
#define VACITE_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#define vac_STR(cstr) (vac_String){.len = sizeof("" cstr "")-1, .ptr = cstr}
#define vac_ZSTR(cstr) (vac_ZString){.len = sizeof("" cstr "")-1, .ptr = cstr}

// Used for the compilation pipeline of a Vacite program.
typedef struct vac_Compile {
    alignas(8) uint8_t raw[360];
} vac_Compile;

// Used for reporting diagnostics during Vacite compilation.
typedef struct vac_Diagnostics {
    alignas(8) uint8_t raw[72];
} vac_Diagnostics;

// Stores the data of a declared symbol.
typedef struct vac_Symbol {
    alignas(4) uint8_t raw[24];
} vac_Symbol;

// The bytecode virtual machine.
typedef struct vac_Vm {
    alignas(8) uint8_t raw[136];
} vac_Vm;

// A runtime value in a `vac_Vm`.
typedef struct vac_Value {
    alignas(8) uint8_t raw[8];
} vac_Value;

// A function a function contained in `vac_Vm`.
typedef struct vac_Func {
    alignas(8) uint8_t raw[24];
} vac_Func;

// Represents a reference to a type during compilation.
typedef uint32_t vac_Type;

// A string storing its length and is not guaranteed to be null terminated.
typedef struct vac_String {
    size_t len;
    char const *ptr;
} vac_String;

// A null terminated string storing its length.
typedef struct vac_ZString {
    size_t len;
    char const *ptr;
} vac_ZString;

typedef enum vac_BuiltinTypes : uint32_t {
    vac_Type_INT = 0,
    vac_Type_REAL = 1,
    vac_Type_BOOL = 2,
    vac_Type_STR = 3,
    vac_Type_TYPE = 4,
    vac_Type_VOID = 5,
    vac_Type_NORETURN = 6
} vac_BuiltinTypes;

// A possible result of some `vac_` functions.
typedef enum vac_Error : uint8_t {
    vac_OK = 0,
    vac_PARSE_ERROR = 1,
    vac_SEMA_ERROR = 2
} vac_Error;

// Initialises an instance of a `vac_Diagnostics`.
void vac_diags_init(vac_Diagnostics *out);

// Deinitialises `vac_Diagnostics`
void vac_diags_deinit(vac_Diagnostics *diags);

// Prints the diagnostics in `diags`
void vac_diags_print(vac_Diagnostics *diags, vac_Compile *c);

// Initialises the `out` `vac_Compile` parameter, with the `diags` diagnostics.
void vac_init(vac_Diagnostics *diags, vac_Compile *out);

// Deinitialises and frees memory of a `vac_Compile`.
void vac_deinit(vac_Compile *c);

// Parses a `vac_ZString` as Vacite source code.
//
// Errors:
//  - vac_PARSE_ERROR: an error occured during the parsing.
vac_Error vac_parse(vac_Compile *c, vac_ZString source);

// Returns a `vac_Symbol` with the `out` parameter, emitting an error if the symbol
// does not exist.
void vac_expect_symbol(vac_Compile *c, vac_String symbol, vac_Symbol *out);

// Expects a symbol to be a function of type `(params) -> ret_type`, emitting an
// error if it is not, returning a `vac_Func`.
vac_Func vac_expect_func(vac_Compile *c, vac_Symbol symbol, uint32_t ret_type, uint32_t num_of_params, uint32_t const *params);

// Links a function symbol to a C function, emitting an error if it is not a function
// like the `vac_expect_func` function.
//
// The `ctx` parameter is a pointer that will be passed to the linked function,
// allowing you to pass and modify arbitrary data in the linked function.
void vac_link_func(vac_Compile *c, vac_Symbol symbol, void (*func_to_link)(vac_Vm *, void *), void *ctx, uint32_t ret_type, uint32_t num_of_params, uint32_t const *params);

// Gets a symbol, and if it exists, returns `true`, else returns `false`.
bool vac_get_symbol(vac_Compile *c, vac_String symbol, vac_Symbol *out);

// Takes a `vac_Compile` and converts it to a `vac_Vm`. The `vac_Compile` is recommended
// to be deinitialised after running this function.
//
// Errors:
//  - vac_SEMA_ERROR: an error occured during semantic analysis.
vac_Error vac_to_bytecode(vac_Compile *c, vac_Vm *out);

// Gets the currently executing function's parameter's value.
//
// `param_idx`: which parameter to access, 0 indexed.
// `params_count`: the number of parameters the function has.
vac_Value vac_vm_get_param(vac_Vm *vm, int32_t param_idx, int32_t params_count);

// Returns a `vac_String`, assuming `value` is a string.
vac_String vac_vm_read_str(vac_Vm *vm, vac_Value value);

// Runs a `vac_Vm`, given an entry function `start_fn`.
void vac_vm_run(vac_Vm *vm, vac_Func start_fn);

// Deinitialises a `vac_Vm` instance.
void vac_vm_deinit(vac_Vm *vm);

#endif
