const std = @import("std");
const mir = @import("mod.zig");
const cfg = @import("cfg.zig");
const removeBlocks = cfg.removeBlocks;

pub const DefRef = struct {
    block: u32,
    index: u32,
};

pub const EdgeSlot = enum {
    br,
    then_edge,
    else_edge,
};

pub const Truth = union(enum) {
    constant: bool,
    value: mir.VReg,
};

pub const PredEdge = struct {
    block: u32,
    slot: EdgeSlot,
    edge: mir.Edge,
    truth: Truth,
};

pub fn collectDefs(arena: std.mem.Allocator, func: *const mir.Function) ![]?DefRef {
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

pub fn truthOf(func: *const mir.Function, defs: []const ?DefRef, arg: mir.VReg) ?Truth {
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

pub fn substituteParamArg(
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

pub fn selectedEdge(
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

const no_block: u32 = std.math.maxInt(u32);
const many_blocks: u32 = std.math.maxInt(u32) - 1;

// NOTE: for each register, the one block that reads it, if there is only one.
const Readers = struct {
    blocks: []u32,

    fn note(self: Readers, block: u32, values: []const mir.VReg) void {
        for (values) |value| {
            if (value >= self.blocks.len) continue;
            const reader = &self.blocks[value];
            if (reader.* == no_block) reader.* = block else if (reader.* != block) reader.* = many_blocks;
        }
    }

    fn outside(self: Readers, home: u32, value: mir.VReg) bool {
        return self.blocks[value] != no_block and self.blocks[value] != home;
    }

    fn collect(arena: std.mem.Allocator, func: *const mir.Function) !Readers {
        const self = Readers{ .blocks = try arena.alloc(u32, func.vregs.len) };
        @memset(self.blocks, no_block);
        for (func.blocks, 0..) |block, index| {
            const at: u32 = @intCast(index);
            for (block.insts) |inst| {
                self.note(at, inst.operands);
                if (inst.addr_index) |value| self.note(at, &.{value});
                switch (inst.extra) {
                    .call => |target| switch (target) {
                        .indirect => |callee| self.note(at, &.{callee}),
                        .symbol => {},
                    },
                    .edge => |edge| self.note(at, edge.args),
                    .brif => |info| {
                        self.note(at, info.then_edge.args);
                        self.note(at, info.else_edge.args);
                    },
                    else => {},
                }
            }
        }
        return self;
    }
};

// NOTE: the blocks that jump to each block. An entry may be out of date or repeated.
fn predecessorLists(arena: std.mem.Allocator, func: *const mir.Function) ![]std.ArrayList(u32) {
    const lists = try arena.alloc(std.ArrayList(u32), func.blocks.len);
    @memset(lists, .empty);
    for (func.blocks, 0..) |block, index| {
        if (block.insts.len == 0) continue;
        switch (block.insts[block.insts.len - 1].extra) {
            .edge => |edge| try addPredecessor(arena, lists, edge.target, @intCast(index)),
            .brif => |info| {
                try addPredecessor(arena, lists, info.then_edge.target, @intCast(index));
                try addPredecessor(arena, lists, info.else_edge.target, @intCast(index));
            },
            else => {},
        }
    }
    return lists;
}

fn addPredecessor(arena: std.mem.Allocator, lists: []std.ArrayList(u32), target: u32, from: u32) !void {
    if (target >= lists.len) return error.InvalidBlock;
    try lists[target].append(arena, from);
}

pub fn threadBoolJoins(arena: std.mem.Allocator, func: *mir.Function) !bool {
    if (func.blocks.len < 2) return false;
    const defs = try collectDefs(arena, func);
    const readers = try Readers.collect(arena, func);
    const predecessors = try predecessorLists(arena, func);
    const removed = try arena.alloc(bool, func.blocks.len);
    @memset(removed, false);
    // NOTE: the join that last looked at each block, so that a repeated predecessor counts once.
    const seen = try arena.alloc(usize, func.blocks.len);
    @memset(seen, std.math.maxInt(usize));
    var preds: std.ArrayList(PredEdge) = .empty;
    var changed = false;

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

        const home: u32 = @intCast(join_index);
        // NOTE: the block goes away, so neither its parameter nor its comparison may be read elsewhere.
        if (readers.outside(home, param) or readers.outside(home, cond_vreg)) continue;
        if (cond_vreg != param) {
            if (std.mem.findScalar(mir.VReg, info.then_edge.args, cond_vreg) != null) continue;
            if (std.mem.findScalar(mir.VReg, info.else_edge.args, cond_vreg) != null) continue;
        }

        preds.clearRetainingCapacity();
        var valid = true;
        for (predecessors[join_index].items) |block_index| {
            if (block_index == join_index or removed[block_index] or seen[block_index] == join_index) continue;
            seen[block_index] = join_index;
            const block = func.blocks[block_index];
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
                            .block = block_index,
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
                                .block = block_index,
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
            readers.note(pred.block, chosen.args);
            try addPredecessor(arena, predecessors, chosen.target, pred.block);
            if (pred.slot == .br and pred.truth == .value) {
                readers.note(pred.block, other.args);
                try addPredecessor(arena, predecessors, other.target, pred.block);
            }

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

        removed[join_index] = true;
        changed = true;
    }
    if (changed) try removeBlocks(arena, func, removed);
    return changed;
}
