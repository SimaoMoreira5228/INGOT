const std = @import("std");
const ir = @import("mod.zig");

const Allocator = std.mem.Allocator;
const SourceLoc = ir.SourceLoc;

// NOTE: zero is `void`, and type `n` is `types[n - 1]`.
pub const TypeRef = u32;
pub const void_type: TypeRef = 0;

pub const Encoding = enum(u8) {
    signed,
    unsigned,
    signed_char,
    unsigned_char,
    boolean,
    float,
    utf,
};

pub const Qualifier = enum(u8) {
    constant,
    @"volatile",
    restrict,
    atomic,
};

pub const Base = struct {
    name: []const u8,
    size: u32,
    encoding: Encoding,
};

pub const Qualified = struct {
    qualifier: Qualifier,
    type: TypeRef,
};

pub const Typedef = struct {
    name: []const u8,
    type: TypeRef,
};

pub const Array = struct {
    element: TypeRef,
    // NOTE: null when the length is unknown.
    count: ?u64,
    vector: bool = false,
};

pub const Signature = struct {
    result: TypeRef,
    params: []const TypeRef = &.{},
    variadic: bool = false,
    prototyped: bool = true,
};

pub const Member = struct {
    name: []const u8 = "",
    type: TypeRef,
    bit_offset: u64,
    // NOTE: nonzero for a bit field.
    bit_size: u32 = 0,
};

pub const Record = struct {
    name: []const u8 = "",
    is_union: bool,
    complete: bool = false,
    size: u64 = 0,
    members: []const Member = &.{},
};

pub const Enumerator = struct {
    name: []const u8,
    // NOTE: the bits of the value, which the underlying type says how to read.
    value: i64,
};

pub const Enumeration = struct {
    name: []const u8 = "",
    underlying: TypeRef,
    enumerators: []const Enumerator = &.{},
};

pub const pointer_size = 8;

pub const Type = union(enum) {
    base: Base,
    pointer: TypeRef,
    qualified: Qualified,
    typedef: Typedef,
    array: Array,
    function: Signature,
    record: Record,
    enumeration: Enumeration,

    pub fn dupe(self: Type, arena: Allocator) !Type {
        var copy = self;
        switch (copy) {
            .base => |*base| base.name = try arena.dupe(u8, base.name),
            .typedef => |*typedef| typedef.name = try arena.dupe(u8, typedef.name),
            .pointer, .qualified, .array => {},
            .function => |*signature| signature.params = try arena.dupe(TypeRef, signature.params),
            .record => |*record| {
                record.name = try arena.dupe(u8, record.name);
                const members = try arena.dupe(Member, record.members);
                for (members) |*member| {
                    member.name = try arena.dupe(u8, member.name);
                }
                record.members = members;
            },
            .enumeration => |*enumeration| {
                enumeration.name = try arena.dupe(u8, enumeration.name);
                const enumerators = try arena.dupe(Enumerator, enumeration.enumerators);
                for (enumerators) |*enumerator| {
                    enumerator.name = try arena.dupe(u8, enumerator.name);
                }
                enumeration.enumerators = enumerators;
            },
        }
        return copy;
    }
};

pub const Scope = struct {
    parent: u32,
    loc: SourceLoc,
};

pub const Storage = union(enum) {
    none,
    // NOTE: an `alloca` that holds the variable for as long as its scope lasts.
    address: *ir.Value,
    // NOTE: the symbol of a variable with static storage.
    symbol: []const u8,
};

pub const Variable = struct {
    name: []const u8,
    type: TypeRef,
    loc: SourceLoc,
    // NOTE: zero is the function itself, and scope `n` is `scopes[n - 1]`.
    scope: u32 = 0,
    // NOTE: the position among the source parameters counted from one, or zero for a local.
    parameter: u32 = 0,
    storage: Storage = .none,
    // NOTE: when set, the variable is at the address in `storage` rounded up to this.
    realign: u32 = 0,
};

pub const Function = struct {
    loc: SourceLoc,
    result: TypeRef,
    variadic: bool = false,
    prototyped: bool = true,
    scopes: std.ArrayList(Scope) = .empty,
    variables: std.ArrayList(Variable) = .empty,

    pub fn addScope(self: *Function, alloc: Allocator, scope: Scope) !u32 {
        if (scope.parent > self.scopes.items.len) return error.InvalidScope;
        try self.scopes.append(alloc, scope);
        return @intCast(self.scopes.items.len);
    }

    pub fn addVariable(self: *Function, alloc: Allocator, variable: Variable) !void {
        var copy = variable;
        copy.name = try alloc.dupe(u8, variable.name);
        if (copy.storage == .symbol) {
            copy.storage = .{ .symbol = try alloc.dupe(u8, copy.storage.symbol) };
        }
        try self.variables.append(alloc, copy);
    }

    // NOTE: once a pass may move or delete stores, memory no longer says what a variable holds.
    pub fn dropAddresses(self: *Function) void {
        for (self.variables.items) |*variable| {
            if (variable.storage == .address) variable.storage = .none;
        }
    }
};

pub const Global = struct {
    name: []const u8,
    type: TypeRef,
    loc: SourceLoc,
    symbol: []const u8,
};

pub const Info = struct {
    types: std.ArrayList(Type) = .empty,
    globals: std.ArrayList(Global) = .empty,

    pub fn get(self: *const Info, ref: TypeRef) ?*Type {
        if (ref == void_type or ref > self.types.items.len) return null;
        return &self.types.items[ref - 1];
    }

    pub fn addType(self: *Info, alloc: Allocator, ty: Type) !TypeRef {
        if (self.types.items.len >= std.math.maxInt(u32) - 1) return error.OutputTooLarge;
        try self.types.append(alloc, try ty.dupe(alloc));
        return @intCast(self.types.items.len);
    }

    pub fn addGlobal(self: *Info, alloc: Allocator, global: Global) !void {
        const copy = Global{
            .name = try alloc.dupe(u8, global.name),
            .type = global.type,
            .loc = global.loc,
            .symbol = try alloc.dupe(u8, global.symbol),
        };
        // NOTE: a later declaration of a symbol may complete its type, as with `int a[]; int a[4];`.
        for (self.globals.items) |*existing| {
            if (std.mem.eql(u8, existing.symbol, copy.symbol)) {
                existing.* = copy;
                return;
            }
        }
        try self.globals.append(alloc, copy);
    }

    pub fn sizeOf(self: *const Info, ref: TypeRef) ?u64 {
        return sizeIn(self.types.items, ref);
    }
};

// NOTE: null for `void`, functions, incomplete types and reference cycles.
pub fn sizeIn(types: []const Type, ref: TypeRef) ?u64 {
    var current = ref;
    var count: u64 = 1;
    for (0..types.len) |_| {
        if (current == void_type or current > types.len) return null;
        const size: u64 = switch (types[current - 1]) {
            .base => |base| base.size,
            .pointer => pointer_size,
            .function => return null,
            .record => |record| if (record.complete) record.size else return null,
            .qualified => |qualified| {
                current = qualified.type;
                continue;
            },
            .typedef => |typedef| {
                current = typedef.type;
                continue;
            },
            .enumeration => |enumeration| {
                current = enumeration.underlying;
                continue;
            },
            .array => |array| {
                count = std.math.mul(u64, count, array.count orelse return null) catch return null;
                current = array.element;
                continue;
            },
        };
        return std.math.mul(u64, size, count) catch null;
    }
    return null;
}
