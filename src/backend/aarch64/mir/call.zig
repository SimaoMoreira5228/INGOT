const mir = @import("../../../mir/mod.zig");
const arg_places = @import("../../../mir/arg_places.zig");
const encode = @import("aarch64_gen");
const custom_calls = @import("../custom_calls.zig");
const mir_isel = @import("isel.zig");
const conventions = @import("conventions.zig");
const mir_config = @import("config.zig");
const codegen = @import("codegen.zig");
const abi = @import("../abi.zig");

const R = encode.Regs;
const int_arg_regs = [_]encode.Reg{
    R.x0, R.x1, R.x2, R.x3, R.x4, R.x5, R.x6, R.x7,
};

pub fn emitCall(ctx: anytype, inst: mir.Inst) !void {
    const target = switch (inst.extra) {
        .call => |t| t,
        else => return error.Unsupported,
    };

    if (inst.call_cc == .custom) {
        try conventions.emitCustomCall(ctx, inst);
        return;
    }
    if (inst.tail) {
        try codegen.prepareTailCall(ctx);
    }

    var stack_pass = arg_places.Assigner.init(&mir_config.target_config);
    for (inst.operands, 0..) |arg, i| {
        const place = stack_pass.next(ctx.func.vregs[arg].ty.kind == .float, arg_places.markOf(inst.arg_places, i));
        if (place != .stack) continue;
        // NOTE: a tail call would have to write into the caller's own incoming area.
        if (inst.tail) return error.Unsupported;
        try storeStackArgument(ctx, arg, place.stack);
    }

    var assigner = arg_places.Assigner.init(&mir_config.target_config);
    for (inst.operands, 0..) |arg, i| {
        const ty = ctx.func.vregs[arg].ty;
        switch (ty.kind) {
            .float => if (ty.bits != 32 and ty.bits != 64) return error.Unsupported,
            .int, .ptr, .ref => {},
            else => return error.Unsupported,
        }
        switch (assigner.next(ty.kind == .float, arg_places.markOf(inst.arg_places, i))) {
            .fpr => |index| try ctx.loadFloat(arg, @intCast(index)),
            .gpr => |index| {
                const reg = int_arg_regs[index];
                if (inst.tail and abi.preservedHasGpr(ctx.conventions.saved, reg)) return error.Unsupported;
                try ctx.loadRaw(arg, reg);
            },
            .stack => {},
            .result_register => try ctx.loadRaw(arg, R.x8),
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

fn storeStackArgument(ctx: anytype, vreg: mir.VReg, index: usize) !void {
    const disp: i32 = @intCast(index * arg_places.stack_slot_size);
    // NOTE: the argument is read from the frame first, then written relative to `sp` itself.
    const location = try ctx.locationOf(vreg);
    if (location != .fpr) try ctx.loadRaw(vreg, R.x16);
    const base = ctx.base;
    ctx.base = R.sp;
    defer ctx.base = base;
    switch (location) {
        .fpr => |id| {
            const src = try mir_config.fprFromId(id);
            try ctx.storeSlotFprUsing(src, disp, ctx.func.vregs[vreg].ty.bits, R.x17);
        },
        else => try ctx.storeSlotGpr(R.x16, disp),
    }
}

fn emitTailJump(ctx: anytype, target: mir.CallTarget) !void {
    var register: ?conventions.TailTarget = null;
    if (target == .indirect) {
        register = try conventions.tailTarget(&int_arg_regs, ctx.conventions.saved);
        try ctx.loadGprWithScratch(target.indirect, register.?.hold, register.?.branch);
    }
    try conventions.branchToTail(ctx, target, register);
}

pub fn emitCallResult(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const index = switch (inst.extra) {
        .result_register => |register| register,
        else => return error.Unsupported,
    };
    if (inst.ty.kind == .float) return ctx.storeXmm(dst, @intCast(index));
    if (inst.ty.kind != .int and !inst.ty.isPointer()) return error.Unsupported;

    const reg: encode.Reg = @intCast(index);
    try ctx.canonicalizeReg(reg, inst.ty.bits);
    try ctx.storeRaw(dst, reg);
}
