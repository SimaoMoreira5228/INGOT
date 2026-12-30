#ifndef INGOT_H
#define INGOT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32)
#define IG_API __declspec(dllexport)
#else
#define IG_API __attribute__((visibility("default")))
#endif

typedef struct ig_context ig_context;
typedef struct ig_module ig_module;
typedef struct ig_func ig_func;
typedef struct ig_builder ig_builder;
typedef struct ig_var ig_var;
typedef struct ig_block ig_block;
typedef struct ig_value ig_value;
typedef struct ig_type ig_type;
typedef struct ig_global ig_global;
typedef struct ig_struct ig_struct;
typedef struct ig_target ig_target;
typedef struct ig_jit ig_jit;
typedef struct ig_cache ig_cache;
typedef struct ig_session ig_session;
typedef struct ig_artifact ig_artifact;
typedef struct ig_manifest ig_manifest;
typedef struct ig_change_set ig_change_set;
typedef struct ig_sidecar_resolution ig_sidecar_resolution;

typedef enum ig_status {
    IG_OK = 0,
    IG_ERROR_INVALID_ARGUMENT = 1,
    IG_ERROR_OUT_OF_MEMORY = 2,
    IG_ERROR_VERIFY = 3,
    IG_ERROR_PARSE = 4,
    IG_ERROR_COMPILE = 5,
    IG_ERROR_TARGET = 6,
    IG_ERROR_UNSUPPORTED = 7,
    IG_ERROR_IO = 8,
    IG_ERROR_UNDEFINED_BEHAVIOR = 9,
    IG_ERROR_NOT_FOUND = 10,
    IG_ERROR_RESOURCE_LIMIT = 11,
    IG_ERROR_CANCELLED = 12
} ig_status;

typedef enum ig_uninitialized_policy {
    IG_UNINITIALIZED_REJECT = 0,
    IG_UNINITIALIZED_ZERO = 1
} ig_uninitialized_policy;

typedef enum ig_cc {
    IG_CC_C = 0,
    IG_CC_FAST = 1,
    IG_CC_COLD = 2,
    IG_CC_PRESERVE_MOST = 3,
    IG_CC_PRESERVE_NONE = 4,
    IG_CC_CUSTOM = 5,
    IG_CC_WIN64 = 6
} ig_cc;

typedef enum ig_target_arch {
    IG_TARGET_X86_64 = 0,
    IG_TARGET_AARCH64 = 1,
    IG_TARGET_RISCV64 = 2
} ig_target_arch;

typedef struct ig_callconv_desc {
    const char *name;
    ig_target_arch target;
    const char *const *args;
    size_t arg_count;
    const char *const *fp_args;
    size_t fp_arg_count;
    const char *const *returns;
    size_t return_count;
    const char *const *preserved;
    size_t preserved_count;
    uint32_t stack_align;
    int red_zone;
} ig_callconv_desc;

typedef enum ig_cmp_pred {
    IG_CMP_EQ = 0,
    IG_CMP_NE = 1,
    IG_CMP_ULT = 2,
    IG_CMP_ULE = 3,
    IG_CMP_UGT = 4,
    IG_CMP_UGE = 5,
    IG_CMP_SLT = 6,
    IG_CMP_SLE = 7,
    IG_CMP_SGT = 8,
    IG_CMP_SGE = 9,
    IG_CMP_OEQ = 10,
    IG_CMP_ONE = 11,
    IG_CMP_OLT = 12,
    IG_CMP_OLE = 13,
    IG_CMP_OGT = 14,
    IG_CMP_OGE = 15,
    IG_CMP_ORD = 16,
    IG_CMP_UNO = 17
} ig_cmp_pred;

enum {
    IG_FLAG_NSW = 1u << 0,
    IG_FLAG_NUW = 1u << 1,
    IG_FLAG_EXACT = 1u << 2,
    IG_FLAG_INBOUNDS = 1u << 3,
    IG_FLAG_NNAN = 1u << 4,
    IG_FLAG_NINF = 1u << 5,
    IG_FLAG_NSZ = 1u << 6,
    IG_FLAG_REASSOC = 1u << 7,
    IG_FLAG_CONTRACT = 1u << 8,
    IG_FLAG_ARCP = 1u << 9,
    IG_FLAG_VOLATILE = 1u << 10
};

