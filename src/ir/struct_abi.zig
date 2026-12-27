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

pub const ArgPlace = enum {
    assigned,
    stack,
    result_register,
    integer,
};

pub const ArgAbi = struct {
    layout: ?*const StructLayout = null,
    place: ArgPlace = .assigned,
};
