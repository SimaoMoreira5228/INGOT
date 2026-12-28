const std = @import("std");
const ir = @import("../mod.zig");
const debug = @import("../debug.zig");
const format = @import("format.zig");

const Writer = format.Writer;
const Reader = format.Reader;

const Tag = std.meta.Tag(debug.Type);
const StorageTag = std.meta.Tag(debug.Storage);

pub fn encodeModule(writer: *Writer, module: *const ir.Module) !void {
    const section = try writer.beginSection();

    try writer.writeCount(module.debug.types.items.len);
    for (module.debug.types.items) |ty| {
        try encodeType(writer, ty);
    }

    try writer.writeCount(module.debug.globals.items.len);
    for (module.debug.globals.items) |global| {
        try writer.writeString(global.name);
        try writer.writeString(global.symbol);
        try writer.writeU32(global.type);
        try encodeLoc(writer, global.loc);
    }

    try writer.endSection(section);
}

pub fn decodeModule(body: *Reader, module: *ir.Module, tmp: std.mem.Allocator) !void {
    var reader = try body.readSection();
    const alloc = module.ctx.alloc;

    const type_count = try reader.readCount(2);
    for (0..type_count) |_| {
        _ = try module.debug.addType(alloc, try decodeType(&reader, tmp));
    }

    const global_count = try reader.readCount(21);
    for (0..global_count) |_| {
        const name = try reader.readString();
        const symbol = try reader.readString();
        const ty = try reader.readU32();
        const loc = try decodeLoc(&reader);
        try module.debug.addGlobal(alloc, .{ .name = name, .type = ty, .loc = loc, .symbol = symbol });
    }

    try reader.expectEnd();
}

pub fn encodeLoc(writer: *Writer, loc: ir.SourceLoc) !void {
    try writer.writeU32(loc.file);
    try writer.writeU32(loc.line);
    try writer.writeU32(loc.column);
    try writer.writeU32(loc.scope);
    try writer.writeBool(loc.prologue);
}

pub fn decodeLoc(reader: *Reader) !ir.SourceLoc {
    return .{
        .file = try reader.readU32(),
        .line = try reader.readU32(),
        .column = try reader.readU32(),
        .scope = try reader.readU32(),
        .prologue = try reader.readBool(),
    };
}

fn encodeType(writer: *Writer, ty: debug.Type) !void {
    try writer.writeU8(@backingInt(std.meta.activeTag(ty)));
    switch (ty) {
        .base => |base| {
            try writer.writeString(base.name);
            try writer.writeU32(base.size);
            try writer.writeU8(@backingInt(base.encoding));
        },
        .pointer => |pointee| try writer.writeU32(pointee),
        .qualified => |qualified| {
            try writer.writeU8(@backingInt(qualified.qualifier));
            try writer.writeU32(qualified.type);
        },
        .typedef => |typedef| {
            try writer.writeString(typedef.name);
            try writer.writeU32(typedef.type);
        },
        .array => |array| {
            try writer.writeU32(array.element);
            try writer.writeBool(array.count != null);
            try writer.writeU64(array.count orelse 0);
            try writer.writeBool(array.vector);
        },
        .function => |signature| {
            try writer.writeU32(signature.result);
            try writer.writeCount(signature.params.len);
            for (signature.params) |param| {
                try writer.writeU32(param);
            }
            try writer.writeBool(signature.variadic);
            try writer.writeBool(signature.prototyped);
        },
        .record => |record| {
            try writer.writeString(record.name);
            try writer.writeBool(record.is_union);
            try writer.writeBool(record.complete);
            try writer.writeU64(record.size);
            try writer.writeCount(record.members.len);
            for (record.members) |member| {
                try writer.writeString(member.name);
                try writer.writeU32(member.type);
                try writer.writeU64(member.bit_offset);
                try writer.writeU32(member.bit_size);
            }
        },
        .enumeration => |enumeration| {
            try writer.writeString(enumeration.name);
            try writer.writeU32(enumeration.underlying);
            try writer.writeCount(enumeration.enumerators.len);
            for (enumeration.enumerators) |enumerator| {
                try writer.writeString(enumerator.name);
                try writer.writeU64(@bitCast(enumerator.value));
            }
        },
    }
}

