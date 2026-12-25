const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const classify = @import("struct_classify.zig");
const cursor_mod = @import("cursor.zig");
const abi_args = @import("abi_args.zig");

const Value = ir.Value;
const Layout = ir.StructLayout;
const Cursor = cursor_mod.Cursor;
const Error = cursor_mod.Error;
const Part = classify.Part;
const Parts = classify.Parts;

const Builder = struct {
    cursor: *Cursor,
    list: *Value,

    fn pointerType(self: Builder) Error!*const types.Type {
        return self.cursor.ctx().typePtr(0) catch return error.OutOfMemory;
    }

    fn load(self: Builder, ty: *const types.Type, offset: u32) Error!*Value {
        const at = try self.cursor.address(self.list, offset);
        return self.cursor.emit(.load, ty, &.{at}, .{ .memory = .{} });
    }

    fn store(self: Builder, offset: u32, value: *Value) Error!void {
        const void_ty = self.cursor.ctx().typeVoid() catch return error.OutOfMemory;
        const at = try self.cursor.address(self.list, offset);
        _ = try self.cursor.emit(.store, void_ty, &.{ at, value }, .{ .memory = .{} });
    }

    fn number(self: Builder, bytes: u32, value: u64) Error!*Value {
        return self.cursor.constant(try self.cursor.intType(bytes), value);
    }

    fn binary(self: Builder, op: ir.Op, lhs: *Value, rhs: *Value) Error!*Value {
        return self.cursor.emit(op, lhs.ty, &.{ lhs, rhs }, .none);
    }

    fn compare(self: Builder, predicate: ir.CmpPred, lhs: *Value, rhs: *Value) Error!*Value {
        const bool_ty = self.cursor.ctx().typeInt(1) catch return error.OutOfMemory;
        return self.cursor.emit(.icmp, bool_ty, &.{ lhs, rhs }, .{ .cmp = predicate });
    }

    fn select(self: Builder, condition: *Value, then: *Value, otherwise: *Value) Error!*Value {
        return self.cursor.emit(.select, then.ty, &.{ condition, then, otherwise }, .none);
    }

    fn advance(self: Builder, base: *Value, offset: *Value) Error!*Value {
        var wide = offset;
        if (offset.ty.bits != 64) {
            wide = try self.cursor.emit(.sext, try self.cursor.intType(8), &.{offset}, .none);
        }
        return self.cursor.emit(.ptradd, base.ty, &.{ base, wide }, .none);
    }

    fn alignPointer(self: Builder, pointer: *Value, alignment: u32) Error!*Value {
        if (alignment <= 8) return pointer;
        const word = try self.cursor.intType(8);
        const bits = try self.cursor.emit(.bitcast, word, &.{pointer}, .none);
        const bumped = try self.binary(.add, bits, try self.number(8, 15));
        const rounded = try self.binary(.and_, bumped, try self.number(8, ~@as(u64, 15)));
        return self.cursor.emit(.bitcast, pointer.ty, &.{rounded}, .none);
    }
};

fn roundedSize(layout: *const Layout) u32 {
    return std.mem.alignForward(u32, layout.size, 8);
}

fn copyPart(builder: Builder, temporary: *Value, part: Part, source: *Value) Error!void {
    var at_source = part;
    at_source.offset = 0;
    const loaded = try builder.cursor.load(source, at_source);
    try builder.cursor.store(temporary, part, loaded);
}

fn copyFromMemory(builder: Builder, temporary: *Value, layout: *const Layout, source: *Value) Error!void {
    try builder.cursor.copy(temporary, source, layout.size);
}

// NOTE: the struct came in registers only if every part fitted, otherwise the whole of it is on the stack.
fn takeSystemV(builder: Builder, temporary: *Value, layout: *const Layout) Error!void {
    const ptr_ty = try builder.pointerType();
    const overflow = try builder.load(ptr_ty, 8);
    const aligned = try builder.alignPointer(overflow, layout.alignment);
    const next = try builder.cursor.address(aligned, roundedSize(layout));

    const parts = classify.systemVParts(layout) orelse {
        try copyFromMemory(builder, temporary, layout, aligned);
        return builder.store(8, next);
    };

    var ints: u32 = 0;
    var floats: u32 = 0;
    for (parts.slice()) |part| {
        if (part.is_float) floats += 1 else ints += 1;
    }

    const i32_ty = try builder.cursor.intType(4);
    const gp_offset = try builder.load(i32_ty, 0);
    const fp_offset = try builder.load(i32_ty, 4);
    const save = try builder.load(ptr_ty, 16);
    const gp_end = try builder.binary(.add, gp_offset, try builder.number(4, ints * 8));
    const fp_end = try builder.binary(.add, fp_offset, try builder.number(4, floats * 16));
    const fits = try builder.binary(
        .and_,
        try builder.compare(.ule, gp_end, try builder.number(4, 48)),
        try builder.compare(.ule, fp_end, try builder.number(4, 176)),
    );

    var int_used: u32 = 0;
    var float_used: u32 = 0;
    for (parts.slice()) |part| {
        const base_offset = if (part.is_float) fp_offset else gp_offset;
        const step = if (part.is_float) float_used * 16 else int_used * 8;
        if (part.is_float) float_used += 1 else int_used += 1;

        const register = try builder.cursor.address(try builder.advance(save, base_offset), step);
        const memory = try builder.cursor.address(aligned, part.offset);
        try copyPart(builder, temporary, part, try builder.select(fits, register, memory));
    }

    try builder.store(0, try builder.select(fits, gp_end, gp_offset));
    try builder.store(4, try builder.select(fits, fp_end, fp_offset));
    try builder.store(8, try builder.select(fits, overflow, next));
}

