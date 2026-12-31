const std = @import("std");
const mir = @import("../mod.zig");
const mir_cfg = @import("../cfg.zig");
const opt_cleanup = @import("cleanup.zig");
const opt_rotate = @import("rotate.zig");
const opt_rematerialize = @import("rematerialize.zig");

pub const Config = struct {
    immediate_bits: u16,
    // NOTE: a 32-bit compare encodes any 32-bit pattern, so its constant need not fit sign extended.
    compares_words: bool = false,
};

const DefRef = struct {
    block: u32,
    index: u32,
};

const Addr = struct {
    base: mir.VReg,
    base_alloca: bool = false,
    disp: u64 = 0,
    index: ?mir.VReg = null,
    scale: u8 = 1,
};

const ScaledIndex = struct {
    index: mir.VReg,
    scale: u8,
};

const Constants = struct {
    is_const: []bool,
    values: []u64,
};

fn maskToBits(value: u64, bits: u16) u64 {
    if (bits >= 64) return value;
    if (bits == 0) return 0;
    const mask: u64 = (@as(u64, 1) << @intCast(bits)) - 1;
    return value & mask;
}

fn signExtendTo64(value: u64, bits: u16) u64 {
    if (bits >= 64) return value;
    if (bits == 0) return 0;
    const masked = maskToBits(value, bits);
    const sign_bit: u64 = @as(u64, 1) << @intCast(bits - 1);
    if ((masked & sign_bit) == 0) return masked;
    return masked | ~((sign_bit - 1) | sign_bit);
}

fn fitsImmediate(value: u64, bits: u16, config: *const Config) bool {
    if (bits <= config.immediate_bits) return true;
    if (config.immediate_bits >= 64) return true;
    const signed: i64 = @bitCast(value);
    const limit: i64 = @as(i64, 1) << @intCast(config.immediate_bits - 1);
    return signed >= -limit and signed <= limit - 1;
}

fn fitsDisp(value: u64) ?i32 {
    const signed: i64 = @bitCast(value);
    if (signed < std.math.minInt(i32) or signed > std.math.maxInt(i32)) return null;
    return @intCast(signed);
}

fn defOf(func: *const mir.Function, defs: []const ?DefRef, vreg: mir.VReg) ?*const mir.Inst {
    if (vreg >= defs.len) return null;
    const ref = defs[vreg] orelse return null;
    return &func.blocks[ref.block].insts[ref.index];
}

fn computeConstants(arena: std.mem.Allocator, func: *const mir.Function) !Constants {
    const count = func.vregs.len;
    const is_const = try arena.alloc(bool, count);
    @memset(is_const, false);
    const values = try arena.alloc(u64, count);
    @memset(values, 0);

    var changed = true;
    var round: usize = 0;
    while (changed and round <= count) : (round += 1) {
        changed = false;
        for (func.blocks) |block| {
            for (block.insts) |inst| {
                const dst = inst.dst orelse continue;
                if (dst >= count) continue;

                var next: ?u64 = null;
                switch (inst.op) {
                    .const_int => next = maskToBits(inst.imm, inst.ty.bits),
                    .const_null => next = 0,
                    .sext, .zext, .trunc => {
                        if (inst.operands.len != 1) continue;
                        const src = inst.operands[0];
                        if (src >= count or !is_const[src]) continue;
                        const src_bits = func.vregs[src].ty.bits;
                        const dst_bits = inst.ty.bits;
                        const raw = values[src];
                        next = switch (inst.op) {
                            .sext => maskToBits(signExtendTo64(raw, src_bits), dst_bits),
                            .zext => maskToBits(raw, src_bits) & maskToBits(std.math.maxInt(u64), dst_bits),
                            .trunc => maskToBits(raw, dst_bits),
                            else => unreachable,
                        };
                    },
                    .bitcast => {
                        if (inst.operands.len != 1) continue;
                        const src = inst.operands[0];
                        if (src >= count or !is_const[src]) continue;
                        if (inst.ty.isFloat() or func.vregs[src].ty.isFloat()) continue;
                        if (inst.ty.bits != func.vregs[src].ty.bits) continue;
                        next = maskToBits(values[src], inst.ty.bits);
                    },
                    else => {},
                }

                if (next) |value| {
                    if (!is_const[dst] or values[dst] != value) {
                        is_const[dst] = true;
                        values[dst] = value;
                        changed = true;
                    }
                }
            }
        }
    }

    return .{ .is_const = is_const, .values = values };
}

