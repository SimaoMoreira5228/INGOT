const encode = @import("x86_64_gen");
const jump_table = @import("../../../mir/jump_table.zig");

// NOTE: `rcx` may hold a value, so it is kept in a vector register nothing is allocated to meanwhile.
const rcx_save: u8 = 7;

// NOTE: leaves the selector, zero extended and rebased, in rax.
fn loadIndex(ctx: anytype, table: jump_table.Table) !void {
    try ctx.loadRaw(table.selector, .rax);
    if (table.bits < 32) {
        try encode.encode_AND32ri32(ctx.enc, .rax, @intCast((@as(u32, 1) << @intCast(table.bits)) - 1));
    } else if (table.bits == 32) {
        try encode.encode_MOV32rr(ctx.enc, .rax, .rax);
    }
    if (table.low != 0) {
        try encode.encode_MOVQGprXmm64(ctx.enc, rcx_save, .rcx);
        try encode.encode_MOV64ri(ctx.enc, .rcx, table.low);
        try encode.encode_SUB64rr(ctx.enc, .rax, .rcx);
        try encode.encode_MOVQXmmGpr64(ctx.enc, .rcx, rcx_save);
    }
}

pub fn emit(ctx: anytype, table: jump_table.Table) !void {
    const labels = try ctx.arena.alloc(u32, table.leaves.len);
    for (table.leaves, labels) |edge, *label| {
        label.* = if (try ctx.edgeHasCopies(edge)) try ctx.newLabel() else ctx.jump_targets[edge.target];
    }
    const start = try ctx.newLabel();

    try loadIndex(ctx, table);
    try encode.encode_CMP64ri32(ctx.enc, .rax, @intCast(table.entries.len - 1));
    try ctx.emitJcc(.a, labels[0]);
    try encode.encode_MOVQGprXmm64(ctx.enc, rcx_save, .rcx);
    try encode.encode_LEA64rip(ctx.enc, .rcx, 0);
    try ctx.addFixup(ctx.enc.len() - 4, start, null);
    try encode.encode_MOV32rm(ctx.enc, .rax, .{ .base = .rcx, .index = .rax, .scale = 4 });
    try encode.encode_MOVSXD64(ctx.enc, .rax, .rax);
    try encode.encode_ADD64rr(ctx.enc, .rax, .rcx);
    try encode.encode_MOVQXmmGpr64(ctx.enc, .rcx, rcx_save);
    try encode.encode_JMP64r(ctx.enc, .rax);

    try ctx.bindLabel(start);
    const base = ctx.enc.len();
    for (table.entries) |leaf| {
        try ctx.enc.code.appendNTimes(ctx.enc.gpa, 0, 4);
        try ctx.addFixup(ctx.enc.len() - 4, labels[leaf], base);
    }

    for (table.leaves, labels) |edge, label| {
        if (label == ctx.jump_targets[edge.target]) continue;
        try ctx.bindLabel(label);
        try ctx.emitEdgeCopies(edge);
        try ctx.emitJmp(ctx.jump_targets[edge.target]);
    }
}