/* NOTE: the operations work within 128-bit halves and behave as the x86 instructions they are named for. */
typedef enum ig_vector_opcode {
    IG_VECTOR_ADD_SAT_S = 0,
    IG_VECTOR_ADD_SAT_U = 1,
    IG_VECTOR_SUB_SAT_S = 2,
    IG_VECTOR_SUB_SAT_U = 3,
    IG_VECTOR_MIN_S = 4,
    IG_VECTOR_MIN_U = 5,
    IG_VECTOR_MAX_S = 6,
    IG_VECTOR_MAX_U = 7,
    IG_VECTOR_AVG_U = 8,
    IG_VECTOR_MUL_HIGH_S = 9,
    IG_VECTOR_MUL_HIGH_U = 10,
    IG_VECTOR_MUL_ROUND_S = 11,
    IG_VECTOR_SIGN = 12,
    IG_VECTOR_SHUFFLE_BYTES = 13,
    IG_VECTOR_PERMUTE = 14,
    IG_VECTOR_SHL_EACH = 15,
    IG_VECTOR_LSHR_EACH = 16,
    IG_VECTOR_ASHR_EACH = 17,
    IG_VECTOR_FMIN = 18,
    IG_VECTOR_FMAX = 19,
    IG_VECTOR_ABS = 20,
    IG_VECTOR_SQRT = 21,
    IG_VECTOR_ROUND = 22,
    IG_VECTOR_PACK_S = 23,
    IG_VECTOR_PACK_U = 24,
    IG_VECTOR_MUL_ADD_WORDS = 25,
    IG_VECTOR_MUL_ADD_BYTES = 26,
    IG_VECTOR_MUL_EVEN_S = 27,
    IG_VECTOR_MUL_EVEN_U = 28,
    IG_VECTOR_SUM_ABS_DIFF = 29,
    IG_VECTOR_SHL_ALL = 30,
    IG_VECTOR_LSHR_ALL = 31,
    IG_VECTOR_ASHR_ALL = 32,
    IG_VECTOR_EXTEND_S = 33,
    IG_VECTOR_EXTEND_U = 34,
    IG_VECTOR_CONVERT = 35,
    IG_VECTOR_CONVERT_TRUNC = 36,
    IG_VECTOR_FCOMPARE = 37,
    IG_VECTOR_MOVE_MASK = 38,
    IG_VECTOR_TEST_ZERO = 39,
    IG_VECTOR_TEST_CARRY = 40,
    /* NOTE: each 128-bit half holds the carry-less product of the two operands' low 64-bit lanes. */
    IG_VECTOR_CLMUL = 41
} ig_vector_opcode;

/* NOTE: a feature the target lacks fails the compilation. The JIT also needs the host to have it. */
enum {
    IG_FEATURE_AVX2 = 1u << 0,
    IG_FEATURE_SSSE3 = 1u << 1,
    IG_FEATURE_SSE41 = 1u << 2
};

typedef struct ig_options {
    int32_t opt_level;
    int32_t debug_info;
    int32_t init_locals_zero;
    int32_t clear_call_clobbered;
    int32_t pic;
    int32_t keep_frame_pointer;
    uint32_t features;
    int32_t optimize_size;
    int32_t no_stack_protector;
    int32_t no_cet;
    /* When set, ig_compile_object and ig_compile_object_mem append to this file what code generation
     * did and why, for `ingot explain --codegen`. x86-64 only. */
    const char *codegen_report;
} ig_options;

IG_API const char *ig_status_string(ig_status status);

IG_API ig_context *ig_context_new(void);
IG_API void ig_context_free(ig_context *ctx);

IG_API ig_module *ig_module_new(ig_context *ctx, const char *name);
typedef ig_status (*ig_body_materialize_fn)(void *user_data, ig_func *func);
IG_API ig_status ig_module_set_body_provider(
    ig_module *module,
    ig_body_materialize_fn materialize,
    void *user_data
);
IG_API ig_status ig_func_set_lazy(ig_func *func, int lazy);
IG_API ig_func *ig_func_new(
    ig_module *module,
    const char *name,
    ig_cc cc,
    ig_type **param_types,
    size_t param_count,
    ig_type *ret_type
);
IG_API ig_func *ig_func_new_custom(
    ig_module *module,
    const char *name,
    const char *convention,
    ig_type **param_types,
    size_t param_count,
    ig_type *ret_type
);
IG_API ig_status ig_module_add_callconv(ig_module *module, const ig_callconv_desc *desc);
IG_API int ig_module_has_callconv(ig_module *module, const char *name, ig_target_arch target);
IG_API ig_func *ig_module_find_func(ig_module *module, const char *name);
IG_API ig_global *ig_global_new(ig_module *module, const char *name, ig_type *ty, int is_extern);
IG_API int ig_module_add_source_file(ig_module *module, const char *path);
IG_API ig_status ig_module_verify(ig_module *module);
typedef struct ig_ct_violation {
    const char *file;
    size_t file_len;
    const char *function;
    size_t function_len;
    const char *rule;
    uint32_t line;
    uint32_t column;
} ig_ct_violation;
/* NOTE: Strings in out are owned by the module. */
IG_API ig_status ig_module_check_constant_time(ig_module *module, ig_ct_violation *out);
typedef struct ig_asm_problem {
    const char *file;
    size_t file_len;
    const char *function;
    size_t function_len;
    uint32_t line;
    uint32_t column;
    char message[161];
} ig_asm_problem;
/* NOTE: Strings in out are owned by the module. */
IG_API ig_status ig_module_check_asm(ig_module *module, ig_target *target, ig_asm_problem *out);
IG_API ig_status ig_module_add_file(ig_module *module, const char *name, uint32_t *out_file);

