const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const edit = @import("../../ir/edit.zig");

const Type = types.Type;
const Value = ir.Value;
const Layout = ir.StructLayout;

pub const Error = error{Unsupported} || std.mem.Allocator.Error;

const int_registers = 6;
const float_registers = 8;

const Part = struct {
    offset: u32,
    bytes: u32,
    is_float: bool,
};

const Parts = struct {
    items: [2]Part = undefined,
    len: usize = 0,

    fn slice(self: *const Parts) []const Part {
        return self.items[0..self.len];
    }
};

// NOTE: the System V classification. Null means the struct travels in memory.
fn classify(layout: *const Layout) ?Parts {
    if (layout.size > 16) return null;

    var used = [2]bool{ false, false };
    var integer = [2]bool{ false, false };
    for (layout.fields) |field| {
        const bytes = @max(1, (@as(u32, field.ty.bits) + 7) / 8);
        const width: u32 = if (field.ty.isPtr() or field.ty.isRef()) 8 else bytes;
        if (field.offset % width != 0) return null;

        const word = field.offset / 8;
        used[word] = true;
        if (!field.ty.isFloat()) integer[word] = true;
    }

    var parts = Parts{};
    for (used, integer, 0..) |present, is_integer, word| {
        if (!present) continue;
        const offset: u32 = @intCast(word * 8);
        const bytes = @min(8, layout.size - offset);
        if (!is_integer and bytes != 4 and bytes != 8) return null;
        parts.items[parts.len] = .{ .offset = offset, .bytes = bytes, .is_float = !is_integer };
        parts.len += 1;
    }
    return parts;
}

const Registers = struct {
    ints: usize = 0,
    floats: usize = 0,
    stack: usize = 0,

    fn scalar(self: *Registers, ty: *const Type) void {
        if (ty.isFloat()) {
            if (self.floats < float_registers) self.floats += 1 else self.stack += 1;
        } else if (self.ints < int_registers) {
            self.ints += 1;
        } else {
            self.stack += 1;
        }
    }

    // NOTE: a struct goes entirely in registers or entirely in memory, and in memory it uses none.
    fn take(self: *Registers, layout: *const Layout) ?Parts {
        const parts = classify(layout) orelse return null;
        var ints: usize = 0;
        var floats: usize = 0;
        for (parts.slice()) |part| {
            if (part.is_float) floats += 1 else ints += 1;
        }
        if (self.ints + ints > int_registers or self.floats + floats > float_registers) return null;
        self.ints += ints;
        self.floats += floats;
        return parts;
    }
};

