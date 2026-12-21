pub const ir = @import("ir/ir.zig");
pub const types = @import("ir/types.zig");
pub const builder = @import("ir/builder.zig");
pub const verifier = @import("ir/verifier.zig");
pub const text = @import("ir/text.zig");
pub const binary = @import("ir/binary.zig");
pub const opt = @import("opt/optimize.zig");
pub const rewrite = @import("opt/rewrite.zig");
pub const interp = @import("interp/interp.zig");
pub const qbe = @import("frontend/qbe.zig");
pub const bigint = @import("ir/bigint.zig");
pub const codegen = @import("target/x86_64/codegen.zig");
pub const encode = @import("target/x86_64/encode.zig");
pub const aarch64 = @import("target/aarch64/codegen.zig");
pub const aarch64_encode = @import("target/aarch64/encode.zig");
pub const elf = @import("emit/elf.zig");
pub const object = @import("emit/object.zig");
pub const jit = @import("jit/jit.zig");
pub const capi = @import("capi/ingot_c.zig");
pub const capi_builder_ops = @import("capi/builder_ops.zig");
pub const capi_compile = @import("capi/compile.zig");
pub const capi_callconv = @import("capi/callconv_ops.zig");

comptime {
    _ = capi;
    _ = capi_builder_ops;
    _ = capi_compile;
    _ = capi_callconv;
}

test {
    _ = @import("analysis/dominators_test.zig");
    _ = @import("analysis/loops_test.zig");
    _ = @import("ir/ir_test.zig");
    _ = @import("ir/text_test.zig");
    _ = @import("ir/binary_test.zig");
    _ = @import("ir/features_test.zig");
    _ = @import("ir/callconv_test.zig");
    _ = @import("opt/opt_test.zig");
    _ = @import("opt/rewrite_test.zig");
    _ = @import("opt/sccp_test.zig");
    _ = @import("opt/licm_test.zig");
    _ = @import("opt/mem2reg_test.zig");
    _ = @import("opt/mem2reg_qbe_test.zig");
    _ = @import("opt/memory_test.zig");
    _ = @import("opt/jit_opt_test.zig");
    _ = @import("interp/interp_test.zig");
    _ = @import("interp/wide_test.zig");
    _ = @import("interp/feature_test.zig");
    _ = @import("integration_test.zig");
    _ = @import("differential_test.zig");
    _ = @import("target/x86_64/codegen_test.zig");
    _ = @import("target/x86_64/mir_test.zig");
    _ = @import("target/x86_64/mir_global_test.zig");
    _ = @import("target/aarch64/encode_test.zig");
    _ = @import("target/aarch64/codegen_test.zig");
    _ = @import("emit/elf_test.zig");
    _ = @import("emit/aarch64_test.zig");
    _ = @import("aarch64_e2e_test.zig");
    _ = @import("jit/jit_test.zig");
    _ = @import("jit/jit_call_test.zig");
    _ = @import("jit/jit_float_test.zig");
    _ = @import("jit/jit_checked_test.zig");
    _ = @import("jit/jit_tail_test.zig");
    _ = @import("jit/jit_callconv_test.zig");
    _ = @import("qbe_test.zig");
}
