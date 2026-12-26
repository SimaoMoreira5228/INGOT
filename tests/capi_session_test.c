#include <ingot.h>
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static ig_session_desc default_desc(uint32_t workers) {
    ig_session_desc desc = {0};
    desc.size = sizeof(desc);
    desc.max_workers = workers;
    desc.max_modules = 16;
    desc.max_functions = 128;
    desc.max_instructions = 1000000;
    desc.max_batch_instructions = 100000;
    desc.max_memory_bytes = 64 * 1024 * 1024;
    return desc;
}

static ig_module *build_module(ig_context *ctx, const char *name, int64_t value) {
    ig_type *i64 = ig_type_int(ctx, 64);
    ig_module *module = ig_module_new(ctx, name);
    assert(module != NULL);
    ig_func *func = ig_func_new(module, "entry", IG_CC_C, &i64, 1, i64);
    assert(func != NULL);
    ig_builder *builder = ig_builder_new(func);
    assert(builder != NULL);
    ig_value *x = ig_builder_use(builder, ig_builder_param_var(builder, 0));
    ig_value *constant = ig_const_int(builder, i64, value);
    ig_value *sum = ig_add(builder, x, constant, 0);
    assert(sum != NULL);
    assert(ig_builder_ret(builder, sum) == IG_OK);
    assert(ig_module_verify(module) == IG_OK);
    return module;
}

static ig_artifact *compile_pair(
    ig_context *ctx,
    ig_target *target,
    uint32_t workers,
    const int64_t *values
) {
    ig_session_desc desc = default_desc(workers);
    ig_session *session = NULL;
    assert(ig_session_create(ctx, &desc, &session) == IG_OK);
    assert(session != NULL);

    for (size_t i = 0; i < 2; i++) {
        char name[32];
        snprintf(name, sizeof(name), "module_%zu", i);
        ig_module *module = build_module(ctx, name, values[i]);
        assert(ig_session_add_module(session, module) == IG_OK);
    }

    ig_compile_request request = {0};
    request.size = sizeof(request);
    request.target = target;
    ig_artifact *artifact = NULL;
    ig_status status = ig_session_compile(session, &request, &artifact);
    if (status != IG_OK) {
        fprintf(stderr, "session compile failed: %s\n", ig_status_string(status));
        assert(0);
    }
    ig_session_destroy(session);
    return artifact;
}

int main(void) {
    ig_context *ctx = ig_context_new();
    assert(ctx != NULL);
    ig_target *target = ig_target_host(ctx);
    assert(target != NULL);

    const int64_t values[2] = { 1, 2 };
    ig_artifact *serial = compile_pair(ctx, target, 1, values);
    ig_artifact *parallel = compile_pair(ctx, target, 2, values);
    assert(ig_artifact_count(serial) == 2);
    assert(ig_artifact_count(parallel) == 2);

    for (size_t i = 0; i < 2; i++) {
        const uint8_t *serial_data = NULL;
        size_t serial_size = 0;
        const uint8_t *parallel_data = NULL;
        size_t parallel_size = 0;
        assert(ig_artifact_data(serial, i, &serial_data, &serial_size) == IG_OK);
        assert(ig_artifact_data(parallel, i, &parallel_data, &parallel_size) == IG_OK);
        assert(serial_size > 64);
        assert(serial_size == parallel_size);
        assert(memcmp(serial_data, parallel_data, serial_size) == 0);
        assert(serial_data[0] == 0x7f && serial_data[1] == 'E' && serial_data[2] == 'L' && serial_data[3] == 'F');
    }

    const uint8_t *unused_data = NULL;
    size_t unused_size = 0;
    assert(ig_artifact_data(serial, 2, &unused_data, &unused_size) == IG_ERROR_NOT_FOUND);
    assert(ig_artifact_data(NULL, 0, &unused_data, &unused_size) == IG_ERROR_INVALID_ARGUMENT);
    ig_artifact_free(serial);
    ig_artifact_free(parallel);
    ig_artifact_free(NULL);

    ig_session *invalid = NULL;
    ig_session_desc bad_desc = default_desc(0);
    assert(ig_session_create(ctx, &bad_desc, &invalid) == IG_ERROR_INVALID_ARGUMENT);
    assert(invalid == NULL);
    bad_desc = default_desc(1);
    bad_desc.size = 0;
    assert(ig_session_create(ctx, &bad_desc, &invalid) == IG_ERROR_INVALID_ARGUMENT);
    assert(ig_session_create(NULL, NULL, &invalid) == IG_ERROR_INVALID_ARGUMENT);
    assert(ig_session_create(ctx, NULL, NULL) == IG_ERROR_INVALID_ARGUMENT);

    ig_session_desc limited_desc = default_desc(2);
    limited_desc.max_memory_bytes = 1;
    ig_session *limited = NULL;
    assert(ig_session_create(ctx, &limited_desc, &limited) == IG_OK);
    ig_module *limited_module = build_module(ctx, "limited", 3);
    assert(ig_session_add_module(limited, limited_module) == IG_OK);
    ig_compile_request request = {0};
    request.size = sizeof(request);
    request.target = target;
    ig_artifact *limited_artifact = NULL;
    assert(ig_session_compile(limited, &request, &limited_artifact) == IG_ERROR_RESOURCE_LIMIT);
    assert(limited_artifact == NULL);
    ig_session_destroy(limited);

    ig_session_desc cancelled_desc = default_desc(1);
    ig_session *cancelled = NULL;
    assert(ig_session_create(ctx, &cancelled_desc, &cancelled) == IG_OK);
    ig_module *cancelled_module = build_module(ctx, "cancelled", 4);
    assert(ig_session_add_module(cancelled, cancelled_module) == IG_OK);
    ig_session_cancel(cancelled);
    assert(ig_session_compile(cancelled, &request, &limited_artifact) == IG_ERROR_CANCELLED);
    assert(limited_artifact == NULL);
    ig_session_destroy(cancelled);

    ig_target_free(target);
    ig_context_free(ctx);
    return 0;
}
