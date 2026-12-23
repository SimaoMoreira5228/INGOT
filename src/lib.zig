pub const ir = @import("ir/ir.zig");
pub const types = @import("ir/types.zig");
pub const builder = @import("ir/builder.zig");
pub const verifier = @import("ir/verifier.zig");
pub const text = @import("ir/text.zig");
pub const binary = @import("ir/binary.zig");
pub const opt = @import("opt/optimize.zig");
pub const legalize = @import("opt/legalize.zig");
pub const remarks = @import("diagnostics/remarks.zig");
pub const rewrite = @import("opt/rewrite.zig");
pub const interp = @import("interp/interp.zig");
pub const qbe = @import("frontend/qbe/qbe.zig");
pub const bigint = @import("ir/bigint.zig");
pub const codegen = @import("backend/x86_64/codegen.zig");
pub const encode = @import("x86_64_gen");
pub const aarch64 = @import("backend/aarch64/codegen.zig");
pub const aarch64_encode = @import("aarch64_gen");
pub const riscv64 = @import("backend/riscv64/codegen.zig");
pub const riscv64_encode = @import("riscv64_gen");
pub const elf = @import("emit/elf/elf.zig");
pub const coff = @import("emit/coff/coff.zig");
pub const rdi = @import("emit/rdi/rdi.zig");
pub const object = @import("emit/object.zig");
pub const cache = @import("cache/content.zig");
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
