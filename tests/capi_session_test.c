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


    {
        ig_context *old_ctx = ig_context_new();
        assert(old_ctx != NULL);
        ig_target *old_target = ig_target_host(old_ctx);
        assert(old_target != NULL);
        ig_session_desc old_desc = default_desc(2);
        ig_session *old_session = NULL;
        assert(ig_session_create(old_ctx, &old_desc, &old_session) == IG_OK);
        const int64_t old_values[2] = { 1, 2 };
        for (size_t i = 0; i < 2; i++) {
            char name[32];
            snprintf(name, sizeof(name), "module_%zu", i);
            assert(ig_session_add_module(old_session, build_module(old_ctx, name, old_values[i])) == IG_OK);
        }
        ig_compile_request req = {0};
        req.size = sizeof(req);
        req.target = old_target;

        ig_manifest *old_manifest = NULL;
        assert(ig_session_manifest(old_session, &req, &old_manifest) == IG_OK);
        assert(old_manifest != NULL);
        uint8_t *manifest_bytes = NULL;
        size_t manifest_size = 0;
        assert(ig_manifest_write(old_manifest, &manifest_bytes, &manifest_size) == IG_OK);
        assert(manifest_bytes != NULL && manifest_size > 32);
        ig_manifest *read_manifest = NULL;
        assert(ig_manifest_read(manifest_bytes, manifest_size, &read_manifest) == IG_OK);
        assert(read_manifest != NULL);
        manifest_bytes[manifest_size - 1] ^= 0x55;
        ig_manifest *bad_manifest = NULL;
        assert(ig_manifest_read(manifest_bytes, manifest_size, &bad_manifest) == IG_ERROR_VERIFY);
        assert(bad_manifest == NULL);
        ig_free(manifest_bytes);
        ig_manifest_free(read_manifest);
        ig_manifest_free(NULL);

        ig_artifact *old_artifact = NULL;
        assert(ig_session_compile(old_session, &req, &old_artifact) == IG_OK);
        assert(old_artifact != NULL);
        assert(ig_artifact_compiled_modules(old_artifact) == 2);
        assert(ig_artifact_reused_modules(old_artifact) == 0);
        ig_session_destroy(old_session);

        ig_context *new_ctx = ig_context_new();
        assert(new_ctx != NULL);
        ig_target *new_target = ig_target_host(new_ctx);
        assert(new_target != NULL);
        ig_session_desc new_desc = default_desc(2);
        ig_session *new_session = NULL;
        assert(ig_session_create(new_ctx, &new_desc, &new_session) == IG_OK);
        const int64_t new_values[2] = { 1, 3 };
        for (size_t i = 0; i < 2; i++) {
            char name[32];
            snprintf(name, sizeof(name), "module_%zu", i);
            assert(ig_session_add_module(new_session, build_module(new_ctx, name, new_values[i])) == IG_OK);
        }
        req.target = new_target;

        ig_change_set *changes = NULL;
        assert(ig_session_invalidate(new_session, &req, old_manifest, &changes) == IG_OK);
        assert(changes != NULL);
        assert(ig_change_set_module_count(changes) == 2);
        assert(ig_change_set_module_invalid(changes, 0) == 0);
        assert(ig_change_set_module_invalid(changes, 1) == 1);
        assert(ig_change_set_module_invalid(changes, 2) == 1);
        assert(ig_change_set_invalid_modules(changes) == 1);
        assert(ig_change_set_invalid_functions(changes) == 1);
        assert(ig_change_set_environment_changed(changes) == 0);
        ig_change_set_free(changes);
        ig_change_set_free(NULL);

        ig_artifact *incremental = NULL;
        assert(ig_session_compile_incremental(
            new_session,
            &req,
            old_manifest,
            old_artifact,
            &incremental
        ) == IG_OK);
        assert(incremental != NULL);
        assert(ig_artifact_count(incremental) == 2);
        assert(ig_artifact_compiled_modules(incremental) == 1);
        assert(ig_artifact_reused_modules(incremental) == 1);
        const uint8_t *old_reused = NULL;
        size_t old_reused_size = 0;
        const uint8_t *new_reused = NULL;
        size_t new_reused_size = 0;
        assert(ig_artifact_data(old_artifact, 0, &old_reused, &old_reused_size) == IG_OK);
        assert(ig_artifact_data(incremental, 0, &new_reused, &new_reused_size) == IG_OK);
        assert(old_reused_size == new_reused_size);
        assert(memcmp(old_reused, new_reused, old_reused_size) == 0);

        ig_artifact_free(incremental);
        ig_artifact_free(old_artifact);
        ig_manifest_free(old_manifest);
        ig_session_destroy(new_session);
        ig_target_free(new_target);
        ig_context_free(new_ctx);
        ig_target_free(old_target);
        ig_context_free(old_ctx);
    }

    {
        ig_context *side_ctx = ig_context_new();
        assert(side_ctx != NULL);
        ig_target *side_target = ig_target_host(side_ctx);
        assert(side_target != NULL);
        ig_module *side_module = build_module(side_ctx, "sidecar_module", 5);
        uint8_t *side_bytes = NULL;
        size_t side_size = 0;
        assert(ig_sidecar_write(side_module, side_target, &side_bytes, &side_size) == IG_OK);
        assert(side_bytes != NULL && side_size > 64);
        const char *side_path = ".zig-cache/capi-sidecar-test.igb";
        FILE *side_file = fopen(side_path, "wb");
        assert(side_file != NULL);
        assert(fwrite(side_bytes, 1, side_size, side_file) == side_size);
        assert(fclose(side_file) == 0);

        ig_sidecar_request side_req = {0};
        side_req.size = sizeof(side_req);
        side_req.target = side_target;
        side_req.object_path = "libsidecar.a";
        side_req.sidecar_path = side_path;
        ig_sidecar_resolution *resolution = NULL;
        assert(ig_sidecar_resolve(side_ctx, &side_req, &resolution) == IG_OK);
        assert(resolution != NULL);
        assert(ig_sidecar_resolution_representation(resolution) == IG_REPRESENTATION_IR_SIDECAR);
        assert(strcmp(ig_sidecar_resolution_object_path(resolution), "libsidecar.a") == 0);
        assert(strcmp(ig_sidecar_resolution_sidecar_path(resolution), side_path) == 0);
        assert(ig_sidecar_resolution_digest(resolution) != NULL);
        ig_module *resolved_module = ig_sidecar_resolution_module(resolution);
        assert(resolved_module != NULL);
        assert(ig_module_find_func(resolved_module, "entry") != NULL);
        ig_sidecar_resolution_free(resolution);
        resolution = NULL;

        uint8_t wrong_digest[32];
        memset(wrong_digest, 0, sizeof(wrong_digest));
        side_req.expected_digest = wrong_digest;
        assert(ig_sidecar_resolve(side_ctx, &side_req, &resolution) == IG_ERROR_VERIFY);
        assert(resolution == NULL);
        side_req.expected_digest = NULL;

        ig_target *wrong_target = ig_target_new(side_ctx, IG_TARGET_X86_64, IG_FORMAT_RDI);
        assert(wrong_target != NULL);
        side_req.target = wrong_target;
        assert(ig_sidecar_resolve(side_ctx, &side_req, &resolution) == IG_ERROR_TARGET);
        assert(resolution == NULL);
        ig_target_free(wrong_target);

        side_req.target = side_target;
        side_req.sidecar_path = NULL;
        assert(ig_sidecar_resolve(side_ctx, &side_req, &resolution) == IG_OK);
        assert(resolution != NULL);
        assert(ig_sidecar_resolution_representation(resolution) == IG_REPRESENTATION_NATIVE_OBJECT);
        assert(strcmp(ig_sidecar_resolution_object_path(resolution), "libsidecar.a") == 0);
        assert(ig_sidecar_resolution_sidecar_path(resolution) == NULL);
        assert(ig_sidecar_resolution_digest(resolution) == NULL);
        assert(ig_sidecar_resolution_module(resolution) == NULL);
        ig_sidecar_resolution_free(resolution);
        ig_sidecar_resolution_free(NULL);

        assert(remove(side_path) == 0);
        ig_free(side_bytes);
        ig_target_free(side_target);
        ig_context_free(side_ctx);
    }

    ig_target_free(target);
    ig_context_free(ctx);
    return 0;
}