typedef enum ig_linkage {
    IG_LINKAGE_EXPORTED = 0,
    IG_LINKAGE_LOCAL = 1,
    IG_LINKAGE_WEAK = 2,
    IG_LINKAGE_AVAILABLE = 3
} ig_linkage;

typedef enum ig_visibility {
    IG_VISIBILITY_DEFAULT = 0,
    IG_VISIBILITY_HIDDEN = 1,
    IG_VISIBILITY_PROTECTED = 2
} ig_visibility;

IG_API ig_status ig_func_set_visibility(ig_func *func, ig_visibility visibility);
IG_API ig_status ig_global_set_visibility(ig_global *global, ig_visibility visibility);
IG_API ig_status ig_func_set_linkage(ig_func *func, ig_linkage linkage);

typedef enum ig_inlining {
    IG_INLINING_AUTOMATIC = 0,
    IG_INLINING_ALWAYS = 1,
    IG_INLINING_NEVER = 2
} ig_inlining;

/* NOTE: `IG_FEATURE_*` bits the function may use on top of those the module is compiled for. */
IG_API ig_status ig_func_set_features(ig_func *func, uint32_t features);
/* NOTE: the `IG_FEATURE_*` bits of the machine running the call. */
IG_API uint32_t ig_host_features(void);
IG_API ig_status ig_func_set_inlining(ig_func *func, ig_inlining inlining);
IG_API ig_status ig_func_set_used(ig_func *func, int used);
/* NOTE: ELF only. */
IG_API ig_status ig_func_set_section(ig_func *func, const char *name);
IG_API ig_status ig_global_set_linkage(ig_global *global, ig_linkage linkage);
IG_API ig_status ig_global_set_section(ig_global *global, const char *section);
/* NOTE: The target may be added after the alias, but must be defined by ig_module_verify. ELF only. */
IG_API ig_status ig_module_add_symbol_alias(
    ig_module *module,
    const char *name,
    const char *target,
    ig_linkage linkage,
    ig_visibility visibility);
IG_API ig_status ig_global_set_initializer(ig_global *global, const void *bytes, size_t len);
IG_API ig_status ig_global_add_reloc(ig_global *global, uint32_t offset, const char *symbol, int64_t addend);
IG_API ig_status ig_global_set_const(ig_global *global, int is_const);
IG_API ig_status ig_global_set_thread_local(ig_global *global, int is_thread_local);
IG_API ig_status ig_global_set_alignment(ig_global *global, uint32_t alignment);

IG_API ig_type *ig_type_void(ig_context *ctx);
IG_API ig_type *ig_type_int(ig_context *ctx, uint32_t bits);
IG_API ig_type *ig_type_float(ig_context *ctx, uint32_t bits);
IG_API ig_type *ig_type_bf16(ig_context *ctx);
/* NOTE: x87 values compile for x86-64 only. */
IG_API ig_type *ig_type_x87(ig_context *ctx);
IG_API ig_type *ig_type_ptr(ig_context *ctx);
IG_API ig_type *ig_type_ref(ig_context *ctx);
IG_API ig_type *ig_type_vector(ig_context *ctx, uint32_t lanes, ig_type *elem, int scalable);
IG_API ig_type *ig_type_tuple(ig_context *ctx, ig_type **elems, size_t count);

IG_API ig_builder *ig_builder_new(ig_func *func);
IG_API ig_status ig_builder_set_uninitialized_policy(ig_builder *builder, uint32_t policy);
IG_API ig_status ig_builder_set_loc(ig_builder *builder, uint32_t file, uint32_t line, uint32_t column);

/* NOTE: Debug type 0 is void. The optimizer drops variable addresses above level 0. */
typedef uint32_t ig_debug_type;

#define IG_DEBUG_TYPE_INVALID UINT32_MAX
#define IG_DEBUG_UNKNOWN_COUNT UINT64_MAX

typedef enum ig_debug_encoding {
    IG_DEBUG_SIGNED = 0,
    IG_DEBUG_UNSIGNED = 1,
    IG_DEBUG_SIGNED_CHAR = 2,
    IG_DEBUG_UNSIGNED_CHAR = 3,
    IG_DEBUG_BOOLEAN = 4,
    IG_DEBUG_FLOAT = 5,
    IG_DEBUG_UTF = 6,
    IG_DEBUG_COMPLEX_FLOAT = 7
} ig_debug_encoding;

typedef enum ig_debug_qualifier {
    IG_DEBUG_CONST = 0,
    IG_DEBUG_VOLATILE = 1,
    IG_DEBUG_RESTRICT = 2,
    IG_DEBUG_ATOMIC = 3
} ig_debug_qualifier;

typedef struct ig_debug_member {
    const char *name;
    ig_debug_type type;
    uint32_t bit_size;
    uint64_t bit_offset;
} ig_debug_member;

typedef struct ig_debug_enumerator {
    const char *name;
    int64_t value;
} ig_debug_enumerator;