const Cursor = struct {
    func: *ir.Function,
    block: *ir.Block,
    before: ?*Value,
    loc: ?ir.SourceLoc = null,

    fn emit(self: *Cursor, op: ir.Op, ty: *const Type, operands: []const *Value, extra: ir.Extra) Error!*Value {
        const value = try self.func.newValue(op, ty, operands, .{}, extra);
        value.source_loc = self.loc;
        if (self.before) |before| {
            edit.insertBefore(self.block, before, value);
        } else {
            self.func.appendInst(self.block, value) catch return error.OutOfMemory;
        }
        return value;
    }

    fn ctx(self: *Cursor) *ir.Context {
        return self.func.module.ctx;
    }

    fn intType(self: *Cursor, bytes: u32) Error!*const Type {
        return self.ctx().typeInt(@intCast(bytes * 8)) catch return error.OutOfMemory;
    }

    fn partType(self: *Cursor, part: Part) Error!*const Type {
        if (part.is_float) {
            return self.ctx().typeFloat(@intCast(part.bytes * 8)) catch return error.OutOfMemory;
        }
        return self.intType(if (std.math.isPowerOfTwo(part.bytes)) part.bytes else 8);
    }

    fn constant(self: *Cursor, ty: *const Type, number: u64) Error!*Value {
        const bytes = try self.ctx().alloc.alloc(u8, std.math.divCeil(u16, ty.bits, 8) catch unreachable);
        for (bytes, 0..) |*byte, i| {
            byte.* = @truncate(number >> @intCast(i * 8));
        }
        return self.emit(.const_int, ty, &.{}, .{ .int_const = bytes });
    }

    fn address(self: *Cursor, base: *Value, offset: u32) Error!*Value {
        if (offset == 0) return base;
        const index = try self.constant(try self.intType(8), offset);
        return self.emit(.ptradd, base.ty, &.{ base, index }, .none);
    }

    // NOTE: a part of 3, 5, 6 or 7 bytes is assembled from smaller accesses, so nothing past the struct is touched.
    fn load(self: *Cursor, base: *Value, part: Part) Error!*Value {
        const ty = try self.partType(part);
        const memory: ir.Extra = .{ .memory = .{} };
        if (part.is_float or std.math.isPowerOfTwo(part.bytes)) {
            return self.emit(.load, ty, &.{try self.address(base, part.offset)}, memory);
        }

        var result: ?*Value = null;
        var done: u32 = 0;
        while (done < part.bytes) {
            const chunk = std.math.floorPowerOfTwo(u32, part.bytes - done);
            const at = try self.address(base, part.offset + done);
            const piece = try self.emit(.load, try self.intType(chunk), &.{at}, memory);
            var wide = try self.emit(.zext, ty, &.{piece}, .none);
            if (done > 0) wide = try self.emit(.shl, ty, &.{ wide, try self.constant(ty, done * 8) }, .none);
            result = if (result) |sum| try self.emit(.or_, ty, &.{ sum, wide }, .none) else wide;
            done += chunk;
        }
        return result.?;
    }

    fn store(self: *Cursor, base: *Value, part: Part, value: *Value) Error!void {
        const void_ty = self.ctx().typeVoid() catch return error.OutOfMemory;
        const memory: ir.Extra = .{ .memory = .{} };
        if (part.is_float or std.math.isPowerOfTwo(part.bytes)) {
            _ = try self.emit(.store, void_ty, &.{ try self.address(base, part.offset), value }, memory);
            return;
        }

        var done: u32 = 0;
        while (done < part.bytes) {
            const chunk = std.math.floorPowerOfTwo(u32, part.bytes - done);
            var piece = value;
            if (done > 0) {
                piece = try self.emit(.lshr, value.ty, &.{ value, try self.constant(value.ty, done * 8) }, .none);
            }
            piece = try self.emit(.trunc, try self.intType(chunk), &.{piece}, .none);
            _ = try self.emit(.store, void_ty, &.{ try self.address(base, part.offset + done), piece }, memory);
            done += chunk;
        }
    }

    fn copy(self: *Cursor, destination: *Value, source: *Value, size: u32) Error!void {
        var offset: u32 = 0;
        while (offset < size) : (offset += 8) {
            const part = Part{ .offset = offset, .bytes = @min(8, size - offset), .is_float = false };
            try self.store(destination, part, try self.load(source, part));
        }
    }
};

fn newTemporary(func: *ir.Function, layout: *const Layout) Error!*Value {
    const entry = func.entry orelse return error.Unsupported;
    var cursor = Cursor{ .func = func, .block = entry, .before = entry.first };
    const word = try cursor.intType(8);
    const count = try cursor.constant(word, std.math.divCeil(u32, layout.size, 8) catch unreachable);
    const ptr_ty = cursor.ctx().typePtr(0) catch return error.OutOfMemory;
    cursor.before = count.next;
    return cursor.emit(.alloca, ptr_ty, &.{count}, .{ .alloca = .{ .elem_ty = word, .alignment = @max(8, layout.alignment) } });
}

const Params = struct {
    list: std.ArrayList(*Value) = .empty,

    fn add(self: *Params, func: *ir.Function, ty: *const Type, on_stack: bool) Error!*Value {
        const extra: ir.Extra = if (on_stack) .{ .param_abi = .{ .on_stack = true } } else .none;
        const param = try func.newValue(.param, ty, &.{}, .{}, extra);
        param.param_index = @intCast(self.list.items.len);
        try self.list.append(func.module.ctx.alloc, param);
        return param;
    }
};