fn collectDefs(arena: std.mem.Allocator, func: *const mir.Function) ![]?DefRef {
    const defs = try arena.alloc(?DefRef, func.vregs.len);
    @memset(defs, null);
    for (func.blocks, 0..) |block, block_index| {
        for (block.insts, 0..) |inst, inst_index| {
            const dst = inst.dst orelse continue;
            if (dst >= defs.len) continue;
            defs[dst] = .{
                .block = @intCast(block_index),
                .index = @intCast(inst_index),
            };
        }
    }
    return defs;
}

fn constOf(func: *const mir.Function, constants: *const Constants, vreg: mir.VReg) ?u64 {
    if (vreg >= func.vregs.len) return null;
    if (!constants.is_const[vreg]) return null;
    return constants.values[vreg];
}

fn stripWrappers(
    func: *const mir.Function,
    defs: []const ?DefRef,
    vreg: mir.VReg,
) mir.VReg {
    var current = vreg;
    var depth: usize = 0;
    while (depth < 64) : (depth += 1) {
        const def = defOf(func, defs, current) orelse break;
        switch (def.op) {
            .bitcast, .mov, .freeze => {
                if (def.operands.len != 1) break;
                current = def.operands[0];
            },
            else => break,
        }
    }
    return current;
}

fn isAllocaDerived(
    func: *const mir.Function,
    defs: []const ?DefRef,
    vreg: mir.VReg,
    depth: usize,
) bool {
    if (depth > 64) return false;
    const stripped = stripWrappers(func, defs, vreg);
    const def = defOf(func, defs, stripped) orelse return false;
    return switch (def.op) {
        .alloca => true,
        .ptradd => if (def.operands.len == 2) isAllocaDerived(func, defs, def.operands[0], depth + 1) else false,
        else => false,
    };
}

fn scaledIndex(
    func: *const mir.Function,
    defs: []const ?DefRef,
    constants: *const Constants,
    vreg: mir.VReg,
) ?ScaledIndex {
    const stripped = stripWrappers(func, defs, vreg);
    const def = defOf(func, defs, stripped) orelse return null;
    if (def.ty.bits != 64) return null;

    switch (def.op) {
        .mul => {
            if (def.operands.len != 2) return null;
            const a = def.operands[0];
            const b = def.operands[1];
            var index: mir.VReg = undefined;
            var amount: u64 = undefined;
            if (constOf(func, constants, a)) |value| {
                if (constOf(func, constants, b) != null) return null;
                amount = value;
                index = b;
            } else if (constOf(func, constants, b)) |value| {
                amount = value;
                index = a;
            } else {
                return null;
            }
            const scale: u8 = switch (amount) {
                1 => 1,
                2 => 2,
                4 => 4,
                8 => 8,
                else => return null,
            };
            return .{ .index = index, .scale = scale };
        },
        .shl => {
            if (def.operands.len != 2) return null;
            const amount = constOf(func, constants, def.operands[1]) orelse return null;
            if (constOf(func, constants, def.operands[0]) != null) return null;
            const scale: u8 = switch (amount) {
                1 => 2,
                2 => 4,
                3 => 8,
                else => return null,
            };
            return .{ .index = def.operands[0], .scale = scale };
        },
        else => return null,
    }
}

const AddedConstant = struct {
    variable: mir.VReg,
    constant: u64,
};