typedef struct ig_debug_variable {
    const char *name;
    ig_debug_type type;
    uint32_t file;
    uint32_t line;
    uint32_t column;
    uint32_t scope;     /* NOTE: 0 is the function itself. */
    uint32_t parameter; /* NOTE: counted from 1, or 0 for a local. */
    ig_value *address;  /* NOTE: must be an alloca. */
    const char *symbol;
} ig_debug_variable;

IG_API ig_debug_type ig_debug_base_type(ig_module *module, const char *name, uint32_t size,
                                        ig_debug_encoding encoding);
IG_API ig_debug_type ig_debug_pointer_type(ig_module *module, ig_debug_type pointee);
IG_API ig_debug_type ig_debug_qualified_type(ig_module *module, ig_debug_qualifier qualifier,
                                             ig_debug_type type);
IG_API ig_debug_type ig_debug_typedef(ig_module *module, const char *name, ig_debug_type type);
IG_API ig_debug_type ig_debug_array_type(ig_module *module, ig_debug_type element, uint64_t count,
                                         int vector);
IG_API ig_debug_type ig_debug_function_type(ig_module *module, ig_debug_type result,
                                            const ig_debug_type *params, size_t count, int variadic,
                                            int prototyped);
IG_API ig_debug_type ig_debug_record_type(ig_module *module, const char *name, int is_union);
IG_API ig_status ig_debug_record_complete(ig_module *module, ig_debug_type record, uint64_t size,
                                          const ig_debug_member *members, size_t count);
IG_API ig_debug_type ig_debug_enum_type(ig_module *module, const char *name, ig_debug_type underlying,
                                        const ig_debug_enumerator *enumerators, size_t count);
IG_API ig_status ig_debug_global(ig_module *module, const char *name, ig_debug_type type, uint32_t file,
                                 uint32_t line, uint32_t column, const char *symbol);
IG_API ig_status ig_func_set_debug(ig_func *func, ig_debug_type result, uint32_t file, uint32_t line,
                                   uint32_t column, int variadic, int prototyped);
IG_API uint32_t ig_builder_debug_scope(ig_builder *builder, uint32_t parent, uint32_t file, uint32_t line,
                                       uint32_t column);
IG_API ig_status ig_builder_set_debug_scope(ig_builder *builder, uint32_t scope);
/* NOTE: While set, instructions are entry code, which a breakpoint on the function goes past. */
IG_API ig_status ig_builder_set_prologue(ig_builder *builder, int prologue);
IG_API ig_status ig_builder_debug_variable(ig_builder *builder, const ig_debug_variable *variable);
IG_API void ig_builder_at(ig_builder *builder, ig_block *block);
IG_API ig_block *ig_builder_current(ig_builder *b);
/* NOTE: Call only after the function is built and sealed. */
IG_API ig_status ig_builder_finish(ig_builder *b);
IG_API ig_block *ig_block_new(ig_builder *builder);
IG_API ig_block *ig_block_new_named(ig_builder *builder, const char *name);
IG_API ig_var *ig_builder_var(ig_builder *builder, ig_type *ty);
IG_API ig_var *ig_builder_param_var(ig_builder *builder, uint32_t index);
IG_API ig_status ig_builder_def(ig_builder *builder, ig_var *var, ig_value *value);
IG_API ig_value *ig_builder_use(ig_builder *builder, ig_var *var);
IG_API ig_status ig_builder_seal(ig_builder *builder, ig_block *block);

IG_API ig_status ig_builder_br(ig_builder *builder, ig_block *target);
IG_API ig_status ig_builder_br_args(
    ig_builder *builder,
    ig_block *target,
    ig_value **args,
    size_t arg_count
);
IG_API ig_status ig_builder_brif(
    ig_builder *builder,
    ig_value *cond,
    ig_block *then_block,
    ig_block *else_block
);
/* NOTE: values must be distinct, zero extended selector bits. */
IG_API ig_status ig_builder_switch(
    ig_builder *builder,
    ig_value *selector,
    ig_block *default_block,
    const uint64_t *values,
    ig_block *const *blocks,
    size_t case_count
);
IG_API ig_status ig_builder_brif_args(
    ig_builder *builder,
    ig_value *cond,
    ig_block *then_block,
    ig_value **then_args,
    size_t then_arg_count,
    ig_block *else_block,
    ig_value **else_args,
    size_t else_arg_count
);
IG_API ig_status ig_builder_ret(ig_builder *builder, ig_value *value);
IG_API ig_status ig_builder_ret_multi(ig_builder *builder, ig_value **values, size_t count);
IG_API ig_status ig_builder_unreachable(ig_builder *builder);

IG_API ig_value *ig_const_int(ig_builder *builder, ig_type *ty, int64_t value);
IG_API ig_value *ig_const_uint(ig_builder *builder, ig_type *ty, uint64_t value);
IG_API ig_value *ig_const_int_bytes(
    ig_builder *builder,
    ig_type *ty,
    const uint8_t *bytes,
    size_t len
);
IG_API ig_value *ig_const_float(ig_builder *builder, ig_type *ty, double value);
IG_API ig_value *ig_const_null(ig_builder *builder, ig_type *ty);

