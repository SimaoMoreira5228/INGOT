pub const ir = @import("ir/ir.zig");
pub const types = @import("ir/types.zig");
pub const builder = @import("ir/builder.zig");
pub const verifier = @import("ir/verifier.zig");
pub const text = @import("ir/text.zig");
pub const interp = @import("interp/interp.zig");
pub const capi = @import("capi/ingot_c.zig");

comptime {
    _ = capi;
}

test {
    _ = @import("ir/ir_test.zig");
    _ = @import("ir/text_test.zig");
    _ = @import("interp/interp_test.zig");
    _ = @import("integration_test.zig");
}