fn addedConstant(
    func: *const mir.Function,
    defs: []const ?DefRef,
    constants: *const Constants,
    vreg: mir.VReg,
) ?AddedConstant {
    const def = defOf(func, defs, stripWrappers(func, defs, vreg)) orelse return null;
    if (def.op != .add or def.ty.bits != 64 or def.operands.len != 2) return null;
    for ([2][2]usize{ .{ 0, 1 }, .{ 1, 0 } }) |order| {
        const value = constOf(func, constants, def.operands[order[1]]) orelse continue;
        const variable = def.operands[order[0]];
        if (constOf(func, constants, variable) != null) return null;
        return .{ .variable = variable, .constant = maskToBits(value, 64) };
    }
    return null;
}

fn decomposeAddr(
    func: *const mir.Function,
    defs: []const ?DefRef,
    constants: *const Constants,
    vreg: mir.VReg,
    depth: usize,
) ?Addr {
    if (depth > 64) return null;
    const stripped = stripWrappers(func, defs, vreg);
    const def = defOf(func, defs, stripped) orelse return .{ .base = stripped };

    switch (def.op) {
        .alloca => return .{ .base = stripped, .base_alloca = true },
        .ptradd => {
            if (def.operands.len != 2) return null;
            const base = def.operands[0];
            var offset = def.operands[1];
            var addr = decomposeAddr(func, defs, constants, base, depth + 1) orelse return null;
            var displacement: u64 = 0;
            if (addedConstant(func, defs, constants, offset)) |sum| {
                displacement = sum.constant;
                offset = sum.variable;
            }
            if (constOf(func, constants, offset)) |value| {
                const off_bits = func.vregs[offset].ty.bits;
                addr.disp +%= signExtendTo64(value, off_bits);
                return addr;
            }
            if (addr.index != null) addr = .{ .base = stripWrappers(func, defs, base) };
            addr.disp +%= displacement;
            if (scaledIndex(func, defs, constants, offset)) |scaled| {
                addr.index = scaled.index;
                addr.scale = scaled.scale;
            } else {
                addr.index = offset;
                addr.scale = 1;
            }
            return addr;
        },
        .add => {
            if (def.ty.bits != 64 or def.operands.len != 2) return null;
            var lhs = def.operands[0];
            var rhs = def.operands[1];
            if (constOf(func, constants, lhs) != null and constOf(func, constants, rhs) == null) {
                const tmp = lhs;
                lhs = rhs;
                rhs = tmp;
            }
            if (constOf(func, constants, rhs)) |value| {
                var addr = decomposeAddr(func, defs, constants, lhs, depth + 1) orelse return null;
                addr.disp +%= maskToBits(value, 64);
                return addr;
            }

            if (scaledIndex(func, defs, constants, rhs)) |scaled| {
                var addr = decomposeAddr(func, defs, constants, lhs, depth + 1) orelse return null;
                if (addr.index != null) addr = .{ .base = stripWrappers(func, defs, lhs) };
                addr.index = scaled.index;
                addr.scale = scaled.scale;
                return addr;
            }
            if (scaledIndex(func, defs, constants, lhs)) |scaled| {
                var addr = decomposeAddr(func, defs, constants, rhs, depth + 1) orelse return null;
                if (addr.index != null) addr = .{ .base = stripWrappers(func, defs, rhs) };
                addr.index = scaled.index;
                addr.scale = scaled.scale;
                return addr;
            }

            if (!isAllocaDerived(func, defs, lhs, 0) and isAllocaDerived(func, defs, rhs, 0)) {
                const tmp = lhs;
                lhs = rhs;
                rhs = tmp;
            }
            var addr = decomposeAddr(func, defs, constants, lhs, depth + 1) orelse return null;
            if (addr.index != null) addr = .{ .base = stripWrappers(func, defs, lhs) };
            addr.index = rhs;
            addr.scale = 1;
            return addr;
        },
        else => return .{ .base = stripped },
    }
}

fn singleOperand(arena: std.mem.Allocator, operand: mir.VReg) ![]mir.VReg {
    const slice = try arena.alloc(mir.VReg, 1);
    slice[0] = operand;
    return slice;
}

