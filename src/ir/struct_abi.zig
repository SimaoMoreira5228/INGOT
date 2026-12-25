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

// NOTE: `result_register` is the dedicated result pointer register, which only AAPCS64 has.
pub const ArgPlace = enum {
    assigned,
    stack,
    result_register,
};

// NOTE: `layout` marks a pointer as a struct passed by value. `place` is what ABI lowering leaves behind.
pub const ArgAbi = struct {
    layout: ?*const StructLayout = null,
    place: ArgPlace = .assigned,
};
