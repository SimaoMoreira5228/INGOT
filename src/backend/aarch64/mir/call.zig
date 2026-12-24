const mir = @import("../../../mir/mod.zig");
const encode = @import("aarch64_gen");
const custom_calls = @import("../custom_calls.zig");
const mir_isel = @import("isel.zig");
const codegen = @import("codegen.zig");

const R = encode.Regs;
const int_arg_regs = [_]encode.Reg{
    R.x0, R.x1, R.x2, R.x3, R.x4, R.x5, R.x6, R.x7,
};

pub fn emitCall(ctx: anytype, inst: mir.Inst) !void {
    const target = switch (inst.extra) {
        .call => |t| t,
        else => return error.Unsupported,
    };

    var int_count: usize = 0;
    var float_count: usize = 0;
    for (inst.operands) |arg| {
        const ty = ctx.func.vregs[arg].ty;
        switch (ty.kind) {
            .float => {
                if (ty.bits != 32 and ty.bits != 64) return error.Unsupported;
                if (float_count >= 8) return error.Unsupported;
                const fpr: encode.FReg = @intCast(float_count);
                float_count += 1;
                try ctx.loadFloat(arg, fpr);
            },
            .int, .ptr, .ref => {
                if (int_count >= int_arg_regs.len) return error.Unsupported;
                const reg = int_arg_regs[int_count];
                int_count += 1;
                try ctx.loadRaw(arg, reg);
            },
            else => return error.Unsupported,
        }
    }

    if (inst.tail) {
        try emitTailJump(ctx, target);
        return;
    }
    switch (target) {
        .symbol => |symbol| {
            _ = try mir_isel.requireOpName("call", 1, &.{.BL});
            try custom_calls.emitCallSymbol(ctx, symbol);
        },
        .indirect => |callee| {
            _ = try mir_isel.requireOpName("call", 1, &.{.BLR});
            try ctx.loadGprWithScratch(callee, R.x16, R.x17);
            try encode.encode_BLR(ctx.enc, R.x16);
        },
    }

    try ctx.stackmap.record(ctx.enc.len());

    if (inst.ty.kind == .void) return;
    const dst = inst.dst orelse return error.MissingSlot;
    switch (inst.ty.kind) {
        .float => try ctx.storeXmm(dst, 0),
        .int => {
            try ctx.canonicalizeReg(R.x0, inst.ty.bits);
            try ctx.storeRaw(dst, R.x0);
        },
        .ptr, .ref => try ctx.storeRaw(dst, R.x0),
        else => return error.Unsupported,
    }
}

fn emitTailJump(ctx: anytype, target: mir.CallTarget) !void {
    // NOTE: releasing a large frame uses x16 and x17, so the target waits in x15.
    switch (target) {
        .symbol => {},
        .indirect => |callee| try ctx.loadGprWithScratch(callee, R.x15, R.x17),
    }
    try codegen.emitTailExit(ctx);
    switch (target) {
        .symbol => |symbol| try custom_calls.emitJumpSymbol(ctx, symbol),
        .indirect => {
            try encode.encode_ORR64rr(ctx.enc, R.x16, R.xzr, R.x15);
            try encode.encode_BR(ctx.enc, R.x16);
        },
    }
}

pub fn emitCallSecond(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    if (inst.ty.kind != .int and !inst.ty.isPointer()) return error.Unsupported;
    try ctx.canonicalizeReg(R.x1, inst.ty.bits);
    try ctx.storeRaw(dst, R.x1);
}
