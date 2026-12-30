const std = @import("std");
const mir = @import("../mod.zig");
const mir_flow = @import("../flow.zig");

const EarlyReturn = struct {
    arm: enum { then, otherwise },
    // NOTE: the block that only returns, reached through `args`.
    exit: u32,
    args: []const mir.VReg,
    rest: u32,
};

const Renaming = struct {
    arena: std.mem.Allocator,
    names: []const mir.VReg,

    fn name(self: Renaming, vreg: mir.VReg) mir.VReg {
        return if (vreg < self.names.len) self.names[vreg] else vreg;
    }

    fn each(self: Renaming, operands: []const mir.VReg) ![]const mir.VReg {
        const renamed = try self.arena.dupe(mir.VReg, operands);
        for (renamed) |*operand| operand.* = self.name(operand.*);
        return renamed;
    }

    fn edge(self: Renaming, taken: mir.Edge) !mir.Edge {
        return .{ .target = taken.target, .args = try self.each(taken.args) };
    }

    fn apply(self: Renaming, inst: *mir.Inst) !void {
        inst.operands = try self.each(inst.operands);
        if (inst.addr_index) |index| inst.addr_index = self.name(index);
        switch (inst.extra) {
            .call => |target| if (target == .indirect) {
                inst.extra = .{ .call = .{ .indirect = self.name(target.indirect) } };
            },
            .edge => |taken| inst.extra = .{ .edge = try self.edge(taken) },
            .brif => |info| inst.extra = .{ .brif = .{
                .then_edge = try self.edge(info.then_edge),
                .else_edge = try self.edge(info.else_edge),
            } },
            else => {},
        }
    }
};

const UsedSink = struct {
    used: []bool,

    pub fn use(self: *UsedSink, vreg: mir.VReg) error{}!void {
        if (vreg < self.used.len) self.used[vreg] = true;
    }
};

fn terminatorOf(block: mir.Block) ?mir.Inst {
    return if (block.insts.len == 0) null else block.insts[block.insts.len - 1];
}

fn predecessorCount(func: *const mir.Function, wanted: u32) usize {
    var count: usize = 0;
    for (func.blocks) |block| {
        const terminator = terminatorOf(block) orelse continue;
        switch (terminator.extra) {
            .edge => |edge| count += @intFromBool(edge.target == wanted),
            .brif => |info| {
                count += @intFromBool(info.then_edge.target == wanted);
                count += @intFromBool(info.else_edge.target == wanted);
            },
            else => {},
        }
    }
    return count;
}

fn returnsAtOnce(block: mir.Block) bool {
    const terminator = terminatorOf(block) orelse return false;
    if (terminator.op != .ret) return false;
    for (block.insts[0 .. block.insts.len - 1]) |inst| {
        if (!inst.isCheapToRebuild()) return false;
    }
    return true;
}

fn callsSomething(block: mir.Block) bool {
    for (block.insts) |inst| {
        if (inst.op.isCallLike() or inst.op == .alloca) return true;
    }
    return false;
}

fn find(func: *const mir.Function) ?EarlyReturn {
    const entry = func.blocks[func.entry];
    if (callsSomething(entry)) return null;
    const branch = terminatorOf(entry) orelse return null;
    if (branch.op != .brif) return null;
    const info = branch.extra.brif;

    for ([_]mir.Edge{ info.then_edge, info.else_edge }, [_]mir.Edge{ info.else_edge, info.then_edge }, 0..) |early, late, arm| {
        if (early.target == late.target or predecessorCount(func, late.target) != 1) continue;
        if (!returnsAtOnce(func.blocks[early.target])) continue;
        return .{
            .arm = if (arm == 0) .then else .otherwise,
            .exit = early.target,
            .args = early.args,
            .rest = late.target,
        };
    }
    return null;
}

fn newVReg(arena: std.mem.Allocator, vregs: *std.ArrayList(mir.VRegInfo), of: mir.VReg, block: u32) !mir.VReg {
    const fresh: mir.VReg = @intCast(vregs.items.len);
    var info = vregs.items[of];
    info.def_block = block;
    info.param = .none;
    try vregs.append(arena, info);
    return fresh;
}

