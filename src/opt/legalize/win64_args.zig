const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const abi_args = @import("abi_args.zig");
const cursor_mod = @import("cursor.zig");
const classify = @import("struct_classify.zig");

const Value = ir.Value;
const Layout = ir.StructLayout;
const Cursor = cursor_mod.Cursor;
const Error = cursor_mod.Error;

const register_arguments = 4;
const slot_bytes = 8;

// NOTE: Windows x64 copies passed by address are 16 byte aligned whatever the struct needs.
const copy_alignment = 16;

fn fitsRegister(layout: *const Layout) bool {
    return layout.size <= 8 and std.math.isPowerOfTwo(layout.size);
}

fn wholePart(layout: *const Layout) classify.Part {
    return .{ .offset = 0, .bytes = layout.size, .is_float = false };
}

pub fn isInt128(ty: *const ir.Type) bool {
    return ty.kind == .int and ty.bits == 128;
}

// NOTE: an `i128` is passed by address like a 16 byte struct, and returned in `xmm0` as two lanes.
const int128_layout = Layout{ .name = "", .size = 16, .alignment = 16, .fields = &.{} };

fn lanesType(cursor: *Cursor) Error!*const ir.Type {
    const lane = try cursor.intType(8);
    return cursor.ctx().typeVector(2, lane, false) catch return error.OutOfMemory;
}

// NOTE: stores a value in one shape and reads it back in another.
fn reshape(cursor: *Cursor, value: *Value, ty: *const ir.Type) Error!*Value {
    const slot = try newCopy(cursor.func, &int128_layout);
    const void_ty = cursor.ctx().typeVoid() catch return error.OutOfMemory;
    _ = try cursor.emit(.store, void_ty, &.{ slot, value }, .{ .memory = .{} });
    return cursor.emit(.load, ty, &.{slot}, .{ .memory = .{} });
}

fn elementBytes(ty: *const ir.Type) u32 {
    return std.math.ceilPowerOfTwoAssert(u32, ty.sizeBytes());
}

// NOTE: several results travel like the C struct holding them in order.
fn elementOffset(elems: []const *const ir.Type, index: usize) u32 {
    var offset: u32 = 0;
    for (elems[0 .. index + 1], 0..) |elem, i| {
        offset = std.mem.alignForward(u32, offset, elementBytes(elem));
        if (i < index) offset += elementBytes(elem);
    }
    return offset;
}

fn tupleLayout(func: *ir.Function, ty: *const ir.Type) Error!*const Layout {
    const last = ty.elems.len - 1;
    var alignment: u32 = 1;
    for (ty.elems) |elem| {
        alignment = @max(alignment, elementBytes(elem));
    }
    const end = elementOffset(ty.elems, last) + elementBytes(ty.elems[last]);
    const layout = try func.module.ctx.alloc.create(Layout);
    layout.* = .{ .name = "", .size = std.mem.alignForward(u32, end, alignment), .alignment = alignment, .fields = &.{} };
    return layout;
}

fn elementAddress(cursor: *Cursor, base: *Value, elems: []const *const ir.Type, index: usize) Error!*Value {
    return cursor.address(base, elementOffset(elems, index));
}

fn newCopy(func: *ir.Function, layout: *const Layout) Error!*Value {
    var aligned = layout.*;
    aligned.alignment = @max(copy_alignment, layout.alignment);
    return abi_args.newTemporary(func, &aligned);
}

// NOTE: the results are read right after the call, where the slot still holds them.
fn readElements(func: *ir.Function, call: *Value, slot: *Value) Error!void {
    const block = call.block orelse return error.Unsupported;
    var cursor = Cursor{ .func = func, .block = block, .before = call, .loc = call.source_loc };
    // NOTE: a copy, since replacing an `extract` removes it from the list being walked.
    for (try func.module.ctx.alloc.dupe(*Value, func.values.items)) |user| {
        if (user.block == null or user.op != .extract or user.extra != .extract_index) continue;
        if (user.operands.len != 1 or user.operands[0] != call) continue;

        const index = user.extra.extract_index;
        const at = try elementAddress(&cursor, slot, call.ty.elems, index);
        const loaded = try cursor.emit(.load, user.ty, &.{at}, .{ .memory = .{} });
        func.replaceAllUses(user, loaded);
        edit.removeInstruction(user.block.?, user);
        edit.removeValue(func, user);
    }
}

