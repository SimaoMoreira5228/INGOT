const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const edit = @import("../../ir/edit.zig");

const Type = types.Type;
const Value = ir.Value;
const Layout = ir.StructLayout;
const classify = @import("struct_classify.zig");
const Part = classify.Part;
const Parts = classify.Parts;
const Registers = classify.Registers;

pub const Error = error{Unsupported} || std.mem.Allocator.Error;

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

    fn keep(self: *Params, func: *ir.Function, param: *Value, place: ir.ArgPlace) Error!void {
        param.extra = if (place == .assigned) .none else .{ .param_abi = .{ .place = place } };
        param.param_index = @intCast(self.list.items.len);
        try self.list.append(func.module.ctx.alloc, param);
    }

    fn add(self: *Params, func: *ir.Function, ty: *const Type, place: ir.ArgPlace) Error!*Value {
        const param = try func.newValue(.param, ty, &.{}, .{}, .none);
        try self.keep(func, param, place);
        return param;
    }
};

// NOTE: System V hands the result pointer back to the caller, the others do not.
fn memoryResultType(ctx: *ir.Context, arch: ir.TargetArch) Error!*const Type {
    if (arch != .x86_64) return ctx.typeVoid() catch return error.OutOfMemory;
    return ctx.typePtr(0) catch return error.OutOfMemory;
}

fn hiddenPlace(registers: *Registers, ty: *const Type) ir.ArgPlace {
    if (registers.arch == .aarch64) return .result_register;
    return registers.scalar(ty);
}

fn lowerParams(func: *ir.Function, arch: ir.TargetArch, hidden: *?*Value) Error!void {
    var params = Params{};
    var registers = Registers{ .arch = arch };
    const entry = func.entry orelse return error.Unsupported;

    if (func.ret_layout) |layout| {
        if (classify.resultParts(arch, layout) == null) {
            const ptr_ty = func.module.ctx.typePtr(0) catch return error.OutOfMemory;
            hidden.* = try params.add(func, ptr_ty, hiddenPlace(&registers, ptr_ty));
        }
    }

    // NOTE: copies go before the first original instruction, after any temporaries they write to.
    const first = entry.first;
    for (func.params.items) |param| {
        const layout = if (param.extra == .param_abi) param.extra.param_abi.layout else null;
        const struct_layout = layout orelse {
            try params.keep(func, param, registers.scalar(param.ty));
            continue;
        };

        const passing = registers.take(struct_layout, true);
        if (passing == .reference) {
            try params.keep(func, param, registers.scalar(param.ty));
            continue;
        }

        const temporary = try newTemporary(func, struct_layout);
        var cursor = Cursor{ .func = func, .block = entry, .before = first };
        func.replaceAllUses(param, temporary);
        switch (passing) {
            .parts => |parts| {
                if (parts.skips_register) _ = try params.add(func, try cursor.intType(8), .assigned);
                for (parts.slice()) |part| {
                    const scalar = try params.add(func, try cursor.partType(part), part.place);
                    try cursor.store(temporary, part, scalar);
                }
            },
            .memory => {
                if (struct_layout.alignment >= 16 and registers.stack % 2 != 0) {
                    _ = try params.add(func, try cursor.intType(8), .stack);
                    registers.stack += 1;
                }
                var offset: u32 = 0;
                while (offset < struct_layout.size) : (offset += 8) {
                    const part = classify.wordPart(struct_layout, offset / 8);
                    const scalar = try params.add(func, try cursor.partType(part), .stack);
                    try cursor.store(temporary, part, scalar);
                    registers.stack += 1;
                }
            },
            .reference => unreachable,
        }
    }
    func.params = params.list;
}

fn lowerReturns(func: *ir.Function, arch: ir.TargetArch, hidden: ?*Value) Error!void {
    const layout = func.ret_layout orelse return;
    const parts = classify.resultParts(arch, layout);
    const ret_ty = if (parts) |in_registers|
        try returnType(func.module.ctx, in_registers)
    else
        try memoryResultType(func.module.ctx, arch);

    for (func.blocks.items) |block| {
        const ret = block.last orelse continue;
        if (ret.op != .ret) continue;
        if (ret.operands.len != 1) return error.Unsupported;

        var cursor = Cursor{ .func = func, .block = block, .before = ret, .loc = ret.source_loc };
        const source = ret.operands[0];
        var results: [classify.max_parts]*Value = undefined;
        var count: usize = 0;
        if (parts) |in_registers| {
            for (in_registers.slice()) |part| {
                results[count] = try cursor.load(source, part);
                count += 1;
            }
        } else {
            try cursor.copy(hidden.?, source, layout.size);
            if (!ret_ty.isVoid()) {
                results[0] = hidden.?;
                count = 1;
            }
        }
        ret.operands = try func.module.ctx.alloc.dupe(*Value, results[0..count]);
    }

    func.ret_type = ret_ty;
    func.ret_layout = null;
}

