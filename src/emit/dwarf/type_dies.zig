const std = @import("std");
const debug = @import("../../ir/debug.zig");
const die = @import("die.zig");

const Writer = die.Writer;
const tag = die.tag;
const at = die.at;

// NOTE: returns where each type begins, counted from the start of the unit.
pub fn write(writer: *Writer, types: []const debug.Type, unit_start: usize) ![]const u32 {
    const offsets = try writer.alloc.alloc(u32, types.len);
    for (types, offsets) |ty, *offset| {
        offset.* = std.math.cast(u32, writer.info.items.len - unit_start) orelse return error.OutputTooLarge;
        try writeType(writer, types, ty);
    }
    return offsets;
}

fn writeType(writer: *Writer, types: []const debug.Type, ty: debug.Type) !void {
    switch (ty) {
        .base => |base| {
            writer.begin(tag.base_type);
            try writer.name(base.name);
            try writer.data1(at.encoding, encoding(base.encoding));
            try writer.udata(at.byte_size, base.size);
            try writer.end(false);
        },
        .pointer => |pointee| {
            writer.begin(tag.pointer_type);
            try writer.udata(at.byte_size, debug.pointer_size);
            try writer.typeRef(pointee);
            try writer.end(false);
        },
        .qualified => |qualified| {
            writer.begin(switch (qualified.qualifier) {
                .constant => tag.const_type,
                .@"volatile" => tag.volatile_type,
                .restrict => tag.restrict_type,
                .atomic => tag.atomic_type,
            });
            try writer.typeRef(qualified.type);
            try writer.end(false);
        },
        .typedef => |typedef| {
            writer.begin(tag.typedef);
            try writer.name(typedef.name);
            try writer.typeRef(typedef.type);
            try writer.end(false);
        },
        .array => |array| {
            writer.begin(tag.array_type);
            try writer.typeRef(array.element);
            if (array.vector) try writer.flag(at.gnu_vector);
            try writer.end(true);

            writer.begin(tag.subrange_type);
            if (array.count) |count| try writer.udata(at.count, count);
            try writer.end(false);
            try writer.endChildren();
        },
        .function => |signature| {
            writer.begin(tag.subroutine_type);
            try writer.typeRef(signature.result);
            if (signature.prototyped) try writer.flag(at.prototyped);
            try writer.end(true);

            for (signature.params) |param| {
                writer.begin(tag.formal_parameter);
                try writer.typeRef(param);
                try writer.end(false);
            }
            if (signature.variadic) {
                writer.begin(tag.unspecified_parameters);
                try writer.end(false);
            }
            try writer.endChildren();
        },
        .record => |record| try writeRecord(writer, record),
        .enumeration => |enumeration| {
            const signed = switch (types[enumeration.underlying - 1].base.encoding) {
                .signed, .signed_char => true,
                else => false,
            };
            writer.begin(tag.enumeration_type);
            try writer.name(enumeration.name);
            try writer.typeRef(enumeration.underlying);
            try writer.udata(at.byte_size, types[enumeration.underlying - 1].base.size);
            try writer.end(true);

            for (enumeration.enumerators) |enumerator| {
                writer.begin(tag.enumerator);
                try writer.name(enumerator.name);
                if (signed) {
                    try writer.sdata(at.const_value, enumerator.value);
                } else {
                    try writer.udata(at.const_value, @bitCast(enumerator.value));
                }
                try writer.end(false);
            }
            try writer.endChildren();
        },
    }
}

fn writeRecord(writer: *Writer, record: debug.Record) !void {
    writer.begin(if (record.is_union) tag.union_type else tag.structure_type);
    try writer.name(record.name);
    if (!record.complete) {
        try writer.flag(at.declaration);
        try writer.end(false);
        return;
    }
    try writer.udata(at.byte_size, record.size);
    try writer.end(true);

    for (record.members) |member| {
        writer.begin(tag.member);
        try writer.name(member.name);
        try writer.typeRef(member.type);
        if (member.bit_size != 0) {
            try writer.udata(at.bit_size, member.bit_size);
            try writer.udata(at.data_bit_offset, member.bit_offset);
        } else {
            try writer.udata(at.data_member_location, member.bit_offset / 8);
        }
        try writer.end(false);
    }
    try writer.endChildren();
}

fn encoding(kind: debug.Encoding) u8 {
    return switch (kind) {
        .boolean => 0x02,
        .float => 0x04,
        .signed => 0x05,
        .signed_char => 0x06,
        .unsigned => 0x07,
        .unsigned_char => 0x08,
        .utf => 0x10,
    };
}
