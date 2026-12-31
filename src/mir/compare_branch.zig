const std = @import("std");
const mir = @import("mod.zig");
const mir_analysis = @import("analysis.zig");
const mir_flow = @import("flow.zig");

// NOTE: brings each compare next to the branch or select that reads it, and the `and` it compares with
// zero next to the compare, so that the flags can pass from one to the other.
pub fn sink(arena: std.mem.Allocator, func: *mir.Function) !void {
    const uses = try mir_analysis.computeUseCounts(arena, func);
    for (func.blocks) |block| {
        sinkOverflow(block.insts, uses);
        var index = block.insts.len;
        while (index > 0) {
            index -= 1;
            const user = block.insts[index];
            const wanted: mir.Op = switch (user.op) {
                .brif, .select => .icmp,
                .icmp => .and_,
                else => continue,
            };
            if (user.operands.len == 0 or uses[user.operands[0]] != 1) continue;
            const from = definitionOf(block.insts[0..index], user.operands[0]) orelse continue;
            const found = block.insts[from].op;
            if (found != wanted and !(user.op != .icmp and found == .fcmp)) continue;
            std.mem.rotate(mir.Inst, block.insts[from..index], 1);
        }
    }
}

// NOTE: arithmetic and its `overflow` move as one, down to the first instruction reading either.
fn sinkOverflow(insts: []mir.Inst, uses: []const u32) void {
    var index = insts.len;
    while (index > 1) {
        index -= 1;
        if (insts[index].op != .overflow) continue;
        const flag = insts[index].dst.?;
        const result = insts[index - 1].dst.?;
        if (uses[flag] != 1) continue;

        var reader = Reads{ .result = result, .flag = flag };
        var end = index + 1;
        while (end < insts.len) : (end += 1) {
            mir_flow.visitUses(insts[end], .{}, &reader) catch unreachable;
            if (reader.found) break;
        }
        if (end == index + 1 or end == insts.len) continue;
        std.mem.rotate(mir.Inst, insts[index - 1 .. end], 2);
    }
}

const Reads = struct {
    result: mir.VReg,
    flag: mir.VReg,
    found: bool = false,

    pub fn use(self: *Reads, vreg: mir.VReg) error{}!void {
        if (vreg == self.result or vreg == self.flag) self.found = true;
    }
};

fn definitionOf(insts: []const mir.Inst, vreg: mir.VReg) ?usize {
    var index = insts.len;
    while (index > 0) {
        index -= 1;
        if (insts[index].dst == vreg) return index;
    }
    return null;
}

// NOTE: constants may sit between a compare and its user, and must then be emitted without touching the flags.
pub fn find(insts: []const mir.Inst, index: usize) ?usize {
    return findUser(insts, index, .brif);
}

pub fn findSelect(insts: []const mir.Inst, index: usize) ?usize {
    return findUser(insts, index, .select);
}

fn findUser(insts: []const mir.Inst, index: usize, user: mir.Op) ?usize {
    const compare = insts[index];
    const dst = compare.dst orelse return null;

    for (insts[index + 1 ..], index + 1..) |inst, position| {
        // NOTE: a spill or a reload between the two leaves the flags as they are.
        if (inst.isCheapToRebuild() or inst.op == .mov) continue;
        if (inst.op != user or inst.operands.len == 0 or inst.operands[0] != dst) return null;
        return position;
    }

    return null;
}
