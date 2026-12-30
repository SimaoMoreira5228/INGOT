const std = @import("std");
const mir = @import("../mod.zig");

const Rematerializer = struct {
    arena: std.mem.Allocator,
    source: []const ?mir.Inst,
    vregs: std.ArrayList(mir.VRegInfo),
    insts: std.ArrayList(mir.Inst) = .empty,
    block: u32 = 0,
    // NOTE: the copies still usable: a constant for the instruction it was made for, and an address, which
    // takes more to make, until the next call.
    copies: std.ArrayList([2]mir.VReg) = .empty,

    fn use(self: *Rematerializer, vreg: mir.VReg) !mir.VReg {
        if (vreg >= self.source.len) return vreg;
        const definition = self.source[vreg] orelse return vreg;
        for (self.copies.items) |copy| {
            if (copy[0] == vreg) return copy[1];
        }

        const fresh: mir.VReg = @intCast(self.vregs.items.len);
        var info = self.vregs.items[vreg];
        info.def_block = self.block;
        try self.vregs.append(self.arena, info);
        var clone = definition;
        clone.dst = fresh;
        try self.insts.append(self.arena, clone);
        try self.copies.append(self.arena, .{ vreg, fresh });
        return fresh;
    }

    fn useEach(self: *Rematerializer, operands: []const mir.VReg) ![]const mir.VReg {
        const rewritten = try self.arena.dupe(mir.VReg, operands);
        for (rewritten) |*operand| operand.* = try self.use(operand.*);
        return rewritten;
    }

    fn useEdge(self: *Rematerializer, edge: mir.Edge) !mir.Edge {
        return .{ .target = edge.target, .args = try self.useEach(edge.args) };
    }

    fn forgetConstants(self: *Rematerializer) void {
        var kept: usize = 0;
        for (self.copies.items) |copy| {
            if (self.source[copy[0]].?.op != .global_addr) continue;
            self.copies.items[kept] = copy;
            kept += 1;
        }
        self.copies.shrinkRetainingCapacity(kept);
    }

    fn rewrite(self: *Rematerializer, original: mir.Inst) !void {
        self.forgetConstants();
        var inst = original;
        inst.operands = try self.useEach(inst.operands);
        if (inst.addr_index) |index| inst.addr_index = try self.use(index);
        switch (inst.extra) {
            .call => |target| if (target == .indirect) {
                inst.extra = .{ .call = .{ .indirect = try self.use(target.indirect) } };
            },
            .edge => |edge| inst.extra = .{ .edge = try self.useEdge(edge) },
            .brif => |info| inst.extra = .{ .brif = .{
                .then_edge = try self.useEdge(info.then_edge),
                .else_edge = try self.useEdge(info.else_edge),
            } },
            else => {},
        }
        try self.insts.append(self.arena, inst);
        if (inst.op.isCallLike() or inst.op == .asm_) self.copies.clearRetainingCapacity();
    }
};

// NOTE: a constant or symbol address is cheaper to make again at each use than to keep in a register.
pub fn run(arena: std.mem.Allocator, func: *mir.Function) !void {
    const source = try arena.alloc(?mir.Inst, func.vregs.len);
    @memset(source, null);
    var found = false;
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (!inst.isCheapToRebuild()) continue;
            const dst = inst.dst orelse continue;
            source[dst] = inst;
            found = true;
        }
    }
    if (!found) return;

    var rematerializer = Rematerializer{
        .arena = arena,
        .source = source,
        .vregs = .fromOwnedSlice(try arena.dupe(mir.VRegInfo, func.vregs)),
    };
    for (func.blocks, 0..) |*block, block_index| {
        rematerializer.insts = .empty;
        rematerializer.block = @intCast(block_index);
        rematerializer.copies.clearRetainingCapacity();
        for (block.insts) |inst| {
            const defines_source = if (inst.dst) |dst| dst < source.len and source[dst] != null else false;
            if (!defines_source) try rematerializer.rewrite(inst);
        }
        block.insts = rematerializer.insts.items;
    }
    func.vregs = rematerializer.vregs.items;
}
