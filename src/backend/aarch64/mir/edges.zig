const mir = @import("../../../mir/mod.zig");
const edges = @import("../../../mir/edges.zig");
const encode = @import("aarch64_gen");
const mir_config = @import("config.zig");

const LocRef = edges.LocRef;
const R = encode.Regs;
const vector = @import("vector.zig");

fn emitVectorMove(ctx: anytype, src: LocRef, dst: LocRef) !void {
    const source: encode.FReg = switch (src) {
        .fpr => |id| try mir_config.fprFromId(id),
        .disp => |disp| blk: {
            try vector.loadSlot(ctx, 0, disp);
            break :blk 0;
        },
        .gpr => return error.Unsupported,
    };
    switch (dst) {
        .fpr => |id| try vector.move(ctx, try mir_config.fprFromId(id), source),
        .disp => |disp| try vector.storeSlot(ctx, source, disp),
        .gpr => return error.Unsupported,
    }
}

fn emitLocMove(ctx: anytype, src: LocRef, dst: LocRef, ty: mir.MirType) !void {
    if (ty.isVector()) return emitVectorMove(ctx, src, dst);
    if (ty.isFloat()) {
        const bits = ty.bits;
        if (bits != 32 and bits != 64) return error.Unsupported;
        switch (src) {
            .fpr => |source_id| switch (dst) {
                .fpr => |dest_id| {
                    const source = try mir_config.fprFromId(source_id);
                    const dest = try mir_config.fprFromId(dest_id);
                    try ctx.moveFprBits(dest, source, bits);
                },
                .disp => |disp| try ctx.storeSlotFpr(try mir_config.fprFromId(source_id), disp, bits),
                .gpr => return error.Unsupported,
            },
            .disp => |source| switch (dst) {
                .fpr => |dest_id| try ctx.loadSlotFpr(try mir_config.fprFromId(dest_id), source, bits),
                .disp => |dest| {
                    try ctx.loadSlotFpr(0, source, bits);
                    try ctx.storeSlotFpr(0, dest, bits);
                },
                .gpr => return error.Unsupported,
            },
            .gpr => return error.Unsupported,
        }
        return;
    }

    switch (src) {
        .gpr => |source_id| {
            const source = try mir_config.regFromId(source_id);
            switch (dst) {
                .gpr => |dest_id| {
                    const dest = try mir_config.regFromId(dest_id);
                    try ctx.emitMoveGpr(dest, source);
                },
                .disp => |disp| try ctx.storeSlotGpr(source, disp),
                .fpr => return error.Unsupported,
            }
        },
        .disp => |source| switch (dst) {
            .gpr => |dest_id| {
                const dest = try mir_config.regFromId(dest_id);
                try ctx.loadSlotGpr(dest, source);
            },
            .disp => |dest| {
                try ctx.loadSlotGpr(R.x16, source);
                try ctx.storeSlotGpr(R.x16, dest);
            },
            .fpr => return error.Unsupported,
        },
        .fpr => return error.Unsupported,
    }
}

pub fn edgeHasCopies(ctx: anytype, edge: mir.Edge) !bool {
    return edges.edgeHasCopies(ctx.func, ctx.alloc, ctx.frame.value_disp, edge);
}

pub fn emitEdgeCopies(ctx: anytype, edge: mir.Edge) !void {
    const moves = try edges.plan(
        ctx.arena,
        ctx.func,
        ctx.alloc,
        ctx.frame.value_disp,
        ctx.frame.temp_disp,
        edge,
    );
    for (moves) |move| {
        try emitLocMove(ctx, move.src, move.dst, move.ty);
    }
}
