const encode = @import("riscv64_gen");
const jump_table = @import("../../../mir/jump_table.zig");

const R = encode.Regs;

// NOTE: from the `auipc` below to the first entry.
const table_distance = 24;

pub fn emit(ctx: anytype, table: jump_table.Table) !void {
    const labels = try ctx.arena.alloc(u32, table.leaves.len);
    for (table.leaves, labels) |edge, *label| {
        label.* = if (try ctx.edgeHasCopies(edge)) try ctx.newLabel() else ctx.jump_targets[edge.target];
    }

    // NOTE: t0 and t1 are never allocated.
    try ctx.loadRaw(table.selector, R.t0);
    if (table.bits < 64) {
        try ctx.loadImm(R.t1, (@as(u64, 1) << @intCast(table.bits)) - 1);
        try encode.encode_AND(ctx.enc, R.t0, R.t0, R.t1);
    }
    if (table.low != 0) {
        try ctx.loadImm(R.t1, table.low);
        try encode.encode_SUB(ctx.enc, R.t0, R.t0, R.t1);
    }
    // NOTE: a jump reaches further than a branch, so the range check skips over one.
    try ctx.loadImm(R.t1, table.entries.len);
    try encode.encode_BLTU(ctx.enc, R.t0, R.t1, 8);
    try ctx.emitJmp(labels[0]);

    try encode.encode_AUIPC(ctx.enc, R.t1, 0);
    try encode.encode_SLLI(ctx.enc, R.t0, R.t0, 2);
    try encode.encode_ADD(ctx.enc, R.t1, R.t1, R.t0);
    try encode.encode_LW(ctx.enc, R.t0, R.t1, table_distance);
    try encode.encode_ADD(ctx.enc, R.t0, R.t0, R.t1);
    try encode.encode_JALR(ctx.enc, R.zero, R.t0, table_distance);

    // NOTE: each entry counts from its own address.
    for (table.entries) |leaf| {
        try ctx.emitTableEntry(labels[leaf]);
    }

    for (table.leaves, labels) |edge, label| {
        if (label == ctx.jump_targets[edge.target]) continue;
        try ctx.bindLabel(label);
        try ctx.emitEdgeCopies(edge);
        try ctx.emitJmp(ctx.jump_targets[edge.target]);
    }
}
