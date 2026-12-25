const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const Value = ir.Value;
const Type = types.Type;
const Error = error{Unsupported} || std.mem.Allocator.Error;

fn leafCount(ty: *const Type, limb_bits: u16) usize {
    if (ty.isInt() and limb_bits > 0 and ty.bits > limb_bits) {
        return (@as(usize, ty.bits) + limb_bits - 1) / limb_bits;
    }
    return 1;
}

pub fn usesHiddenBuffer(ty: *const Type, limb_bits: u16, homogeneous_floats: u8) bool {
    if (ty.isVoid()) return false;
    if (ty.isTuple()) {
        var leaves: usize = 0;
        for (ty.elems) |elem| {
            leaves += leafCount(elem, limb_bits);
        }
        return leaves > 2 and !(isHomogeneousFloat(ty.elems) and ty.elems.len <= homogeneous_floats);
    }
    return leafCount(ty, limb_bits) > 2;
}

fn isHomogeneousFloat(elems: []const *const Type) bool {
    for (elems) |elem| {
        if (!elem.isFloat() or elem.bits != elems[0].bits) return false;
    }
    return true;
}

fn scalarMemoryAlignment(ty: *const Type) u32 {
    if (ty.isFloat()) return if (ty.bits <= 32) 4 else 8;
    if (ty.isPtr() or ty.isRef()) return 8;
    if (ty.isInt()) {
        if (ty.bits <= 8) return 1;
        if (ty.bits <= 16) return 2;
        if (ty.bits <= 32) return 4;
    }
    return 8;
}

pub fn createHiddenParam(l: anytype) Error!*Value {
    const ptr_ty = try l.ptrType();
    const buf = try l.func.newValue(.param, ptr_ty, &.{}, .{}, .none);
    buf.block = null;
    l.hidden_ret_buf = buf;
    return buf;
}

fn allocReturnBuffer(l: anytype, leaf_count: usize, loc: ?ir.SourceLoc) Error!*Value {
    const limb_ty = try l.limbType();
    const ptr_ty = try l.ptrType();
    const count = try l.emitConstInt(limb_ty, @intCast(leaf_count), loc);
    return l.emit(
        .alloca,
        ptr_ty,
        &.{count},
        .{},
        .{ .alloca = .{ .elem_ty = limb_ty, .alignment = 8 } },
        loc,
        false,
    );
}

fn emitBufferAddress(l: anytype, base: *Value, byte_offset: usize, loc: ?ir.SourceLoc) Error!*Value {
    if (byte_offset == 0) return base;
    const limb_ty = try l.limbType();
    const ptr_ty = try l.ptrType();
    const offset = try l.emitConstInt(limb_ty, @intCast(byte_offset), loc);
    return l.emit(.ptradd, ptr_ty, &.{ base, offset }, .{}, .none, loc, false);
}

fn emitBufferStore(l: anytype, base: *Value, index: usize, value: *Value, loc: ?ir.SourceLoc) Error!void {
    const address = try emitBufferAddress(l, base, index * 8, loc);
    const void_ty = try l.voidType();
    _ = try l.emit(
        .store,
        void_ty,
        &.{ address, value },
        .{},
        .{ .memory = .{ .alignment = scalarMemoryAlignment(value.ty) } },
        loc,
        false,
    );
}

fn emitBufferLoad(
    l: anytype,
    base: *Value,
    index: usize,
    leaf_ty: *const Type,
    loc: ?ir.SourceLoc,
    secret: bool,
) Error!*Value {
    const address = try emitBufferAddress(l, base, index * 8, loc);
    return l.emit(
        .load,
        leaf_ty,
        &.{address},
        .{},
        .{ .memory = .{ .alignment = scalarMemoryAlignment(leaf_ty) } },
        loc,
        secret,
    );
}

fn hiddenCallOperands(l: anytype, flat_ops: []*Value, buf: *Value, info: anytype) Error![]*Value {
    const alloc = l.ctx().alloc;
    const out = try alloc.alloc(*Value, flat_ops.len + 1);
    switch (info.callee) {
        .indirect => {
            out[0] = flat_ops[0];
            out[1] = buf;
            @memcpy(out[2..], flat_ops[1..]);
        },
        else => {
            out[0] = buf;
            @memcpy(out[1..], flat_ops);
        },
    }
    return out;
}

pub fn rewriteCall(
    l: anytype,
    v: *Value,
    orig_ty: *const Type,
    info: anytype,
    flat_ops: []*Value,
    loc: ?ir.SourceLoc,
    secret: bool,
) Error!void {
    if (info.tail) return error.Unsupported;
    if (orig_ty.isInt()) {
        const limb_ty = try l.limbType();
        const count = l.wideSlotCount(orig_ty.bits);
        const buf = try allocReturnBuffer(l, count, loc);
        const call_ops = try hiddenCallOperands(l, flat_ops, buf, info);
        v.op = .call;
        v.ty = try l.voidType();
        v.operands = call_ops;
        v.flags = .{};
        v.extra = .{ .call = info };
        try l.func.appendInst(l.block, v);
        const leaves = try l.alloc.alloc(*Value, count);
        for (0..count) |i| {
            leaves[i] = try emitBufferLoad(l, buf, i, limb_ty, loc, secret);
        }
        l.reps[v.id] = .{
            .ty = l.origType(v.id),
            .bits = orig_ty.bits,
            .vals = leaves,
        };
        return;
    }
    if (orig_ty.isTuple()) {
        const flattened = try l.flattenTupleType(orig_ty);
        const leaf_count = flattened.ty.elems.len;
        const buf = try allocReturnBuffer(l, leaf_count, loc);
        const call_ops = try hiddenCallOperands(l, flat_ops, buf, info);
        v.op = .call;
        v.ty = try l.voidType();
        v.operands = call_ops;
        v.flags = .{};
        v.extra = .{ .call = info };
        try l.func.appendInst(l.block, v);
        const leaves = try l.alloc.alloc(*Value, leaf_count);
        for (0..leaf_count) |i| {
            leaves[i] = try emitBufferLoad(l, buf, i, flattened.ty.elems[i], loc, secret);
        }
        l.tuple_reps[v.id] = .{
            .flat = leaves,
            .ranges = flattened.ranges,
        };
        return;
    }
    return error.Unsupported;
}

pub fn rewriteRet(l: anytype, v: *Value, flat: []*Value) Error!void {
    const buf = l.hidden_ret_buf orelse return error.Unsupported;
    for (flat, 0..) |value, index| {
        try emitBufferStore(l, buf, index, value, v.source_loc);
    }
    v.operands = &.{};
    try l.func.appendInst(l.block, v);
    try l.setSingle(v.id, v, v.ty);
}
