#include <ingot.h>
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static int64_t invoke_add(void *addr, int64_t a, int64_t b) {
    int64_t (*fn)(int64_t, int64_t) = (int64_t (*)(int64_t, int64_t))addr;
    return fn(a, b);
}

static int64_t invoke_inc(void *addr) {
    int64_t (*fn)(void) = (int64_t (*)(void))addr;
    return fn();
}

typedef struct {
    ig_type *i64;
    ig_func *one;
    ig_func *two;
    ig_func *dead;
    int one_calls;
    int two_calls;
    int dead_calls;
} LazyState;

static void build_times_two(ig_func *func, ig_type *i64) {
    ig_builder *b = ig_builder_new(func);
    assert(b != NULL);
    ig_value *x = ig_builder_use(b, ig_builder_param_var(b, 0));
    ig_value *two = ig_const_int(b, i64, 2);
    ig_value *product = ig_mul(b, x, two, 0);
    assert(product != NULL);
    assert(ig_builder_ret(b, product) == IG_OK);
}

static void build_plus_one(ig_func *func, ig_type *i64, ig_func *two) {
    ig_builder *b = ig_builder_new(func);
    assert(b != NULL);
    ig_value *x = ig_builder_use(b, ig_builder_param_var(b, 0));
    ig_value *args[1] = { x };
    ig_value *inner = ig_call(b, two, args, 1);
    assert(inner != NULL);
    ig_value *one = ig_const_int(b, i64, 1);
    ig_value *sum = ig_add(b, inner, one, 0);
    assert(sum != NULL);
    assert(ig_builder_ret(b, sum) == IG_OK);
}

static ig_status materialize_lazy(void *data, ig_func *func) {
    LazyState *state = (LazyState *)data;
    if (func == state->one) {
        state->one_calls++;
        build_plus_one(func, state->i64, state->two);
        return IG_OK;
    }
    if (func == state->two) {
        state->two_calls++;
        build_times_two(func, state->i64);
        return IG_OK;
    }
    state->dead_calls++;
    return IG_ERROR_UNSUPPORTED;
}

static ig_module *build_lazy_module(
    ig_context *ctx,
    ig_type *i64,
    LazyState *state,
    int lazy,
    int with_dead
) {
    ig_module *m = ig_module_new(ctx, lazy ? "lazy_module" : "eager_module");
    assert(m != NULL);
    state->i64 = i64;
    ig_func *root = ig_func_new(m, "root", IG_CC_C, &i64, 1, i64);
    ig_func *one = ig_func_new(m, "lazy_one", IG_CC_C, &i64, 1, i64);
    ig_func *two = ig_func_new(m, "lazy_two", IG_CC_C, &i64, 1, i64);
    ig_func *dead = with_dead ? ig_func_new(m, "lazy_dead", IG_CC_C, &i64, 1, i64) : NULL;
    assert(root && one && two && (!with_dead || dead));
    assert(ig_func_set_linkage(one, IG_LINKAGE_LOCAL) == IG_OK);
    assert(ig_func_set_linkage(two, IG_LINKAGE_LOCAL) == IG_OK);
    if (dead) assert(ig_func_set_linkage(dead, IG_LINKAGE_LOCAL) == IG_OK);
    state->one = one;
    state->two = two;
    state->dead = dead;

    ig_builder *b = ig_builder_new(root);
    assert(b != NULL);
    ig_value *x = ig_builder_use(b, ig_builder_param_var(b, 0));
    ig_value *args[1] = { x };
    ig_value *result = ig_call_symbol(b, "lazy_one", i64, args, 1, IG_CC_C);
    assert(result != NULL);
    assert(ig_builder_ret(b, result) == IG_OK);

    if (lazy) {
        assert(ig_func_set_lazy(one, 1) == IG_OK);
        assert(ig_func_set_lazy(two, 1) == IG_OK);
        if (dead) assert(ig_func_set_lazy(dead, 1) == IG_OK);
        assert(ig_func_set_lazy(root, 1) != IG_OK);
        assert(ig_module_set_body_provider(m, materialize_lazy, state) == IG_OK);
    } else {
        build_plus_one(one, i64, two);
        build_times_two(two, i64);
        if (dead) build_times_two(dead, i64);
    }
    assert(ig_module_verify(m) == IG_OK);
    return m;
}

static int64_t invoke_root(void *addr, int64_t x) {
    int64_t (*fn)(int64_t) = (int64_t (*)(int64_t))addr;
    return fn(x);
}

