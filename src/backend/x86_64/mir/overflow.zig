const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const mir_isel = @import("isel.zig");
const mir_ops = @import("ops.zig");
const immediates = @import("immediates.zig");
const memory_operand = @import("memory_operand.zig");
const result_placement = @import("result_placement.zig");
const branch_emit = @import("branch.zig");
const float_compare = @import("float_compare.zig");

// NOTE: everything after the arithmetic may only move values, so that the flags reach their reader.
pub fn emitArithmetic(ctx: anytype, inst: mir.Inst) !void {
    if (inst.op == .umul_ovf) return emitUnsignedProduct(ctx, inst);

    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    const side = immediates.checkedSide(ctx, inst);
    var lhs = inst.operands[0];
    var rhs = inst.operands[1];
    if (side == 0) {
        lhs = inst.operands[1];
        rhs = inst.operands[0];
    }

    const dreg = try ctx.gprLocation(dst);
    var out = dreg orelse .rax;
    if (side != null) {
        const imm = mir_ops.imm32Of(ctx.constants[rhs].?);
        if (inst.op == .smul_ovf) {
            const source = (try ctx.gprLocation(lhs)) orelse blk: {
                try ctx.loadRaw(lhs, out);
                break :blk out;
            };
            try mir_ops.emitMulImm(ctx, bits, out, source, imm);
        } else {
            try ctx.loadRaw(lhs, out);
            try mir_ops.emitAluImm(ctx, plainOp(inst.op), out, imm, bits);
        }
    } else {
        if (try ctx.gprLocation(rhs) == out) {
            if (inst.op == .sub_ovf) {
                out = .rax;
            } else {
                rhs = lhs;
                lhs = inst.operands[1];
            }
        }
        try ctx.loadRaw(lhs, out);
        try mir_ops.emitBinOpWith(ctx, plainOp(inst.op), out, rhs, bits);
    }

    if (dreg == null or dreg.? != out) try ctx.storeRaw(dst, out);
}

fn plainOp(op: mir.Op) mir.Op {
    return switch (op) {
        .add_ovf => .add,
        .sub_ovf => .sub,
        else => .mul,
    };
}

// NOTE: nothing lives in `rdx` here, so it may be overwritten.
fn emitUnsignedProduct(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    try ctx.loadRaw(inst.operands[0], .rax);
    const factor = (try ctx.gprLocation(inst.operands[1])) orelse blk: {
        try ctx.loadRaw(inst.operands[1], .rcx);
        break :blk .rcx;
    };

    if (inst.ty.bits == 32) {
        _ = try mir_isel.requireInst(.MUL32r);
        try encode.encode_MUL32r(ctx.enc, .rax, factor);
    } else {
        _ = try mir_isel.requireInst(.MUL64r);
        try encode.encode_MUL64r(ctx.enc, .rax, factor);
    }
    try ctx.storeRaw(dst, .rax);
}

fn condition(inst: mir.Inst) !encode.Condition {
    if (inst.extra != .overflow) return error.Unsupported;
    return switch (inst.extra.overflow) {
        .overflow => .o,
        .carry => .b,
    };
}

pub fn emitFlag(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    _ = try mir_isel.requireInst(.SETccReg);
    _ = try mir_isel.requireCast(.zext, 8, 32, &.{.MOVZX32r8});

    const out = (try ctx.gprLocation(dst)) orelse .rax;
    try encode.encode_SETccReg(ctx.enc, try condition(inst), out);
    try encode.encode_MOVZX32r8(ctx.enc, out, out);
    if (try ctx.gprLocation(dst) == null) try ctx.storeRaw(dst, .rax);
}

// NOTE: an address with both parts spilled is added up, which writes the flags.
fn leavesFlags(ctx: anytype, inst: mir.Inst) !bool {
    switch (inst.op) {
        .mov, .const_int, .const_null => return true,
        .global_addr => return inst.isCheapToRebuild(),
        .load, .store => {
            const index = inst.addr_index orelse return true;
            const base = inst.baseOperand() orelse return true;
            return try ctx.gprLocation(index) != null or try ctx.gprLocation(base) != null;
        },
        else => return false,
    }
}

fn findReader(ctx: anytype, insts: []const mir.Inst, roles: []const memory_operand.Role, index: usize) !?usize {
    const flag = insts[index].dst orelse return null;
    if (ctx.use_counts[flag] != 1) return null;

    for (insts[index + 1 ..], index + 1..) |inst, position| {
        if (roles[position] != .normal) return null;
        const reads = inst.operands.len != 0 and inst.operands[0] == flag;
        switch (inst.op) {
            .brif => return if (reads) position else null,
            .select => return if (reads and !inst.ty.isX87() and !inst.ty.isWide()) position else null,
            .check_bounds => return if (reads and ctx.constants[inst.operands[1]] == 1) position else null,
            else => if (!try leavesFlags(ctx, inst)) return null,
        }
    }
    return null;
}

pub fn fuse(
    ctx: anytype,
    insts: []const mir.Inst,
    roles: []const memory_operand.Role,
    index: usize,
) !float_compare.Fused {
    const position = try findReader(ctx, insts, roles, index) orelse return .unfused;
    const cond = try condition(insts[index]);

    for (insts[index + 1 .. position]) |between| {
        try ctx.recordLine(between.source_loc);
        switch (between.op) {
            .load, .store => try mir_ops.emitInst(ctx, between),
            else => try mir_ops.emitKeepingFlags(ctx, between),
        }
    }

    const reader = insts[position];
    try ctx.recordLine(reader.source_loc);
    switch (reader.op) {
        .brif => {
            if (reader.extra != .brif) return error.Unsupported;
            try branch_emit.emitFusedBranch(ctx, cond, reader.extra.brif);
            return .terminated;
        },
        .select => {
            try result_placement.place(ctx, insts, roles, position);
            try mir_ops.emitSelect(ctx, reader, cond);
        },
        else => {
            const fine = try ctx.newLabel();
            try ctx.emitJcc(branch_emit.invertCondition(cond), fine);
            try ctx.emitTrap(reader.trap_code);
            try ctx.bindLabel(fine);
        },
    }
    return .{ .resume_at = position + 1 };
}
