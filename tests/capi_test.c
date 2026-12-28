#include <ingot.h>
#include <assert.h>
#include <stdio.h>
#include <string.h>

int main(void) {
    ig_context *ctx = ig_context_new();
    assert(ctx != NULL);

    ig_module *m = ig_module_new(ctx, "capi_test");
    assert(m != NULL);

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
    assert(ig_module_has_callconv(m, "vm", IG_TARGET_X86_64) == 1);
    assert(ig_module_has_callconv(m, "vm", IG_TARGET_AARCH64) == 0);
    assert(ig_module_add_callconv(m, &cc_desc) != IG_OK);
    ig_callconv_desc bad_desc = cc_desc;
    bad_desc.stack_align = 3;
    bad_desc.name = "bad";
    assert(ig_module_add_callconv(m, &bad_desc) != IG_OK);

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

    ig_func *policy_fn = ig_func_new(m, "uninitialized_policy", IG_CC_C, NULL, 0, i64);
    assert(policy_fn != NULL);
    ig_builder *policy_builder = ig_builder_new(policy_fn);
    assert(policy_builder != NULL);
    ig_var *uninitialized = ig_builder_var(policy_builder, i64);
    assert(uninitialized != NULL);
    assert(ig_builder_use(policy_builder, uninitialized) == NULL);
    assert(ig_builder_set_uninitialized_policy(policy_builder, UINT32_MAX) == IG_ERROR_INVALID_ARGUMENT);
    assert(ig_builder_set_uninitialized_policy(policy_builder, IG_UNINITIALIZED_ZERO) == IG_OK);
    ig_value *zero = ig_builder_use(policy_builder, uninitialized);
    assert(zero != NULL);
    assert(ig_builder_ret(policy_builder, zero) == IG_OK);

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

    assert(IG_CC_PRESERVE_NONE == 4);
    ig_type *i1 = ig_type_int(ctx, 1);
    ig_type *bf16 = ig_type_bf16(ctx);
    ig_type *ref = ig_type_ref(ctx);
    assert(i1 && bf16 && ref);
    ig_type *tuple_elems[2] = {i64, i1};
    ig_type *tuple_ty = ig_type_tuple(ctx, tuple_elems, 2);
    assert(tuple_ty != NULL);
    assert(ig_type_tuple(ctx, tuple_elems, 0) == NULL);

    ig_module *checked_mod = ig_module_new(ctx, "capi_builder_ops");
    assert(checked_mod != NULL);

    ig_type *pair_params[2] = {i64, i1};
    ig_func *pair = ig_func_new(checked_mod, "pair", IG_CC_C, pair_params, 2, tuple_ty);
    assert(pair != NULL);
    ig_builder *pb = ig_builder_new(pair);
    assert(pb != NULL);
    ig_value *pair_a = ig_builder_use(pb, ig_builder_param_var(pb, 0));
    ig_value *pair_b = ig_builder_use(pb, ig_builder_param_var(pb, 1));
    ig_value *pair_vals[2] = {pair_a, pair_b};
    assert(ig_builder_ret_multi(pb, pair_vals, 2) == IG_OK);

    ig_func *caller = ig_func_new(checked_mod, "caller", IG_CC_C, pair_params, 2, i64);
    assert(caller != NULL);
    ig_builder *cb = ig_builder_new(caller);
    assert(cb != NULL);
    ig_value *caller_a = ig_builder_use(cb, ig_builder_param_var(cb, 0));
    ig_value *caller_b = ig_builder_use(cb, ig_builder_param_var(cb, 1));
    ig_value *call_args[2] = {caller_a, caller_b};
    ig_value *call = ig_call(cb, pair, call_args, 2);
    assert(call != NULL);
    ig_value *q = ig_extract(cb, call, 0);
    ig_value *flag_val = ig_extract(cb, call, 1);
    assert(q && flag_val);
    ig_value *flag64 = ig_zext(cb, flag_val, i64);
    assert(flag64 != NULL);
    ig_value *caller_sum = ig_add(cb, q, flag64, 0);
    assert(caller_sum != NULL);
    assert(ig_mark_secret(cb, caller_sum) == IG_OK);
    ig_value *frame_state[2] = {caller_a, caller_b};
    assert(ig_set_frame_state(cb, call, frame_state, 2) == IG_OK);
    assert(ig_builder_ret(cb, caller_sum) == IG_OK);

    ig_type *checked_params[2] = {i64, i64};
    ig_func *checked = ig_func_new(checked_mod, "checked", IG_CC_C, checked_params, 2, i64);
    assert(checked != NULL);
    ig_builder *kb = ig_builder_new(checked);
    assert(kb != NULL);
    ig_value *ka = ig_builder_use(kb, ig_builder_param_var(kb, 0));
    ig_value *kc = ig_builder_use(kb, ig_builder_param_var(kb, 1));
    ig_value *ovf = ig_add_ovf_s(kb, ka, kc);
    assert(ovf != NULL);
    ig_value *ovf_res = ig_extract(kb, ovf, 0);
    ig_value *ovf_flag = ig_extract(kb, ovf, 1);
    assert(ovf_res && ovf_flag);
    ig_value *ovf_flag64 = ig_zext(kb, ovf_flag, i64);
    ig_value *ovf_sum = ig_add(kb, ovf_res, ovf_flag64, 0);
    ig_value *trap_val = ig_add_trap_s(kb, ka, kc, 42);
    assert(trap_val != NULL);
    ig_value *one = ig_const_int(kb, i64, 1);
    ig_value *safe = ig_sdiv_safe(kb, ovf_sum, one, 0);
    assert(safe != NULL);
    ig_value *ten = ig_const_int(kb, i64, 10);
    assert(ig_check_bounds(kb, ka, ten, 9) != NULL);
    ig_value *null_ref = ig_const_null(kb, ref);
    assert(null_ref != NULL);
    assert(ig_check_null(kb, null_ref, 5) != NULL);
    assert(ig_builder_ret(kb, safe) == IG_OK);

    ig_func *trap_fn = ig_func_new(checked_mod, "trapfn", IG_CC_C, NULL, 0, ig_type_void(ctx));
    assert(trap_fn != NULL);
    ig_builder *tb = ig_builder_new(trap_fn);
    assert(tb != NULL);
    assert(ig_trap(tb, 99) == IG_OK);

    ig_func *bf_fn = ig_func_new(checked_mod, "bfconst", IG_CC_C, NULL, 0, bf16);
    assert(bf_fn != NULL);
    ig_builder *bb = ig_builder_new(bf_fn);
    assert(bb != NULL);
    ig_value *bf_const = ig_const_float(bb, bf16, 1.5);
    assert(bf_const != NULL);
    assert(ig_builder_ret(bb, bf_const) == IG_OK);

    ig_func *tail_fn = ig_func_new(checked_mod, "tailcall", IG_CC_C, &i64, 1, i64);
    assert(tail_fn != NULL);
    ig_builder *tlb = ig_builder_new(tail_fn);
    assert(tlb != NULL);
    ig_value *tail_arg = ig_builder_use(tlb, ig_builder_param_var(tlb, 0));
    ig_value *tail_args[1] = {tail_arg};
    ig_value *tail_call = ig_call_symbol_ex(tlb, "external_callee", i64, tail_args, 1, IG_CC_C, 1);
    assert(tail_call != NULL);
    assert(ig_call_set_nogc(tlb, tail_call) == IG_OK);
    assert(ig_call_set_nogc(tlb, tail_arg) != IG_OK);
    assert(ig_builder_ret(tlb, tail_call) == IG_OK);

    ig_func *gc_fn = ig_func_new(checked_mod, "gc_refs", IG_CC_C, &ref, 1, ref);
    assert(gc_fn != NULL);
    assert(ig_func_set_gc_strategy(gc_fn, "") != IG_OK);
    assert(ig_func_set_gc_strategy(gc_fn, "toy") == IG_OK);
    ig_gc_strategy_desc half = {0};
    half.name = "half";
    half.load_barrier = "toy_load";
    assert(ig_module_add_gc_strategy(checked_mod, &half) != IG_OK);
    ig_gc_strategy_desc toy = {0};
    toy.name = "toy";
    toy.poll = "toy_poll";
    assert(ig_module_add_gc_strategy(checked_mod, &toy) == IG_OK);
    assert(ig_module_add_gc_strategy(checked_mod, &toy) != IG_OK);
    ig_builder *gb = ig_builder_new(gc_fn);
    assert(gb != NULL);
    ig_value *gc_arg = ig_builder_use(gb, ig_builder_param_var(gb, 0));
    ig_value *gc_slot = ig_alloca(gb, ref, NULL, 8);
    assert(gc_slot != NULL);
    assert(ig_gc_store_ref(gb, gc_slot, gc_arg) != NULL);
    ig_value *gc_loaded = ig_gc_load_ref(gb, gc_slot);
    assert(gc_loaded != NULL);
    ig_value *gc_offset = ig_const_int(gb, i64, 8);
    ig_value *gc_derived = ig_ref_derive(gb, gc_loaded, gc_offset);
    assert(gc_derived != NULL);
    assert(ig_builder_ret(gb, gc_derived) == IG_OK);

    assert(ig_module_verify(checked_mod) == IG_OK);

    ig_type *i32 = ig_type_int(ctx, 32);
    assert(i32 != NULL);
    ig_type *v4i32 = ig_type_vector(ctx, 4, i32, 0);
    assert(v4i32 != NULL);
    assert(ig_type_vector(ctx, 0, i32, 0) == NULL);
    ig_type *scalable = ig_type_vector(ctx, 4, i32, 1);
    assert(scalable != NULL);

    ig_func *vec_fn = ig_func_new(checked_mod, "vec_ops", IG_CC_C, &v4i32, 1, v4i32);
    assert(vec_fn != NULL);
    ig_builder *vb = ig_builder_new(vec_fn);
    assert(vb != NULL);
    ig_value *vec_a = ig_builder_use(vb, ig_builder_param_var(vb, 0));
    ig_value *scalar = ig_const_int(vb, i32, 9);
    ig_value *splat = ig_splat(vb, scalar, v4i32);
    assert(splat != NULL);
    assert(ig_splat(vb, scalar, scalable) == NULL);
    ig_value *lane = ig_extract_lane(vb, splat, 2);
    assert(lane != NULL);
    assert(ig_extract_lane(vb, splat, 4) == NULL);
    ig_value *inserted = ig_insert(vb, vec_a, lane, 1);
    assert(inserted != NULL);
    assert(ig_insert(vb, vec_a, lane, 4) == NULL);
    const uint32_t mask[4] = { 0, 4, 1, 5 };
    ig_value *shuffled = ig_shuffle(vb, inserted, splat, v4i32, mask, 4);
    assert(shuffled != NULL);
    assert(ig_shuffle(vb, inserted, splat, v4i32, mask, 2) == NULL);
    ig_value *vec_sum = ig_add(vb, shuffled, vec_a, 0);
    assert(vec_sum != NULL);
    ig_value *vec_cmp = ig_icmp(vb, IG_CMP_SLT, vec_sum, vec_a);
    assert(vec_cmp != NULL);
    ig_value *vec_sel = ig_select(vb, vec_cmp, vec_sum, vec_a);
    assert(vec_sel != NULL);
    ig_value *slot = ig_alloca(vb, v4i32, NULL, 4);
    assert(slot != NULL);
    ig_value *loaded = ig_load(vb, v4i32, slot, 4, 0);
    assert(loaded != NULL);
    assert(ig_store(vb, slot, loaded, 4, 0) != NULL);
    assert(ig_builder_ret(vb, vec_sel) == IG_OK);
    assert(ig_module_verify(checked_mod) == IG_OK);

    ig_module *struct_mod = ig_module_new(ctx, "structs");
    assert(struct_mod != NULL);
    ig_type *ptr = ig_type_ptr(ctx);
    const ig_field pair_fields[] = { { i64, 0 }, { ig_type_float(ctx, 64), 8 } };
    const ig_struct *layout = ig_module_add_struct(struct_mod, "pair", 16, 8, pair_fields, 2);
    assert(layout != NULL);
    assert(ig_module_add_struct(struct_mod, "pair", 16, 8, pair_fields, 2) == NULL);
    assert(ig_module_add_struct(struct_mod, "short", 8, 8, pair_fields, 2) == NULL);

    ig_func *keep = ig_func_new(struct_mod, "keep", IG_CC_C, &ptr, 1, ptr);
    assert(ig_func_set_param_struct(keep, 0, layout) == IG_OK);
    assert(ig_func_set_param_struct(keep, 1, layout) != IG_OK);
    assert(ig_func_set_result_struct(keep, layout) == IG_OK);
    ig_builder *keep_builder = ig_builder_new(keep);
    assert(ig_builder_ret(keep_builder, ig_builder_use(keep_builder, ig_builder_param_var(keep_builder, 0))) == IG_OK);

    ig_func *forward = ig_func_new(struct_mod, "forward", IG_CC_C, &ptr, 1, ptr);
    assert(ig_func_set_param_struct(forward, 0, layout) == IG_OK);
    assert(ig_func_set_result_struct(forward, layout) == IG_OK);
    ig_builder *forward_builder = ig_builder_new(forward);
    ig_value *argument = ig_builder_use(forward_builder, ig_builder_param_var(forward_builder, 0));
    ig_value *kept = ig_call_symbol(forward_builder, "keep", ptr, &argument, 1, IG_CC_C);
    assert(kept != NULL);
    assert(ig_call_set_arg_struct(forward_builder, kept, 0, layout) == IG_OK);
    assert(ig_call_set_arg_struct(forward_builder, kept, 1, layout) != IG_OK);
    assert(ig_call_set_result_struct(forward_builder, kept, layout) == IG_OK);
    assert(ig_call_set_variadic(forward_builder, kept, 2) != IG_OK);
    assert(ig_builder_ret(forward_builder, kept) == IG_OK);
    assert(ig_module_verify(struct_mod) == IG_OK);

    ig_func *logger = ig_func_new(struct_mod, "logger", IG_CC_C, &i64, 1, i64);
    assert(ig_func_set_variadic(logger) == IG_OK);
    ig_builder *logger_builder = ig_builder_new(logger);
    ig_value *list = ig_alloca(logger_builder, i64, ig_const_int(logger_builder, i64, 4), 16);
    assert(list != NULL);
    assert(ig_va_start(logger_builder, list) == IG_OK);
    assert(ig_func_addr(logger_builder, keep) != NULL);
    assert(ig_va_arg_struct(logger_builder, layout, list) != NULL);
    ig_value *first = ig_va_arg(logger_builder, i64, list);
    assert(first != NULL);
    assert(ig_builder_ret(logger_builder, first) == IG_OK);
    assert(ig_va_start(forward_builder, argument) != IG_OK);
    assert(ig_module_verify(struct_mod) == IG_OK);

    const ig_member members[] = { { 1, 1, 0, -1, 1 }, { 8, 8, 0, -1, 1 } };
    uint64_t offsets[2];
    uint64_t record_size = 0;
    uint32_t record_alignment = 0;
    assert(ig_layout_compute(IG_TARGET_AARCH64, members, 2, 0, 1, 0, offsets, &record_size, &record_alignment) == IG_OK);
    assert(record_size == 16 && record_alignment == 8 && offsets[1] == 64);

    ig_global *per_thread = ig_global_new(struct_mod, "per_thread", i64, 0);
    assert(ig_global_set_thread_local(per_thread, 1) == IG_OK);
    assert(ig_global_set_visibility(per_thread, IG_VISIBILITY_HIDDEN) == IG_OK);
    assert(ig_func_set_visibility(keep, IG_VISIBILITY_PROTECTED) == IG_OK);
    assert(ig_func_set_linkage(forward, IG_LINKAGE_AVAILABLE) == IG_OK);
    assert(ig_func_set_inlining(keep, IG_INLINING_NEVER) == IG_OK);
    assert(ig_func_set_inlining(keep, (ig_inlining)3) == IG_ERROR_INVALID_ARGUMENT);
    assert(ig_func_set_features(keep, ig_host_features()) == IG_OK);
    assert(ig_func_set_features(keep, 0) == IG_OK);
    assert(ig_func_set_features(keep, 1u << 31) == IG_ERROR_INVALID_ARGUMENT);

    ig_module *section_mod = ig_module_new(ctx, "section_capi");
    assert(section_mod != NULL);
    ig_func *section_marker = ig_func_new(section_mod, "marker", IG_CC_C, NULL, 0, i64);
    assert(section_marker != NULL);
    ig_builder *marker_builder = ig_builder_new(section_marker);
    assert(marker_builder != NULL);
    assert(ig_builder_ret(marker_builder, ig_const_int(marker_builder, i64, 0)) == IG_OK);
    ig_global *constructor_slot = ig_global_new(section_mod, "constructor_slot", i64, 0);
    assert(constructor_slot != NULL);
    uint8_t slot_bytes[8] = {0};
    assert(ig_global_set_alignment(constructor_slot, 8) == IG_OK);
    assert(ig_global_set_section(constructor_slot, ".symtab") == IG_ERROR_UNSUPPORTED);
    assert(ig_global_set_section(constructor_slot, NULL) == IG_ERROR_INVALID_ARGUMENT);
    assert(ig_global_set_section(constructor_slot, ".init_array") == IG_OK);
    assert(ig_module_add_symbol_alias(section_mod, "marker_again", "marker", IG_LINKAGE_WEAK,
                                      IG_VISIBILITY_HIDDEN) == IG_OK);
    assert(ig_module_add_symbol_alias(section_mod, "marker_again", "marker", IG_LINKAGE_EXPORTED,
                                      IG_VISIBILITY_DEFAULT) == IG_ERROR_INVALID_ARGUMENT);
    assert(ig_module_add_symbol_alias(section_mod, "self", "self", IG_LINKAGE_EXPORTED,
                                      IG_VISIBILITY_DEFAULT) == IG_ERROR_INVALID_ARGUMENT);
    assert(ig_global_set_initializer(constructor_slot, slot_bytes, sizeof slot_bytes) == IG_OK);
    assert(ig_global_add_reloc(constructor_slot, 0, "marker", 0) == IG_OK);
    assert(ig_module_verify(section_mod) == IG_OK);
    ig_global *external_slot = ig_global_new(section_mod, "external_slot", i64, 1);
    assert(external_slot != NULL);
    assert(ig_global_set_section(external_slot, ".fini_array") == IG_ERROR_INVALID_ARGUMENT);

    ig_module *cross = ig_module_new(ctx, "cross");
    ig_func *reader = ig_func_new(cross, "reader", IG_CC_C, &ptr, 1, i64);
    ig_builder *reader_builder = ig_builder_new(reader);
    uint32_t any = ig_module_add_alias_class(cross, "any", 0);
    uint32_t longs = ig_module_add_alias_class(cross, "long", any);
    assert(any != 0 && longs != 0 && ig_module_add_alias_class(cross, "long", 0) == 0);
    ig_value *address = ig_builder_use(reader_builder, ig_builder_param_var(reader_builder, 0));
    ig_value *access = ig_load(reader_builder, i64, address, 8, 0);
    assert(ig_value_set_alias_class(access, longs) == IG_OK);
    assert(ig_value_set_alias_scope(access, 1, IG_SCOPE_NO_ALIAS) == IG_OK);
    assert(ig_value_set_alias_class(address, longs) != IG_OK);
    assert(ig_builder_ret(reader_builder, access) == IG_OK);
    assert(ig_module_verify(cross) == IG_OK);

    ig_func *picker = ig_func_new(cross, "picker", IG_CC_C, &i64, 1, i64);
    ig_builder *pick = ig_builder_new(picker);
    ig_block *fallback = ig_block_new_named(pick, "fallback");
    ig_block *three = ig_block_new_named(pick, "three");
    ig_value *chosen = ig_builder_use(pick, ig_builder_param_var(pick, 0));
    uint64_t case_values[] = { 3 };
    ig_block *case_blocks[] = { three };
    assert(ig_builder_switch(pick, chosen, fallback, case_values, case_blocks, 1) == IG_OK);
    ig_builder_at(pick, fallback);
    assert(ig_builder_ret(pick, chosen) == IG_OK);
    ig_builder_at(pick, three);
    assert(ig_builder_ret(pick, chosen) == IG_OK);
    assert(ig_module_verify(cross) == IG_OK);

    ig_target *arm = ig_target_new(ctx, IG_TARGET_AARCH64, IG_FORMAT_ELF);
    assert(arm != NULL);
    uint8_t *object_bytes = NULL;
    size_t object_size = 0;
    assert(ig_compile_object_mem(cross, arm, NULL, &object_bytes, &object_size) == IG_OK);
    assert(object_size > 20 && object_bytes[18] == 183);
    ig_free(object_bytes);

    ig_module *ct = ig_module_new(ctx, "constant_time");
    assert(ct != NULL);
    uint32_t ct_file = 0;
    assert(ig_module_add_file(ct, "ct.c", &ct_file) == IG_OK);
    ig_func *plain = ig_func_new(ct, "plain", IG_CC_C, &i64, 1, i64);
    ig_builder *plain_builder = ig_builder_new(plain);
    ig_value *plain_x = ig_builder_use(plain_builder, ig_builder_param_var(plain_builder, 0));
    ig_value *plain_sum = ig_add(plain_builder, plain_x, ig_const_int(plain_builder, i64, 1), 0);
    assert(plain_sum != NULL && ig_builder_ret(plain_builder, plain_sum) == IG_OK);
    ig_ct_violation violation = {0};
    assert(ig_module_check_constant_time(ct, &violation) == IG_OK);
    assert(ig_module_check_constant_time(NULL, &violation) == IG_ERROR_INVALID_ARGUMENT);
    assert(ig_module_check_constant_time(ct, NULL) == IG_ERROR_INVALID_ARGUMENT);

    ig_func *leak = ig_func_new(ct, "leak", IG_CC_C, &i64, 1, i64);
    ig_builder *leak_builder = ig_builder_new(leak);
    assert(ig_builder_set_loc(leak_builder, ct_file, 7, 3) == IG_OK);
    ig_value *secret = ig_builder_use(leak_builder, ig_builder_param_var(leak_builder, 0));
    assert(ig_mark_secret(leak_builder, secret) == IG_OK);
    ig_value *ct_zero = ig_const_int(leak_builder, i64, 0);
    ig_value *choose = ig_icmp(leak_builder, IG_CMP_EQ, secret, ct_zero);
    ig_block *yes = ig_block_new_named(leak_builder, "yes");
    ig_block *no = ig_block_new_named(leak_builder, "no");
    assert(yes && no && ig_builder_brif(leak_builder, choose, yes, no) == IG_OK);
    ig_builder_at(leak_builder, yes);
    assert(ig_builder_ret(leak_builder, ct_zero) == IG_OK);
    ig_builder_at(leak_builder, no);
    assert(ig_builder_ret(leak_builder, ct_zero) == IG_OK);
    assert(ig_module_check_constant_time(ct, &violation) == IG_ERROR_UNDEFINED_BEHAVIOR);
    assert(violation.rule != NULL && strcmp(violation.rule, "a secret value decides a branch") == 0);
    assert(violation.function != NULL && violation.function_len == 4 &&
        memcmp(violation.function, "leak", 4) == 0);
    assert(violation.file != NULL && violation.file_len == 4 &&
        memcmp(violation.file, "ct.c", 4) == 0);
    assert(violation.line == 7 && violation.column == 3);

    ig_context_free(ctx);
    return 0;
}