// NOTE: the strings stay borrowed from the input, and the caller copies the type.
fn decodeType(reader: *Reader, tmp: std.mem.Allocator) !debug.Type {
    const tag = std.enums.fromInt(Tag, try reader.readU8()) orelse return error.InvalidDebugInfo;
    switch (tag) {
        .base => return .{ .base = .{
            .name = try reader.readString(),
            .size = try reader.readU32(),
            .encoding = std.enums.fromInt(debug.Encoding, try reader.readU8()) orelse return error.InvalidDebugInfo,
        } },
        .pointer => return .{ .pointer = try reader.readU32() },
        .qualified => return .{ .qualified = .{
            .qualifier = std.enums.fromInt(debug.Qualifier, try reader.readU8()) orelse
                return error.InvalidDebugInfo,
            .type = try reader.readU32(),
        } },
        .typedef => return .{ .typedef = .{
            .name = try reader.readString(),
            .type = try reader.readU32(),
        } },
        .array => {
            const element = try reader.readU32();
            const counted = try reader.readBool();
            const count = try reader.readU64();
            return .{ .array = .{
                .element = element,
                .count = if (counted) count else null,
                .vector = try reader.readBool(),
            } };
        },
        .function => {
            const result = try reader.readU32();
            const params = try tmp.alloc(debug.TypeRef, try reader.readCount(4));
            for (params) |*param| {
                param.* = try reader.readU32();
            }
            return .{ .function = .{
                .result = result,
                .params = params,
                .variadic = try reader.readBool(),
                .prototyped = try reader.readBool(),
            } };
        },
        .record => {
            const name = try reader.readString();
            const is_union = try reader.readBool();
            const complete = try reader.readBool();
            const size = try reader.readU64();
            const members = try tmp.alloc(debug.Member, try reader.readCount(20));
            for (members) |*member| {
                member.* = .{
                    .name = try reader.readString(),
                    .type = try reader.readU32(),
                    .bit_offset = try reader.readU64(),
                    .bit_size = try reader.readU32(),
                };
            }
            return .{ .record = .{
                .name = name,
                .is_union = is_union,
                .complete = complete,
                .size = size,
                .members = members,
            } };
        },
        .enumeration => {
            const name = try reader.readString();
            const underlying = try reader.readU32();
            const enumerators = try tmp.alloc(debug.Enumerator, try reader.readCount(12));
            for (enumerators) |*enumerator| {
                enumerator.* = .{
                    .name = try reader.readString(),
                    .value = @bitCast(try reader.readU64()),
                };
            }
            return .{ .enumeration = .{ .name = name, .underlying = underlying, .enumerators = enumerators } };
        },
    }
}

pub fn encodeFunction(writer: *Writer, func: *const ir.Function) !void {
    const described = func.debug orelse return writer.writeBool(false);
    try writer.writeBool(true);
    try encodeLoc(writer, described.loc);
    try writer.writeU32(described.result);
    try writer.writeBool(described.variadic);
    try writer.writeBool(described.prototyped);

    try writer.writeCount(described.scopes.items.len);
    for (described.scopes.items) |scope| {
        try writer.writeU32(scope.parent);
        try encodeLoc(writer, scope.loc);
    }

    try writer.writeCount(described.variables.items.len);
    for (described.variables.items) |variable| {
        try writer.writeString(variable.name);
        try writer.writeU32(variable.type);
        try encodeLoc(writer, variable.loc);
        try writer.writeU32(variable.scope);
        try writer.writeU32(variable.parameter);
        try writer.writeU32(variable.realign);
        try encodeStorage(writer, variable.storage);
    }
}

fn encodeStorage(writer: *Writer, storage: debug.Storage) !void {
    // NOTE: a removed `alloca` is no longer among the values.
    if (storage == .address and storage.address.block == null) {
        return writer.writeU8(@backingInt(StorageTag.none));
    }
    try writer.writeU8(@backingInt(std.meta.activeTag(storage)));
    switch (storage) {
        .none => {},
        .address => |value| try writer.writeU32(value.id),
        .symbol => |symbol| try writer.writeString(symbol),
    }
}

pub fn decodeFunction(
    reader: *Reader,
    func: *ir.Function,
    values: *const std.AutoHashMap(u32, *ir.Value),
) !void {
    if (!try reader.readBool()) return;
    const alloc = func.module.ctx.alloc;
    const loc = try decodeLoc(reader);
    const described = try func.describe(loc, try reader.readU32());
    described.variadic = try reader.readBool();
    described.prototyped = try reader.readBool();

    const scope_count = try reader.readCount(21);
    for (0..scope_count) |_| {
        const parent = try reader.readU32();
        _ = try described.addScope(alloc, .{ .parent = parent, .loc = try decodeLoc(reader) });
    }

    const variable_count = try reader.readCount(38);
    for (0..variable_count) |_| {
        var variable = debug.Variable{
            .name = try reader.readString(),
            .type = try reader.readU32(),
            .loc = try decodeLoc(reader),
            .scope = try reader.readU32(),
            .parameter = try reader.readU32(),
            .realign = try reader.readU32(),
        };
        const tag = std.enums.fromInt(StorageTag, try reader.readU8()) orelse return error.InvalidDebugInfo;
        variable.storage = switch (tag) {
            .none => .none,
            .address => .{ .address = values.get(try reader.readU32()) orelse return error.UnknownValueId },
            .symbol => .{ .symbol = try reader.readString() },
        };
        try described.addVariable(alloc, variable);
    }
}
