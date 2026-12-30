const mir = @import("../../../mir/mod.zig");
const edges = @import("../../../mir/edges.zig");
const encode = @import("x86_64_gen");
const mir_config = @import("config.zig");
const report_emit = @import("report.zig");
const vector_move = @import("vector_move.zig");

const LocRef = edges.LocRef;

fn emitVectorMove(ctx: anytype, src: LocRef, dst: LocRef, ymm: bool) !void {
    switch (src) {
        .fpr => |source| switch (dst) {
            .fpr => |dest| if (source != dest) try vector_move.register(ctx, ymm, dest, source),
            .disp => |dest| try vector_move.store(ctx, ymm, .{ .base = ctx.base, .disp = dest }, source),
            .gpr => return error.Unsupported,
        },
        .disp => |source| switch (dst) {
            .fpr => |dest| try vector_move.load(ctx, ymm, dest, .{ .base = ctx.base, .disp = source }),
            .disp => |dest| {
                try vector_move.load(ctx, ymm, 0, .{ .base = ctx.base, .disp = source });
                try vector_move.store(ctx, ymm, .{ .base = ctx.base, .disp = dest }, 0);
            },
            .gpr => return error.Unsupported,
        },
        .gpr => return error.Unsupported,
    }
}

fn emitLocMove(ctx: anytype, src: LocRef, dst: LocRef, ty: mir.MirType) !void {
    if (ty.isWide()) {
        try emitVectorMove(ctx, src, dst, ty.isYmm());
        return;
    }
    const is_f32 = ty.bits == 32;

    if (ty.isFloat()) {
        switch (src) {
            .fpr => |source| switch (dst) {
                .fpr => |dest| {
                    if (is_f32) {
                        try encode.encode_MOVSSrr(ctx.enc, dest, source);
                    } else {
                        try encode.encode_MOVSDrr(ctx.enc, dest, source);
                    }
                },
                .disp => |dest| {
                    if (is_f32) {
                        try encode.encode_MOVSSmr(ctx.enc, source, .{ .base = ctx.base, .disp = dest });
                    } else {
                        try encode.encode_MOVSDmr(ctx.enc, source, .{ .base = ctx.base, .disp = dest });
                    }
                },
                .gpr => return error.Unsupported,
            },
            .disp => |source| switch (dst) {
                .fpr => |dest| {
                    if (is_f32) {
                        try encode.encode_MOVSSrm(ctx.enc, dest, .{ .base = ctx.base, .disp = source });
                    } else {
                        try encode.encode_MOVSDrm(ctx.enc, dest, .{ .base = ctx.base, .disp = source });
                    }
                },
                .disp => |dest| {
                    if (is_f32) {
                        try encode.encode_MOVSSrm(ctx.enc, 0, .{ .base = ctx.base, .disp = source });
                        try encode.encode_MOVSSmr(ctx.enc, 0, .{ .base = ctx.base, .disp = dest });
                    } else {
                        try encode.encode_MOVSDrm(ctx.enc, 0, .{ .base = ctx.base, .disp = source });
                        try encode.encode_MOVSDmr(ctx.enc, 0, .{ .base = ctx.base, .disp = dest });
                    }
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
                    try encode.encode_MOV64rr(ctx.enc, dest, source);
                },
                .disp => |dest| try encode.encode_MOV64mr(ctx.enc, source, .{ .base = ctx.base, .disp = dest }),
                .fpr => return error.Unsupported,
            }
        },
        .disp => |source| switch (dst) {
            .gpr => |dest_id| {
                const dest = try mir_config.regFromId(dest_id);
                try encode.encode_MOV64rm(ctx.enc, dest, .{ .base = ctx.base, .disp = source });
            },
            .disp => |dest| {
                try encode.encode_MOV64rm(ctx.enc, .rax, .{ .base = ctx.base, .disp = source });
                try encode.encode_MOV64mr(ctx.enc, .rax, .{ .base = ctx.base, .disp = dest });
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
    try report_emit.edge(ctx, edge);
    for (moves) |move| {
        try emitLocMove(ctx, move.src, move.dst, move.ty);
    }
}
