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

int main(void) {
    ig_context *ctx = ig_context_new();
    assert(ctx != NULL);
    ig_module *m = ig_module_new(ctx, "compile_test");
    ig_type *i64 = ig_type_int(ctx, 64);
    ig_type *params[2] = {i64, i64};
    ig_func *f = ig_func_new(m, "add", IG_CC_C, params, 2, i64);
    assert(f != NULL);

    ig_builder *b = ig_builder_new(f);
    ig_value *a = ig_builder_use(b, ig_builder_param_var(b, 0));
    ig_value *c = ig_builder_use(b, ig_builder_param_var(b, 1));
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
    ig_free(object);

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

    ig_jit_free(jit);
    ig_target_free(target);
    ig_context_free(ctx);
    return 0;
}
