const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const compare_branch = @import("../../../mir/compare_branch.zig");
const encode = @import("x86_64_gen");
const mir_isel = @import("isel.zig");
const mir_x87 = @import("x87.zig");
const mir_ops = @import("ops.zig");
const branch_emit = @import("branch.zig");
const constant_pool = @import("constant_pool.zig");
const result_placement = @import("result_placement.zig");
const memory_operand = @import("memory_operand.zig");

pub const Condition = struct {
    code: encode.Condition,
    // NOTE: unordered operands set ZF and PF, so equality has to look at the parity too.
    parity: enum { ignored, and_ordered, or_unordered } = .ignored,
};

const Order = struct {
    first: u1,
    condition: Condition,

    fn second(self: Order) u1 {
        return self.first ^ 1;
    }
};

// NOTE: "below" also holds for unordered operands, so the lesser predicates compare the other way round.
fn orderOf(pred: mir.CmpPred) !Order {
    return switch (pred) {
        .eq, .oeq => .{ .first = 0, .condition = .{ .code = .e, .parity = .and_ordered } },
        .ne => .{ .first = 0, .condition = .{ .code = .ne, .parity = .or_unordered } },
        .one => .{ .first = 0, .condition = .{ .code = .ne } },
        .ogt => .{ .first = 0, .condition = .{ .code = .a } },
        .oge => .{ .first = 0, .condition = .{ .code = .ae } },
        .olt => .{ .first = 1, .condition = .{ .code = .a } },
        .ole => .{ .first = 1, .condition = .{ .code = .ae } },
        .ord => .{ .first = 0, .condition = .{ .code = .np } },
        .uno => .{ .first = 0, .condition = .{ .code = .p } },
        else => error.Unsupported,
    };
}

fn predicateOf(inst: mir.Inst) !mir.CmpPred {
    return switch (inst.extra) {
        .cmp => |pred| pred,
        else => error.Unsupported,
    };
}

// NOTE: the operand a compare can read from memory.
pub fn memoryOperand(inst: mir.Inst) !u1 {
    return (try orderOf(try predicateOf(inst))).second();
}

fn emitFlags(ctx: anytype, inst: mir.Inst) !Condition {
    const pred = try predicateOf(inst);
    const order = try orderOf(pred);
    const first = inst.operands[order.first];
    const second = inst.operands[order.second()];
    const ty = ctx.func.vregs[first].ty;
    if (ty.isX87()) {
        try mir_x87.emitCompare(ctx, first, second);
        return order.condition;
    }

    const is_f32 = ty.bits == 32;
    const expected: []const encode.InstId = if (is_f32) &.{.UCOMISSrr} else &.{.UCOMISDrr};
    _ = try mir_isel.requireFcmp(ty.bits, pred, expected);
    const lhs = (try ctx.xmmLocation(first)) orelse blk: {
        try ctx.loadFloat(first, 0);
        break :blk 0;
    };

    if (ctx.unread.isSet(second)) {
        if (is_f32) {
            try encode.encode_UCOMISSrm(ctx.enc, lhs, constant_pool.address);
            try constant_pool.reference(ctx, .{ ctx.constants[second].?, 0 }, 4);
        } else {
            try encode.encode_UCOMISDrm(ctx.enc, lhs, constant_pool.address);
            try constant_pool.reference(ctx, .{ ctx.constants[second].?, 0 }, 8);
        }
        return order.condition;
    }

    const rhs = (try ctx.xmmLocation(second)) orelse blk: {
        try ctx.loadFloat(second, 1);
        break :blk 1;
    };
    if (is_f32) {
        try encode.encode_UCOMISSrr(ctx.enc, lhs, rhs);
    } else {
        try encode.encode_UCOMISDrr(ctx.enc, lhs, rhs);
    }
    return order.condition;
}

pub fn emitFcmp(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    _ = try mir_isel.requireInst(.SETccReg);
    _ = try mir_isel.requireCast(.zext, 8, 32, &.{.MOVZX32r8});
    const condition = try emitFlags(ctx, inst);

    const held = try ctx.gprLocation(dst);
    const out = held orelse .rax;
    try encode.encode_SETccReg(ctx.enc, condition.code, out);
    try encode.encode_MOVZX32r8(ctx.enc, out, out);

    switch (condition.parity) {
        .ignored => {},
        .and_ordered => {
            try encode.encode_SETccReg(ctx.enc, .np, .rcx);
            try encode.encode_MOVZX32r8(ctx.enc, .rcx, .rcx);
            try encode.encode_AND64rr(ctx.enc, out, .rcx);
        },
        .or_unordered => {
            try encode.encode_SETccReg(ctx.enc, .p, .rcx);
            try encode.encode_MOVZX32r8(ctx.enc, .rcx, .rcx);
            try encode.encode_OR64rr(ctx.enc, out, .rcx);
        },
    }

    if (held == null) try ctx.storeRaw(dst, .rax);
}

