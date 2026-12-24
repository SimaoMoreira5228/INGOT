const std = @import("std");
const mir = @import("mir.zig");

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

fn removeBlocks(arena: std.mem.Allocator, func: *mir.Function, removed: []const bool) !void {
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

fn simplifyDiamond(arena: std.mem.Allocator, func: *mir.Function) !bool {
    if (func.blocks.len < 4) return false;
    const preds = try collectPredecessors(arena, func);

    for (func.blocks, 0..) |header, header_index| {
        if (header.insts.len == 0) continue;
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

        var select_count: usize = 0;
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
            if (then_arg != else_arg) select_count += 1;
        }
        if (!valid) continue;

        const old_vcount = func.vregs.len;
        const new_vregs = try arena.alloc(mir.VRegInfo, old_vcount + select_count);
        @memcpy(new_vregs[0..old_vcount], func.vregs);
        func.vregs = new_vregs;

        const new_args = try arena.alloc(mir.VReg, join.params.len);
        var next_vreg: usize = old_vcount;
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
            const select_vreg: mir.VReg = @intCast(next_vreg);
            func.vregs[select_vreg] = .{
                .ty = func.vregs[param].ty,
                .def_block = @intCast(header_index),
                .param = .none,
            };
            next_vreg += 1;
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

        const removed = try arena.alloc(bool, func.blocks.len);
        @memset(removed, false);
        removed[then_index] = true;
        removed[else_index] = true;
        try removeBlocks(arena, func, removed);
        return true;
    }
    return false;
}

fn mergeBlockPair(arena: std.mem.Allocator, func: *mir.Function) !bool {
    if (func.blocks.len < 2) return false;
    const preds = try collectPredecessors(arena, func);

    for (func.blocks, 0..) |block, block_index| {
        if (block.insts.len == 0) continue;
        const term = block.insts[block.insts.len - 1];
        if (term.op != .br) continue;
        const edge = switch (term.extra) {
            .edge => |e| e,
            else => continue,
        };
        const target_index = edge.target;
        if (target_index >= func.blocks.len) continue;
        if (target_index == block_index or target_index == func.entry) continue;
        if (preds[target_index] != 1) continue;
        const target = &func.blocks[target_index];
        if (target.insts.len == 0) continue;
        if (edge.args.len != target.params.len) continue;
        var params_ok = true;
        for (target.params, 0..) |param, i| {
            const arg = edge.args[i];
            if (param >= func.vregs.len or arg >= func.vregs.len) {
                params_ok = false;
                break;
            }
            if (!sameType(func.vregs[param].ty, func.vregs[arg].ty)) {
                params_ok = false;
                break;
            }
            for (target.params) |other| {
                if (arg == other) {
                    params_ok = false;
                    break;
                }
            }
            if (!params_ok) break;
        }
        if (!params_ok) continue;

        const alias = try arena.alloc(mir.VReg, func.vregs.len);
        for (alias, 0..) |*entry, i| {
            entry.* = @intCast(i);
        }
        for (target.params, 0..) |param, i| {
            if (param >= alias.len) return error.MissingSlot;
            alias[param] = edge.args[i];
        }
        try rewriteAllBlocks(arena, func, alias);

        var insts: std.ArrayList(mir.Inst) = .empty;
        for (func.blocks[block_index].insts[0 .. func.blocks[block_index].insts.len - 1]) |inst| {
            try insts.append(arena, inst);
        }
        for (func.blocks[target_index].insts) |inst| {
            try insts.append(arena, inst);
        }
        func.blocks[block_index].insts = try insts.toOwnedSlice(arena);

        const removed = try arena.alloc(bool, func.blocks.len);
        @memset(removed, false);
        removed[target_index] = true;
        try removeBlocks(arena, func, removed);
        return true;
    }
    return false;
}

const DefRef = struct {
    block: u32,
    index: u32,
};

const EdgeSlot = enum {
    br,
    then_edge,
    else_edge,
};

const Truth = union(enum) {
    constant: bool,
    value: mir.VReg,
};

const PredEdge = struct {
    block: u32,
    slot: EdgeSlot,
    edge: mir.Edge,
    truth: Truth,
};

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

