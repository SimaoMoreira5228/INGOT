const encode = @import("aarch64_gen");
const jump_table = @import("../../../mir/jump_table.zig");
const move_imm = @import("../move_imm.zig");

const R = encode.Regs;

pub fn emit(ctx: anytype, table: jump_table.Table) !void {
    const labels = try ctx.arena.alloc(u32, table.leaves.len);
    for (table.leaves, labels) |edge, *label| {
        label.* = if (try ctx.edgeHasCopies(edge)) try ctx.newLabel() else ctx.jump_targets[edge.target];
    }

    // NOTE: x16 and x17 are never allocated.
    try ctx.loadRaw(table.selector, R.x16);
    if (table.bits < 64) {
        try move_imm.emit(ctx.enc, R.x17, (@as(u64, 1) << @intCast(table.bits)) - 1);
        try encode.encode_AND64rr(ctx.enc, R.x16, R.x16, R.x17);
    }
    if (table.low != 0) {
        try move_imm.emit(ctx.enc, R.x17, table.low);
        try encode.encode_SUB64rr(ctx.enc, R.x16, R.x16, R.x17);
    }
    try move_imm.emit(ctx.enc, R.x17, table.entries.len - 1);
    try encode.encode_CMP64rr(ctx.enc, R.x16, R.x17);
    try ctx.emitBcc(.hi, labels[0]);

    // NOTE: the table starts 28 bytes past this instruction.
    try encode.encode_ADR28(ctx.enc, R.x17);
    try encode.encode_ADD64rr(ctx.enc, R.x16, R.x16, R.x16);
    try encode.encode_ADD64rr(ctx.enc, R.x16, R.x16, R.x16);
    try encode.encode_ADD64rr(ctx.enc, R.x17, R.x17, R.x16);
    try encode.encode_LDRSWrt(ctx.enc, R.x16, R.x17, 0);
    try encode.encode_ADD64rr(ctx.enc, R.x16, R.x17, R.x16);
    try encode.encode_BR(ctx.enc, R.x16);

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
