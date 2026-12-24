const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const mir_edges = @import("edges.zig");
const shared_edges = @import("../../../mir/edges.zig");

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
    self: anytype,
    cond: encode.Condition,
    info: mir.BrIfInfo,
) !void {
    if (info.then_edge.target >= self.func.blocks.len) return error.InvalidBlock;
    if (info.else_edge.target >= self.func.blocks.len) return error.InvalidBlock;

    const shape = shared_edges.shapeBranch(
        .{
            .edge = info.then_edge,
            .label = self.jump_targets[info.then_edge.target],
            .has_copies = try self.edgeHasCopies(info.then_edge),
        },
        .{
            .edge = info.else_edge,
            .label = self.jump_targets[info.else_edge.target],
            .has_copies = try self.edgeHasCopies(info.else_edge),
        },
        self.fallthrough_block,
    );
    const jump_cond = if (shape.inverted) invertCondition(cond) else cond;

    if (!shape.taken.has_copies) {
        try self.emitJcc(jump_cond, shape.taken.label);
        try mir_edges.emitEdgeCopies(self, shape.other.edge);
        if (self.fallthrough_block == null or self.fallthrough_block.? != shape.other.label) {
            try self.emitJmp(shape.other.label);
        }
        return;
    }

    const trampoline = try self.newLabel();
    try self.emitJcc(jump_cond, trampoline);
    try mir_edges.emitEdgeCopies(self, shape.other.edge);
    try self.emitJmp(shape.other.label);
    try self.bindLabel(trampoline);
    try mir_edges.emitEdgeCopies(self, shape.taken.edge);
    if (self.fallthrough_block == null or self.fallthrough_block.? != shape.taken.label) {
        try self.emitJmp(shape.taken.label);
    }
}