pub fn lowerCall(func: *ir.Function, call: *Value) Error!void {
    const info = call.extra.call;
    if (info.tail) return error.Unsupported;

    const gpa = func.module.ctx.alloc;
    const block = call.block orelse return error.Unsupported;
    var cursor = Cursor{ .func = func, .block = block, .before = call, .loc = call.source_loc };
    var operands: std.ArrayList(*Value) = .empty;

    const first_arg: usize = if (info.callee == .indirect) 1 else 0;
    if (first_arg == 1) try operands.append(gpa, call.operands[0]);

    var result: ?*Value = null;
    var ret_ty = call.ty;
    const wide_result = isInt128(call.ty);
    if (wide_result) ret_ty = try lanesType(&cursor);
    const several = call.ty.isTuple();
    const result_layout = if (several) try tupleLayout(func, call.ty) else info.result_layout;
    if (result_layout) |layout| {
        result = try newCopy(func, layout);
        if (fitsRegister(layout)) {
            ret_ty = try cursor.intType(layout.size);
        } else {
            try operands.append(gpa, result.?);
            ret_ty = result.?.ty;
        }
    }

    for (call.operands[first_arg..], 0..) |argument, i| {
        const layout = if (i < info.args_abi.len) info.args_abi[i].layout else null;
        const struct_layout = layout orelse {
            if (!isInt128(argument.ty)) {
                try operands.append(gpa, argument);
                continue;
            }
            const copy = try newCopy(func, &int128_layout);
            const void_ty = cursor.ctx().typeVoid() catch return error.OutOfMemory;
            _ = try cursor.emit(.store, void_ty, &.{ copy, argument }, .{ .memory = .{} });
            try operands.append(gpa, copy);
            continue;
        };

        if (fitsRegister(struct_layout)) {
            try operands.append(gpa, try cursor.load(argument, wholePart(struct_layout)));
            continue;
        }

        const copy = try newCopy(func, struct_layout);
        try cursor.copy(copy, argument, struct_layout.size);
        try operands.append(gpa, copy);
    }

    var lowered = info;
    if (info.named_args) |named| {
        const hidden_result = if (result_layout) |layout| !fitsRegister(layout) else false;
        lowered.named_args = named + @intFromBool(hidden_result);
    }
    lowered.args_abi = &.{};
    lowered.result_layout = null;
    const replacement = try cursor.emit(.call, ret_ty, operands.items, .{ .call = lowered });

    if (result) |temporary| {
        if (fitsRegister(result_layout.?)) {
            try cursor.store(temporary, wholePart(result_layout.?), replacement);
        }
        if (several) {
            try readElements(func, call, temporary);
        } else {
            func.replaceAllUses(call, temporary);
        }
    } else if (wide_result) {
        func.replaceAllUses(call, try reshape(&cursor, replacement, call.ty));
    } else {
        func.replaceAllUses(call, replacement);
    }
    edit.removeInstruction(block, call);
    edit.removeValue(func, call);
}