// NOTE: a copy of the returning block that only the entry reaches, so that it can run without a frame.
fn ownExit(arena: std.mem.Allocator, func: *mir.Function, vregs: *std.ArrayList(mir.VRegInfo), found: EarlyReturn) !u32 {
    const exit = func.blocks[found.exit];
    const id: u32 = @intCast(func.blocks.len);

    const names = try arena.alloc(mir.VReg, vregs.items.len);
    for (names, 0..) |*name, vreg| name.* = @intCast(vreg);
    for (exit.params, found.args) |param, arg| names[param] = arg;

    const insts = try arena.dupe(mir.Inst, exit.insts);
    for (insts) |*inst| {
        const renaming = Renaming{ .arena = arena, .names = names };
        try renaming.apply(inst);
        if (inst.dst) |dst| {
            const fresh = try newVReg(arena, vregs, dst, id);
            names[dst] = fresh;
            inst.dst = fresh;
        }
    }

    const blocks = try arena.alloc(mir.Block, func.blocks.len + 1);
    @memcpy(blocks[0..func.blocks.len], func.blocks);
    blocks[id] = .{ .params = &.{}, .insts = insts };
    func.blocks = blocks;
    return id;
}

// NOTE: what the entry hands to the rest of the function is copied at its start, so that the entry and
// the early return leave it where it is and need no register that has to be saved.
pub fn isolate(arena: std.mem.Allocator, func: *mir.Function) !void {
    if (func.gc_strategy != null or func.variadic or func.hasInlineAsm()) return;
    if (predecessorCount(func, func.entry) != 0) return;
    const found = find(func) orelse return;

    var calls = false;
    for (func.blocks, 0..) |block, index| {
        if (index != func.entry) calls = calls or callsSomething(block);
    }
    if (!calls) return;

    var vregs: std.ArrayList(mir.VRegInfo) = .fromOwnedSlice(try arena.dupe(mir.VRegInfo, func.vregs));
    var exit = found.exit;
    if (predecessorCount(func, exit) != 1 or func.blocks[exit].params.len != 0) {
        exit = try ownExit(arena, func, &vregs, found);
        const insts = try arena.dupe(mir.Inst, func.blocks[func.entry].insts);
        const info = &insts[insts.len - 1].extra.brif;
        const edge = if (found.arm == .then) &info.then_edge else &info.else_edge;
        edge.* = .{ .target = exit, .args = &.{} };
        func.blocks[func.entry].insts = insts;
        func.vregs = vregs.items;
    }

    const used = try arena.alloc(bool, vregs.items.len);
    @memset(used, false);
    var sink = UsedSink{ .used = used };
    for (func.blocks, 0..) |block, index| {
        if (index == func.entry or index == exit) continue;
        for (block.insts) |inst| try mir_flow.visitUses(inst, .{}, &sink);
    }

    var handed: std.ArrayList(mir.VReg) = .empty;
    for (func.params) |param| {
        if (used[param]) try handed.append(arena, param);
    }
    for (func.blocks[func.entry].insts) |inst| {
        const dst = inst.dst orelse continue;
        if (used[dst]) try handed.append(arena, dst);
    }
    if (handed.items.len == 0) return;

    const names = try arena.alloc(mir.VReg, vregs.items.len);
    for (names, 0..) |*name, vreg| name.* = @intCast(vreg);
    var copies: std.ArrayList(mir.Inst) = .empty;
    for (handed.items) |value| {
        const copy = try newVReg(arena, &vregs, value, found.rest);
        names[value] = copy;
        const source = try arena.dupe(mir.VReg, &.{value});
        try copies.append(arena, .{ .op = .mov, .dst = copy, .ty = vregs.items[value].ty, .operands = source });
    }
    func.vregs = vregs.items;

    const renaming = Renaming{ .arena = arena, .names = names };
    for (func.blocks, 0..) |*block, index| {
        if (index == func.entry or index == exit) continue;
        const insts = try arena.dupe(mir.Inst, block.insts);
        for (insts) |*inst| try renaming.apply(inst);
        block.insts = insts;
    }
    const rest = &func.blocks[found.rest];
    rest.insts = try std.mem.concat(arena, mir.Inst, &.{ copies.items, rest.insts });

    // NOTE: a debugger follows each value by its copy, which holds it in all but the first few instructions.
    const described = try arena.dupe(mir.VReg, func.value_vregs);
    for (described) |*vreg| vreg.* = renaming.name(vreg.*);
    func.value_vregs = described;
}
