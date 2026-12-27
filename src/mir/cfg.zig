const std = @import("std");
const mir = @import("mod.zig");
const thread_bool_mod = @import("thread_bool.zig");
const threadBoolJoins = thread_bool_mod.threadBoolJoins;

const no_vreg: mir.VReg = std.math.maxInt(u32);
const no_block: u32 = std.math.maxInt(u32);

fn sameType(a: mir.MirType, b: mir.MirType) bool {
    return a.kind == b.kind and a.bits == b.bits and a.lanes == b.lanes and a.elem_kind == b.elem_kind;
}

fn isPureSpeculatable(op: mir.Op) bool {
    return switch (op) {
        .mov,
        .freeze,
        .const_int,
        .const_float,
        .const_null,
        .add,
        .sub,
        .mul,
        .and_,
        .or_,
        .xor,
        .shl,
        .lshr,
        .ashr,
        .popcount,
        .ctz,
        .clz,
        .byteswap,
        .rotl,
        .fadd,
        .fsub,
        .fmul,
        .fdiv,
        .fneg,
        .fabs,
        .icmp,
        .fcmp,
        .sext,
        .zext,
        .trunc,
        .bitcast,
        .sitofp,
        .uitofp,
        .fpext,
        .fptrunc,
        .select,
        .ptradd,
        .ref_derive,
        .global_addr,
        .splat,
        .extract,
        .insert,
        .shuffle,
        => true,
        else => false,
    };
}

fn collectPredecessors(arena: std.mem.Allocator, func: *const mir.Function) ![]u32 {
    const counts = try arena.alloc(u32, func.blocks.len);
    @memset(counts, 0);
    for (func.blocks) |block| {
        if (block.insts.len == 0) continue;
        const term = block.insts[block.insts.len - 1];
        switch (term.op) {
            .br => switch (term.extra) {
                .edge => |edge| {
                    if (edge.target >= counts.len) return error.InvalidBlock;
                    counts[edge.target] += 1;
                },
                else => {},
            },
            .brif => switch (term.extra) {
                .brif => |info| {
                    if (info.then_edge.target >= counts.len) return error.InvalidBlock;
                    if (info.else_edge.target >= counts.len) return error.InvalidBlock;
                    counts[info.then_edge.target] += 1;
                    counts[info.else_edge.target] += 1;
                },
                else => {},
            },
            else => {},
        }
    }
    return counts;
}

fn remapEdge(edge: *mir.Edge, map: []const u32) !void {
    if (edge.target >= map.len) return error.InvalidBlock;
    const mapped = map[edge.target];
    if (mapped == no_block) return error.InvalidBlock;
    edge.target = mapped;
}

fn remapInst(inst: *mir.Inst, map: []const u32) !void {
    switch (inst.extra) {
        .edge => |edge_value| {
            var edge = edge_value;
            try remapEdge(&edge, map);
            inst.extra = .{ .edge = edge };
        },
        .brif => |info_value| {
            var then_edge = info_value.then_edge;
            var else_edge = info_value.else_edge;
            try remapEdge(&then_edge, map);
            try remapEdge(&else_edge, map);
            inst.extra = .{ .brif = .{
                .then_edge = then_edge,
                .else_edge = else_edge,
            } };
        },
        else => {},
    }
}

pub fn removeBlocks(arena: std.mem.Allocator, func: *mir.Function, removed: []const bool) !void {
    const old_count = func.blocks.len;
    const map = try arena.alloc(u32, old_count);
    var new_count: usize = 0;
    for (0..old_count) |old_index| {
        if (removed[old_index]) {
            map[old_index] = no_block;
            continue;
        }
        map[old_index] = @intCast(new_count);
        new_count += 1;
    }

    const new_blocks = try arena.alloc(mir.Block, new_count);
    for (0..old_count) |old_index| {
        if (removed[old_index]) continue;
        new_blocks[map[old_index]] = func.blocks[old_index];
    }
    for (new_blocks) |*block| {
        for (block.insts) |*inst| {
            try remapInst(inst, map);
        }
    }

    if (func.entry >= old_count) return error.InvalidBlock;
    const new_entry = map[func.entry];
    if (new_entry == no_block) return error.InvalidBlock;

    for (func.vregs) |*info| {
        const def_block = info.def_block orelse continue;
        if (def_block >= old_count) continue;
        const mapped = map[def_block];
        if (mapped != no_block) {
            info.def_block = mapped;
        }
    }

    func.blocks = new_blocks;
    func.entry = new_entry;
}

fn rewriteOperands(
    arena: std.mem.Allocator,
    operands: []const mir.VReg,
    alias: []const mir.VReg,
) ![]const mir.VReg {
    var changed = false;
    for (operands) |operand| {
        if (operand < alias.len and alias[operand] != operand) {
            changed = true;
            break;
        }
    }
    if (!changed) return operands;
    const out = try arena.alloc(mir.VReg, operands.len);
    for (operands, 0..) |operand, i| {
        out[i] = if (operand < alias.len) alias[operand] else operand;
    }
    return out;
}

