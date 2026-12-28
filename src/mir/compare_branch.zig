const mir = @import("mod.zig");

// NOTE: constants may sit between a compare and its branch, and must then be emitted without touching the flags.
pub fn find(insts: []const mir.Inst, index: usize) ?usize {
    const compare = insts[index];
    const dst = compare.dst orelse return null;

    for (insts[index + 1 ..], index + 1..) |inst, position| {
        switch (inst.op) {
            .const_int, .const_null => continue,
            .brif => {
                if (inst.operands.len == 0 or inst.operands[0] != dst) return null;
                return position;
            },
            else => return null,
        }
    }

    return null;
}