fn truthOf(func: *const mir.Function, defs: []const ?DefRef, arg: mir.VReg) ?Truth {
    if (arg >= func.vregs.len) return null;
    const ty = func.vregs[arg].ty;
    if (ty.kind != .int) return null;
    if (ty.bits == 1) return .{ .value = arg };
    if (arg < defs.len) {
        if (defs[arg]) |ref| {
            const inst = func.blocks[ref.block].insts[ref.index];
            switch (inst.op) {
                .const_int => {
                    return .{ .constant = inst.imm != 0 };
                },
                .zext, .sext => {
                    if (inst.operands.len != 1) return null;
                    const src = inst.operands[0];
                    if (src >= func.vregs.len) return null;
                    const src_ty = func.vregs[src].ty;
                    if (src_ty.kind != .int or src_ty.bits != 1) return null;
                    return .{ .value = src };
                },
                .icmp, .fcmp => {
                    return .{ .value = arg };
                },
                else => return null,
            }
        }
    }
    return null;
}

fn substituteParamArg(
    arena: std.mem.Allocator,
    args: []const mir.VReg,
    param: mir.VReg,
    replacement: mir.VReg,
) ![]const mir.VReg {
    var changed = false;
    for (args) |arg| {
        if (arg == param) {
            changed = true;
            break;
        }
    }
    if (!changed) return args;
    const out = try arena.alloc(mir.VReg, args.len);
    for (args, 0..) |arg, i| {
        out[i] = if (arg == param) replacement else arg;
    }
    return out;
}

fn selectedEdge(
    arena: std.mem.Allocator,
    edge: mir.Edge,
    param: mir.VReg,
    replacement: mir.VReg,
) !mir.Edge {
    const args = try substituteParamArg(arena, edge.args, param, replacement);
    if (args.ptr == edge.args.ptr) return edge;
    return .{
        .target = edge.target,
        .args = args,
    };
}