fn rewriteEdge(arena: std.mem.Allocator, edge: mir.Edge, alias: []const mir.VReg) !mir.Edge {
    const args = try rewriteOperands(arena, edge.args, alias);
    if (args.ptr == edge.args.ptr) return edge;
    return .{
        .target = edge.target,
        .args = args,
    };
}

fn rewriteInst(arena: std.mem.Allocator, inst: *mir.Inst, alias: []const mir.VReg) !void {
    if (inst.dst) |dst| {
        if (dst < alias.len) inst.dst = alias[dst];
    }
    inst.operands = try rewriteOperands(arena, inst.operands, alias);
    if (inst.addr_index) |index| {
        if (index < alias.len) inst.addr_index = alias[index];
    }
    if (inst.addr_alloca) |alloca_vreg| {
        if (alloca_vreg < alias.len) inst.addr_alloca = alias[alloca_vreg];
    }
    switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| {
                if (callee < alias.len) {
                    inst.extra = .{ .call = .{ .indirect = alias[callee] } };
                }
            },
            .symbol => {},
        },
        .edge => |edge| {
            inst.extra = .{ .edge = try rewriteEdge(arena, edge, alias) };
        },
        .brif => |info| {
            const then_edge = try rewriteEdge(arena, info.then_edge, alias);
            const else_edge = try rewriteEdge(arena, info.else_edge, alias);
            inst.extra = .{ .brif = .{
                .then_edge = then_edge,
                .else_edge = else_edge,
            } };
        },
        else => {},
    }
}

fn rewriteAllBlocks(arena: std.mem.Allocator, func: *mir.Function, alias: []const mir.VReg) !void {
    for (func.blocks) |*block| {
        for (block.insts) |*inst| {
            try rewriteInst(arena, inst, alias);
        }
    }
}

fn pureBlock(block: *const mir.Block) bool {
    if (block.params.len != 0) return false;
    if (block.insts.len == 0) return false;
    for (block.insts[0 .. block.insts.len - 1]) |inst| {
        if (!isPureSpeculatable(inst.op)) return false;
    }
    return true;
}

fn simplifyDiamonds(arena: std.mem.Allocator, func: *mir.Function) !bool {
    if (func.blocks.len < 4) return false;
    const preds = try collectPredecessors(arena, func);
    const removed = try arena.alloc(bool, func.blocks.len);
    @memset(removed, false);
    var vregs: std.ArrayList(mir.VRegInfo) = .empty;
    try vregs.appendSlice(arena, func.vregs);
    var changed = false;

    // NOTE: from the last block, so that an inner diamond tends to fold before the one around it.
    var header_index = func.blocks.len;
    while (header_index > 0) {
        header_index -= 1;
        const header = func.blocks[header_index];
        if (removed[header_index] or header.insts.len == 0) continue;
        const term = header.insts[header.insts.len - 1];
        if (term.op != .brif) continue;
        const info = switch (term.extra) {
            .brif => |b| b,
            else => continue,
        };
        if (term.operands.len != 1) continue;
        const cond = term.operands[0];
        if (cond >= func.vregs.len) continue;
        const cond_ty = func.vregs[cond].ty;
        if (cond_ty.kind != .int or cond_ty.bits != 1) continue;

        const then_index = info.then_edge.target;
        const else_index = info.else_edge.target;
        if (then_index == else_index) continue;
        if (then_index >= func.blocks.len or else_index >= func.blocks.len) continue;
        if (then_index == header_index or else_index == header_index) continue;
        if (then_index == func.entry or else_index == func.entry) continue;
        if (info.then_edge.args.len != 0 or info.else_edge.args.len != 0) continue;
        if (preds[then_index] != 1 or preds[else_index] != 1) continue;

        const then_block = &func.blocks[then_index];
        const else_block = &func.blocks[else_index];
        if (!pureBlock(then_block) or !pureBlock(else_block)) continue;
        if (then_block.params.len != 0 or else_block.params.len != 0) continue;

        const then_term = then_block.insts[then_block.insts.len - 1];
        const else_term = else_block.insts[else_block.insts.len - 1];
        if (then_term.op != .br or else_term.op != .br) continue;
        const then_edge = switch (then_term.extra) {
            .edge => |e| e,
            else => continue,
        };
        const else_edge = switch (else_term.extra) {
            .edge => |e| e,
            else => continue,
        };
        if (then_edge.target != else_edge.target) continue;
        const join_index = then_edge.target;
        if (join_index >= func.blocks.len) continue;
        if (join_index == header_index or join_index == then_index or join_index == else_index) continue;
        const join = &func.blocks[join_index];
        if (then_edge.args.len != join.params.len or else_edge.args.len != join.params.len) continue;

        var valid = true;
        for (join.params, 0..) |param, i| {
            if (param >= func.vregs.len) {
                valid = false;
                break;
            }
            const then_arg = then_edge.args[i];
            const else_arg = else_edge.args[i];
            if (then_arg >= func.vregs.len or else_arg >= func.vregs.len) {
                valid = false;
                break;
            }
            const param_ty = func.vregs[param].ty;
            if (param_ty.isVector()) {
                valid = false;
                break;
            }
            if (!sameType(param_ty, func.vregs[then_arg].ty)) {
                valid = false;
                break;
            }
            if (!sameType(param_ty, func.vregs[else_arg].ty)) {
                valid = false;
                break;
            }
        }
        if (!valid) continue;

        const new_args = try arena.alloc(mir.VReg, join.params.len);
        var insts: std.ArrayList(mir.Inst) = .empty;
        for (header.insts[0 .. header.insts.len - 1]) |inst| {
            try insts.append(arena, inst);
        }
        for (then_block.insts[0 .. then_block.insts.len - 1]) |inst| {
            try insts.append(arena, inst);
        }
        for (else_block.insts[0 .. else_block.insts.len - 1]) |inst| {
            try insts.append(arena, inst);
        }
        for (join.params, 0..) |param, i| {
            const then_arg = then_edge.args[i];
            const else_arg = else_edge.args[i];
            if (then_arg == else_arg) {
                new_args[i] = then_arg;
                continue;
            }
            const select_vreg: mir.VReg = @intCast(vregs.items.len);
            try vregs.append(arena, .{
                .ty = func.vregs[param].ty,
                .def_block = @intCast(header_index),
                .param = .none,
            });
            func.vregs = vregs.items;
            const operands = try arena.alloc(mir.VReg, 3);
            operands[0] = cond;
            operands[1] = then_arg;
            operands[2] = else_arg;
            try insts.append(arena, .{
                .op = .select,
                .dst = select_vreg,
                .ty = func.vregs[param].ty,
                .operands = operands,
                .source_loc = term.source_loc,
            });
            new_args[i] = select_vreg;
        }
        try insts.append(arena, .{
            .op = .br,
            .ty = .{},
            .extra = .{ .edge = .{
                .target = join_index,
                .args = new_args,
            } },
            .source_loc = then_term.source_loc,
        });
        func.blocks[header_index].insts = try insts.toOwnedSlice(arena);

        removed[then_index] = true;
        removed[else_index] = true;
        changed = true;
    }
    if (changed) try removeBlocks(arena, func, removed);
    return changed;
}

