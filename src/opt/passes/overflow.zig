const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");

const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;

const Chain = struct {
    ops: []*Value,
    trap_code: u16,
    loc: ?ir.SourceLoc,
};

pub fn mergeOverflowChecks(temp: std.mem.Allocator, func: *Function) !bool {
    if (func.entry == null) return false;

    var changed = false;
    for (func.blocks.items) |block| {
        var chains: std.ArrayList(Chain) = .empty;
        defer chains.deinit(temp);

        try collectChains(temp, block, &chains);
        for (chains.items) |chain| {
            if (try rewriteChain(temp, func, block, chain)) {
                changed = true;
            }
        }
    }

    if (changed) edit.compactValues(func);
    return changed;
}

fn collectChains(temp: std.mem.Allocator, block: *Block, chains: *std.ArrayList(Chain)) !void {
    var active: std.ArrayList(*Value) = .empty;
    defer active.deinit(temp);
    var active_code: u16 = 0;
    var active_loc: ?ir.SourceLoc = null;

    var cur = block.first;
    while (cur) |value| : (cur = value.next) {
        if (value.isTerminator()) {
            try finishChain(temp, chains, &active, active_code, active_loc);
            return;
        }

        if (ovfOp(value.op) != null) {
            if (eligibleTrap(value)) {
                if (active.items.len > 0 and active_code == value.trap_code) {
                    try active.append(temp, value);
                } else {
                    try finishChain(temp, chains, &active, active_code, active_loc);
                    active_code = value.trap_code;
                    active_loc = value.source_loc;
                    try active.append(temp, value);
                }
            } else {
                try finishChain(temp, chains, &active, active_code, active_loc);
            }
            continue;
        }

        if (!canSeparate(value)) {
            try finishChain(temp, chains, &active, active_code, active_loc);
        }
    }

    try finishChain(temp, chains, &active, active_code, active_loc);
}

fn finishChain(
    temp: std.mem.Allocator,
    chains: *std.ArrayList(Chain),
    active: *std.ArrayList(*Value),
    trap_code: u16,
    loc: ?ir.SourceLoc,
) !void {
    if (active.items.len >= 2) {
        const ops = try temp.dupe(*Value, active.items);
        try chains.append(temp, .{
            .ops = ops,
            .trap_code = trap_code,
            .loc = loc,
        });
    }
    active.clearRetainingCapacity();
}

fn ovfOp(op: ir.Op) ?ir.Op {
    return switch (op) {
        .add_trap_s => .add_ovf_s,
        .add_trap_u => .add_ovf_u,
        .sub_trap_s => .sub_ovf_s,
        .sub_trap_u => .sub_ovf_u,
        .mul_trap_s => .mul_ovf_s,
        .mul_trap_u => .mul_ovf_u,
        else => null,
    };
}

fn eligibleTrap(value: *const Value) bool {
    if (value.secret or value.frame_state.len != 0) return false;
    if (value.operands.len != 2) return false;
    if (ir.flagsToBits(value.flags) != 0) return false;
    if (!value.ty.isInt()) return false;
    for (value.operands) |operand| {
        if (!operand.ty.eql(value.ty)) return false;
        if (!definitelyNonPoison(operand, 0)) return false;
    }
    return true;
}

fn canSeparate(value: *const Value) bool {
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
    if (!value.op.isPure()) return false;
    if (containsSecret(value, 0)) return false;
    return switch (value.op) {
        .udiv, .sdiv, .urem, .srem, .fptosi, .fptoui => false,
        else => true,
    };
}

fn containsSecret(value: *const Value, depth: u32) bool {
    if (depth > 32) return true;
    if (value.secret) return true;
    for (value.operands) |operand| {
        if (containsSecret(operand, depth + 1)) return true;
    }
    return false;
}

