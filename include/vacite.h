#ifndef VACITE_H
#define VACITE_H

#include <stdlib.h>

#define vac_STR(cstr) (vac_String){.len = sizeof("" cstr "")-1, .ptr = cstr}
#define vac_ZSTR(cstr) (vac_ZString){.len = sizeof("" cstr "")-1, .ptr = cstr}

typedef struct vac_Compile {
    alignas(8) uint8_t raw[360];
} vac_Compile;

typedef struct vac_Diagnostics {
    alignas(8) uint8_t raw[72];
} vac_Diagnostics;

typedef struct vac_Symbol {
    alignas(8) uint8_t raw[48];
} vac_Symbol;

typedef struct vac_Vm {
    alignas(8) uint8_t raw[136];
} vac_Vm;

typedef struct vac_Value {
    alignas(8) uint8_t raw[8];
} vac_Value;

typedef struct vac_Func {
    alignas(8) uint8_t raw[16];
} vac_Func;

typedef uint32_t vac_Type;

typedef struct vac_String {
    size_t len;
    char const *ptr;
} vac_String;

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

typedef enum vac_Error : uint8_t {
    vac_OK = 0,
    vac_PARSE_ERROR = 1,
    vac_SEMA_ERROR = 2
} vac_Error;

void vac_diags_init(vac_Diagnostics *);

void vac_diags_deinit(vac_Diagnostics *);

void vac_diags_print(vac_Diagnostics *, vac_Compile *);

void vac_init(vac_Diagnostics *, vac_Compile *);

void vac_deinit(vac_Compile *);

vac_Error vac_parse(vac_Compile *, vac_ZString);

void vac_expect_symbol(vac_Compile *, vac_String, vac_Symbol *);

vac_Func vac_expect_func(vac_Compile *, vac_Symbol, uint32_t , uint32_t , uint32_t const *);

void vac_link_func(vac_Compile *, vac_Symbol, void (*)(vac_Vm *), uint32_t , uint32_t , uint32_t const *);

bool vac_get_symbol(vac_Compile *, vac_String, vac_Symbol *);

vac_Error vac_to_bytecode(vac_Compile *, vac_Vm *);

vac_Value vac_vm_get_param(vac_Vm *, int32_t , int32_t );

vac_String vac_vm_read_str(vac_Vm *, vac_Value);

void vac_vm_run(vac_Vm *, vac_Func);

void vac_vm_deinit(vac_Vm *);

#endif
