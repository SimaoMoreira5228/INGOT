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

const Overflow = struct {
    flag: *Value,
    loc: ?ir.SourceLoc,
};

pub fn mergeOverflowChecks(temp: std.mem.Allocator, func: *Function) !bool {
    if (func.entry == null) return false;

    var memo_arena = std.heap.ArenaAllocator.init(temp);
    defer memo_arena.deinit();

    var changed = false;
    var uses = ir.UseIndex.init(temp);
    defer uses.deinit();
    // NOTE: rewriting a chain appends blocks, which moves the list.
    for (0..func.blocks.items.len) |index| {
        const block = func.blocks.items[index];
        var chains: std.ArrayList(Chain) = .empty;
        defer chains.deinit(temp);

        _ = memo_arena.reset(.retain_capacity);
        try collectChains(temp, memo_arena.allocator(), block, &chains);
        for (chains.items) |chain| {
            const owner = chain.ops[0].block orelse continue;
            if (try rewriteChain(temp, func, &uses, owner, chain)) {
                changed = true;
            }
        }
    }

    if (changed) {
        try edit.rebuildPreds(func);
        edit.compactValues(func);
    }
    return changed;
}

fn collectChains(
    temp: std.mem.Allocator,
    memo_alloc: std.mem.Allocator,
    block: *Block,
    chains: *std.ArrayList(Chain),
) !void {
    var secrets: Secrets = .{ .alloc = memo_alloc };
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

        if (active.items.len > 0 and !try canSeparate(&secrets, value)) {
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

fn canSeparate(secrets: *Secrets, value: *const Value) !bool {
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
    if (!value.op.isPure()) return false;
    if (try secrets.reaches(value)) return false;
    return switch (value.op) {
        .udiv, .sdiv, .urem, .srem, .fptosi, .fptoui => false,
        else => true,
    };
}

const max_depth: u32 = 32;

const Secrets = struct {
    alloc: std.mem.Allocator,
    heights: std.AutoHashMapUnmanaged(*const Value, u32) = .empty,

    const tainted = max_depth + 1;

    fn reaches(self: *Secrets, value: *const Value) !bool {
        return try self.height(value, 0) == tainted;
    }

    fn height(self: *Secrets, value: *const Value, depth: u32) !u32 {
        if (value.secret) return tainted;
        if (value.operands.len == 0) return 0;
        if (self.heights.get(value)) |known| return known;
        if (depth == max_depth) return tainted;

        var found: u32 = 0;
        for (value.operands) |operand| {
            const below = try self.height(operand, depth + 1);
            found = @max(found, @min(below + 1, tainted));
            if (found == tainted) break;
        }
        if (found < tainted or depth == 0) try self.heights.put(self.alloc, value, found);
        return found;
    }
};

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
        .ctz,
        .clz,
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
    uses: *ir.UseIndex,
    block: *Block,
    chain: Chain,
) !bool {
    const last = chain.ops[chain.ops.len - 1];
    const anchor = last.next orelse return false;
    const i1_ty = func.module.ctx.typeInt(1) catch return error.OutOfMemory;
    const void_ty = func.module.ctx.typeVoid() catch return error.OutOfMemory;

    const overflows = try temp.alloc(Overflow, chain.ops.len);
    defer temp.free(overflows);
    var single_location = true;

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

        try uses.add(ovf);
        try uses.add(result);
        try uses.add(flag);
        try uses.replace(func, value, result);
        overflows[index] = .{ .flag = flag, .loc = value.source_loc };
        single_location = single_location and std.meta.eql(value.source_loc, chain.loc);
        edit.removeInstruction(block, value);
    }

    var combined = overflows[0].flag;
    for (overflows[1..]) |overflow| {
        const combined_value = try func.newValue(.or_, i1_ty, &.{ combined, overflow.flag }, .{}, .none);
        combined_value.source_loc = chain.loc;
        edit.insertBefore(block, anchor, combined_value);
        try uses.add(combined_value);
        combined = combined_value;
    }

    if (single_location) {
        const check = try newCheck(func, combined, chain.trap_code, chain.loc);
        edit.insertBefore(block, anchor, check.one);
        edit.insertBefore(block, anchor, check.check);
        try uses.add(check.check);
        return true;
    }

    const rest = try splitBlockBefore(func, block, anchor);
    const cold = try splitOffReports(func, uses, overflows, chain.trap_code);
    const branch = try func.newValue(.brif, void_ty, &.{combined}, .{}, .{ .brif = .{
        .then_edge = .{ .block = cold },
        .else_edge = .{ .block = rest },
    } });
    branch.source_loc = chain.loc;
    try func.appendInst(block, branch);
    try uses.add(branch);
    return true;
}

const Check = struct {
    one: *Value,
    check: *Value,
};

fn newCheck(func: *Function, flag: *Value, trap_code: u16, loc: ?ir.SourceLoc) !Check {
    const ctx = func.module.ctx;
    const i1_ty = ctx.typeInt(1) catch return error.OutOfMemory;
    const void_ty = ctx.typeVoid() catch return error.OutOfMemory;

    const one_bytes = ir.intConstFromI128(ctx.alloc, i1_ty, 1) catch return error.OutOfMemory;
    const one = try func.newValue(.const_int, i1_ty, &.{}, .{}, .{ .int_const = one_bytes });
    one.source_loc = loc;

    const check = try func.newValue(.check_bounds, void_ty, &.{ flag, one }, .{}, .none);
    check.source_loc = loc;
    check.trap_code = trap_code;
    return .{ .one = one, .check = check };
}

fn splitOffReports(func: *Function, uses: *ir.UseIndex, overflows: []const Overflow, trap_code: u16) !*Block {
    const void_ty = func.module.ctx.typeVoid() catch return error.OutOfMemory;
    const cold = try func.createBlock(null);
    for (overflows) |overflow| {
        const check = try newCheck(func, overflow.flag, trap_code, overflow.loc);
        try func.appendInst(cold, check.one);
        try func.appendInst(cold, check.check);
        try uses.add(check.check);
    }

    const end = try func.newValue(.unreachable_, void_ty, &.{}, .{}, .none);
    try func.appendInst(cold, end);
    cold.sealed = true;
    return cold;
}

fn splitBlockBefore(func: *Function, block: *Block, first_moved: *Value) !*Block {
    const rest = try func.createBlock(null);
    var current: ?*Value = first_moved;
    while (current) |value| {
        current = value.next;
        edit.unlinkInstruction(block, value);
        try func.appendInst(rest, value);
    }
    rest.sealed = true;
    return rest;
}
