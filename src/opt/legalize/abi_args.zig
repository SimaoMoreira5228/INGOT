const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const edit = @import("../../ir/edit.zig");

const Type = types.Type;
const Value = ir.Value;
const Layout = ir.StructLayout;
const classify = @import("struct_classify.zig");
const Parts = classify.Parts;
const Registers = classify.Registers;

const cursor_mod = @import("cursor.zig");
const varargs = @import("varargs.zig");
const win64_args = @import("win64_args.zig");
const Cursor = cursor_mod.Cursor;
pub const Error = cursor_mod.Error;

pub fn newTemporary(func: *ir.Function, layout: *const Layout) Error!*Value {
    const entry = func.entry orelse return error.Unsupported;
    var cursor = Cursor{ .func = func, .block = entry, .before = entry.first };
    const word = try cursor.intType(8);
    const count = try cursor.constant(word, std.math.divCeil(u32, layout.size, 8) catch unreachable);
    const ptr_ty = cursor.ctx().typePtr(0) catch return error.OutOfMemory;
    cursor.before = count.next;
    return cursor.emit(.alloca, ptr_ty, &.{count}, .{ .alloca = .{ .elem_ty = word, .alignment = @max(8, layout.alignment) } });
}

// NOTE: beyond this a struct in memory is copied as a block, not passed word by word.
const max_split_bytes = 64;

// NOTE: only System V for x86-64 copies a large struct to the stack; the others pass its address.
fn travelsAsBlock(arch: ir.TargetArch, layout: *const Layout) bool {
    return arch == .x86_64 and (layout.size > max_split_bytes or layout.alignment > 16);
}

fn blockPlace(registers: *Registers, layout: *const Layout) ir.ArgPlace {
    const words = std.math.divCeil(u32, layout.size, 8) catch unreachable;
    registers.stack = std.mem.alignForward(usize, registers.stack, stackWords(layout)) + words;
    return .{ .block = .{ .bytes = layout.size, .alignment = layout.alignment } };
}

// NOTE: the psABIs pass `__int128` as they pass a struct of two words aligned to 16 bytes.
pub const Int128 = struct {
    fields: [2]ir.StructField,

    pub fn init(word: *const Type) Int128 {
        return .{ .fields = .{ .{ .ty = word, .offset = 0 }, .{ .ty = word, .offset = 8 } } };
    }

    pub fn layout(self: *const Int128) Layout {
        return .{ .name = "", .size = 16, .alignment = 16, .fields = &self.fields };
    }
};

