const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const cursor_mod = @import("cursor.zig");
const edit = @import("../../ir/edit.zig");

const Value = ir.Value;
const Cursor = cursor_mod.Cursor;
const Error = cursor_mod.Error;

fn functionUses(func: *const ir.Function) bool {
    if (func.ret_type.isX87()) return true;
    for (func.params.items) |param| {
        if (param.ty.isX87()) return true;
    }
    for (func.blocks.items) |block| {
        for (block.params.items) |param| {
            if (param.ty.isX87()) return true;
        }
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.ty.isX87()) return true;
            if (value.extra == .alloca and value.extra.alloca.elem_ty.isX87()) return true;
            for (value.operands) |operand| {
                if (operand.ty.isX87()) return true;
            }
        }
    }
    return false;
}

// NOTE: for the targets whose `long double` is another format, or that have no x87 unit.
pub fn isUsed(module: *const ir.Module) bool {
    for (module.functions.items) |func| {
        if (functionUses(func)) return true;
    }
    for (module.globals.items) |global| {
        if (global.ty.isX87()) return true;
    }
    for (module.layouts.items) |layout| {
        for (layout.fields) |field| {
            if (field.ty.isX87()) return true;
        }
    }
    return false;
}

fn isCast(value: *const Value) bool {
    if (value.op != .bitcast) return false;
    const from = value.operands[0].ty;
    return value.ty.isX87() != from.isX87();
}

// NOTE: between `x87` and `i80` the bytes go through memory, which also lets an `i80` be split into words.
pub fn lowerCasts(gpa: std.mem.Allocator, module: *ir.Module) Error!void {
    var forwards: std.AutoHashMapUnmanaged(*Value, *Value) = .empty;
    defer forwards.deinit(gpa);

    for (module.functions.items) |func| {
        forwards.clearRetainingCapacity();
        var slot: ?*Value = null;
        for (func.blocks.items) |block| {
            var current = block.first;
            while (current) |value| {
                current = value.next;
                if (!isCast(value)) continue;

                const scratch = slot orelse try scratchSlot(func);
                slot = scratch;

                const source = ir.resolve(&forwards, value.operands[0]);
                var cursor = Cursor{ .func = func, .block = block, .before = value, .loc = value.source_loc };
                const void_ty = cursor.ctx().typeVoid() catch return error.OutOfMemory;
                _ = try cursor.emit(.store, void_ty, &.{ scratch, source }, .{ .memory = .{} });
                const loaded = try cursor.emit(.load, value.ty, &.{scratch}, .{ .memory = .{} });
                try forwards.put(gpa, value, loaded);
                edit.removeInstruction(block, value);
            }
        }
        if (forwards.count() == 0) continue;
        func.replaceAllUsesMapped(&forwards);
        edit.compactValues(func);
    }
}

fn scratchSlot(func: *ir.Function) Error!*Value {
    const entry = func.entry orelse return error.Unsupported;
    var cursor = Cursor{ .func = func, .block = entry, .before = entry.first };
    const elem_ty = cursor.ctx().typeX87() catch return error.OutOfMemory;
    const ptr_ty = cursor.ctx().typePtr(0) catch return error.OutOfMemory;
    return cursor.emit(.alloca, ptr_ty, &.{}, .{ .alloca = .{ .elem_ty = elem_ty, .alignment = 16 } });
}
