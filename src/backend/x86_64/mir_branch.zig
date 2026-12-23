const mir = @import("../../mir/mir.zig");
const encode = @import("x86_64_gen");
const mir_edges = @import("mir_edges.zig");

pub fn invertCondition(cond: encode.Condition) encode.Condition {
    return switch (cond) {
        .e => .ne,
        .ne => .e,
        .b => .ae,
        .ae => .b,
        .be => .a,
        .a => .be,
        .l => .ge,
        .ge => .l,
        .le => .g,
        .g => .le,
        .o => .no,
        .no => .o,
        .s => .ns,
        .ns => .s,
        .p => .np,
        .np => .p,
    };
}

pub fn emitFusedBranch(
    ctx: anytype,
    cond: encode.Condition,
    info: mir.BrIfInfo,
) !void {
    const then_label = try ctx.edgeTargetLabel(info.then_edge);
    const else_target = try ctx.edgeTargetLabel(info.else_edge);

    if (ctx.fallthrough_block != null and ctx.fallthrough_block.? == else_target) {
        if (!try ctx.edgeHasCopies(info.then_edge)) {
            try ctx.emitJcc(cond, then_label);
            try mir_edges.emitEdgeCopies(ctx, info.else_edge);
            return;
        }
        const else_label = try ctx.newLabel();
        try ctx.emitJcc(invertCondition(cond), else_label);
        try mir_edges.emitEdgeCopies(ctx, info.then_edge);
        try ctx.emitJmp(then_label);
        try ctx.bindLabel(else_label);
        try mir_edges.emitEdgeCopies(ctx, info.else_edge);
        return;
    }

    if (ctx.fallthrough_block != null and ctx.fallthrough_block.? == then_label) {
        if (!try ctx.edgeHasCopies(info.else_edge)) {
            try ctx.emitJcc(invertCondition(cond), else_target);
            try mir_edges.emitEdgeCopies(ctx, info.then_edge);
            return;
        }
        const then_local = try ctx.newLabel();
        try ctx.emitJcc(cond, then_local);
        try mir_edges.emitEdgeCopies(ctx, info.else_edge);
        try ctx.emitJmp(else_target);
        try ctx.bindLabel(then_local);
        try mir_edges.emitEdgeCopies(ctx, info.then_edge);
        return;
    }

    const else_label = try ctx.newLabel();
    try ctx.emitJcc(invertCondition(cond), else_label);
    try mir_edges.emitEdgeCopies(ctx, info.then_edge);
    try ctx.emitJmp(then_label);
    try ctx.bindLabel(else_label);
    try mir_edges.emitEdgeCopies(ctx, info.else_edge);
    try ctx.emitJmp(else_target);
}