// NOTE: writes the results into one struct, which the struct return then takes over.
fn gatherResults(func: *ir.Function) Error!void {
    const gpa = func.module.ctx.alloc;
    const elems = func.ret_type.elems;
    const layout = try tupleLayout(func, func.ret_type);
    const ptr_ty = func.module.ctx.typePtr(0) catch return error.OutOfMemory;
    const void_ty = func.module.ctx.typeVoid() catch return error.OutOfMemory;
    for (func.blocks.items) |block| {
        const ret = block.last orelse continue;
        if (ret.op != .ret) continue;
        if (ret.operands.len != elems.len) return error.Unsupported;

        const slot = try newCopy(func, layout);
        var cursor = Cursor{ .func = func, .block = block, .before = ret, .loc = ret.source_loc };
        for (ret.operands, 0..) |result, index| {
            const at = try elementAddress(&cursor, slot, elems, index);
            _ = try cursor.emit(.store, void_ty, &.{ at, result }, .{ .memory = .{} });
        }
        ret.operands = try gpa.dupe(*Value, &.{slot});
    }
    func.ret_type = ptr_ty;
    func.ret_layout = layout;
}

// NOTE: returns how many parameters come before the ones homed for `va_start`.
pub fn lowerSignature(func: *ir.Function) Error!usize {
    const gpa = func.module.ctx.alloc;
    const entry = func.entry orelse return error.Unsupported;
    // NOTE: copies go before the first original instruction, after any temporaries they write to.
    const first = entry.first;

    var params: std.ArrayList(*Value) = .empty;
    var hidden: ?*Value = null;
    if (func.ret_type.isTuple()) try gatherResults(func);
    if (func.ret_layout) |layout| {
        if (!fitsRegister(layout)) {
            const ptr_ty = func.module.ctx.typePtr(0) catch return error.OutOfMemory;
            hidden = try func.newValue(.param, ptr_ty, &.{}, .{}, .none);
            hidden.?.param_index = 0;
            try params.append(gpa, hidden.?);
        }
    }

    for (func.params.items) |param| {
        const layout = if (param.extra == .param_abi) param.extra.param_abi.layout else null;
        param.extra = .none;

        var incoming = param;
        if (layout == null and isInt128(param.ty)) {
            var cursor = Cursor{ .func = func, .block = entry, .before = first };
            const ptr_ty = cursor.ctx().typePtr(0) catch return error.OutOfMemory;
            incoming = try func.newValue(.param, ptr_ty, &.{}, .{}, .none);
            const loaded = try func.newValue(.load, param.ty, &.{incoming}, .{}, .{ .memory = .{} });
            func.replaceAllUses(param, loaded);
            edit.insertBefore(entry, first.?, loaded);
        }
        if (layout) |struct_layout| {
            if (fitsRegister(struct_layout)) {
                const temporary = try newCopy(func, struct_layout);
                var cursor = Cursor{ .func = func, .block = entry, .before = first };
                func.replaceAllUses(param, temporary);
                incoming = try func.newValue(.param, try cursor.intType(struct_layout.size), &.{}, .{}, .none);
                try cursor.store(temporary, wholePart(struct_layout), incoming);
            }
        }
        incoming.param_index = @intCast(params.items.len);
        try params.append(gpa, incoming);
    }
    func.params = params;

    const named = params.items.len;
    if (func.variadic) try homeRegisters(func, entry);
    if (func.ret_layout) |layout| try lowerReturns(func, layout, hidden);
    if (isInt128(func.ret_type)) try lowerWideReturns(func);
    return named;
}

// NOTE: the shadow space sits just below the stack arguments, so homed registers make one array of both.
fn homeRegisters(func: *ir.Function, entry: *ir.Block) Error!void {
    var cursor = Cursor{ .func = func, .block = entry, .before = entry.first };
    const ptr_ty = cursor.ctx().typePtr(0) catch return error.OutOfMemory;
    const void_ty = cursor.ctx().typeVoid() catch return error.OutOfMemory;
    const area = try cursor.emit(.va_area, ptr_ty, &.{}, .none);

    for (func.params.items.len..register_arguments) |position| {
        const param = try func.newValue(.param, try cursor.intType(slot_bytes), &.{}, .{}, .none);
        param.param_index = @intCast(position);
        try func.params.append(func.module.ctx.alloc, param);
        const slot = try cursor.address(area, @intCast(position * slot_bytes));
        _ = try cursor.emit(.store, void_ty, &.{ slot, param }, .{ .memory = .{} });
    }
}

