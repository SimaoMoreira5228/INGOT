const std = @import("std");
const mir = @import("../mod.zig");
const regalloc = @import("../../regalloc/mod.zig");
const frame_mod = @import("layout.zig");
const target = @import("../target.zig");
const edges = @import("../edges.zig");
const layout = @import("../layout.zig");

pub const Plan = struct {
    frameless: bool = false,
    prologue_block: ?u32 = null,
    fast: []const bool = &.{},

    pub fn isFast(self: Plan, block: u32) bool {
        if (self.frameless) return true;
        if (block >= self.fast.len) return false;
        return self.fast[block];
    }
};

fn containsId(ids: []const u8, id: u8) bool {
    for (ids) |candidate| {
        if (candidate == id) return true;
    }
    return false;
}

fn hasCall(func: *const mir.Function) bool {
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op.isCallLike()) return true;
        }
    }
    return false;
}

fn hasAlloca(func: *const mir.Function) bool {
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op == .alloca) return true;
        }
    }
    return false;
}

fn anyCalleeUsed(alloc: *const regalloc.Alloc) bool {
    for (alloc.callee_used) |used| {
        if (used) return true;
    }
    for (alloc.callee_fpr_used) |used| {
        if (used) return true;
    }
    return false;
}

fn anyParamSlot(func: *const mir.Function, alloc: *const regalloc.Alloc) bool {
    for (func.params) |vreg| {
        if (vreg >= alloc.locations.len) return true;
        if (alloc.locations[vreg] == .slot) return true;
    }
    return false;
}

pub fn requiresFrame(
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    frame_info: *const frame_mod.FrameInfo,
) bool {
    if (frame_info.frame_size > 0) return true;
    if (frame_info.scratch_disp != frame_mod.no_disp) return true;
    if (hasCall(func)) return true;
    if (hasAlloca(func)) return true;
    if (anyCalleeUsed(alloc)) return true;
    if (anyParamSlot(func, alloc)) return true;
    return false;
}

fn paramsHoistable(
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    config: *const target.Config,
) bool {
    for (func.params) |vreg| {
        if (vreg >= alloc.locations.len) return false;
        switch (alloc.locations[vreg]) {
            .gpr => |id| {
                if (containsId(config.callee_gprs, id)) return false;
            },
            .fpr => |id| {
                if (containsId(config.callee_fprs, id)) return false;
            },
            .slot => return false,
            .unused => {},
        }
    }
    return true;
}

fn safeVreg(
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    config: *const target.Config,
    vreg: mir.VReg,
) bool {
    if (vreg >= alloc.locations.len) return false;
    if (vreg < func.vregs.len and func.vregs[vreg].ty.isWide()) return false;
    return switch (alloc.locations[vreg]) {
        .gpr => |id| !containsId(config.callee_gprs, id),
        .fpr => |id| !containsId(config.callee_fprs, id),
        .slot => false,
        .unused => true,
    };
}

fn instSafe(
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    config: *const target.Config,
    inst: mir.Inst,
) bool {
    if (inst.op.isCallLike() or inst.op == .alloca) return false;
    if (inst.ty.isWide()) return false;
    if (inst.dst) |dst| {
        if (!safeVreg(func, alloc, config, dst)) return false;
    }
    for (inst.operands) |operand| {
        if (!safeVreg(func, alloc, config, operand)) return false;
    }
    if (inst.addr_index) |index| {
        if (!safeVreg(func, alloc, config, index)) return false;
    }
    return true;
}

fn blockSafe(
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    config: *const target.Config,
    block_index: u32,
) bool {
    if (block_index >= func.blocks.len) return false;
    const block = &func.blocks[block_index];
    for (block.params) |param| {
        if (!safeVreg(func, alloc, config, param)) return false;
    }
    for (block.insts) |inst| {
        if (!instSafe(func, alloc, config, inst)) return false;
    }
    return true;
}

fn edgeArgsSafe(
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    config: *const target.Config,
    edge: mir.Edge,
) bool {
    if (edge.target >= func.blocks.len) return false;
    const target_block = &func.blocks[edge.target];
    if (edge.args.len != target_block.params.len) return false;
    for (edge.args) |arg| {
        if (!safeVreg(func, alloc, config, arg)) return false;
    }
    for (target_block.params) |param| {
        if (!safeVreg(func, alloc, config, param)) return false;
    }
    return true;
}

fn edgeTo(info: mir.BrIfInfo, block: u32) ?mir.Edge {
    if (info.then_edge.target == block) return info.then_edge;
    if (info.else_edge.target == block) return info.else_edge;
    return null;
}

