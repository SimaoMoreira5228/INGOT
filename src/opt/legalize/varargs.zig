const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const edit = @import("../../ir/edit.zig");
const classify = @import("struct_classify.zig");
const cursor_mod = @import("cursor.zig");
const struct_varargs = @import("struct_varargs.zig");
const abi_args = @import("abi_args.zig");

const Value = ir.Value;
const Cursor = cursor_mod.Cursor;
const Error = cursor_mod.Error;
const Registers = classify.Registers;

const x86_int_bytes = 6 * 8;
const x86_save_bytes = x86_int_bytes + 8 * 16;
const aapcs_int_bytes = 8 * 8;
const aapcs_float_bytes = 8 * 16;

pub fn accesses(gpa: std.mem.Allocator, func: *const ir.Function) Error![]*Value {
    var found: std.ArrayList(*Value) = .empty;
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.op == .va_start or value.op == .va_arg) try found.append(gpa, value);
        }
    }
    return found.items;
}

const SaveAreas = struct {
    stack: *Value,
    ints: ?*Value = null,
    floats: ?*Value = null,
    named: Registers,
};

fn buffer(cursor: *Cursor, bytes: u32) Error!*Value {
    const word = try cursor.intType(8);
    const count = try cursor.constant(word, bytes / 8);
    const ptr_ty = cursor.ctx().typePtr(0) catch return error.OutOfMemory;
    return cursor.emit(.alloca, ptr_ty, &.{count}, .{ .alloca = .{ .elem_ty = word, .alignment = 16 } });
}

fn storeAt(cursor: *Cursor, base: *Value, offset: u32, value: *Value) Error!void {
    const void_ty = cursor.ctx().typeVoid() catch return error.OutOfMemory;
    const at = try cursor.address(base, offset);
    _ = try cursor.emit(.store, void_ty, &.{ at, value }, .{ .memory = .{} });
}

fn loadAt(cursor: *Cursor, ty: *const types.Type, base: *Value, offset: u32) Error!*Value {
    return cursor.emit(.load, ty, &.{try cursor.address(base, offset)}, .{ .memory = .{} });
}

fn saveRegisters(cursor: *Cursor, save: *Value, first: usize, end: usize, start: u32, step: u32, is_float: bool) Error!void {
    const func = cursor.func;
    const ty = if (is_float)
        func.module.ctx.typeFloat(64) catch return error.OutOfMemory
    else
        try cursor.intType(8);
    for (first..end) |index| {
        const param = try func.newValue(.param, ty, &.{}, .{}, .none);
        param.param_index = @intCast(func.params.items.len);
        try func.params.append(func.module.ctx.alloc, param);
        try storeAt(cursor, save, start + @as(u32, @intCast(index)) * step, param);
    }
}

fn prepare(func: *ir.Function, arch: ir.TargetArch, named: Registers) Error!SaveAreas {
    const entry = func.entry orelse return error.Unsupported;
    var cursor = Cursor{ .func = func, .block = entry, .before = entry.first };
    const ptr_ty = cursor.ctx().typePtr(0) catch return error.OutOfMemory;

    var stack = try cursor.emit(.va_area, ptr_ty, &.{}, .none);
    stack = try cursor.address(stack, @intCast(named.stack * 8));
    var areas = SaveAreas{ .stack = stack, .named = named };
    switch (arch) {
        .x86_64 => {
            const save = try buffer(&cursor, x86_save_bytes);
            try saveRegisters(&cursor, save, named.ints, 6, 0, 8, false);
            try saveRegisters(&cursor, save, named.floats, 8, x86_int_bytes, 16, true);
            areas.ints = save;
        },
        .aarch64 => {
            const ints = try buffer(&cursor, aapcs_int_bytes);
            const floats = try buffer(&cursor, aapcs_float_bytes);
            try saveRegisters(&cursor, ints, named.ints, 8, 0, 8, false);
            try saveRegisters(&cursor, floats, named.floats, 8, 0, 16, true);
            areas.ints = ints;
            areas.floats = floats;
        },
        .riscv64 => {},
    }
    return areas;
}

fn lowerStart(cursor: *Cursor, arch: ir.TargetArch, areas: SaveAreas, list: *Value) Error!void {
    const i32_ty = try cursor.intType(4);
    const named = areas.named;
    switch (arch) {
        .x86_64 => {
            try storeAt(cursor, list, 0, try cursor.constant(i32_ty, named.ints * 8));
            try storeAt(cursor, list, 4, try cursor.constant(i32_ty, x86_int_bytes + named.floats * 16));
            try storeAt(cursor, list, 8, areas.stack);
            try storeAt(cursor, list, 16, areas.ints.?);
        },
        .aarch64 => {
            const int_offset: u32 = @truncate(0 -% (8 - @as(u64, named.ints)) * 8);
            const float_offset: u32 = @truncate(0 -% (8 - @as(u64, named.floats)) * 16);
            try storeAt(cursor, list, 0, areas.stack);
            try storeAt(cursor, list, 8, try cursor.address(areas.ints.?, aapcs_int_bytes));
            try storeAt(cursor, list, 16, try cursor.address(areas.floats.?, aapcs_float_bytes));
            try storeAt(cursor, list, 24, try cursor.constant(i32_ty, int_offset));
            try storeAt(cursor, list, 28, try cursor.constant(i32_ty, float_offset));
        },
        .riscv64 => try storeAt(cursor, list, 0, areas.stack),
    }
}