fn foldIntBinary(
    arena: std.mem.Allocator,
    is_const: []const bool,
    values: []const u64,
    inst: *mir.Inst,
    config: *const Config,
) !void {
    if (inst.operands.len != 2) return;
    var lhs = inst.operands[0];
    var rhs = inst.operands[1];
    switch (inst.op) {
        .add, .mul, .and_, .or_, .xor => {
            if (is_const[lhs] and !is_const[rhs]) {
                const tmp = lhs;
                lhs = rhs;
                rhs = tmp;
            }
        },
        else => {},
    }
    if (!is_const[rhs]) return;
    const value = values[rhs];
    if (inst.op != .shl and inst.op != .lshr and inst.op != .ashr) {
        if (!fitsImmediate(value, inst.ty.bits, config)) return;
    }
    inst.operands = try singleOperand(arena, lhs);
    inst.imm = value;
    inst.imm_operand = .rhs;
}

fn isSignedPredicate(pred: mir.CmpPred) bool {
    return pred == .slt or pred == .sle or pred == .sgt or pred == .sge;
}

fn isIntegerPredicate(pred: mir.CmpPred) bool {
    return switch (pred) {
        .eq, .ne, .ult, .ule, .ugt, .uge, .slt, .sle, .sgt, .sge => true,
        else => false,
    };
}

fn reversePredicate(pred: mir.CmpPred) ?mir.CmpPred {
    return switch (pred) {
        .eq => .eq,
        .ne => .ne,
        .ult => .ugt,
        .ule => .uge,
        .ugt => .ult,
        .uge => .ule,
        .slt => .sgt,
        .sle => .sge,
        .sgt => .slt,
        .sge => .sle,
        else => null,
    };
}

fn foldIcmp(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    is_const: []const bool,
    values: []const u64,
    inst: *mir.Inst,
    config: *const Config,
) !void {
    if (inst.operands.len != 2) return;
    const pred = switch (inst.extra) {
        .cmp => |p| p,
        else => return,
    };
    if (!isIntegerPredicate(pred)) return;

    var lhs = inst.operands[0];
    var rhs = inst.operands[1];
    var result_pred = pred;
    if (is_const[lhs] and !is_const[rhs]) {
        const reversed = reversePredicate(pred) orelse return;
        const tmp = lhs;
        lhs = rhs;
        rhs = tmp;
        result_pred = reversed;
    }
    if (!is_const[rhs]) return;

    const raw = values[rhs];
    const lhs_ty = func.vregs[lhs].ty;
    var effective = raw;
    if (isSignedPredicate(result_pred) and lhs_ty.kind == .int and lhs_ty.bits < 64) {
        effective = signExtendTo64(raw, lhs_ty.bits);
    } else if (lhs_ty.bits < 64) {
        effective = maskToBits(raw, lhs_ty.bits);
    }
    const word = config.compares_words and lhs_ty.kind == .int and lhs_ty.bits == 32;
    if (!word and !fitsImmediate(effective, 64, config)) return;

    inst.operands = try singleOperand(arena, lhs);
    inst.imm = effective;
    inst.imm_operand = .rhs;
    inst.extra = .{ .cmp = result_pred };
}

fn boolCastSource(
    func: *const mir.Function,
    defs: []const ?DefRef,
    vreg: mir.VReg,
) ?mir.VReg {
    const stripped = stripWrappers(func, defs, vreg);
    const def = defOf(func, defs, stripped) orelse return null;
    switch (def.op) {
        .zext, .sext, .trunc => {
            if (def.operands.len != 1) return null;
            const source = def.operands[0];
            if (source >= func.vregs.len) return null;
            const ty = func.vregs[source].ty;
            if (ty.kind != .int or ty.bits != 1) return null;
            return source;
        },
        else => return null,
    }
}