static void build_atomics(ig_context *ctx, ig_module *m) {
    ig_type *i64 = ig_type_int(ctx, 64);
    ig_func *f = ig_func_new(m, "atomics", IG_CC_C, NULL, 0, i64);
    assert(f != NULL);
    ig_builder *b = ig_builder_new(f);
    assert(b != NULL);

    ig_value *cell = ig_alloca(b, i64, NULL, 8);
    assert(cell != NULL);
    assert(ig_atomic_store(b, cell, ig_const_int(b, i64, 5), IG_ORDERING_RELEASE, 0) != NULL);
    assert(ig_fence(b, IG_ORDERING_SEQ_CST) != NULL);

    ig_value *added = ig_atomic_rmw(b, IG_RMW_ADD, cell, ig_const_int(b, i64, 7), IG_ORDERING_ACQ_REL, 8);
    ig_value *missed = ig_atomic_cmpxchg(b, cell, ig_const_int(b, i64, 1), ig_const_int(b, i64, 99),
        IG_ORDERING_SEQ_CST, IG_ORDERING_RELAXED, 0);
    ig_value *hit = ig_atomic_cmpxchg(b, cell, ig_const_int(b, i64, 12), ig_const_int(b, i64, 40),
        IG_ORDERING_SEQ_CST, IG_ORDERING_ACQUIRE, 0);
    ig_value *now = ig_atomic_load(b, i64, cell, IG_ORDERING_ACQUIRE, 0);
    assert(added != NULL && missed != NULL && hit != NULL && now != NULL);

    assert(ig_value_set_alias_class(now, 0) == IG_OK);
    assert(ig_atomic_rmw(b, (ig_rmw_op)99, cell, added, IG_ORDERING_SEQ_CST, 0) == NULL);
    assert(ig_fence(b, (ig_ordering)99) == NULL);

    ig_value *sum = ig_add(b, ig_add(b, added, missed, 0), ig_add(b, hit, now, 0), 0);
    assert(ig_builder_ret(b, sum) == IG_OK);
}

