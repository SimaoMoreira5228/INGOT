const std = @import("std");
const debug = @import("../../ir/debug.zig");
const object_types = @import("../types.zig");
const rdi_format = @import("format.zig");
const rdi_names = @import("names.zig");

const Allocator = std.mem.Allocator;
const Writer = rdi_format.Writer;
const TypeKind = rdi_format.TypeKind;
const IndexedName = rdi_names.IndexedName;

// NOTE: node 0 is nil and node 1 is `void`, so type `n` of the IR is node `n + 1`.
pub fn nodeIndex(ref: debug.TypeRef) u32 {
    return ref + 1;
}

const Node = struct {
    kind: TypeKind,
    flags: u16 = 0,
    size: u32 = 0,
    fields: [3]u32 = .{ 0, 0, 0 },
};

pub const Table = struct {
    arena: Allocator,
    types: []const debug.Type,
    strings: *rdi_names.StringInterner,
    index_runs: *std.ArrayList(u32),
    names: *std.ArrayList(IndexedName),
    nodes: *std.ArrayList(u8),
    udts: *std.ArrayList(u8),
    members: *std.ArrayList(u8),
    enum_members: *std.ArrayList(u8),
    // NOTE: nodes for bit fields and functions, which follow those of the IR types.
    extra: std.ArrayList(Node) = .empty,
    udt_count: u32 = 1,
    member_count: u32 = 1,
    enum_member_count: u32 = 1,

    fn writer(self: *Table, list: *std.ArrayList(u8)) Writer {
        return .{ .alloc = self.arena, .list = list };
    }

    fn put(self: *Table, node: Node) !void {
        var out = self.writer(self.nodes);
        try out.writeU16(@backingInt(node.kind));
        try out.writeU16(node.flags);
        try out.writeU32(node.size);
        for (node.fields) |field| {
            try out.writeU32(field);
        }
    }

    fn nextExtra(self: *const Table) u32 {
        return @intCast(self.types.len + 2 + self.extra.items.len);
    }

    fn named(self: *Table, name: []const u8, index: u32) !u32 {
        if (name.len != 0) try self.names.append(self.arena, .{ .name = name, .idx = index });
        return self.strings.intern(name);
    }

    // NOTE: every section starts with a zeroed entry, and `signatures` follow the IR types in order.
    pub fn write(self: *Table, signatures: []const debug.Signature) !void {
        var out = self.writer(self.nodes);
        try out.zeros(rdi_format.sizes.type_node);
        out = self.writer(self.udts);
        try out.zeros(rdi_format.sizes.udt);
        out = self.writer(self.members);
        try out.zeros(rdi_format.sizes.member);
        out = self.writer(self.enum_members);
        try out.zeros(rdi_format.sizes.enum_member);

        try self.put(.{ .kind = .void, .fields = .{ try self.named("Void", 1), 0, 0 } });
        const first_signature = self.types.len + 2;
        var functions: std.ArrayList(Node) = .empty;
        for (signatures) |signature| {
            try functions.append(self.arena, try self.function(signature));
        }
        try self.extra.appendSlice(self.arena, functions.items);
        std.debug.assert(first_signature == self.nextExtra() - signatures.len);

        for (self.types, 1..) |ty, ref| {
            try self.put(try self.describe(ty, nodeIndex(@intCast(ref))));
        }
        for (self.extra.items) |extra| {
            try self.put(extra);
        }
    }

    fn function(self: *Table, signature: debug.Signature) !Node {
        const first = std.math.cast(u32, self.index_runs.items.len) orelse return error.OutputTooLarge;
        for (signature.params) |param| {
            try self.index_runs.append(self.arena, nodeIndex(param));
        }
        const count: u32 = @intCast(signature.params.len);
        return .{
            .kind = .function,
            .size = debug.pointer_size,
            .fields = .{ nodeIndex(signature.result), count, if (count == 0) 0 else first },
        };
    }

    fn byteSize(self: *const Table, ref: debug.TypeRef) u32 {
        return std.math.cast(u32, debug.sizeIn(self.types, ref) orelse 0) orelse 0;
    }

    fn describe(self: *Table, ty: debug.Type, index: u32) !Node {
        switch (ty) {
            .base => |base| {
                const kind = builtinKind(base) orelse {
                    return .{ .kind = .alias, .size = base.size, .fields = .{ try self.named(base.name, index), 1, 0 } };
                };
                return .{ .kind = kind, .size = base.size, .fields = .{ try self.named(base.name, index), 0, 0 } };
            },
            .pointer => |pointee| return .{
                .kind = .ptr,
                .size = debug.pointer_size,
                .fields = .{ nodeIndex(pointee), 0, 0 },
            },
            .qualified => |qualified| return .{
                .kind = .modifier,
                .flags = switch (qualified.qualifier) {
                    .constant => 1,
                    .@"volatile" => 2,
                    .restrict => 4,
                    .atomic => 0,
                },
                .size = self.byteSize(qualified.type),
                .fields = .{ nodeIndex(qualified.type), 0, 0 },
            },
            .typedef => |typedef| return .{
                .kind = .alias,
                .size = self.byteSize(typedef.type),
                .fields = .{ try self.named(typedef.name, index), nodeIndex(typedef.type), 0 },
            },
            .array => |array| return .{
                .kind = .array,
                .size = std.math.cast(u32, (debug.sizeIn(self.types, array.element) orelse 0) *| (array.count orelse 0)) orelse 0,
                .fields = .{ nodeIndex(array.element), std.math.cast(u32, array.count orelse 0) orelse 0, 0 },
            },
            .function => |signature| return self.function(signature),
            .record => |described| return self.record(described, index),
            .enumeration => |enumeration| {
                const first = self.enum_member_count;
                var out = self.writer(self.enum_members);
                for (enumeration.enumerators) |enumerator| {
                    try out.writeU32(try self.strings.intern(enumerator.name));
                    try out.writeU32(0);
                    try out.writeU64(@bitCast(enumerator.value));
                }
                const count: u32 = @intCast(enumeration.enumerators.len);
                self.enum_member_count += count;
                const udt_index = try self.udt(index, 1, first, count);
                return .{
                    .kind = .enumeration,
                    .size = self.byteSize(enumeration.underlying),
                    .fields = .{ try self.named(enumeration.name, index), nodeIndex(enumeration.underlying), udt_index },
                };
            },
        }
    }

    fn udt(self: *Table, self_index: u32, flags: u8, member_first: u32, member_count: u32) !u32 {
        var out = self.writer(self.udts);
        try out.writeU32(self_index);
        try out.writeU8(flags);
        try out.writeU8(0);
        try out.writeU16(0);
        try out.writeU32(member_first);
        try out.writeU32(member_count);
        try out.zeros(rdi_format.sizes.udt - 16);
        const index = self.udt_count;
        self.udt_count += 1;
        return index;
    }

    fn record(self: *Table, described: debug.Record, index: u32) !Node {
        const name = try self.named(described.name, index);
        if (!described.complete) {
            const kind: TypeKind = if (described.is_union) .incomplete_union else .incomplete_structure;
            return .{ .kind = kind, .fields = .{ name, 0, 0 } };
        }

        const data_field: u16 = 1;
        const first = self.member_count;
        var out = self.writer(self.members);
        for (described.members) |member| {
            var type_index = nodeIndex(member.type);
            var offset = member.bit_offset / 8;
            if (member.bit_size != 0) {
                const unit_bits = @max(1, debug.sizeIn(self.types, member.type) orelse 1) * 8;
                offset = member.bit_offset / unit_bits * (unit_bits / 8);
                type_index = self.nextExtra();
                try self.extra.append(self.arena, .{
                    .kind = .bit_field,
                    .size = self.byteSize(member.type),
                    .fields = .{ nodeIndex(member.type), @intCast(member.bit_offset % unit_bits), member.bit_size },
                });
            }
            try out.writeU16(data_field);
            try out.writeU16(0);
            try out.writeU32(try self.strings.intern(member.name));
            try out.writeU32(type_index);
            try out.writeU32(std.math.cast(u32, offset) orelse return error.OutputTooLarge);
        }
        const count: u32 = @intCast(described.members.len);
        self.member_count += count;
        return .{
            .kind = if (described.is_union) .union_type else .structure,
            .size = std.math.cast(u32, described.size) orelse return error.OutputTooLarge,
            .fields = .{ name, 0, try self.udt(index, 0, first, count) },
        };
    }
};

fn builtinKind(base: debug.Base) ?TypeKind {
    return switch (base.encoding) {
        .signed => rdi_format.signedTypeKind(base.size),
        .unsigned => rdi_format.unsignedTypeKind(base.size),
        .signed_char => .char8,
        .unsigned_char => .uchar8,
        .boolean => if (base.size == 1) .boolean else null,
        .float => rdi_format.floatTypeKind(base.size, base.name),
        .utf => rdi_format.unsignedTypeKind(base.size),
    };
}

pub fn signatureOf(arena: Allocator, func: *const object_types.DebugFunction) !debug.Signature {
    var params: std.ArrayList(debug.TypeRef) = .empty;
    var position: u32 = 1;
    while (true) : (position += 1) {
        const found = for (func.variables) |variable| {
            if (variable.parameter == position) break variable.type;
        } else break;
        try params.append(arena, found);
    }
    return .{ .result = func.result, .params = params.items };
}
