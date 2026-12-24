const std = @import("std");
const ir = @import("../../ir/mod.zig");
const loops_mod = @import("../../analysis/loops.zig");
const unroll = @import("../../opt/loop/unroll.zig");
const loop_memory = @import("memory.zig");

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;
const Type = ir.Type;
const Function = ir.Function;
const Loop = loops_mod.Loop;
const CmpPred = ir.CmpPred;

pub const UnwrappedCondition = struct {
    condition: *Value,
    invert: bool,
};

pub fn unwrapCondition(start: *Value, header: *Block) ?UnwrappedCondition {
    var current = start;
    var invert = false;
    var depth: usize = 0;
    while (depth < 4) : (depth += 1) {
        if (current.op != .icmp or current.block != header) return null;
        if (!cleanValue(current) or !flagsEmpty(current)) return null;
        if (current.operands.len != 2) return null;
        const pred = switch (current.extra) {
            .cmp => |cmp| cmp,
            else => return null,
        };
        if (pred != .eq and pred != .ne) return .{ .condition = current, .invert = invert };

        const lhs = current.operands[0];
        const rhs = current.operands[1];
        var side: ?*Value = null;
        if (isZeroConstOf(rhs, lhs.ty)) {
            side = lhs;
        } else if (isZeroConstOf(lhs, rhs.ty)) {
            side = rhs;
        }
        const maybe_side = side orelse return .{ .condition = current, .invert = invert };
        if (maybe_side.block != header) return .{ .condition = current, .invert = invert };
        if (!cleanValue(maybe_side) or !flagsEmpty(maybe_side)) return null;
        const is_conversion = switch (maybe_side.op) {
            .zext, .trunc, .bitcast => true,
            else => false,
        };
        if (!is_conversion or maybe_side.operands.len != 1) {
            return .{ .condition = current, .invert = invert };
        }
        const inner = maybe_side.operands[0];
        if (inner.op != .icmp or !inner.ty.isInt() or inner.ty.bits != 1) {
            return .{ .condition = current, .invert = invert };
        }
        if (pred == .eq) invert = !invert;
        current = inner;
    }
    return null;
}

pub fn isZeroConstOf(value: *const Value, ty: *const Type) bool {
    if (!unroll.isConstOp(value)) return false;
    if (!value.ty.eql(ty)) return false;
    const constant = loop_memory.constIntValue(value) orelse return false;
    return constant == 0;
}

pub fn negatePred(pred: CmpPred) CmpPred {
    return switch (pred) {
        .slt => .sge,
        .sle => .sgt,
        .sgt => .sle,
        .sge => .slt,
        .ult => .uge,
        .ule => .ugt,
        .ugt => .ule,
        .uge => .ult,
        else => pred,
    };
}

pub fn flipPred(pred: CmpPred) CmpPred {
    return switch (pred) {
        .slt => .sgt,
        .sle => .sge,
        .sgt => .slt,
        .sge => .sle,
        .ult => .ugt,
        .ule => .uge,
        .ugt => .ult,
        .uge => .ule,
        else => pred,
    };
}

pub fn isHeaderParam(value: *const Value, header: *Block) bool {
    if (value.op != .param or value.block != header) return false;
    return cleanValue(value);
}

pub fn cleanValue(value: *const Value) bool {
    return !value.secret and value.frame_state.len == 0 and value.trap_code == 0;
}

pub fn flagsEmpty(value: *const Value) bool {
    return ir.flagsToBits(value.flags) == 0;
}

pub fn onlyReassoc(flags: ir.Flags) bool {
    if (!flags.reassoc) return false;
    if (flags.nsw or flags.nuw or flags.exact or flags.inbounds) return false;
    if (flags.nnan or flags.ninf or flags.nsz) return false;
    if (flags.contract or flags.arcp or flags.volatile_) return false;
    return true;
}

