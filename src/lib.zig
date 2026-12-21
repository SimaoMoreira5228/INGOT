pub const ir = @import("ir/ir.zig");
pub const types = @import("ir/types.zig");
pub const builder = @import("ir/builder.zig");
pub const verifier = @import("ir/verifier.zig");
pub const capi = @import("capi/ingot_c.zig");

comptime {
    _ = capi;
}

test {
    _ = @import("ir/ir_test.zig");
}