fn memoryPart(layout: *const Layout, offset: u32) Part {
    return .{ .offset = offset, .bytes = @min(8, layout.size - offset), .is_float = false };
}

fn lowerParams(func: *ir.Function, hidden: *?*Value) Error!void {
    var params = Params{};
    var registers = Registers{};
    const entry = func.entry orelse return error.Unsupported;

    if (func.ret_layout) |layout| {
        if (classify(layout) == null) {
            const ptr_ty = func.module.ctx.typePtr(0) catch return error.OutOfMemory;
            hidden.* = try params.add(func, ptr_ty, false);
            registers.scalar(ptr_ty);
        }
    }

    // NOTE: copies go before the first original instruction, after any temporaries they write to.
    const first = entry.first;
    for (func.params.items) |param| {
        const layout = if (param.extra == .param_abi) param.extra.param_abi.layout else null;
        const struct_layout = layout orelse {
            registers.scalar(param.ty);
            param.param_index = @intCast(params.list.items.len);
            try params.list.append(func.module.ctx.alloc, param);
            continue;
        };

        const temporary = try newTemporary(func, struct_layout);
        var cursor = Cursor{ .func = func, .block = entry, .before = first };
        func.replaceAllUses(param, temporary);
        if (registers.take(struct_layout)) |parts| {
            for (parts.slice()) |part| {
                const scalar = try params.add(func, try cursor.partType(part), false);
                try cursor.store(temporary, part, scalar);
            }
            continue;
        }

        if (struct_layout.alignment >= 16 and registers.stack % 2 != 0) {
            _ = try params.add(func, try cursor.intType(8), true);
            registers.stack += 1;
        }
        var offset: u32 = 0;
        while (offset < struct_layout.size) : (offset += 8) {
            const part = memoryPart(struct_layout, offset);
            const scalar = try params.add(func, try cursor.partType(part), true);
            try cursor.store(temporary, part, scalar);
            registers.stack += 1;
        }
    }
    func.params = params.list;
}

fn lowerReturns(func: *ir.Function, hidden: ?*Value) Error!void {
    const layout = func.ret_layout orelse return;
    const parts = classify(layout);

    for (func.blocks.items) |block| {
        const ret = block.last orelse continue;
        if (ret.op != .ret) continue;
        if (ret.operands.len != 1) return error.Unsupported;

        var cursor = Cursor{ .func = func, .block = block, .before = ret, .loc = ret.source_loc };
        const source = ret.operands[0];
        var results: [2]*Value = undefined;
        var count: usize = 1;
        if (parts) |in_registers| {
            count = in_registers.len;
            for (in_registers.slice(), 0..) |part, i| {
                results[i] = try cursor.load(source, part);
            }
        } else {
            results[0] = hidden.?;
            try cursor.copy(hidden.?, source, layout.size);
        }
        ret.operands = try func.module.ctx.alloc.dupe(*Value, results[0..count]);
    }

    func.ret_type = if (parts) |in_registers|
        try returnType(func.module.ctx, in_registers)
    else
        func.module.ctx.typePtr(0) catch return error.OutOfMemory;
    func.ret_layout = null;
}

fn returnType(ctx: *ir.Context, parts: Parts) Error!*const Type {
    var elems: [2]*const Type = undefined;
    for (parts.slice(), 0..) |part, i| {
        const bits: u16 = @intCast(if (std.math.isPowerOfTwo(part.bytes)) part.bytes * 8 else 64);
        elems[i] = (if (part.is_float) ctx.typeFloat(bits) else ctx.typeInt(bits)) catch return error.OutOfMemory;
    }
    if (parts.len == 1) return elems[0];
    return ctx.typeTuple(elems[0..parts.len]) catch return error.OutOfMemory;
}

fn usesStructs(info: ir.CallInfo) bool {
    if (info.result_layout != null) return true;
    for (info.args_abi) |abi| {
        if (abi.layout != null) return true;
    }
    return false;
}