IG_API ig_value *ig_add(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_sub(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_mul(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_umulh(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_udiv(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_sdiv(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_urem(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_srem(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_and(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_or(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_xor(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_shl(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_lshr(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_ashr(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);

IG_API ig_value *ig_fadd(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_fsub(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_fmul(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_fdiv(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_fneg(ig_builder *b, ig_value *a, uint32_t flags);
IG_API ig_value *ig_fabs(ig_builder *b, ig_value *a, uint32_t flags);

IG_API ig_value *ig_icmp(ig_builder *b, ig_cmp_pred pred, ig_value *a, ig_value *c);
IG_API ig_value *ig_fcmp(ig_builder *b, ig_cmp_pred pred, ig_value *a, ig_value *c);

IG_API ig_value *ig_sext(ig_builder *b, ig_value *v, ig_type *to);
IG_API ig_value *ig_zext(ig_builder *b, ig_value *v, ig_type *to);
IG_API ig_value *ig_trunc(ig_builder *b, ig_value *v, ig_type *to);
IG_API ig_value *ig_bitcast(ig_builder *b, ig_value *v, ig_type *to);
IG_API ig_value *ig_sitofp(ig_builder *b, ig_value *v, ig_type *to);
IG_API ig_value *ig_uitofp(ig_builder *b, ig_value *v, ig_type *to);
IG_API ig_value *ig_fptosi(ig_builder *b, ig_value *v, ig_type *to);
IG_API ig_value *ig_fptoui(ig_builder *b, ig_value *v, ig_type *to);
IG_API ig_value *ig_fpext(ig_builder *b, ig_value *v, ig_type *to);
IG_API ig_value *ig_fptrunc(ig_builder *b, ig_value *v, ig_type *to);

IG_API ig_value *ig_select(ig_builder *b, ig_value *cond, ig_value *if_true, ig_value *if_false);
IG_API ig_value *ig_freeze(ig_builder *b, ig_value *v);
IG_API ig_value *ig_ptradd(ig_builder *b, ig_value *base, ig_value *offset, uint32_t flags);
IG_API ig_value *ig_ref_derive(ig_builder *b, ig_value *base, ig_value *offset);
IG_API ig_value *ig_gc_load_ref(ig_builder *b, ig_value *ptr);
IG_API ig_value *ig_gc_store_ref(ig_builder *b, ig_value *ptr, ig_value *value);
typedef struct ig_gc_strategy_desc {
    const char *name;
    const char *poll;
    const char *load_barrier;
    const char *load_flag;
    const char *store_barrier;
    const char *store_flag;
} ig_gc_strategy_desc;

IG_API ig_status ig_module_add_gc_strategy(ig_module *module, const ig_gc_strategy_desc *desc);
IG_API ig_status ig_func_set_gc_strategy(ig_func *func, const char *strategy);
IG_API ig_value *ig_global_addr(ig_builder *b, ig_global *global);
IG_API ig_value *ig_func_addr(ig_builder *b, ig_func *func);

IG_API ig_value *ig_alloca(ig_builder *b, ig_type *elem_ty, ig_value *count, uint32_t alignment);
IG_API ig_value *ig_load(
    ig_builder *b,
    ig_type *ty,
    ig_value *ptr,
    uint32_t alignment,
    uint32_t flags
);
IG_API ig_value *ig_store(
    ig_builder *b,
    ig_value *ptr,
    ig_value *value,
    uint32_t alignment,
    uint32_t flags
);

IG_API ig_value *ig_call(ig_builder *b, ig_func *callee, ig_value **args, size_t arg_count);
IG_API ig_value *ig_call_symbol(
    ig_builder *b,
    const char *symbol,
    ig_type *ret_type,
    ig_value **args,
    size_t arg_count,
    ig_cc cc
);
IG_API ig_value *ig_call_indirect(
    ig_builder *b,
    ig_value *callee,
    ig_value **args,
    size_t arg_count,
    ig_type *ret_type,
    ig_cc cc
);
IG_API ig_value *ig_call_symbol_ex(
    ig_builder *b,
    const char *symbol,
    ig_type *ret_type,
    ig_value **args,
    size_t arg_count,
    ig_cc cc,
    int tail
);
IG_API ig_value *ig_call_indirect_ex(
    ig_builder *b,
    ig_value *callee,
    ig_value **args,
    size_t arg_count,
    ig_type *ret_type,
    ig_cc cc,
    int tail
);
IG_API ig_value *ig_call_symbol_custom(
    ig_builder *b,
    const char *symbol,
    ig_type *ret_type,
    ig_value **args,
    size_t arg_count,
    const char *convention,
    int tail
);
IG_API ig_value *ig_call_indirect_custom(
    ig_builder *b,
    ig_value *callee,
    ig_value **args,
    size_t arg_count,
    ig_type *ret_type,
    const char *convention,
    int tail
);

IG_API ig_status ig_call_set_nogc(ig_builder *b, ig_value *call);
/* NOTE: Class 0 means no class, and is returned on failure. */
typedef enum ig_scope_kind {
    IG_SCOPE_ALIAS = 1,
    IG_SCOPE_NO_ALIAS = 2
} ig_scope_kind;

IG_API uint32_t ig_module_add_alias_class(ig_module *module, const char *name, uint32_t parent);
typedef enum ig_ordering {
    IG_ORDERING_RELAXED = 0,
    IG_ORDERING_ACQUIRE = 1,
    IG_ORDERING_RELEASE = 2,
    IG_ORDERING_ACQ_REL = 3,
    IG_ORDERING_SEQ_CST = 4
} ig_ordering;

typedef enum ig_rmw_op {
    IG_RMW_XCHG = 0,
    IG_RMW_ADD = 1,
    IG_RMW_SUB = 2,
    IG_RMW_AND = 3,
    IG_RMW_OR = 4,
    IG_RMW_XOR = 5
} ig_rmw_op;

/* NOTE: Atomics are 8 to 64 bits, naturally aligned; alignment 0 means natural. */
IG_API ig_value *ig_atomic_load(
    ig_builder *b,
    ig_type *ty,
    ig_value *ptr,
    ig_ordering ordering,
    uint32_t alignment
);
IG_API ig_value *ig_atomic_store(
    ig_builder *b,
    ig_value *ptr,
    ig_value *value,
    ig_ordering ordering,
    uint32_t alignment
);
IG_API ig_value *ig_atomic_rmw(
    ig_builder *b,
    ig_rmw_op op,
    ig_value *ptr,
    ig_value *value,
    ig_ordering ordering,
    uint32_t alignment
);
/* NOTE: Returns the value found, equal to `expected` if `desired` was stored. */
IG_API ig_value *ig_atomic_cmpxchg(
    ig_builder *b,
    ig_value *ptr,
    ig_value *expected,
    ig_value *desired,
    ig_ordering ordering,
    ig_ordering failure_ordering,
    uint32_t alignment
);
IG_API ig_value *ig_fence(ig_builder *b, ig_ordering ordering);

/* NOTE: A promise that the result stays within `bytes` of the base; IG_INRANGE_END bounds only from below. */
#define IG_INRANGE_END 0xffffffffu
IG_API ig_status ig_value_set_inrange(ig_value *address, uint32_t bytes);
IG_API ig_status ig_value_set_alias_class(ig_value *access, uint32_t alias_class);
IG_API ig_status ig_value_set_alias_scope(ig_value *access, uint32_t scope, ig_scope_kind kind);

IG_API ig_status ig_func_set_variadic(ig_func *func);
/* NOTE: ig_stack_restore frees all stack taken since the ig_stack_save that gave `saved`. */
IG_API ig_value *ig_stack_save(ig_builder *b);
/* NOTE: the frame pointer of the function, which keeps one for this. */
IG_API ig_value *ig_frame_address(ig_builder *b);
IG_API ig_status ig_stack_restore(ig_builder *b, ig_value *saved);
/* NOTE: locality runs from 0 (not worth caching) to 3 (keep in every cache level). */
IG_API ig_status ig_prefetch(ig_builder *b, ig_value *ptr, int write, unsigned locality);
IG_API ig_status ig_va_start(ig_builder *b, ig_value *list);
IG_API ig_value *ig_va_arg(ig_builder *b, const ig_type *type, ig_value *list);
/* NOTE: The result points at a copy that lasts until this instruction runs again. */
IG_API ig_value *ig_va_arg_struct(ig_builder *b, const ig_struct *layout, ig_value *list);
IG_API ig_status ig_call_set_variadic(ig_builder *b, ig_value *call, uint32_t named_count);

/* NOTE: bit_width -1 is a non-bitfield; alignments of 0 mean none; offsets receives one bit offset per member. */
typedef struct ig_member {
    uint64_t size;
    uint32_t alignment;
    uint32_t explicit_alignment;
    int32_t bit_width;
    int32_t named;
} ig_member;

#define IG_LAYOUT_UNION 1u
#define IG_LAYOUT_PACKED 2u

IG_API ig_status ig_layout_compute(
    ig_target_arch arch,
    const ig_member *members,
    size_t count,
    uint32_t flags,
    uint32_t min_alignment,
    uint32_t max_alignment,
    uint64_t *offsets,
    uint64_t *size,
    uint32_t *alignment);

/* NOTE: Declare a by-value struct once per module; values carrying it stay pointers. */
typedef struct ig_field {
    const ig_type *type;
    uint32_t offset;
} ig_field;

IG_API const ig_struct *ig_module_add_struct(
    ig_module *module,
    const char *name,
    uint32_t size,
    uint32_t alignment,
    const ig_field *fields,
    size_t count);
IG_API ig_status ig_func_set_param_struct(ig_func *func, uint32_t index, const ig_struct *layout);
IG_API ig_status ig_func_set_result_struct(ig_func *func, const ig_struct *layout);
IG_API ig_status ig_call_set_arg_struct(ig_builder *b, ig_value *call, uint32_t index, const ig_struct *layout);
IG_API ig_status ig_call_set_result_struct(ig_builder *b, ig_value *call, const ig_struct *layout);

IG_API ig_value *ig_extract(ig_builder *b, ig_value *tuple, uint32_t index);
IG_API ig_value *ig_extract_lane(ig_builder *b, ig_value *vec, uint32_t index);
IG_API ig_value *ig_splat(ig_builder *b, ig_value *scalar, ig_type *vec_type);
IG_API ig_value *ig_insert(ig_builder *b, ig_value *vec, ig_value *scalar, uint32_t lane);
IG_API ig_value *ig_shuffle(
    ig_builder *b,
    ig_value *a,
    ig_value *c,
    ig_type *result_type,
    const uint32_t *mask,
    size_t mask_count
);
IG_API ig_value *ig_asm(
    ig_builder *b,
    const char *text,
    const char *const *outputs,
    ig_type *const *output_types,
    size_t output_count,
    const char *const *inputs,
    ig_value *const *input_values,
    size_t input_count,
    const char *const *clobbers,
    size_t clobber_count);
/* NOTE: `c` is NULL for an operation on one vector. */
IG_API ig_value *ig_vector_op(
    ig_builder *b,
    ig_vector_opcode op,
    uint32_t imm,
    ig_value *a,
    ig_value *c,
    ig_type *result_type
);
IG_API ig_value *ig_popcount(ig_builder *b, ig_value *a);
/* NOTE: Both give the width for zero. */
IG_API ig_value *ig_ctz(ig_builder *b, ig_value *a);
IG_API ig_value *ig_clz(ig_builder *b, ig_value *a);
IG_API ig_value *ig_byteswap(ig_builder *b, ig_value *a);
IG_API ig_value *ig_add_ovf_s(ig_builder *b, ig_value *a, ig_value *c);
IG_API ig_value *ig_add_ovf_u(ig_builder *b, ig_value *a, ig_value *c);
IG_API ig_value *ig_sub_ovf_s(ig_builder *b, ig_value *a, ig_value *c);
IG_API ig_value *ig_sub_ovf_u(ig_builder *b, ig_value *a, ig_value *c);
IG_API ig_value *ig_mul_ovf_s(ig_builder *b, ig_value *a, ig_value *c);
IG_API ig_value *ig_mul_ovf_u(ig_builder *b, ig_value *a, ig_value *c);
IG_API ig_value *ig_add_trap_s(ig_builder *b, ig_value *a, ig_value *c, uint16_t trap_code);
IG_API ig_value *ig_add_trap_u(ig_builder *b, ig_value *a, ig_value *c, uint16_t trap_code);
IG_API ig_value *ig_sub_trap_s(ig_builder *b, ig_value *a, ig_value *c, uint16_t trap_code);
IG_API ig_value *ig_sub_trap_u(ig_builder *b, ig_value *a, ig_value *c, uint16_t trap_code);
IG_API ig_value *ig_mul_trap_s(ig_builder *b, ig_value *a, ig_value *c, uint16_t trap_code);
IG_API ig_value *ig_mul_trap_u(ig_builder *b, ig_value *a, ig_value *c, uint16_t trap_code);
IG_API ig_value *ig_udiv_safe(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_sdiv_safe(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_urem_safe(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_srem_safe(ig_builder *b, ig_value *a, ig_value *c, uint32_t flags);
IG_API ig_value *ig_check_bounds(ig_builder *b, ig_value *index, ig_value *len, uint16_t trap_code);
IG_API ig_value *ig_check_null(ig_builder *b, ig_value *ptr, uint16_t trap_code);
IG_API ig_status ig_trap(ig_builder *b, uint16_t trap_code);
IG_API ig_status ig_mark_secret(ig_builder *b, ig_value *v);
IG_API ig_status ig_set_frame_state(ig_builder *b, ig_value *v, ig_value **values, size_t count);

IG_API ig_target *ig_target_host(ig_context *ctx);

typedef enum ig_object_format {
    IG_FORMAT_ELF = 0,
    IG_FORMAT_COFF = 1,
    IG_FORMAT_RDI = 2
} ig_object_format;

/* NOTE: Compiling rewrites the module, so compile it only once. The JIT takes only the host target. */
IG_API ig_target *ig_target_new(ig_context *ctx, ig_target_arch arch, ig_object_format format);
IG_API void ig_target_free(ig_target *target);
IG_API ig_status ig_compile_object(
    ig_module *module,
    ig_target *target,
    const ig_options *options,
    const char *path
);
/* NOTE: Release the text with ig_free. */
/* Runs the IR passes that compiling for `target` with `options` would run first, changing `module`
 * in place. */
IG_API ig_status ig_module_optimize(ig_module *module, ig_target *target, const ig_options *options);
IG_API ig_status ig_module_print(ig_module *module, char **out_data, size_t *out_size);
IG_API ig_status ig_compile_object_mem(
    ig_module *module,
    ig_target *target,
    const ig_options *options,
    uint8_t **out_data,
    size_t *out_size
);
IG_API void ig_free(void *ptr);

IG_API ig_cache *ig_cache_new(ig_context *ctx, const char *directory);
IG_API void ig_cache_free(ig_cache *cache);
IG_API ig_status ig_compile_object_cached(
    ig_module *module,
    ig_target *target,
    const ig_options *options,
    ig_cache *cache,
    const char *path
);
IG_API ig_status ig_compile_object_mem_cached(
    ig_module *module,
    ig_target *target,
    const ig_options *options,
    ig_cache *cache,
    uint8_t **out_data,
    size_t *out_size
);

typedef struct ig_session_desc {
    uint32_t size;
    uint32_t max_workers;
    uint64_t max_modules;
    uint64_t max_functions;
    uint64_t max_instructions;
    uint64_t max_batch_instructions;
    uint64_t max_memory_bytes;
} ig_session_desc;

typedef struct ig_compile_request {
    uint32_t size;
    uint32_t reserved;
    ig_target *target;
    const ig_options *options;
} ig_compile_request;

IG_API ig_status ig_session_create(
    ig_context *ctx,
    const ig_session_desc *desc,
    ig_session **out_session
);
IG_API void ig_session_destroy(ig_session *session);
IG_API void ig_session_cancel(ig_session *session);
IG_API ig_status ig_session_add_module(ig_session *session, ig_module *module);
IG_API ig_status ig_session_compile(
    ig_session *session,
    const ig_compile_request *request,
    ig_artifact **out_artifact
);
IG_API size_t ig_artifact_count(const ig_artifact *artifact);
IG_API ig_status ig_artifact_data(
    const ig_artifact *artifact,
    size_t index,
    const uint8_t **out_data,
    size_t *out_size
);
IG_API size_t ig_artifact_compiled_modules(const ig_artifact *artifact);
IG_API size_t ig_artifact_reused_modules(const ig_artifact *artifact);
IG_API void ig_artifact_free(ig_artifact *artifact);

IG_API ig_status ig_session_manifest(
    ig_session *session,
    const ig_compile_request *request,
    ig_manifest **out_manifest
);
IG_API ig_status ig_manifest_write(
    const ig_manifest *manifest,
    uint8_t **out_data,
    size_t *out_size
);
IG_API ig_status ig_manifest_read(
    const uint8_t *data,
    size_t size,
    ig_manifest **out_manifest
);
IG_API void ig_manifest_free(ig_manifest *manifest);

IG_API ig_status ig_session_invalidate(
    ig_session *session,
    const ig_compile_request *request,
    const ig_manifest *previous,
    ig_change_set **out_changes
);
IG_API size_t ig_change_set_module_count(const ig_change_set *changes);
IG_API int ig_change_set_module_invalid(const ig_change_set *changes, size_t module_index);
IG_API size_t ig_change_set_invalid_modules(const ig_change_set *changes);
IG_API size_t ig_change_set_invalid_functions(const ig_change_set *changes);
IG_API int ig_change_set_environment_changed(const ig_change_set *changes);
IG_API void ig_change_set_free(ig_change_set *changes);

IG_API ig_status ig_session_compile_incremental(
    ig_session *session,
    const ig_compile_request *request,
    const ig_manifest *previous_manifest,
    const ig_artifact *previous_artifact,
    ig_artifact **out_artifact
);

typedef enum ig_representation {
    IG_REPRESENTATION_NATIVE_OBJECT = 0,
    IG_REPRESENTATION_IR_SIDECAR = 1
} ig_representation;

typedef struct ig_sidecar_request {
    uint32_t size;
    uint32_t reserved;
    ig_target *target;
    const char *object_path;
    const char *sidecar_path;
    const uint8_t *expected_digest;
    uint64_t max_bytes;
} ig_sidecar_request;

IG_API ig_status ig_sidecar_write(
    ig_module *module,
    ig_target *target,
    uint8_t **out_data,
    size_t *out_size
);
IG_API ig_status ig_sidecar_resolve(
    ig_context *ctx,
    const ig_sidecar_request *request,
    ig_sidecar_resolution **out_resolution
);
IG_API ig_representation ig_sidecar_resolution_representation(const ig_sidecar_resolution *resolution);
IG_API const char *ig_sidecar_resolution_object_path(const ig_sidecar_resolution *resolution);
IG_API const char *ig_sidecar_resolution_sidecar_path(const ig_sidecar_resolution *resolution);
IG_API const uint8_t *ig_sidecar_resolution_digest(const ig_sidecar_resolution *resolution);
IG_API ig_module *ig_sidecar_resolution_module(const ig_sidecar_resolution *resolution);
IG_API void ig_sidecar_resolution_free(ig_sidecar_resolution *resolution);

IG_API ig_jit *ig_jit_new(ig_context *ctx, ig_target *target);
IG_API void ig_jit_free(ig_jit *jit);
IG_API ig_status ig_jit_add_module(ig_jit *jit, ig_module *module, const ig_options *options);
IG_API void *ig_jit_lookup(ig_jit *jit, const char *name);

#ifdef __cplusplus
}
#endif

#endif
