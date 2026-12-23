const std = @import("std");
const mir = @import("mir.zig");
const mir_analysis = @import("analysis.zig");
const mir_cfg = @import("cfg.zig");

pub const Config = struct {
    immediate_bits: u16,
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
            const offset = def.operands[1];
            var addr = decomposeAddr(func, defs, constants, base, depth + 1) orelse return null;
            if (constOf(func, constants, offset)) |value| {
                const off_bits = func.vregs[offset].ty.bits;
                addr.disp +%= signExtendTo64(value, off_bits);
                return addr;
            }
            if (addr.index != null) return null;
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
                if (addr.index != null) return null;
                addr.index = scaled.index;
                addr.scale = scaled.scale;
                return addr;
            }
            if (scaledIndex(func, defs, constants, lhs)) |scaled| {
                var addr = decomposeAddr(func, defs, constants, rhs, depth + 1) orelse return null;
                if (addr.index != null) return null;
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
            if (addr.index != null) return null;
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
    if (!fitsImmediate(effective, 64, config)) return;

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
    out.op = .mov;
    out.operands = try singleOperand(arena, source);
    out.imm = 0;
    out.imm_operand = .none;
    out.extra = .none;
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

fn transformInst(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    defs: []const ?DefRef,
    constants: *const Constants,
    original: mir.Inst,
    config: *const Config,
) !mir.Inst {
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

fn isRemovablePure(op: mir.Op) bool {
    return switch (op) {
        .const_int,
        .const_null,
        .const_float,
        .mov,
        .freeze,
        .add,
        .sub,
        .mul,
        .and_,
        .or_,
        .xor,
        .shl,
        .lshr,
        .ashr,
        .sext,
        .zext,
        .trunc,
        .bitcast,
        .ptradd,
        .ref_derive,
        .splat,
        .extract,
        .insert,
        .shuffle,
        => true,
        else => false,
    };
}

fn countUses(
    arena: std.mem.Allocator,
    vcount: usize,
    lists: []const std.ArrayList(mir.Inst),
) ![]u32 {
    const counts = try arena.alloc(u32, vcount);
    @memset(counts, 0);
    for (lists) |list| {
        for (list.items) |inst| {
            mir_analysis.addInstUses(counts, inst);
        }
    }
    return counts;
}

fn sameMirType(a: mir.MirType, b: mir.MirType) bool {
    return a.kind == b.kind and a.bits == b.bits and a.lanes == b.lanes and a.elem_kind == b.elem_kind;
}

fn isAliasCopy(op: mir.Op) bool {
    return switch (op) {
        .mov, .freeze, .bitcast, .zext, .sext, .trunc => true,
        else => false,
    };
}

fn resolveAlias(alias: []const mir.VReg, vreg: mir.VReg) mir.VReg {
    var current = vreg;
    var steps: usize = 0;
    while (current < alias.len and alias[current] != current and steps < alias.len) : (steps += 1) {
        current = alias[current];
    }
    if (current >= alias.len) return vreg;
    return current;
}

fn rewriteEdgeAlias(edge: mir.Edge, alias: []const mir.VReg) void {
    const args = @constCast(edge.args);
    for (args) |*arg| {
        arg.* = resolveAlias(alias, arg.*);
    }
}

fn propagateAliases(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    lists: []std.ArrayList(mir.Inst),
) !void {
    const vcount = func.vregs.len;
    const alias = try arena.alloc(mir.VReg, vcount);
    for (alias, 0..) |*entry, i| {
        entry.* = @intCast(i);
    }

    for (lists) |list| {
        for (list.items) |inst| {
            if (!isAliasCopy(inst.op) or inst.operands.len != 1) continue;
            const dst = inst.dst orelse continue;
            const src = inst.operands[0];
            if (dst >= vcount or src >= vcount) continue;
            if (dst == src) continue;
            if (!sameMirType(func.vregs[dst].ty, func.vregs[src].ty)) continue;
            alias[dst] = src;
        }
    }
    for (0..vcount) |i| {
        alias[i] = resolveAlias(alias, @intCast(i));
    }

    for (lists) |*list| {
        for (list.items) |*inst| {
            const operands = @constCast(inst.operands);
            for (operands) |*operand| {
                operand.* = resolveAlias(alias, operand.*);
            }
            if (inst.addr_index) |index| {
                inst.addr_index = resolveAlias(alias, index);
            }
            switch (inst.extra) {
                .call => |target| switch (target) {
                    .indirect => |callee| {
                        inst.extra = .{ .call = .{ .indirect = resolveAlias(alias, callee) } };
                    },
                    .symbol => {},
                },
                .edge => |edge| rewriteEdgeAlias(edge, alias),
                .brif => |info| {
                    rewriteEdgeAlias(info.then_edge, alias);
                    rewriteEdgeAlias(info.else_edge, alias);
                },
                else => {},
            }
        }
    }
}

fn eliminateDead(
    arena: std.mem.Allocator,
    vcount: usize,
    lists: []std.ArrayList(mir.Inst),
) !void {
    while (true) {
        const counts = try countUses(arena, vcount, lists);
        var removed_any = false;
        for (lists) |*list| {
            var write: usize = 0;
            for (list.items) |inst| {
                var keep = true;
                if (inst.dst) |dst| {
                    if (dst < vcount and counts[dst] == 0 and isRemovablePure(inst.op)) {
                        keep = false;
                    }
                }
                if (!keep) {
                    removed_any = true;
                    continue;
                }
                list.items[write] = inst;
                write += 1;
            }
            list.items = list.items[0..write];
        }
        if (!removed_any) return;
    }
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

    try propagateAliases(arena, func, lists);
    try eliminateDead(arena, func.vregs.len, lists);
    for (func.blocks, 0..) |*block, block_index| {
        block.insts = lists[block_index].items;
    }
    try mir_cfg.simplify(arena, func);

    const final_lists = try arena.alloc(std.ArrayList(mir.Inst), func.blocks.len);
    for (func.blocks, 0..) |block, block_index| {
        final_lists[block_index] = .empty;
        for (block.insts) |inst| {
            try final_lists[block_index].append(arena, inst);
        }
    }
    try eliminateDead(arena, func.vregs.len, final_lists);
    for (func.blocks, 0..) |*block, block_index| {
        block.insts = final_lists[block_index].items;
    }
}