const Choice = struct {
    cursor: *Cursor,
    fits: *Value,

    fn pick(self: Choice, in_register: *Value, in_memory: *Value) Error!*Value {
        return self.cursor.emit(.select, in_register.ty, &.{ self.fits, in_register, in_memory }, .none);
    }
};

fn compare(cursor: *Cursor, predicate: ir.CmpPred, lhs: *Value, rhs: *Value) Error!Choice {
    const bool_ty = cursor.ctx().typeInt(1) catch return error.OutOfMemory;
    const fits = try cursor.emit(.icmp, bool_ty, &.{ lhs, rhs }, .{ .cmp = predicate });
    return .{ .cursor = cursor, .fits = fits };
}

fn advance(cursor: *Cursor, base: *Value, offset: *Value) Error!*Value {
    const wide = try cursor.emit(.sext, try cursor.intType(8), &.{offset}, .none);
    return cursor.emit(.ptradd, base.ty, &.{ base, wide }, .none);
}

fn nextInt128(cursor: *Cursor, arch: ir.TargetArch, list: *Value, ty: *const types.Type) Error!*Value {
    const pair = abi_args.Int128.init(try cursor.intType(8));
    const layout = pair.layout();
    const copy = try struct_varargs.lower(cursor, arch, list, &layout, nextPointerSlot);
    return cursor.emit(.load, ty, &.{copy}, .{ .memory = .{} });
}

fn nextAddress(cursor: *Cursor, arch: ir.TargetArch, list: *Value, is_float: bool) Error!*Value {
    const ptr_ty = cursor.ctx().typePtr(0) catch return error.OutOfMemory;
    const i32_ty = try cursor.intType(4);
    if (arch == .riscv64) {
        const current = try loadAt(cursor, ptr_ty, list, 0);
        try storeAt(cursor, list, 0, try cursor.address(current, 8));
        return current;
    }

    const x86 = arch == .x86_64;
    const offset_at: u32 = if (x86) @as(u32, if (is_float) 4 else 0) else @as(u32, if (is_float) 28 else 24);
    const overflow_at: u32 = if (x86) 8 else 0;
    const base_at: u32 = if (x86) 16 else @as(u32, if (is_float) 16 else 8);
    const step = try cursor.constant(i32_ty, if (is_float) 16 else 8);

    const offset = try loadAt(cursor, i32_ty, list, offset_at);
    const base = try loadAt(cursor, ptr_ty, list, base_at);
    const overflow = try loadAt(cursor, ptr_ty, list, overflow_at);
    const limit = try cursor.constant(i32_ty, if (!x86) 0 else if (is_float) x86_save_bytes else x86_int_bytes);
    const choice = try compare(cursor, if (x86) .ult else .slt, offset, limit);

    const address = try choice.pick(try advance(cursor, base, offset), overflow);
    const advanced = try cursor.emit(.add, i32_ty, &.{ offset, step }, .none);
    try storeAt(cursor, list, offset_at, try choice.pick(advanced, offset));
    try storeAt(cursor, list, overflow_at, try choice.pick(overflow, try cursor.address(overflow, 8)));
    return address;
}

fn nextX87Address(cursor: *Cursor, list: *Value) Error!*Value {
    const ptr_ty = cursor.ctx().typePtr(0) catch return error.OutOfMemory;
    const word = try cursor.intType(8);
    const overflow = try loadAt(cursor, ptr_ty, list, 8);
    const bits = try cursor.emit(.bitcast, word, &.{overflow}, .none);
    const negated = try cursor.emit(.sub, word, &.{ try cursor.constant(word, 0), bits }, .none);
    const padding = try cursor.emit(.and_, word, &.{ negated, try cursor.constant(word, 15) }, .none);
    const address = try cursor.emit(.ptradd, ptr_ty, &.{ overflow, padding }, .none);
    try storeAt(cursor, list, 8, try cursor.address(address, 16));
    return address;
}

fn nextPointerSlot(cursor: *Cursor, arch: ir.TargetArch, list: *Value) Error!*Value {
    return nextAddress(cursor, arch, list, false);
}

pub fn lower(func: *ir.Function, arch: ir.TargetArch, named: Registers, found: []const *Value) Error!void {
    const areas: ?SaveAreas = if (func.variadic) try prepare(func, arch, named) else null;
    for (found) |value| {
        const block = value.block orelse return error.Unsupported;
        var cursor = Cursor{ .func = func, .block = block, .before = value, .loc = value.source_loc };
        const list = value.operands[0];
        if (value.op == .va_start) {
            try lowerStart(&cursor, arch, areas orelse return error.Unsupported, list);
        } else if (value.extra == .param_abi) {
            const layout = value.extra.param_abi.layout orelse return error.Unsupported;
            const copy = try struct_varargs.lower(&cursor, arch, list, layout, nextPointerSlot);
            func.replaceAllUses(value, copy);
        } else if (value.ty.isInt() and value.ty.bits == 128) {
            func.replaceAllUses(value, try nextInt128(&cursor, arch, list, value.ty));
        } else {
            const address = if (value.ty.isX87())
                try nextX87Address(&cursor, list)
            else
                try nextAddress(&cursor, arch, list, value.ty.isFloat());
            const loaded = try cursor.emit(.load, value.ty, &.{address}, .{ .memory = .{} });
            func.replaceAllUses(value, loaded);
        }
        edit.removeInstruction(block, value);
        edit.removeValue(func, value);
    }
}