fn takeAapcsRegisters(builder: Builder, temporary: *Value, layout: *const Layout, parts: Parts, floating: bool) Error!void {
    const ptr_ty = try builder.pointerType();
    const i32_ty = try builder.cursor.intType(4);
    const offset_at: u32 = if (floating) 28 else 24;
    const step: u32 = if (floating) @intCast(parts.len * 16) else roundedSize(layout);

    var offset = try builder.load(i32_ty, offset_at);
    const negative = try builder.compare(.slt, offset, try builder.number(4, 0));
    const original = offset;
    if (!floating and layout.alignment >= 16) {
        const bumped = try builder.binary(.add, offset, try builder.number(4, 15));
        offset = try builder.binary(.and_, bumped, try builder.number(4, 0xffff_fff0));
    }
    const end = try builder.binary(.add, offset, try builder.number(4, step));
    const fits = try builder.binary(.and_, negative, try builder.compare(.sle, end, try builder.number(4, 0)));

    const top = try builder.load(ptr_ty, if (floating) 16 else 8);
    const stack = try builder.load(ptr_ty, 0);
    const aligned = try builder.alignPointer(stack, layout.alignment);
    const first = try builder.advance(top, offset);
    for (parts.slice(), 0..) |part, i| {
        const in_register: u32 = if (floating) @intCast(i * 16) else part.offset;
        const register = try builder.cursor.address(first, in_register);
        const memory = try builder.cursor.address(aligned, part.offset);
        try copyPart(builder, temporary, part, try builder.select(fits, register, memory));
    }

    try builder.store(offset_at, try builder.select(negative, end, original));
    const next = try builder.cursor.address(aligned, roundedSize(layout));
    try builder.store(0, try builder.select(fits, stack, next));
}

// NOTE: returns false for a struct passed by reference, whose slot holds a pointer.
fn takeInline(builder: Builder, arch: ir.TargetArch, temporary: *Value, layout: *const Layout) Error!bool {
    switch (arch) {
        .x86_64 => try takeSystemV(builder, temporary, layout),
        .aarch64 => {
            if (classify.homogeneousFloats(layout)) |parts| {
                try takeAapcsRegisters(builder, temporary, layout, parts, true);
                return true;
            }
            if (layout.size > 16) return false;
            var parts = Parts{};
            for (0..roundedSize(layout) / 8) |word| {
                parts.items[word] = classify.wordPart(layout, @intCast(word));
                parts.len += 1;
            }
            try takeAapcsRegisters(builder, temporary, layout, parts, false);
        },
        .riscv64 => {
            if (layout.size > 16) return false;
            const current = try builder.load(try builder.pointerType(), 0);
            const aligned = try builder.alignPointer(current, layout.alignment);
            try copyFromMemory(builder, temporary, layout, aligned);
            try builder.store(0, try builder.cursor.address(aligned, roundedSize(layout)));
        },
    }
    return true;
}

pub fn lower(
    cursor: *Cursor,
    arch: ir.TargetArch,
    list: *Value,
    layout: *const Layout,
    nextPointerSlot: *const fn (*Cursor, ir.TargetArch, *Value) Error!*Value,
) Error!*Value {
    const temporary = try abi_args.newTemporary(cursor.func, layout);
    const builder = Builder{ .cursor = cursor, .list = list };
    if (try takeInline(builder, arch, temporary, layout)) return temporary;

    const slot = try nextPointerSlot(cursor, arch, list);
    const pointer = try cursor.emit(.load, try builder.pointerType(), &.{slot}, .{ .memory = .{} });
    try copyFromMemory(builder, temporary, layout, pointer);
    return temporary;
}
