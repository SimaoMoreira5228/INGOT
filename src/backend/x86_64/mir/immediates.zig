const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const vector_op = @import("vector_op.zig");
const float_compare = @import("float_compare.zig");

// NOTE: the bits a store writes when its instruction can hold them itself.
pub fn stored(ctx: anytype, inst: mir.Inst) ?u64 {
    const value = inst.storedValue();
    const imm = ctx.constants[value] orelse return null;
    const ty = ctx.func.vregs[value].ty;
    if (ty.isVector() or ty.isX87()) return null;

    const bits: u16 = if (ty.isPointer()) 64 else ty.bits;
    return switch (bits) {
        1 => imm & 1,
        8, 16, 32 => imm,
        64 => if (std.math.cast(i32, @as(i64, @bitCast(imm))) != null) imm else null,
        else => null,
    };
}

// NOTE: the operand checked arithmetic can encode itself.
pub fn checkedSide(ctx: anytype, inst: mir.Inst) ?u1 {
    if (fitsImmediate(ctx, inst, 1)) return 1;
    const commutes = inst.op != .sub_ovf;
    return if (commutes and fitsImmediate(ctx, inst, 0)) 0 else null;
}

fn fitsImmediate(ctx: anytype, inst: mir.Inst, side: u1) bool {
    const value = ctx.constants[inst.operands[side]] orelse return false;
    return inst.ty.bits == 32 or std.math.cast(i32, @as(i64, @bitCast(value))) != null;
}

// NOTE: the operand a scalar float instruction can read from memory, when it is a constant.
pub fn memorySide(ctx: anytype, inst: mir.Inst) ?u1 {
    switch (inst.op) {
        .fadd, .fmul, .fsub, .fdiv => {
            if (!inst.ty.isFloat()) return null;
            if (ctx.constants[inst.operands[1]] != null) return 1;
            const commutes = inst.op == .fadd or inst.op == .fmul;
            return if (commutes and ctx.constants[inst.operands[0]] != null) 0 else null;
        },
        .fcmp => {
            if (!ctx.func.vregs[inst.operands[0]].ty.isFloat()) return null;
            const side = float_compare.memoryOperand(inst) catch return null;
            return if (ctx.constants[inst.operands[side]] != null) side else null;
        },
        else => return null,
    }
}

// NOTE: coalescing may leave a register with several definitions, or make it a block's parameter, and
// then it is no constant.
fn collect(ctx: anytype) ![]const ?u64 {
    const constants = try ctx.arena.alloc(?u64, ctx.func.vregs.len);
    @memset(constants, null);

    var defined = try std.DynamicBitSetUnmanaged.initEmpty(ctx.arena, ctx.func.vregs.len);
    for (ctx.func.params) |param| {
        defined.set(param);
    }
    for (ctx.func.blocks) |block| {
        for (block.params) |param| {
            defined.set(param);
        }
    }

    for (ctx.func.blocks) |block| {
        for (block.insts) |inst| {
            const dst = inst.dst orelse continue;
            if (defined.isSet(dst)) {
                constants[dst] = null;
                continue;
            }
            defined.set(dst);

            constants[dst] = switch (inst.op) {
                .const_int, .const_float => inst.imm,
                .const_null => 0,
                else => null,
            };
        }
    }
    return constants;
}

// NOTE: finds the constants, and among them those that need no register as every reader encodes them.
pub fn plan(ctx: anytype) !void {
    ctx.constants = try collect(ctx);

    const taken = try ctx.arena.alloc(u32, ctx.func.vregs.len);
    @memset(taken, 0);
    ctx.unread = try std.DynamicBitSetUnmanaged.initEmpty(ctx.arena, ctx.func.vregs.len);

    for (ctx.func.blocks) |block| {
        for (block.insts) |inst| {
            const value = switch (inst.op) {
                .store => if (stored(ctx, inst) != null) inst.storedValue() else continue,
                .vector_op => vector_op.immediateCount(ctx, inst) orelse continue,
                .fadd, .fsub, .fmul, .fdiv, .fcmp => inst.operands[memorySide(ctx, inst) orelse continue],
                .check_bounds => if (ctx.constants[inst.operands[1]] == 1) inst.operands[1] else continue,
                .add_ovf, .sub_ovf, .smul_ovf => inst.operands[checkedSide(ctx, inst) orelse continue],
                else => continue,
            };
            taken[value] += 1;
            if (taken[value] == ctx.use_counts[value]) ctx.unread.set(value);
        }
    }
}