// NOTE: branches around the move that does not apply; moving a float leaves the flags alone.
pub fn emitSelect(ctx: anytype, inst: mir.Inst, flags: ?Condition) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    var condition = flags orelse blk: {
        const cond = inst.operands[0];
        _ = try mir_isel.requireInst(.TEST64rr);
        const reg = (try ctx.gprLocation(cond)) orelse loaded: {
            try ctx.loadRaw(cond, .rax);
            break :loaded .rax;
        };
        try encode.encode_TEST64rr(ctx.enc, reg, reg);
        break :blk Condition{ .code = .ne };
    };

    var if_true = inst.operands[1];
    var if_false = inst.operands[2];
    if (condition.parity == .or_unordered) {
        std.mem.swap(mir.VReg, &if_true, &if_false);
        condition = .{ .code = branch_emit.invertCondition(condition.code), .parity = .and_ordered };
    }

    const out = (try ctx.xmmLocation(dst)) orelse 0;
    const holds_true = try ctx.xmmLocation(if_true) == out;
    const done = try ctx.newLabel();

    if (condition.parity == .and_ordered) {
        if (holds_true) {
            const otherwise = try ctx.newLabel();
            try ctx.emitJcc(.p, otherwise);
            try ctx.emitJcc(condition.code, done);
            try ctx.bindLabel(otherwise);
            try ctx.loadFloat(if_false, out);
        } else {
            try ctx.loadFloat(if_false, out);
            try ctx.emitJcc(.p, done);
            try ctx.emitJcc(branch_emit.invertCondition(condition.code), done);
            try ctx.loadFloat(if_true, out);
        }
    } else if (holds_true) {
        try ctx.emitJcc(condition.code, done);
        try ctx.loadFloat(if_false, out);
    } else {
        try ctx.loadFloat(if_false, out);
        try ctx.emitJcc(branch_emit.invertCondition(condition.code), done);
        try ctx.loadFloat(if_true, out);
    }

    try ctx.bindLabel(done);
    try ctx.storeXmm(dst, out);
}

const Extremum = struct {
    op: enum { min, max },
    lhs: mir.VReg,
    rhs: mir.VReg,
};

// NOTE: `min a, b` is `a < b ? a : b` and `max a, b` is `a > b ? a : b`, for NaNs and signed zeros
// too. The non-strict predicates differ on zeros of opposite sign, so they are left out.
fn extremumOf(ctx: anytype, insts: []const mir.Inst, index: usize, position: usize) !?Extremum {
    const compare = insts[index];
    const select = insts[position];
    const pred = try predicateOf(compare);
    if (pred != .olt and pred != .ogt) return null;
    if (ctx.func.vregs[compare.operands[0]].ty.isX87()) return null;

    const x = compare.operands[0];
    const y = compare.operands[1];
    const if_true = select.operands[1];
    const if_false = select.operands[2];
    const straight = if_true == x and if_false == y;
    if (!straight and !(if_true == y and if_false == x)) return null;

    for (insts[index + 1 .. position]) |between| {
        if (between.dst == x or between.dst == y) return null;
    }

    const less = (pred == .olt) == straight;
    return .{
        .op = if (less) .min else .max,
        .lhs = if_true,
        .rhs = if_false,
    };
}

fn emitExtremum(ctx: anytype, inst: mir.Inst, extremum: Extremum) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    var out = (try ctx.xmmLocation(dst)) orelse 0;
    // NOTE: the operation does not commute, so a result that holds the second operand is made aside.
    if (extremum.lhs != extremum.rhs and try ctx.xmmLocation(extremum.rhs) == out) out = 0;
    try ctx.loadFloat(extremum.lhs, out);
    const rhs = (try ctx.xmmLocation(extremum.rhs)) orelse blk: {
        try ctx.loadFloat(extremum.rhs, 1);
        break :blk 1;
    };

    const is_f32 = inst.ty.bits == 32;
    switch (extremum.op) {
        .min => if (is_f32) {
            try encode.encode_MINSSrr(ctx.enc, out, rhs);
        } else {
            try encode.encode_MINSDrr(ctx.enc, out, rhs);
        },
        .max => if (is_f32) {
            try encode.encode_MAXSSrr(ctx.enc, out, rhs);
        } else {
            try encode.encode_MAXSDrr(ctx.enc, out, rhs);
        },
    }
    try ctx.storeXmm(dst, out);
}

pub const Fused = union(enum) {
    unfused,
    terminated,
    resume_at: usize,
};

// NOTE: emits the compare at `index` together with the branch or select that alone reads it.
pub fn fuse(ctx: anytype, insts: []const mir.Inst, roles: []const memory_operand.Role, index: usize) !Fused {
    const compare = insts[index];
    const dst = compare.dst orelse return .unfused;
    if (dst >= ctx.use_counts.len or ctx.use_counts[dst] != 1) return .unfused;
    const parity = (try orderOf(try predicateOf(compare))).condition.parity;

    if (compare_branch.find(insts, index)) |position| {
        if (parity != .ignored) return .unfused;
        const info = switch (insts[position].extra) {
            .brif => |brif| brif,
            else => return error.Unsupported,
        };
        const condition = try emitFlags(ctx, compare);
        for (insts[index + 1 .. position]) |between| {
            try mir_ops.emitKeepingFlags(ctx, between);
        }
        try branch_emit.emitFusedBranch(ctx, condition.code, info);
        return .terminated;
    }

    const position = compare_branch.findSelect(insts, index) orelse return .unfused;
    const select = insts[position];
    if (select.ty.isWide()) return .unfused;
    if (!select.ty.isFloat() and parity != .ignored) return .unfused;

    const extremum = if (select.ty.isFloat()) try extremumOf(ctx, insts, index, position) else null;
    const condition: ?Condition = if (extremum == null) try emitFlags(ctx, compare) else null;
    for (insts[index + 1 .. position]) |between| {
        try mir_ops.emitKeepingFlags(ctx, between);
    }
    try result_placement.place(ctx, insts, roles, position);

    if (extremum) |found| {
        try emitExtremum(ctx, select, found);
    } else if (select.ty.isFloat()) {
        try emitSelect(ctx, select, condition);
    } else {
        try mir_ops.emitSelect(ctx, select, condition.?.code);
    }
    return .{ .resume_at = position + 1 };
}