fn returnType(ctx: *ir.Context, parts: Parts) Error!*const Type {
    var elems: [classify.max_parts]*const Type = undefined;
    for (parts.slice(), 0..) |part, i| {
        const bits: u16 = @intCast(if (std.math.isPowerOfTwo(part.bytes)) part.bytes * 8 else 64);
        elems[i] = (if (part.is_float) ctx.typeFloat(bits) else ctx.typeInt(bits)) catch return error.OutOfMemory;
    }
    if (parts.len == 1) return elems[0];
    return ctx.typeTuple(elems[0..parts.len]) catch return error.OutOfMemory;
}

fn needsLowering(info: ir.CallInfo, arch: ir.TargetArch) bool {
    if (arch == .riscv64 and info.named_args != null) return true;
    if (info.result_layout != null) return true;
    for (info.args_abi) |abi| {
        if (abi.layout != null) return true;
    }
    return false;
}

const Arguments = struct {
    gpa: std.mem.Allocator,
    operands: std.ArrayList(*Value) = .empty,
    marks: std.ArrayList(ir.ArgAbi) = .empty,

    fn add(self: *Arguments, value: *Value, place: ir.ArgPlace) Error!void {
        try self.operands.append(self.gpa, value);
        try self.marks.append(self.gpa, .{ .place = place });
    }
};

fn lowerArgument(
    cursor: *Cursor,
    arguments: *Arguments,
    registers: *Registers,
    argument: *Value,
    layout: *const Layout,
    named: bool,
) Error!void {
    switch (registers.take(layout, named)) {
        .parts => |parts| {
            if (parts.skips_register) try arguments.add(try cursor.constant(try cursor.intType(8), 0), .assigned);
            for (parts.slice()) |part| {
                try arguments.add(try cursor.load(argument, part), part.place);
            }
        },
        .memory => {
            if (layout.alignment >= 16 and registers.stack % 2 != 0) {
                try arguments.add(try cursor.constant(try cursor.intType(8), 0), .stack);
                registers.stack += 1;
            }
            var offset: u32 = 0;
            while (offset < layout.size) : (offset += 8) {
                try arguments.add(try cursor.load(argument, classify.wordPart(layout, offset / 8)), .stack);
                registers.stack += 1;
            }
        },
        .reference => {
            const copy = try newTemporary(cursor.func, layout);
            try cursor.copy(copy, argument, layout.size);
            try arguments.add(copy, registers.scalar(copy.ty));
        },
    }
}

fn lowerCall(func: *ir.Function, arch: ir.TargetArch, call: *Value) Error!void {
    const info = call.extra.call;
    if (info.tail or info.cc != .c) return error.Unsupported;

    const block = call.block orelse return error.Unsupported;
    var cursor = Cursor{ .func = func, .block = block, .before = call, .loc = call.source_loc };
    var arguments = Arguments{ .gpa = func.module.ctx.alloc };
    var registers = Registers{ .arch = arch };

    const first_arg: usize = if (info.callee == .indirect) 1 else 0;
    if (first_arg == 1) try arguments.operands.append(arguments.gpa, call.operands[0]);

    var result: ?*Value = null;
    var result_parts: ?Parts = null;
    var ret_ty = call.ty;
    if (info.result_layout) |layout| {
        result = try newTemporary(func, layout);
        result_parts = classify.resultParts(arch, layout);
        if (result_parts) |parts| {
            ret_ty = try returnType(func.module.ctx, parts);
        } else {
            try arguments.add(result.?, hiddenPlace(&registers, result.?.ty));
            ret_ty = try memoryResultType(func.module.ctx, arch);
        }
    }

    for (call.operands[first_arg..], 0..) |argument, i| {
        const layout = if (i < info.args_abi.len) info.args_abi[i].layout else null;
        const named = if (info.named_args) |count| i < count else true;
        if (layout) |struct_layout| {
            try lowerArgument(&cursor, &arguments, &registers, argument, struct_layout, named);
        } else {
            const place = if (named) registers.scalar(argument.ty) else registers.unnamed(argument.ty);
            try arguments.add(argument, place);
        }
    }

    var lowered = info;
    lowered.args_abi = arguments.marks.items;
    lowered.result_layout = null;
    const replacement = try cursor.emit(.call, ret_ty, arguments.operands.items, .{ .call = lowered });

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

// NOTE: the slot-backed emitters know nothing about argument marks or mixed result registers.
pub fn needsMirBackend(func: *const ir.Function) bool {
    if (func.ret_type.isTuple()) {
        for (func.ret_type.elems) |elem| {
            if (elem.isFloat()) return true;
        }
    }
    for (func.params.items) |param| {
        if (param.extra == .param_abi) return true;
    }
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.op == .call and value.extra.call.args_abi.len != 0) return true;
        }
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
                if (value.op == .call and needsLowering(value.extra.call, arch)) try calls.append(gpa, value);
            }
        }

        const own = functionUsesStructs(func);
        if (!own and calls.items.len == 0) continue;
        if (own and func.cc != .c) return error.Unsupported;

        for (calls.items) |call| {
            try lowerCall(func, arch, call);
        }
        if (own) {
            var hidden: ?*Value = null;
            try lowerParams(func, arch, &hidden);
            try lowerReturns(func, arch, hidden);
        }
        edit.rebuildPreds(func) catch return error.OutOfMemory;
    }
}
