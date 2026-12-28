const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const Cursor = @import("cursor.zig").Cursor;

const frame_alignment = 16;
const max_alignment = 4096;

fn constantCount(alloca: *const ir.Value) ?u64 {
    if (alloca.operands.len == 0) return 1;
    const count = alloca.operands[0];
    if (count.op != .const_int or count.extra != .int_const) return null;
    return ir.intConstToU64(count.extra.int_const);
}

// NOTE: no backend aligns its frame past 16 bytes, so stronger requests round the address up.
pub fn lowerOveraligned(func: *ir.Function) !bool {
    var changed = false;
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| {
            current = value.next;
            if (value.op != .alloca or value.extra != .alloca or value.secret) continue;

            const info = value.extra.alloca;
            if (info.alignment <= frame_alignment or info.alignment > max_alignment) continue;
            if (!std.math.isPowerOfTwo(info.alignment)) continue;
            const count = constantCount(value) orelse continue;
            const bytes = std.math.mul(u64, info.elem_ty.sizeBytes(), count) catch continue;
            const padded = std.math.add(u64, bytes, info.alignment) catch continue;

            var cursor = Cursor{ .func = func, .block = block, .before = value, .loc = value.source_loc };
            const word = try cursor.intType(8);
            const byte = try cursor.intType(1);
            const storage = try cursor.emit(.alloca, value.ty, &.{try cursor.constant(word, padded)}, .{
                .alloca = .{ .elem_ty = byte, .alignment = frame_alignment },
            });
            const address = try cursor.emit(.bitcast, word, &.{storage}, .none);
            const bumped = try cursor.emit(.add, word, &.{ address, try cursor.constant(word, info.alignment - 1) }, .none);
            const mask = try cursor.constant(word, ~@as(u64, info.alignment - 1));
            const rounded = try cursor.emit(.and_, word, &.{ bumped, mask }, .none);
            const aligned = try cursor.emit(.bitcast, value.ty, &.{rounded}, .none);

            func.replaceAllUses(value, aligned);
            if (func.debug) |described| {
                for (described.variables.items) |*variable| {
                    if (variable.storage != .address or variable.storage.address != value) continue;
                    variable.storage = .{ .address = storage };
                    variable.realign = info.alignment;
                }
            }
            edit.removeInstruction(block, value);
            edit.removeValue(func, value);
            changed = true;
        }
    }
    return changed;
}