fn threadBoolJoin(arena: std.mem.Allocator, func: *mir.Function) !bool {
    if (func.blocks.len < 2) return false;
    const defs = try collectDefs(arena, func);

    for (func.blocks, 0..) |join_block, join_index| {
        if (join_index == func.entry) continue;
        if (join_block.params.len != 1) continue;
        if (join_block.insts.len == 0) continue;
        const param = join_block.params[0];
        if (param >= func.vregs.len) continue;
        const param_ty = func.vregs[param].ty;
        if (param_ty.kind != .int) continue;

        var cond_vreg: mir.VReg = undefined;
        var invert = false;
        const term = join_block.insts[join_block.insts.len - 1];
        if (term.op != .brif) continue;
        if (term.operands.len != 1) continue;
        if (join_block.insts.len == 1) {
            if (param_ty.bits != 1) continue;
            if (term.operands[0] != param) continue;
            cond_vreg = param;
        } else if (join_block.insts.len == 2) {
            const cond_inst = join_block.insts[0];
            if (cond_inst.op != .icmp) continue;
            const cond_dst = cond_inst.dst orelse continue;
            if (term.operands[0] != cond_dst) continue;
            if (cond_inst.operands.len != 1) continue;
            if (cond_inst.operands[0] != param) continue;
            if (cond_inst.imm_operand != .rhs) continue;
            if (cond_inst.imm != 0) continue;
            const pred = switch (cond_inst.extra) {
                .cmp => |p| p,
                else => continue,
            };
            if (pred == .ne) {
                invert = false;
            } else if (pred == .eq) {
                invert = true;
            } else {
                continue;
            }
            cond_vreg = cond_dst;
        } else {
            continue;
        }

        const info = switch (term.extra) {
            .brif => |b| b,
            else => continue,
        };
        if (info.then_edge.target >= func.blocks.len or info.else_edge.target >= func.blocks.len) continue;
        if (info.then_edge.target == join_index or info.else_edge.target == join_index) continue;

        var preds: std.ArrayList(PredEdge) = .empty;
        var valid = true;
        for (func.blocks, 0..) |block, block_index| {
            if (block_index == join_index) continue;
            if (block.insts.len == 0) continue;
            const block_term = block.insts[block.insts.len - 1];
            switch (block_term.op) {
                .br => switch (block_term.extra) {
                    .edge => |edge| {
                        if (edge.target != join_index) continue;
                        if (edge.args.len != 1) {
                            valid = false;
                            break;
                        }
                        const truth = truthOf(func, defs, edge.args[0]) orelse {
                            valid = false;
                            break;
                        };
                        switch (truth) {
                            .value => |cond| {
                                if (cond >= func.vregs.len) {
                                    valid = false;
                                    break;
                                }
                                const cond_ty = func.vregs[cond].ty;
                                if (cond_ty.kind != .int or cond_ty.bits != 1) {
                                    valid = false;
                                    break;
                                }
                            },
                            .constant => {},
                        }
                        try preds.append(arena, .{
                            .block = @intCast(block_index),
                            .slot = .br,
                            .edge = edge,
                            .truth = truth,
                        });
                    },
                    else => {},
                },
                .brif => switch (block_term.extra) {
                    .brif => |block_info| {
                        const edges = [_]struct { slot: EdgeSlot, edge: mir.Edge }{
                            .{ .slot = .then_edge, .edge = block_info.then_edge },
                            .{ .slot = .else_edge, .edge = block_info.else_edge },
                        };
                        for (edges) |item| {
                            if (item.edge.target != join_index) continue;
                            if (item.edge.args.len != 1) {
                                valid = false;
                                break;
                            }
                            const truth = truthOf(func, defs, item.edge.args[0]) orelse {
                                valid = false;
                                break;
                            };
                            switch (truth) {
                                .constant => {},
                                .value => {
                                    valid = false;
                                    break;
                                },
                            }
                            try preds.append(arena, .{
                                .block = @intCast(block_index),
                                .slot = item.slot,
                                .edge = item.edge,
                                .truth = truth,
                            });
                        }
                    },
                    else => {},
                },
                else => {},
            }
            if (!valid) break;
        }
        if (!valid) continue;
        if (preds.items.len == 0) continue;

        var external_use = false;
        for (func.blocks, 0..) |block, block_index| {
            if (block_index == join_index) continue;
            for (block.insts) |inst| {
                for (inst.operands) |operand| {
                    if (operand == param) external_use = true;
                }
                if (inst.addr_index) |index| {
                    if (index == param) external_use = true;
                }
                switch (inst.extra) {
                    .call => |target| switch (target) {
                        .indirect => |callee| if (callee == param) {
                            external_use = true;
                        },
                        .symbol => {},
                    },
                    .edge => |edge| {
                        for (edge.args) |arg| {
                            if (arg == param) external_use = true;
                        }
                    },
                    .brif => |brinfo| {
                        for (brinfo.then_edge.args) |arg| {
                            if (arg == param) external_use = true;
                        }
                        for (brinfo.else_edge.args) |arg| {
                            if (arg == param) external_use = true;
                        }
                    },
                    else => {},
                }
            }
        }
        if (external_use) continue;

        for (preds.items) |pred| {
            const replacement = pred.edge.args[0];
            const take_then = switch (pred.truth) {
                .constant => |value| if (invert) !value else value,
                .value => !invert,
            };
            const chosen_raw = if (take_then) info.then_edge else info.else_edge;
            const other_raw = if (take_then) info.else_edge else info.then_edge;
            const chosen = try selectedEdge(arena, chosen_raw, param, replacement);
            const other = try selectedEdge(arena, other_raw, param, replacement);

            var block = &func.blocks[pred.block];
            const block_term = &block.insts[block.insts.len - 1];
            switch (pred.slot) {
                .br => {
                    switch (pred.truth) {
                        .constant => {
                            block_term.extra = .{ .edge = chosen };
                        },
                        .value => |cond| {
                            const operands = try arena.alloc(mir.VReg, 1);
                            operands[0] = cond;
                            block_term.op = .brif;
                            block_term.ty = .{};
                            block_term.operands = operands;
                            block_term.extra = .{ .brif = .{
                                .then_edge = chosen,
                                .else_edge = other,
                            } };
                        },
                    }
                },
                .then_edge, .else_edge => {
                    var block_info = switch (block_term.extra) {
                        .brif => |b| b,
                        else => continue,
                    };
                    if (pred.slot == .then_edge) {
                        block_info.then_edge = chosen;
                    } else {
                        block_info.else_edge = chosen;
                    }
                    block_term.extra = .{ .brif = block_info };
                },
            }
        }

        const removed = try arena.alloc(bool, func.blocks.len);
        @memset(removed, false);
        removed[join_index] = true;
        try removeBlocks(arena, func, removed);
        return true;
    }
    return false;
}

pub fn simplify(arena: std.mem.Allocator, func: *mir.Function) !void {
    while (try simplifyDiamond(arena, func)) {}
    while (try mergeBlockPair(arena, func)) {}
    while (try threadBoolJoin(arena, func)) {}
    while (try mergeBlockPair(arena, func)) {}
}
