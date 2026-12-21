#include <ingot.h>
#include <assert.h>
#include <stdio.h>

int main(void) {
    ig_context *ctx = ig_context_new();
    assert(ctx != NULL);

    ig_module *m = ig_module_new(ctx, "capi_test");
    assert(m != NULL);

    ig_type *i64 = ig_type_int(ctx, 64);
    assert(i64 != NULL);

    ig_func *f = ig_func_new(m, "sum", IG_CC_C, &i64, 1, i64);
    assert(f != NULL);

    ig_builder *b = ig_builder_new(f);
    assert(b != NULL);

    ig_var *n = ig_builder_param_var(b, 0);
    ig_var *acc = ig_builder_var(b, i64);
    assert(ig_builder_def(b, acc, ig_const_int(b, i64, 0)) == IG_OK);

    ig_block *head = ig_block_new_named(b, "head");
    ig_block *body = ig_block_new_named(b, "body");
    ig_block *done = ig_block_new_named(b, "done");
    assert(head && body && done);
    assert(ig_builder_br(b, head) == IG_OK);

    ig_builder_at(b, head);
    ig_value *n_head = ig_builder_use(b, n);
    ig_value *acc_head = ig_builder_use(b, acc);
    assert(n_head && acc_head);
    ig_value *cond = ig_icmp(b, IG_CMP_SGT, n_head, ig_const_int(b, i64, 0));
    assert(cond);
    assert(ig_builder_brif(b, cond, body, done) == IG_OK);

    ig_builder_at(b, body);
    ig_value *acc_body = ig_builder_use(b, acc);
    ig_value *n_body = ig_builder_use(b, n);
    ig_value *sum = ig_add(b, acc_body, n_body, 0);
    assert(ig_builder_def(b, acc, sum) == IG_OK);
    ig_value *dec = ig_sub(b, n_body, ig_const_int(b, i64, 1), 0);
    assert(ig_builder_def(b, n, dec) == IG_OK);
    assert(ig_builder_br(b, head) == IG_OK);

    ig_builder_at(b, done);
    ig_value *result = ig_builder_use(b, acc);
    assert(ig_builder_ret(b, result) == IG_OK);

    assert(ig_builder_seal(b, head) == IG_OK);
    assert(ig_builder_seal(b, body) == IG_OK);
    assert(ig_builder_seal(b, done) == IG_OK);

    ig_status status = ig_module_verify(m);
    if (status != IG_OK) {
        fprintf(stderr, "verify failed: %s\n", ig_status_string(status));
        return 1;
    }

    assert(ig_type_int(ctx, 0) == NULL);
    assert(ig_type_int(ctx, 65536) == NULL);
    ig_type *i256 = ig_type_int(ctx, 256);
    assert(i256 != NULL);
    ig_module *wide_mod = ig_module_new(ctx, "wide_capi");
    assert(wide_mod != NULL);
    ig_func *wide_func = ig_func_new(wide_mod, "wide_const", IG_CC_C, NULL, 0, i256);
    assert(wide_func != NULL);
    ig_builder *wide_builder = ig_builder_new(wide_func);
    assert(wide_builder != NULL);
    uint8_t wide_bytes[32] = {0};
    wide_bytes[0] = 0x2a;
    ig_value *wide_const = ig_const_int_bytes(wide_builder, i256, wide_bytes, sizeof wide_bytes);
    assert(wide_const != NULL);
    assert(ig_builder_ret(wide_builder, wide_const) == IG_OK);
    assert(ig_module_verify(wide_mod) == IG_OK);

    ig_context_free(ctx);
    return 0;
}