fn resolve(alias: []mir.VReg, vreg: mir.VReg) mir.VReg {
    var current = vreg;
    while (alias[current] != current) {
        alias[current] = alias[alias[current]];
        current = alias[current];
    }
    return current;
}

// NOTE: the parameters of `target` can become the arguments only if no argument is itself one of them.
fn mergeable(func: *const mir.Function, alias: []mir.VReg, target: mir.Block, args: []const mir.VReg) bool {
    if (target.insts.len == 0 or args.len != target.params.len) return false;
    for (target.params, args) |param, arg| {
        if (param >= func.vregs.len or arg >= func.vregs.len) return false;
        if (!sameType(func.vregs[param].ty, func.vregs[arg].ty)) return false;
        if (std.mem.findScalar(mir.VReg, target.params, resolve(alias, arg)) != null) return false;
    }
    return true;
}

// NOTE: a block takes in each successor that nothing else jumps to, a whole chain at a time.
fn mergeBlockPairs(arena: std.mem.Allocator, func: *mir.Function) !bool {
    if (func.blocks.len < 2) return false;
    const preds = try collectPredecessors(arena, func);
    const removed = try arena.alloc(bool, func.blocks.len);
    @memset(removed, false);
    const alias = try arena.alloc(mir.VReg, func.vregs.len);
    for (alias, 0..) |*entry, i| {
        entry.* = @intCast(i);
    }
    var changed = false;

    for (func.blocks, 0..) |*block, block_index| {
        if (removed[block_index]) continue;
        var insts: std.ArrayList(mir.Inst) = .empty;
        var current = block.insts;
        while (current.len > 0) {
            const term = current[current.len - 1];
            if (term.op != .br or term.extra != .edge) break;
            const edge = term.extra.edge;
            if (edge.target >= func.blocks.len) break;
            if (edge.target == block_index or edge.target == func.entry or preds[edge.target] != 1) break;
            const target = func.blocks[edge.target];
            if (!mergeable(func, alias, target, edge.args)) break;

            for (target.params, edge.args) |param, arg| {
                alias[param] = resolve(alias, arg);
            }
            if (insts.items.len == 0) try insts.appendSlice(arena, current);
            _ = insts.pop();
            try insts.appendSlice(arena, target.insts);
            current = insts.items;
            removed[edge.target] = true;
            changed = true;
        }
        block.insts = current;
    }
    if (!changed) return false;

    for (alias, 0..) |_, i| {
        _ = resolve(alias, @intCast(i));
    }
    try rewriteAllBlocks(arena, func, alias);
    try removeBlocks(arena, func, removed);
    return true;
}

pub fn simplify(arena: std.mem.Allocator, func: *mir.Function) !void {
    while (try simplifyDiamonds(arena, func)) {}
    _ = try mergeBlockPairs(arena, func);
    while (try threadBoolJoins(arena, func)) {}
    _ = try mergeBlockPairs(arena, func);
}
