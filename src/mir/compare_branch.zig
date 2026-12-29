const mir = @import("mod.zig");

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
        switch (inst.op) {
            .const_int, .const_null => continue,
            else => {
                if (inst.op != user or inst.operands.len == 0 or inst.operands[0] != dst) return null;
                return position;
            },
        }
    }

    return null;
}