int main(void) {
    ig_context *ctx = ig_context_new();
    assert(ctx != NULL);
    ig_module *m = ig_module_new(ctx, "compile_test");
    ig_type *i64 = ig_type_int(ctx, 64);
    ig_type *params[2] = {i64, i64};
    ig_func *f = ig_func_new(m, "add", IG_CC_C, params, 2, i64);
    assert(f != NULL);

    ig_builder *b = ig_builder_new(f);
    assert(ig_module_add_source_file(m, "capi_compile_test.c") == 0);
    assert(ig_module_add_source_file(m, "capi_compile_test.c") == 0);
    assert(ig_builder_set_loc(b, 99, 1, 1) != IG_OK);
    assert(ig_builder_set_loc(b, 0, 1, 5) == IG_OK);
    ig_value *a = ig_builder_use(b, ig_builder_param_var(b, 0));
    ig_value *c = ig_builder_use(b, ig_builder_param_var(b, 1));
    assert(ig_builder_set_loc(b, 0, 2, 5) == IG_OK);
    ig_value *sum = ig_add(b, a, c, 0);
    assert(sum != NULL);
    assert(ig_builder_ret(b, sum) == IG_OK);

    ig_global *counter = ig_global_new(m, "counter", i64, 0);
    assert(counter != NULL);
    ig_func *inc = ig_func_new(m, "inc", IG_CC_C, NULL, 0, i64);
    assert(inc != NULL);
    ig_builder *ib = ig_builder_new(inc);
    assert(ib != NULL);
    ig_value *ptr = ig_global_addr(ib, counter);
    assert(ptr != NULL);
    ig_value *old = ig_load(ib, i64, ptr, 8, 0);
    assert(old != NULL);
    ig_value *next = ig_add(ib, old, ig_const_int(ib, i64, 1), 0);
    assert(ig_store(ib, ptr, next, 8, 0) != NULL);
    assert(ig_builder_ret(ib, next) == IG_OK);

    build_atomics(ctx, m);

    const char *cc_args[2] = { "r12", "r13" };
    const char *cc_returns[1] = { "rax" };
    ig_callconv_desc cc_desc = {0};
    cc_desc.name = "vm";
    cc_desc.target = IG_TARGET_X86_64;
    cc_desc.args = cc_args;
    cc_desc.arg_count = 2;
    cc_desc.returns = cc_returns;
    cc_desc.return_count = 1;
    cc_desc.stack_align = 16;
    cc_desc.red_zone = 0;
    assert(ig_module_add_callconv(m, &cc_desc) == IG_OK);

    ig_type *custom_params[2] = {i64, i64};
    ig_func *custom_add = ig_func_new_custom(m, "custom_add", "vm", custom_params, 2, i64);
    assert(custom_add != NULL);
    ig_builder *cab = ig_builder_new(custom_add);
    assert(cab != NULL);
    ig_value *ca = ig_builder_use(cab, ig_builder_param_var(cab, 0));
    ig_value *cb = ig_builder_use(cab, ig_builder_param_var(cab, 1));
    ig_value *csum = ig_add(cab, ca, cb, 0);
    assert(csum != NULL);
    assert(ig_builder_ret(cab, csum) == IG_OK);

    ig_func *call_custom = ig_func_new(m, "call_custom", IG_CC_C, custom_params, 2, i64);
    assert(call_custom != NULL);
    ig_builder *ccb = ig_builder_new(call_custom);
    assert(ccb != NULL);
    ig_value *cca = ig_builder_use(ccb, ig_builder_param_var(ccb, 0));
    ig_value *ccb_val = ig_builder_use(ccb, ig_builder_param_var(ccb, 1));
    ig_value *custom_call_args[2] = {cca, ccb_val};
    ig_value *custom_result = ig_call_symbol_custom(
        ccb,
        "custom_add",
        i64,
        custom_call_args,
        2,
        "vm",
        0
    );
    assert(custom_result != NULL);
    assert(ig_builder_ret(ccb, custom_result) == IG_OK);

    assert(ig_module_verify(m) == IG_OK);

    ig_target *target = ig_target_host(ctx);
    assert(target != NULL);

    uint8_t *object = NULL;
    size_t object_size = 0;
    ig_status status = ig_compile_object_mem(m, target, NULL, &object, &object_size);
    if (status != IG_OK) {
        fprintf(stderr, "compile_object_mem failed: %s\n", ig_status_string(status));
        return 1;
    }
    assert(object != NULL);
    assert(object_size > 64);
    assert(object[0] == 0x7f);
    assert(object[1] == 'E');
    assert(object[2] == 'L');
    assert(object[3] == 'F');
    const size_t default_object_size = object_size;
    ig_free(object);

    ig_options hardened_options = {0};
    hardened_options.init_locals_zero = 1;
    hardened_options.clear_call_clobbered = 1;
    uint8_t *hardened_object = NULL;
    size_t hardened_size = 0;
    status = ig_compile_object_mem(m, target, &hardened_options, &hardened_object, &hardened_size);
    if (status != IG_OK) {
        fprintf(stderr, "compile hardened object failed: %s\n", ig_status_string(status));
        return 1;
    }
    assert(hardened_object != NULL);
    assert(hardened_size > default_object_size);
    assert(hardened_object[0] == 0x7f);
    assert(hardened_object[1] == 'E');
    assert(hardened_object[2] == 'L');
    assert(hardened_object[3] == 'F');
    ig_free(hardened_object);

    ig_options debug_options = {0};
    debug_options.debug_info = 1;
    uint8_t *debug_object = NULL;
    size_t debug_size = 0;
    status = ig_compile_object_mem(m, target, &debug_options, &debug_object, &debug_size);
    if (status != IG_OK) {
        fprintf(stderr, "compile debug object failed: %s\n", ig_status_string(status));
        return 1;
    }
    assert(debug_object != NULL);
    int saw_debug_line = 0;
    int saw_eh_frame = 0;
    for (size_t i = 0; i + 11 <= debug_size; i++) {
        if (memcmp(debug_object + i, ".debug_line", 11) == 0) saw_debug_line = 1;
        if (memcmp(debug_object + i, ".eh_frame", 9) == 0) saw_eh_frame = 1;
    }
    assert(saw_debug_line);
    assert(saw_eh_frame);
    ig_free(debug_object);

    ig_cache *mem_cache = ig_cache_new(ctx, NULL);
    assert(mem_cache != NULL);
    uint8_t *cached_first = NULL;
    size_t cached_first_size = 0;
    status = ig_compile_object_mem_cached(
        m,
        target,
        NULL,
        mem_cache,
        &cached_first,
        &cached_first_size
    );
    if (status != IG_OK) {
        fprintf(stderr, "compile cached object failed: %s\n", ig_status_string(status));
        return 1;
    }
    assert(cached_first != NULL);
    assert(cached_first_size > 64);
    assert(cached_first[0] == 0x7f);
    assert(cached_first[1] == 'E');

    uint8_t *cached_second = NULL;
    size_t cached_second_size = 0;
    status = ig_compile_object_mem_cached(
        m,
        target,
        NULL,
        mem_cache,
        &cached_second,
        &cached_second_size
    );
    assert(status == IG_OK);
    assert(cached_second != NULL);
    assert(cached_second_size == cached_first_size);
    assert(memcmp(cached_first, cached_second, cached_first_size) == 0);
    ig_free(cached_first);
    ig_free(cached_second);

    uint8_t *unused_data = NULL;
    size_t unused_size = 0;
    assert(ig_compile_object_mem_cached(NULL, target, NULL, mem_cache, &unused_data, &unused_size) == IG_ERROR_INVALID_ARGUMENT);
    assert(ig_compile_object_mem_cached(m, target, NULL, NULL, &unused_data, &unused_size) == IG_ERROR_INVALID_ARGUMENT);
    assert(ig_compile_object_cached(m, target, NULL, NULL, "unused.o") == IG_ERROR_INVALID_ARGUMENT);
    ig_cache_free(mem_cache);
    ig_cache_free(NULL);
    assert(ig_cache_new(NULL, NULL) == NULL);

    ig_cache *disk_cache = ig_cache_new(ctx, ".zig-cache/capi-cache-test");
    assert(disk_cache != NULL);
    const char *cached_path = ".zig-cache/capi-cache-test/out.o";
    status = ig_compile_object_cached(m, target, NULL, disk_cache, cached_path);
    if (status != IG_OK) {
        fprintf(stderr, "compile cached file failed: %s\n", ig_status_string(status));
        return 1;
    }
    status = ig_compile_object_cached(m, target, NULL, disk_cache, cached_path);
    assert(status == IG_OK);
    assert(remove(cached_path) == 0);
    ig_cache_free(disk_cache);

    ig_jit *jit = ig_jit_new(ctx, target);
    assert(jit != NULL);
    status = ig_jit_add_module(jit, m, NULL);
    if (status != IG_OK) {
        fprintf(stderr, "jit add failed: %s\n", ig_status_string(status));
        return 1;
    }
    void *addr = ig_jit_lookup(jit, "add");
    assert(addr != NULL);
    assert(invoke_add(addr, 20, 22) == 42);

    void *inc_addr = ig_jit_lookup(jit, "inc");
    assert(inc_addr != NULL);
    assert(invoke_inc(inc_addr) == 1);
    assert(invoke_inc(inc_addr) == 2);
    int64_t *counter_addr = (int64_t *)ig_jit_lookup(jit, "counter");
    assert(counter_addr != NULL);
    assert(*counter_addr == 2);

    void *call_custom_addr = ig_jit_lookup(jit, "call_custom");
    assert(call_custom_addr != NULL);
    assert(invoke_add(call_custom_addr, 20, 22) == 42);

    void *atomics_addr = ig_jit_lookup(jit, "atomics");
    assert(atomics_addr != NULL);
    assert(invoke_inc(atomics_addr) == 5 + 12 + 12 + 40);

    LazyState lazy_state = {0};
    LazyState eager_state = {0};
    ig_module *lazy_module = build_lazy_module(ctx, i64, &lazy_state, 1, 1);
    ig_module *eager_module = build_lazy_module(ctx, i64, &eager_state, 0, 0);
    uint8_t *lazy_object = NULL;
    size_t lazy_size = 0;
    uint8_t *eager_object = NULL;
    size_t eager_size = 0;
    assert(ig_compile_object_mem(lazy_module, target, NULL, &lazy_object, &lazy_size) == IG_OK);
    assert(ig_compile_object_mem(eager_module, target, NULL, &eager_object, &eager_size) == IG_OK);
    assert(lazy_state.one_calls == 1);
    assert(lazy_state.two_calls == 1);
    assert(lazy_state.dead_calls == 0);
    assert(eager_state.one_calls == 0 && eager_state.two_calls == 0 && eager_state.dead_calls == 0);
    assert(lazy_size > 64 && lazy_size == eager_size);
    assert(memcmp(lazy_object, eager_object, lazy_size) == 0);
    assert(lazy_object[0] == 0x7f && lazy_object[1] == 'E' && lazy_object[2] == 'L' && lazy_object[3] == 'F');
    assert(ig_module_verify(lazy_module) == IG_OK);
    ig_free(lazy_object);
    ig_free(eager_object);

    ig_options foreign_options = {0};
    foreign_options.features = IG_FEATURE_AVX2;
    ig_target *foreign_target = ig_target_new(ctx, IG_TARGET_AARCH64, IG_FORMAT_ELF);
    assert(foreign_target != NULL);
    uint8_t *foreign_object = NULL;
    size_t foreign_size = 0;
    status = ig_compile_object_mem(eager_module, foreign_target, &foreign_options, &foreign_object, &foreign_size);
    assert(status == IG_ERROR_UNSUPPORTED);
    ig_target_free(foreign_target);

    ig_jit *lazy_jit = ig_jit_new(ctx, target);
    assert(lazy_jit != NULL);
    assert(ig_jit_add_module(lazy_jit, lazy_module, NULL) == IG_OK);
    void *root_addr = ig_jit_lookup(lazy_jit, "root");
    assert(root_addr != NULL);
    assert(invoke_root(root_addr, 20) == 41);
    assert(ig_jit_lookup(lazy_jit, "lazy_dead") == NULL);
    assert(lazy_state.one_calls == 1 && lazy_state.two_calls == 1 && lazy_state.dead_calls == 0);
    ig_jit_free(lazy_jit);
    ig_jit_free(jit);
    ig_target_free(target);
    ig_context_free(ctx);
    return 0;
}
