const types = @import("types.zig");
const Type = types.Type;

pub const StructField = struct {
    ty: *const Type,
    offset: u32,
};

pub const StructLayout = struct {
    name: []const u8,
    size: u32,
    alignment: u32,
    fields: []const StructField,
};

// NOTE: `layout` marks a pointer as a struct passed by value. `on_stack` is what ABI lowering leaves behind.
pub const ArgAbi = struct {
    layout: ?*const StructLayout = null,
    on_stack: bool = false,
};
