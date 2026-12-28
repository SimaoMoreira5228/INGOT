const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const edit = @import("../../ir/edit.zig");
const abi_args = @import("abi_args.zig");
const registers = @import("vector_width.zig");

const Type = types.Type;
const Value = ir.Value;
const Layout = ir.StructLayout;

pub const Error = abi_args.Error;

// NOTE: System V, AAPCS64 and LP64D pass a vector with no register of its width as they pass a struct.
pub fn lowerModule(module: *ir.Module, arch: ir.TargetArch, width: registers.Width) Error!void {
    for (module.functions.items) |func| {
        var lowering = Lowering{ .func = func, .arch = arch, .width = width };
        try lowering.parameters();
        try lowering.body();
    }
}

const Lowering = struct {
    func: *ir.Function,
    arch: ir.TargetArch,
    width: registers.Width,

    fn isWide(self: *const Lowering, cc: ir.CallingConvention, ty: *const Type) bool {
        // NOTE: only the C convention has registers for more than 128 bits.
        const bits = if (cc == .c) @max(self.width.bits, registers.baseline_bits) else registers.baseline_bits;
        return ty.isVector() and !ty.scalable and ty.totalBits() > bits and
            ty.totalBits() % registers.baseline_bits == 0;
    }

    // NOTE: the variadic arguments of a call have no register wider than 128 bits, so those go on the stack.
    fn passesWide(self: *const Lowering, info: ir.CallInfo, index: usize, ty: *const Type) bool {
        const unnamed = if (info.named_args) |named| index >= named else false;
        return self.isWide(if (unnamed) .fast else info.cc, ty);
    }

    fn layoutOf(self: *Lowering, ty: *const Type) Error!*const Layout {
        const ctx = self.func.module.ctx;
        const size = ty.sizeBytes();
        const fields = try ctx.alloc.alloc(ir.StructField, size / 8);
        const word = ctx.typeInt(64) catch return error.OutOfMemory;
        for (fields, 0..) |*field, index| field.* = .{ .ty = word, .offset = @intCast(index * 8) };

        const layout = try ctx.alloc.create(Layout);
        layout.* = .{
            .name = "vector",
            .size = size,
            .alignment = if (self.arch == .x86_64) @min(size, 64) else 16,
            .fields = fields,
        };
        return layout;
    }

    fn pointerType(self: *Lowering) Error!*const Type {
        return self.func.module.ctx.typePtr(0) catch return error.OutOfMemory;
    }

    fn loadFrom(self: *Lowering, pointer: *Value, ty: *const Type, layout: *const Layout) Error!*Value {
        const memory: ir.Extra = .{ .memory = .{ .alignment = @min(layout.alignment, 16) } };
        const load = try self.func.newValue(.load, ty, &.{pointer}, .{}, memory);
        load.source_loc = pointer.source_loc;
        load.secret = pointer.secret;
        return load;
    }

    fn spill(self: *Lowering, value: *Value, layout: *const Layout, before: *Value) Error!*Value {
        const temporary = try abi_args.newTemporary(self.func, layout);
        const void_ty = self.func.module.ctx.typeVoid() catch return error.OutOfMemory;
        const memory: ir.Extra = .{ .memory = .{ .alignment = @min(layout.alignment, 16) } };
        const store = try self.func.newValue(.store, void_ty, &.{ temporary, value }, .{}, memory);
        store.source_loc = before.source_loc;
        edit.insertBefore(before.block.?, before, store);
        return temporary;
    }

    fn parameters(self: *Lowering) Error!void {
        const entry = self.func.entry orelse return;
        for (self.func.params.items) |param| {
            if (!self.isWide(self.func.cc, param.ty)) continue;
            const layout = try self.layoutOf(param.ty);
            const load = try self.loadFrom(param, param.ty, layout);
            self.func.replaceAllUses(param, load);
            load.operands[0] = param;
            edit.insertBefore(entry, entry.first.?, load);
            param.ty = try self.pointerType();
            param.extra = .{ .param_abi = .{ .layout = layout } };
        }
    }

    fn body(self: *Lowering) Error!void {
        const returns_wide = self.isWide(self.func.cc, self.func.ret_type);
        if (returns_wide) {
            self.func.ret_layout = try self.layoutOf(self.func.ret_type);
            self.func.ret_type = try self.pointerType();
        }

        for (self.func.blocks.items) |block| {
            var next = block.first;
            while (next) |value| {
                next = value.next;
                if (value.op == .call) try self.call(value);
                if (value.op == .ret and returns_wide) {
                    value.operands[0] = try self.spill(value.operands[0], self.func.ret_layout.?, value);
                }
            }
        }
    }

    fn call(self: *Lowering, value: *Value) Error!void {
        const ctx = self.func.module.ctx;
        var info = value.extra.call;
        const first: usize = if (info.callee == .indirect) 1 else 0;
        const arguments = value.operands[first..];
        const wide_result = self.isWide(info.cc, value.ty);

        var wide_argument = false;
        for (arguments, 0..) |argument, index| {
            wide_argument = wide_argument or self.passesWide(info, index, argument.ty);
        }
        if (!wide_result and !wide_argument) return;

        if (wide_argument) {
            const marks = try ctx.alloc.alloc(ir.ArgAbi, arguments.len);
            for (marks, 0..) |*mark, index| mark.* = if (index < info.args_abi.len) info.args_abi[index] else .{};
            for (arguments, marks, 0..) |*argument, *mark, index| {
                if (!self.passesWide(info, index, argument.*.ty)) continue;
                mark.layout = try self.layoutOf(argument.*.ty);
                argument.* = try self.spill(argument.*, mark.layout.?, value);
            }
            info.args_abi = marks;
        }

        if (wide_result) {
            const layout = try self.layoutOf(value.ty);
            const load = try self.loadFrom(value, value.ty, layout);
            self.func.replaceAllUses(value, load);
            load.operands[0] = value;
            value.ty = try self.pointerType();
            edit.insertBefore(value.block.?, value.next.?, load);
            info.result_layout = layout;
        }
        value.extra = .{ .call = info };
    }
};