fn lowerStart(cursor: *Cursor, list: *Value, named: usize) Error!void {
    const ptr_ty = cursor.ctx().typePtr(0) catch return error.OutOfMemory;
    const void_ty = cursor.ctx().typeVoid() catch return error.OutOfMemory;
    const area = try cursor.emit(.va_area, ptr_ty, &.{}, .none);
    const first = try cursor.address(area, @intCast(named * slot_bytes));
    _ = try cursor.emit(.store, void_ty, &.{ list, first }, .{ .memory = .{} });
}

fn nextSlot(cursor: *Cursor, list: *Value) Error!*Value {
    const ptr_ty = cursor.ctx().typePtr(0) catch return error.OutOfMemory;
    const void_ty = cursor.ctx().typeVoid() catch return error.OutOfMemory;
    const current = try cursor.emit(.load, ptr_ty, &.{list}, .{ .memory = .{} });
    const following = try cursor.address(current, slot_bytes);
    _ = try cursor.emit(.store, void_ty, &.{ list, following }, .{ .memory = .{} });
    return current;
}

// NOTE: `named` counts the parameters before the homed registers, including any hidden result pointer.
pub fn lowerAccesses(func: *ir.Function, named: usize, found: []const *Value) Error!void {
    for (found) |value| {
        const block = value.block orelse return error.Unsupported;
        var cursor = Cursor{ .func = func, .block = block, .before = value, .loc = value.source_loc };
        const list = value.operands[0];
        if (value.op == .va_start) {
            try lowerStart(&cursor, list, named);
        } else if (value.extra == .param_abi) {
            const layout = value.extra.param_abi.layout orelse return error.Unsupported;
            const copy = try newCopy(func, layout);
            var source = try nextSlot(&cursor, list);
            if (!fitsRegister(layout)) {
                source = try cursor.emit(.load, source.ty, &.{source}, .{ .memory = .{} });
            }
            try cursor.copy(copy, source, layout.size);
            func.replaceAllUses(value, copy);
        } else {
            const address = try nextSlot(&cursor, list);
            const loaded = try cursor.emit(.load, value.ty, &.{address}, .{ .memory = .{} });
            func.replaceAllUses(value, loaded);
        }
        edit.removeInstruction(block, value);
        edit.removeValue(func, value);
    }
}

fn lowerWideReturns(func: *ir.Function) Error!void {
    const gpa = func.module.ctx.alloc;
    for (func.blocks.items) |block| {
        const ret = block.last orelse continue;
        if (ret.op != .ret) continue;
        if (ret.operands.len != 1) return error.Unsupported;

        var cursor = Cursor{ .func = func, .block = block, .before = ret, .loc = ret.source_loc };
        const lanes = try reshape(&cursor, ret.operands[0], try lanesType(&cursor));
        ret.operands = try gpa.dupe(*Value, &.{lanes});
        func.ret_type = lanes.ty;
    }
}

fn lowerReturns(func: *ir.Function, layout: *const Layout, hidden: ?*Value) Error!void {
    const gpa = func.module.ctx.alloc;
    var ret_ty: *const ir.Type = func.ret_type;

    if (hidden == null) {
        ret_ty = func.module.ctx.typeInt(@intCast(layout.size * 8)) catch return error.OutOfMemory;
    }

    for (func.blocks.items) |block| {
        const ret = block.last orelse continue;
        if (ret.op != .ret) continue;
        if (ret.operands.len != 1) return error.Unsupported;

        var cursor = Cursor{ .func = func, .block = block, .before = ret, .loc = ret.source_loc };
        const source = ret.operands[0];
        var returned: *Value = undefined;
        if (hidden) |destination| {
            try cursor.copy(destination, source, layout.size);
            returned = destination;
        } else {
            returned = try cursor.load(source, wholePart(layout));
        }
        ret.operands = try gpa.dupe(*Value, &.{returned});
    }

    func.ret_type = ret_ty;
    func.ret_layout = null;
}