// NOTE: claims both registers when the value can be left whole, and nothing otherwise.
fn takesWholeInt128(registers: *Registers, layout: *const Layout, named: bool) bool {
    var probe = registers.*;
    const parts = switch (probe.take(layout, named)) {
        .parts => |parts| parts,
        .memory, .reference => return false,
    };
    if (parts.skips_register) return false;
    for (parts.slice()) |part| {
        if (part.place == .stack) return false;
    }
    registers.* = probe;
    return true;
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

fn lowerParams(func: *ir.Function, arch: ir.TargetArch, hidden: *?*Value) Error!Registers {
    var params = Params{};
    var registers = Registers{ .arch = arch };
    const entry = func.entry orelse return error.Unsupported;

    if (func.ret_layout) |layout| {
        if (classify.resultParts(arch, layout) == null and !classify.returnsInX87(arch, layout)) {
            const ptr_ty = func.module.ctx.typePtr(0) catch return error.OutOfMemory;
            hidden.* = try params.add(func, ptr_ty, hiddenPlace(&registers, ptr_ty));
        }
    }

    // NOTE: copies go before the first original instruction, after any temporaries they write to.
    const first = entry.first;
    for (func.params.items) |param| {
        var cursor = Cursor{ .func = func, .block = entry, .before = first };
        const wide = win64_args.isInt128(param.ty);
        const pair = Int128.init(try cursor.intType(8));
        const pair_layout = pair.layout();
        if (wide and takesWholeInt128(&registers, &pair_layout, true)) {
            try params.keep(func, param, .assigned);
            continue;
        }
        const layout = if (wide) &pair_layout else if (param.extra == .param_abi) param.extra.param_abi.layout else null;
        const struct_layout = layout orelse {
            try params.keep(func, param, registers.scalar(param.ty));
            continue;
        };

        const passing = registers.take(struct_layout, true);
        if (passing == .reference) {
            try params.keep(func, param, registers.scalar(param.ty));
            continue;
        }

        if (passing == .memory and travelsAsBlock(arch, struct_layout)) {
            try params.keep(func, param, blockPlace(&registers, struct_layout));
            continue;
        }

        const temporary = try newTemporary(func, struct_layout);
        cursor.before = first;
        if (wide) {
            const whole = try cursor.emit(.load, param.ty, &.{temporary}, .{ .memory = .{} });
            func.replaceAllUses(param, whole);
            cursor.before = whole;
        } else {
            func.replaceAllUses(param, temporary);
        }
        switch (passing) {
            .parts => |parts| {
                if (parts.skips_register) _ = try params.add(func, try cursor.intType(8), .assigned);
                for (parts.slice()) |part| {
                    const scalar = try params.add(func, try cursor.partType(part), part.place);
                    try cursor.store(temporary, part, scalar);
                }
            },
            .memory => {
                while (registers.stack % stackWords(struct_layout) != 0) {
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
    return registers;
}

fn stackWords(layout: *const Layout) usize {
    return if (layout.alignment >= 16) layout.alignment / 8 else 1;
}

fn lowerReturns(func: *ir.Function, arch: ir.TargetArch, hidden: ?*Value) Error!void {
    const layout = func.ret_layout orelse return;
    const parts = classify.resultParts(arch, layout);
    const in_x87 = classify.returnsInX87(arch, layout);
    const ret_ty = if (parts) |in_registers|
        try returnType(func.module.ctx, in_registers)
    else if (in_x87)
        func.module.ctx.typeX87() catch return error.OutOfMemory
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
        } else if (in_x87) {
            results[0] = try cursor.emit(.load, ret_ty, &.{source}, .{ .memory = .{} });
            count = 1;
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
    if (parts.len == 0) return ctx.typeVoid() catch return error.OutOfMemory;
    var elems: [classify.max_parts]*const Type = undefined;
    for (parts.slice(), 0..) |part, i| {
        const bits: u16 = @intCast(if (std.math.isPowerOfTwo(part.bytes)) part.bytes * 8 else 64);
        elems[i] = (if (part.is_float) ctx.typeFloat(bits) else ctx.typeInt(bits)) catch return error.OutOfMemory;
    }
    if (parts.len == 1) return elems[0];
    return ctx.typeTuple(elems[0..parts.len]) catch return error.OutOfMemory;
}

fn usesInt128(func: *const ir.Function) bool {
    if (win64_args.isInt128(func.ret_type)) return true;
    for (func.params.items) |param| {
        if (win64_args.isInt128(param.ty)) return true;
    }
    return false;
}

fn passesInt128(call: *const Value) bool {
    if (win64_args.isInt128(call.ty)) return true;
    for (call.operands) |operand| {
        if (win64_args.isInt128(operand.ty)) return true;
    }
    return false;
}

fn needsLowering(call: *const Value, arch: ir.TargetArch) bool {
    const info = call.extra.call;
    if (info.cc == .win64 and (call.ty.isTuple() or passesInt128(call))) return true;
    if (info.cc == .c and !info.tail and passesInt128(call)) return true;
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
            if (travelsAsBlock(registers.arch, layout)) {
                try arguments.add(argument, blockPlace(registers, layout));
                return;
            }
            while (registers.stack % stackWords(layout) != 0) {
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
    var in_x87 = false;
    if (info.result_layout) |layout| {
        result = try newTemporary(func, layout);
        result_parts = classify.resultParts(arch, layout);
        in_x87 = classify.returnsInX87(arch, layout);
        if (result_parts) |parts| {
            ret_ty = try returnType(func.module.ctx, parts);
        } else if (in_x87) {
            ret_ty = func.module.ctx.typeX87() catch return error.OutOfMemory;
        } else {
            try arguments.add(result.?, hiddenPlace(&registers, result.?.ty));
            ret_ty = try memoryResultType(func.module.ctx, arch);
        }
    }

    var named_operands: ?u32 = null;
    for (call.operands[first_arg..], 0..) |argument, i| {
        if (info.named_args != null and info.named_args.? == i) named_operands = @intCast(arguments.operands.items.len - first_arg);
        const layout = if (i < info.args_abi.len) info.args_abi[i].layout else null;
        const named = if (info.named_args) |count| i < count else true;
        if (layout) |struct_layout| {
            try lowerArgument(&cursor, &arguments, &registers, argument, struct_layout, named);
        } else if (win64_args.isInt128(argument.ty)) {
            const pair = Int128.init(try cursor.intType(8));
            const pair_layout = pair.layout();
            if (takesWholeInt128(&registers, &pair_layout, named)) {
                try arguments.add(argument, .assigned);
                continue;
            }
            const temporary = try newTemporary(func, &pair_layout);
            const void_ty = func.module.ctx.typeVoid() catch return error.OutOfMemory;
            _ = try cursor.emit(.store, void_ty, &.{ temporary, argument }, .{ .memory = .{} });
            try lowerArgument(&cursor, &arguments, &registers, temporary, &pair_layout, named);
        } else {
            const place = if (named) registers.scalar(argument.ty) else registers.unnamed(argument.ty);
            try arguments.add(argument, place);
        }
    }

    var lowered = info;
    if (info.named_args != null) {
        lowered.named_args = named_operands orelse @intCast(arguments.operands.items.len - first_arg);
    }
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
        if (in_x87) {
            const void_ty = func.module.ctx.typeVoid() catch return error.OutOfMemory;
            _ = try cursor.emit(.store, void_ty, &.{ temporary, replacement }, .{ .memory = .{} });
        }
        func.replaceAllUses(call, temporary);
    } else {
        func.replaceAllUses(call, replacement);
    }
    edit.removeInstruction(block, call);
    edit.removeValue(func, call);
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
                if (value.op == .call and needsLowering(value, arch)) try calls.append(gpa, value);
            }
        }

        const windows = func.cc == .win64;
        var windows_named: usize = func.params.items.len;
        const rewritten = usesInt128(func) or func.ret_type.isTuple() or func.variadic;
        if (windows and (functionUsesStructs(func) or rewritten)) {
            if (arch != .x86_64) return error.Unsupported;
            windows_named = try win64_args.lowerSignature(func);
        }
        const own = !windows and (functionUsesStructs(func) or func.variadic or (func.cc == .c and usesInt128(func)));
        const reads = try varargs.accesses(gpa, func);
        if (!own and !windows and calls.items.len == 0 and reads.len == 0) continue;
        if (own and func.cc != .c) return error.Unsupported;

        for (calls.items) |call| {
            if (call.extra.call.cc != .win64) {
                try lowerCall(func, arch, call);
                continue;
            }
            if (arch != .x86_64) return error.Unsupported;
            try win64_args.lowerCall(func, call);
        }
        if (own) {
            var hidden: ?*Value = null;
            const named = try lowerParams(func, arch, &hidden);
            try lowerReturns(func, arch, hidden);
            try varargs.lower(func, arch, named, reads);
        } else if (windows) {
            if (arch != .x86_64 and reads.len != 0) return error.Unsupported;
            try win64_args.lowerAccesses(func, windows_named, reads);
        } else {
            try varargs.lower(func, arch, .{ .arch = arch }, reads);
        }
        edit.rebuildPreds(func) catch return error.OutOfMemory;
    }
}