pub fn reductionOpLegal(op: ir.Op, ty: *const Type, flags: ir.Flags) bool {
    if (ty.isInt()) {
        if (ir.flagsToBits(flags) != 0) return false;
        return switch (op) {
            .add, .mul, .and_, .or_, .xor => true,
            else => false,
        };
    }
    if (ty.kind == .float) {
        if (!onlyReassoc(flags)) return false;
        return op == .fadd or op == .fmul;
    }
    return false;
}

pub fn reductionOpLegalForElem(op: ir.Op, elem_ty: *const Type) bool {
    if (elem_ty.isInt()) {
        return switch (op) {
            .add, .mul, .and_, .or_, .xor => true,
            else => false,
        };
    }
    if (elem_ty.kind == .float) return op == .fadd or op == .fmul;
    return false;
}

pub fn dataOpAllowed(op: ir.Op, ty: *const Type) bool {
    if (ty.isInt()) {
        return switch (op) {
            .add, .sub, .mul, .and_, .or_, .xor, .shl, .lshr, .ashr => true,
            else => false,
        };
    }
    if (ty.kind == .float) {
        return switch (op) {
            .fadd, .fsub, .fmul, .fdiv, .fneg, .fabs => true,
            else => false,
        };
    }
    return false;
}

pub fn dataArity(op: ir.Op) usize {
    return switch (op) {
        .fneg, .fabs => 1,
        else => 2,
    };
}

pub fn countUsesInLoop(func: *Function, loop: *const Loop, header: *Block, target: *Value) std.mem.Allocator.Error!usize {
    var count: usize = 0;
    for (loop.blocks) |block_id| {
        const block = findBlockById(func, block_id) orelse continue;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            for (value.operands) |operand| {
                if (operand == target) count += 1;
            }
            for (value.frame_state) |operand| {
                if (operand == target) count += 1;
            }
            if (block == header) continue;
            switch (value.extra) {
                .br => |edge| count += edgeUseCount(edge, target),
                .brif => |info| {
                    count += edgeUseCount(info.then_edge, target);
                    count += edgeUseCount(info.else_edge, target);
                },
                else => {},
            }
        }
    }
    return count;
}

pub fn edgeUseCount(edge: Edge, target: *Value) usize {
    var count: usize = 0;
    for (edge.args) |maybe| {
        const arg = maybe orelse continue;
        if (arg == target) count += 1;
    }
    return count;
}

pub fn findBlockById(func: *Function, block_id: u32) ?*Block {
    for (func.blocks.items) |block| {
        if (block.id == block_id) return block;
    }
    return null;
}

pub fn containsBlockId(ids: []const u32, block_id: u32) bool {
    for (ids) |id| {
        if (id == block_id) return true;
    }
    return false;
}

pub fn hasOutsideUseOfBodyValue(func: *Function, loop: *const Loop, header: *Block) bool {
    for (func.blocks.items) |block| {
        if (loops_mod.contains(loop, block.id)) continue;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            for (value.operands) |operand| {
                if (isNonHeaderLoopValue(operand, loop, header)) return true;
            }
            for (value.frame_state) |operand| {
                if (isNonHeaderLoopValue(operand, loop, header)) return true;
            }
            switch (value.extra) {
                .br => |edge| if (edgeUsesNonHeader(edge, loop, header)) return true,
                .brif => |info| {
                    if (edgeUsesNonHeader(info.then_edge, loop, header)) return true;
                    if (edgeUsesNonHeader(info.else_edge, loop, header)) return true;
                },
                else => {},
            }
        }
    }
    return false;
}

pub fn edgeUsesNonHeader(edge: Edge, loop: *const Loop, header: *Block) bool {
    for (edge.args) |maybe| {
        const arg = maybe orelse continue;
        if (isNonHeaderLoopValue(arg, loop, header)) return true;
    }
    return false;
}

pub fn isNonHeaderLoopValue(value: *const Value, loop: *const Loop, header: *Block) bool {
    const block = value.block orelse return false;
    if (!loops_mod.contains(loop, block.id)) return false;
    return block != header;
}