fn simplifyBoolCompare(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    defs: []const ?DefRef,
    constants: *const Constants,
    original: mir.Inst,
) !?mir.Inst {
    if (original.op != .icmp or original.operands.len != 2) return null;
    const pred = switch (original.extra) {
        .cmp => |p| p,
        else => return null,
    };
    if (pred != .eq and pred != .ne) return null;

    var lhs = original.operands[0];
    var rhs = original.operands[1];
    const lhs_zero = if (constOf(func, constants, lhs)) |value| value == 0 else false;
    const rhs_zero = if (constOf(func, constants, rhs)) |value| value == 0 else false;
    if (lhs_zero and !rhs_zero) {
        const tmp = lhs;
        lhs = rhs;
        rhs = tmp;
    }
    const rhs_is_zero = if (constOf(func, constants, rhs)) |value| value == 0 else false;
    if (!rhs_is_zero) return null;
    const source = boolCastSource(func, defs, lhs) orelse return null;

    var out = original;
    out.operands = try singleOperand(arena, source);
    out.extra = .none;
    if (pred == .ne) {
        out.op = .mov;
        out.imm = 0;
        out.imm_operand = .none;
    } else {
        out.op = .xor;
        out.imm = 1;
        out.imm_operand = .rhs;
    }
    return out;
}

fn foldPtrAdd(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    is_const: []const bool,
    values: []const u64,
    inst: *mir.Inst,
) !void {
    if (inst.operands.len != 2) return;
    const offset = inst.operands[1];
    if (!is_const[offset]) return;
    const offset_ty = func.vregs[offset].ty;
    inst.operands = try singleOperand(arena, inst.operands[0]);
    inst.imm = signExtendTo64(values[offset], offset_ty.bits);
    inst.imm_operand = .rhs;
}

fn foldMemory(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    defs: []const ?DefRef,
    constants: *const Constants,
    inst: *mir.Inst,
) !void {
    if (inst.op == .load and inst.operands.len != 1) return;
    if (inst.op == .store and inst.operands.len != 2) return;
    if (inst.op != .load and inst.op != .store) return;

    const pointer = inst.operands[0];
    const addr = decomposeAddr(func, defs, constants, pointer, 0) orelse return;
    if (addr.base_alloca and addr.index != null and addr.index.? == addr.base) return;
    const disp = fitsDisp(addr.disp) orelse return;

    inst.addr_disp = disp;
    inst.addr_index = addr.index;
    inst.addr_scale = addr.scale;
    if (addr.base_alloca) {
        inst.addr_alloca = addr.base;
        if (inst.op == .load) {
            inst.operands = &.{};
        } else {
            inst.operands = try singleOperand(arena, inst.operands[1]);
        }
        return;
    }

    inst.addr_alloca = null;
    if (inst.op == .load) {
        inst.operands = try singleOperand(arena, addr.base);
    } else {
        const slice = try arena.alloc(mir.VReg, 2);
        slice[0] = addr.base;
        slice[1] = inst.operands[1];
        inst.operands = slice;
    }
}

fn simplifySelectCondition(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    defs: []const ?DefRef,
    constants: *const Constants,
    original: mir.Inst,
) !?mir.Inst {
    if (original.op != .select or original.operands.len != 3) return null;
    const cond = original.operands[0];
    if (cond >= defs.len) return null;
    const ref = defs[cond] orelse return null;
    const def = &func.blocks[ref.block].insts[ref.index];
    if (def.op != .icmp) return null;

    var value: ?mir.VReg = null;
    var invert = false;
    if (def.operands.len == 1 and def.imm_operand == .rhs and def.imm == 0) {
        const pred = switch (def.extra) {
            .cmp => |p| p,
            else => return null,
        };
        if (pred != .eq and pred != .ne) return null;
        value = def.operands[0];
        invert = pred == .eq;
    } else if (def.operands.len == 2) {
        const pred = switch (def.extra) {
            .cmp => |p| p,
            else => return null,
        };
        if (pred != .eq and pred != .ne) return null;
        const lhs = def.operands[0];
        const rhs = def.operands[1];
        if (constOf(func, constants, rhs)) |constant| {
            if (constant == 0) {
                value = lhs;
                invert = pred == .eq;
            }
        }
        if (value == null) {
            if (constOf(func, constants, lhs)) |constant| {
                if (constant == 0) {
                    value = rhs;
                    invert = pred == .eq;
                }
            }
        }
    }
    const operand = value orelse return null;
    if (operand >= func.vregs.len) return null;
    const operand_ty = func.vregs[operand].ty;
    if (operand_ty.kind != .int and operand_ty.kind != .ptr and operand_ty.kind != .ref) return null;

    var out = original;
    const operands = try arena.alloc(mir.VReg, 3);
    operands[0] = operand;
    operands[1] = if (invert) original.operands[2] else original.operands[1];
    operands[2] = if (invert) original.operands[1] else original.operands[2];
    out.operands = operands;
    return out;
}

