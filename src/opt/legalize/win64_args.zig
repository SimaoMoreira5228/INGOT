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

// NOTE: Windows x64 copies passed by address are 16 byte aligned whatever the struct needs.
const copy_alignment = 16;

fn fitsRegister(layout: *const Layout) bool {
    return layout.size <= 8 and std.math.isPowerOfTwo(layout.size);
}

fn wholePart(layout: *const Layout) classify.Part {
    return .{ .offset = 0, .bytes = layout.size, .is_float = false };
}

fn newCopy(func: *ir.Function, layout: *const Layout) Error!*Value {
    var aligned = layout.*;
    aligned.alignment = @max(copy_alignment, layout.alignment);
    return abi_args.newTemporary(func, &aligned);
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
    if (info.result_layout) |layout| {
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
            try operands.append(gpa, argument);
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
    lowered.args_abi = &.{};
    lowered.result_layout = null;
    const replacement = try cursor.emit(.call, ret_ty, operands.items, .{ .call = lowered });

    if (result) |temporary| {
        if (fitsRegister(info.result_layout.?)) {
            try cursor.store(temporary, wholePart(info.result_layout.?), replacement);
        }
        func.replaceAllUses(call, temporary);
    } else {
        func.replaceAllUses(call, replacement);
    }
    edit.removeInstruction(block, call);
    edit.removeValue(func, call);
}

pub fn lowerSignature(func: *ir.Function) Error!void {
    const gpa = func.module.ctx.alloc;
    const entry = func.entry orelse return error.Unsupported;
    // NOTE: copies go before the first original instruction, after any temporaries they write to.
    const first = entry.first;

    var params: std.ArrayList(*Value) = .empty;
    var hidden: ?*Value = null;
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

    if (func.ret_layout) |layout| try lowerReturns(func, layout, hidden);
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