fn lowerCall(func: *ir.Function, call: *Value) Error!void {
    const info = call.extra.call;
    if (info.tail or info.cc != .c) return error.Unsupported;

    const block = call.block orelse return error.Unsupported;
    var cursor = Cursor{ .func = func, .block = block, .before = call, .loc = call.source_loc };
    const gpa = func.module.ctx.alloc;
    var operands: std.ArrayList(*Value) = .empty;
    var args_abi: std.ArrayList(ir.ArgAbi) = .empty;
    var registers = Registers{};

    const first_arg: usize = if (info.callee == .indirect) 1 else 0;
    if (first_arg == 1) try operands.append(gpa, call.operands[0]);

    var result: ?*Value = null;
    var result_parts: ?Parts = null;
    if (info.result_layout) |layout| {
        result = try newTemporary(func, layout);
        result_parts = classify(layout);
        if (result_parts == null) {
            try operands.append(gpa, result.?);
            try args_abi.append(gpa, .{});
            registers.scalar(result.?.ty);
        }
    }

    for (call.operands[first_arg..], 0..) |argument, i| {
        const layout = if (i < info.args_abi.len) info.args_abi[i].layout else null;
        const struct_layout = layout orelse {
            registers.scalar(argument.ty);
            try operands.append(gpa, argument);
            try args_abi.append(gpa, .{});
            continue;
        };

        if (registers.take(struct_layout)) |parts| {
            for (parts.slice()) |part| {
                try operands.append(gpa, try cursor.load(argument, part));
                try args_abi.append(gpa, .{});
            }
            continue;
        }

        if (struct_layout.alignment >= 16 and registers.stack % 2 != 0) {
            try operands.append(gpa, try cursor.constant(try cursor.intType(8), 0));
            try args_abi.append(gpa, .{ .on_stack = true });
            registers.stack += 1;
        }
        var offset: u32 = 0;
        while (offset < struct_layout.size) : (offset += 8) {
            try operands.append(gpa, try cursor.load(argument, memoryPart(struct_layout, offset)));
            try args_abi.append(gpa, .{ .on_stack = true });
            registers.stack += 1;
        }
    }

    var lowered = info;
    lowered.args_abi = args_abi.items;
    lowered.result_layout = null;
    var ret_ty = call.ty;
    if (result_parts) |parts| {
        ret_ty = try returnType(func.module.ctx, parts);
    }
    const replacement = try cursor.emit(.call, ret_ty, operands.items, .{ .call = lowered });

    if (result) |temporary| {
        if (result_parts) |parts| {
            for (parts.slice(), 0..) |part, i| {
                var piece = replacement;
                if (parts.len > 1) {
                    const elem = ret_ty.elems[i];
                    piece = try cursor.emit(.extract, elem, &.{replacement}, .{ .extract_index = @intCast(i) });
                }
                try cursor.store(temporary, part, piece);
            }
        }
        func.replaceAllUses(call, temporary);
    } else {
        func.replaceAllUses(call, replacement);
    }
    edit.removeInstruction(block, call);
}

fn functionUsesStructs(func: *const ir.Function) bool {
    if (func.ret_layout != null) return true;
    for (func.params.items) |param| {
        if (param.extra == .param_abi and param.extra.param_abi.layout != null) return true;
    }
    return false;
}

pub fn lowerModule(module: *ir.Module, arch: ir.TargetArch) Error!void {
    for (module.functions.items) |func| {
        var calls: std.ArrayList(*Value) = .empty;
        const gpa = module.ctx.alloc;
        for (func.blocks.items) |block| {
            var current = block.first;
            while (current) |value| : (current = value.next) {
                if (value.op == .call and usesStructs(value.extra.call)) try calls.append(gpa, value);
            }
        }

        const own = functionUsesStructs(func);
        if (!own and calls.items.len == 0) continue;
        if (arch != .x86_64 or (own and func.cc != .c)) return error.Unsupported;

        for (calls.items) |call| {
            try lowerCall(func, call);
        }
        if (own) {
            var hidden: ?*Value = null;
            try lowerParams(func, &hidden);
            try lowerReturns(func, hidden);
        }
        edit.rebuildPreds(func) catch return error.OutOfMemory;
    }
}
