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

// NOTE: the argument is the address of this many bytes, which travel on the stack in its place.
pub const StackBlock = struct {
    bytes: u32,
    alignment: u32,
};

pub const ArgPlace = union(enum) {
    assigned,
    stack,
    result_register,
    integer,
    block: StackBlock,
};

pub const ArgAbi = struct {
    layout: ?*const StructLayout = null,
    place: ArgPlace = .assigned,
};