fn definitelyNonPoison(value: *const Value, depth: u32) bool {
    if (depth > 32) return false;
    if (value.secret or value.frame_state.len != 0) return false;
    if (value.trap_code != 0 and ovfOp(value.op) == null) return false;
    if (ir.flagsToBits(value.flags) != 0) return false;

    return switch (value.op) {
        .const_int,
        .const_float,
        .const_null,
        .param,
        .alloca,
        .global_addr,
        .load,
        .freeze,
        => true,
        .add,
        .sub,
        .mul,
        .and_,
        .or_,
        .xor,
        .fadd,
        .fsub,
        .fmul,
        .fdiv,
        .fneg,
        .fabs,
        .icmp,
        .fcmp,
        .select,
        .sext,
        .zext,
        .trunc,
        .bitcast,
        .sitofp,
        .uitofp,
        .fpext,
        .fptrunc,
        .ptradd,
        .popcount,
        .byteswap,
        .ref_derive,
        .extract,
        .splat,
        .insert,
        .shuffle,
        => blk: {
            for (value.operands) |operand| {
                if (!definitelyNonPoison(operand, depth + 1)) break :blk false;
            }
            break :blk true;
        },
        .shl,
        .lshr,
        .ashr,
        => shiftNonPoison(value, depth),
        .udiv_safe,
        .sdiv_safe,
        .urem_safe,
        .srem_safe,
        .add_ovf_s,
        .add_ovf_u,
        .sub_ovf_s,
        .sub_ovf_u,
        .mul_ovf_s,
        .mul_ovf_u,
        .add_trap_s,
        .add_trap_u,
        .sub_trap_s,
        .sub_trap_u,
        .mul_trap_s,
        .mul_trap_u,
        => blk: {
            for (value.operands) |operand| {
                if (!definitelyNonPoison(operand, depth + 1)) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

fn shiftNonPoison(value: *const Value, depth: u32) bool {
    if (value.operands.len != 2) return false;
    if (!definitelyNonPoison(value.operands[0], depth + 1)) return false;
    if (!definitelyNonPoison(value.operands[1], depth + 1)) return false;
    const amount = value.operands[1];
    if (amount.op != .const_int) return false;
    if (!amount.ty.isInt() or amount.ty.bits == 0) return false;
    const bytes = switch (amount.extra) {
        .int_const => |data| data,
        else => return false,
    };
    const raw = ir.intConstToU64(bytes) orelse return false;
    return raw < value.ty.bits;
}

fn rewriteChain(
    temp: std.mem.Allocator,
    func: *Function,
    block: *Block,
    chain: Chain,
) !bool {
    const last = chain.ops[chain.ops.len - 1];
    const anchor = last.next orelse return false;
    const ctx_alloc = func.module.ctx.alloc;
    const i1_ty = func.module.ctx.typeInt(1) catch return error.OutOfMemory;
    const void_ty = func.module.ctx.typeVoid() catch return error.OutOfMemory;

    const flags = try temp.alloc(*Value, chain.ops.len);
    defer temp.free(flags);

    for (chain.ops, 0..) |value, index| {
        const ovf_op = ovfOp(value.op) orelse return error.InvalidOperand;
        const tuple_ty = func.module.ctx.typeTuple(&.{ value.ty, i1_ty }) catch return error.OutOfMemory;
        const ovf = try func.newValue(ovf_op, tuple_ty, value.operands, .{}, .none);
        ovf.source_loc = value.source_loc;
        edit.insertBefore(block, value, ovf);

        const result = try func.newValue(.extract, value.ty, &.{ovf}, .{}, .{ .extract_index = 0 });
        result.source_loc = value.source_loc;
        result.name = value.name;
        edit.insertBefore(block, value, result);

        const flag = try func.newValue(.extract, i1_ty, &.{ovf}, .{}, .{ .extract_index = 1 });
        flag.source_loc = value.source_loc;
        edit.insertBefore(block, value, flag);

        func.replaceAllUses(value, result);
        flags[index] = flag;
        edit.removeInstruction(block, value);
    }

    var combined = flags[0];
    for (flags[1..]) |flag| {
        const combined_value = try func.newValue(.or_, i1_ty, &.{ combined, flag }, .{}, .none);
        combined_value.source_loc = chain.loc;
        edit.insertBefore(block, anchor, combined_value);
        combined = combined_value;
    }

    const one_bytes = ir.intConstFromI128(ctx_alloc, i1_ty, 1) catch return error.OutOfMemory;
    const one = try func.newValue(.const_int, i1_ty, &.{}, .{}, .{ .int_const = one_bytes });
    one.source_loc = chain.loc;
    edit.insertBefore(block, anchor, one);

    const check = try func.newValue(.check_bounds, void_ty, &.{ combined, one }, .{}, .none);
    check.source_loc = chain.loc;
    check.trap_code = chain.trap_code;
    edit.insertBefore(block, anchor, check);
    return true;
}