pub fn collectLive(
    temp: std.mem.Allocator,
    loop: *const Loop,
    body: *Block,
    latch: ?*Block,
) std.mem.Allocator.Error!std.AutoHashMap(*Value, void) {
    var live = std.AutoHashMap(*Value, void).init(temp);
    errdefer live.deinit();

    const blocks = [2]?*Block{ body, latch };
    for (blocks) |maybe_block| {
        const block = maybe_block orelse continue;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.isTerminator()) {
                for (value.operands) |operand| {
                    try markLiveValue(loop, operand, &live);
                }
                switch (value.extra) {
                    .br => |edge| try markLiveEdge(loop, edge, &live),
                    .brif => |info| {
                        try markLiveEdge(loop, info.then_edge, &live);
                        try markLiveEdge(loop, info.else_edge, &live);
                    },
                    else => {},
                }
                continue;
            }
            if (!value.op.isPure()) {
                try markLiveValue(loop, value, &live);
            }
        }
    }
    return live;
}

pub fn markLiveEdge(
    loop: *const Loop,
    edge: Edge,
    live: *std.AutoHashMap(*Value, void),
) std.mem.Allocator.Error!void {
    for (edge.args) |maybe| {
        const arg = maybe orelse continue;
        try markLiveValue(loop, arg, live);
    }
}

pub fn markLiveValue(
    loop: *const Loop,
    value: *Value,
    live: *std.AutoHashMap(*Value, void),
) std.mem.Allocator.Error!void {
    const block = value.block orelse return;
    if (!loops_mod.contains(loop, block.id)) return;
    if (value.op == .param) return;
    if (live.contains(value)) return;
    try live.put(value, {});
    if (value.op == .const_int or value.op == .const_float) return;
    for (value.operands) |operand| {
        try markLiveValue(loop, operand, live);
    }
    for (value.frame_state) |operand| {
        try markLiveValue(loop, operand, live);
    }
    switch (value.extra) {
        .br => |edge| try markLiveEdge(loop, edge, live),
        .brif => |info| {
            try markLiveEdge(loop, info.then_edge, live);
            try markLiveEdge(loop, info.else_edge, live);
        },
        else => {},
    }
}

pub fn markAddressChain(
    temp: std.mem.Allocator,
    value: *Value,
    body: *Block,
    iv: *Value,
    set: *std.AutoHashMap(*Value, void),
) std.mem.Allocator.Error!void {
    if (value == iv) return;
    if (value.op == .const_int or value.op == .const_float) return;
    if (value.block != body) return;
    const linear = switch (value.op) {
        .add, .sub, .mul, .shl, .sext, .zext, .trunc, .ptradd, .bitcast => true,
        else => false,
    };
    if (!linear) return;
    if (set.contains(value)) return;
    try set.put(value, {});
    for (value.operands) |operand| {
        try markAddressChain(temp, operand, body, iv, set);
    }
}

pub fn addressValueOnlyUsedForAddresses(
    func: *Function,
    body: *Block,
    addr_set: *const std.AutoHashMap(*Value, void),
    target: *Value,
) bool {
    for (func.values.items) |user| {
        for (user.operands, 0..) |operand, index| {
            if (operand != target) continue;
            if (!isAddressUse(user, index, body, addr_set)) return false;
        }
        for (user.frame_state) |operand| {
            if (operand == target) return false;
        }
        switch (user.extra) {
            .br => |edge| if (edgeUsesValue(edge, target)) return false,
            .brif => |info| {
                if (edgeUsesValue(info.then_edge, target)) return false;
                if (edgeUsesValue(info.else_edge, target)) return false;
            },
            else => {},
        }
    }
    return true;
}

pub fn isAddressUse(
    user: *const Value,
    operand_index: usize,
    body: *Block,
    addr_set: *const std.AutoHashMap(*Value, void),
) bool {
    if (user.block == null) return false;
    if (user.block != body) return false;
    if (addr_set.contains(@constCast(user))) return true;
    if ((user.op == .load or user.op == .store) and operand_index == 0) return true;
    return false;
}

pub fn edgeUsesValue(edge: Edge, target: *Value) bool {
    for (edge.args) |maybe| {
        const arg = maybe orelse continue;
        if (arg == target) return true;
    }
    return false;
}
