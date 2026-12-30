const std = @import("std");
const mir = @import("../../mir/mod.zig");

const Split = struct {
    from: u32,
    to: u32,
    block: u32,
};

// NOTE: what the spiller adds to the edges into a join: an argument on each, and a block of its own for
// one that needs a reload while its source branches two ways.
pub const Edges = struct {
    arena: std.mem.Allocator,
    func: *mir.Function,
    splits: std.ArrayList(Split) = .empty,

    fn sourceOf(self: *const Edges, from: u32, to: u32) u32 {
        for (self.splits.items) |split| {
            if (split.from == from and split.to == to) return split.block;
        }
        return from;
    }

    pub fn addParam(self: *Edges, block: u32, param: mir.VReg) !void {
        const target = &self.func.blocks[block];
        target.params = try std.mem.concat(self.arena, mir.VReg, &.{ target.params, &.{param} });
    }

    // NOTE: returns the block whose end only the edge from `from` to `to` runs through.
    pub fn own(self: *Edges, from: u32, to: u32) !u32 {
        const source = self.sourceOf(from, to);
        const insts = self.func.blocks[source].insts;
        const terminator = insts[insts.len - 1];
        if (terminator.op == .br) return source;

        const added: u32 = @intCast(self.func.blocks.len);
        const rebuilt = try self.arena.dupe(mir.Inst, insts);
        const info = &rebuilt[rebuilt.len - 1].extra.brif;
        const edge = if (info.then_edge.target == to) &info.then_edge else &info.else_edge;
        const jump = mir.Inst{ .op = .br, .extra = .{ .edge = edge.* }, .source_loc = terminator.source_loc };
        edge.* = .{ .target = added, .args = &.{} };

        const blocks = try self.arena.alloc(mir.Block, added + 1);
        @memcpy(blocks[0..added], self.func.blocks);
        blocks[source].insts = rebuilt;
        blocks[added] = .{ .params = &.{}, .insts = try self.arena.dupe(mir.Inst, &.{jump}) };
        self.func.blocks = blocks;

        try self.splits.append(self.arena, .{ .from = from, .to = to, .block = added });
        return added;
    }

    pub fn pass(self: *Edges, from: u32, to: u32, argument: mir.VReg) !void {
        const source = self.sourceOf(from, to);
        const insts = try self.arena.dupe(mir.Inst, self.func.blocks[source].insts);
        switch (insts[insts.len - 1].extra) {
            .edge => |*edge| try self.append(edge, argument),
            .brif => |*info| {
                if (info.then_edge.target == to) try self.append(&info.then_edge, argument);
                if (info.else_edge.target == to) try self.append(&info.else_edge, argument);
            },
            else => return error.InvalidBlock,
        }
        self.func.blocks[source].insts = insts;
    }

    fn append(self: *Edges, edge: *mir.Edge, argument: mir.VReg) !void {
        edge.args = try std.mem.concat(self.arena, mir.VReg, &.{ edge.args, &.{argument} });
    }

    // NOTE: the analysed block each block stands for, which for a split edge is the one it left.
    pub fn origins(self: *const Edges) ![]const u32 {
        const result = try self.arena.alloc(u32, self.func.blocks.len);
        for (result, 0..) |*origin, block| origin.* = @intCast(block);
        for (self.splits.items) |split| result[split.block] = split.from;
        return result;
    }
};