fn tryCandidate(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    frame_info: *const frame_mod.FrameInfo,
    config: *const target.Config,
    preds: []const u32,
    info: mir.BrIfInfo,
    fast_block: u32,
    slow_block: u32,
) !?Plan {
    const entry = func.entry;

    if (fast_block >= func.blocks.len) return null;
    if (slow_block >= func.blocks.len) return null;
    if (fast_block == entry or slow_block == entry) return null;
    if (fast_block == slow_block) return null;
    if (preds[fast_block] != 1 or preds[slow_block] != 1) return null;
    if (!blockSafe(func, alloc, config, entry)) return null;
    if (!blockSafe(func, alloc, config, fast_block)) return null;

    const fast_block_info = &func.blocks[fast_block];
    if (fast_block_info.insts.len == 0) return null;
    const term = fast_block_info.insts[fast_block_info.insts.len - 1];
    if (term.op != .ret) return null;

    const fast_edge = edgeTo(info, fast_block) orelse return null;
    const slow_edge = edgeTo(info, slow_block) orelse return null;
    if (!edgeArgsSafe(func, alloc, config, fast_edge)) return null;

    const slow_copies = try edges.edgeHasCopies(func, alloc, frame_info.value_disp, slow_edge);
    if (slow_copies) return null;

    const fast_copies = try edges.edgeHasCopies(func, alloc, frame_info.value_disp, fast_edge);
    if (fast_copies and frame_info.temp_disp.len != 0) return null;

    const fast = try arena.alloc(bool, func.blocks.len);
    @memset(fast, false);
    fast[entry] = true;
    fast[fast_block] = true;

    return .{
        .frameless = false,
        .prologue_block = slow_block,
        .fast = fast,
    };
}

fn findShrink(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    frame_info: *const frame_mod.FrameInfo,
    config: *const target.Config,
) !?Plan {
    const entry = func.entry;
    if (entry >= func.blocks.len) return null;
    const entry_block = &func.blocks[entry];
    if (entry_block.insts.len == 0) return null;

    const term = entry_block.insts[entry_block.insts.len - 1];
    if (term.op != .brif) return null;
    const info = switch (term.extra) {
        .brif => |branch| branch,
        else => return null,
    };
    const then_target = info.then_edge.target;
    const else_target = info.else_edge.target;
    if (then_target == else_target) return null;

    const preds = try arena.alloc(u32, func.blocks.len);
    @memset(preds, 0);
    for (func.blocks) |block| {
        if (block.insts.len == 0) continue;
        const block_term = block.insts[block.insts.len - 1];
        switch (block_term.op) {
            .br => switch (block_term.extra) {
                .edge => |edge| {
                    if (edge.target < preds.len) preds[edge.target] += 1;
                },
                else => {},
            },
            .brif => switch (block_term.extra) {
                .brif => |branch| {
                    if (branch.then_edge.target < preds.len) preds[branch.then_edge.target] += 1;
                    if (branch.else_edge.target < preds.len) preds[branch.else_edge.target] += 1;
                },
                else => {},
            },
            else => {},
        }
    }
    if (preds[entry] != 0) return null;

    if (try tryCandidate(
        arena,
        func,
        alloc,
        frame_info,
        config,
        preds,
        info,
        then_target,
        else_target,
    )) |plan| {
        return plan;
    }

    return try tryCandidate(
        arena,
        func,
        alloc,
        frame_info,
        config,
        preds,
        info,
        else_target,
        then_target,
    );
}

pub fn analyze(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    frame_info: *const frame_mod.FrameInfo,
    config: *const target.Config,
) !Plan {
    if (!requiresFrame(func, alloc, frame_info)) {
        return .{ .frameless = true };
    }
    if (!paramsHoistable(func, alloc, config)) return .{};
    if (try findShrink(arena, func, alloc, frame_info, config)) |plan| {
        return plan;
    }
    return .{};
}

pub fn blockOrder(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    plan: *const Plan,
) ![]u32 {
    const base = try layout.blockOrder(arena, func);
    const prologue_block = plan.prologue_block orelse return base;

    const order = try arena.alloc(u32, base.len);
    var length: usize = 0;
    order[length] = func.entry;
    length += 1;

    for (base) |block| {
        if (block == func.entry or block == prologue_block) continue;
        if (!plan.isFast(block)) continue;
        order[length] = block;
        length += 1;
    }
    order[length] = prologue_block;
    length += 1;
    for (base) |block| {
        if (block == func.entry or block == prologue_block) continue;
        if (plan.isFast(block)) continue;
        order[length] = block;
        length += 1;
    }

    return order[0..length];
}