fn transformInst(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    defs: []const ?DefRef,
    constants: *const Constants,
    original: mir.Inst,
    config: *const Config,
) !mir.Inst {
    if (try simplifySelectCondition(arena, func, defs, constants, original)) |simplified| {
        return simplified;
    }
    if (try simplifyBoolCompare(arena, func, defs, constants, original)) |simplified| {
        return simplified;
    }
    var inst = original;
    switch (original.op) {
        .add, .sub, .mul, .and_, .or_, .xor, .shl, .lshr, .ashr => {
            try foldIntBinary(arena, constants.is_const, constants.values, &inst, config);
        },
        .icmp => try foldIcmp(arena, func, constants.is_const, constants.values, &inst, config),
        .ptradd, .ref_derive => try foldPtrAdd(arena, func, constants.is_const, constants.values, &inst),
        .load, .store => try foldMemory(arena, func, defs, constants, &inst),
        else => {},
    }
    return inst;
}

pub fn optimize(arena: std.mem.Allocator, func: *mir.Function, config: *const Config) !void {
    const constants = try computeConstants(arena, func);
    const defs = try collectDefs(arena, func);

    const lists = try arena.alloc(std.ArrayList(mir.Inst), func.blocks.len);
    for (lists) |*list| {
        list.* = .empty;
    }

    for (func.blocks, 0..) |block, block_index| {
        for (block.insts) |inst| {
            const transformed = try transformInst(arena, func, defs, &constants, inst, config);
            try lists[block_index].append(arena, transformed);
        }
    }

    try opt_cleanup.propagateAliases(arena, func, lists);
    _ = try opt_rotate.simplifyRotates(arena, func, lists);
    try opt_cleanup.eliminateDead(arena, func.vregs.len, lists);
    for (func.blocks, 0..) |*block, block_index| {
        block.insts = lists[block_index].items;
    }
    try mir_cfg.simplify(arena, func);

    const post_constants = try computeConstants(arena, func);
    const post_defs = try collectDefs(arena, func);
    const post_lists = try arena.alloc(std.ArrayList(mir.Inst), func.blocks.len);
    for (post_lists) |*list| list.* = .empty;
    for (func.blocks, 0..) |block, block_index| {
        for (block.insts) |inst| {
            const simplified = try simplifySelectCondition(
                arena,
                func,
                post_defs,
                &post_constants,
                inst,
            ) orelse inst;
            try post_lists[block_index].append(arena, simplified);
        }
    }
    for (func.blocks, 0..) |*block, block_index| {
        block.insts = post_lists[block_index].items;
    }

    try opt_rematerialize.run(arena, func);

    const final_lists = try arena.alloc(std.ArrayList(mir.Inst), func.blocks.len);
    for (func.blocks, 0..) |block, block_index| {
        final_lists[block_index] = .empty;
        for (block.insts) |inst| {
            try final_lists[block_index].append(arena, inst);
        }
    }
    try opt_cleanup.eliminateDead(arena, func.vregs.len, final_lists);
    for (func.blocks, 0..) |*block, block_index| {
        block.insts = final_lists[block_index].items;
    }
}
