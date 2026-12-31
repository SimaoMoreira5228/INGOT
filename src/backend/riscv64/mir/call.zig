const std = @import("std");
const hardening_emit = @import("../hardening.zig");
const arg_places = @import("../../../mir/arg_places.zig");
const ir = @import("../../../ir/mod.zig");
const mir = @import("../../../mir/mod.zig");
const encode = @import("riscv64_gen");
const mir_config = @import("config.zig");
const mir_isel = @import("isel.zig");
const codegen = @import("codegen.zig");
const frame_link = @import("frame_link.zig");
const abi = @import("../abi.zig");

const R = encode.Regs;

fn resolveCallConvention(ctx: anytype, cc: ir.CallingConvention) !?abi.Convention {
    switch (cc) {
        .c => return null,
        .custom => {
            const conv = abi.resolve(ctx.arena, ctx.module, cc) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Unsupported,
            };
            try frame_link.checkConvention(&conv, ctx.hardening.keep_frame_pointer, ctx.dynamic);
            return conv;
        },
        else => return error.Unsupported,
    }
}

fn validateCallArgsMir(
    ctx: anytype,
    operands: []const mir.VReg,
    gpr_regs: []const encode.Reg,
    fpr_regs: []const encode.FReg,
) !void {
    var int_count: usize = 0;
    var float_count: usize = 0;
    for (operands) |arg| {
        if (arg >= ctx.func.vregs.len) return error.Unsupported;
        const ty = ctx.func.vregs[arg].ty;
        switch (ty.kind) {
            .float => {
                if (ty.bits != 32 and ty.bits != 64) return error.Unsupported;
                float_count += 1;
                if (float_count > fpr_regs.len) return error.Unsupported;
            },
            .int, .ptr, .ref => {
                int_count += 1;
                if (int_count > gpr_regs.len) return error.Unsupported;
            },
            else => return error.Unsupported,
        }
    }
}

fn loadArgGpr(ctx: anytype, vreg: mir.VReg, dst: encode.Reg, scratch: encode.Reg) !void {
    const location = try ctx.locationOf(vreg);
    switch (location) {
        .gpr => |id| try ctx.emitMoveGpr(dst, try mir_config.regFromId(id)),
        .slot => try ctx.loadSlotGprUsing(dst, try ctx.valueDisp(vreg), scratch),
        .fpr, .unused => return error.Unsupported,
    }
}

fn loadArgFpr(ctx: anytype, vreg: mir.VReg, dst: encode.FReg, scratch: encode.Reg) !void {
    const ty = ctx.func.vregs[vreg].ty;
    if (ty.bits != 32 and ty.bits != 64) return error.Unsupported;
    const location = try ctx.locationOf(vreg);
    switch (location) {
        .fpr => |id| try ctx.moveFprBits(dst, try mir_config.fprFromId(id), ty.bits),
        .slot => try ctx.loadSlotFprUsing(dst, try ctx.valueDisp(vreg), ty.bits, scratch),
        .gpr, .unused => return error.Unsupported,
    }
}

fn storeCallResult(ctx: anytype, dst: mir.VReg, loc: abi.ReturnLoc, scratch: encode.Reg) !void {
    switch (loc) {
        .void => {},
        .gpr => |reg| {
            const ty = ctx.func.vregs[dst].ty;
            if (ty.kind == .int) try ctx.canonicalizeReg(reg, ty.bits);
            const location = try ctx.locationOf(dst);
            switch (location) {
                .gpr => |id| try ctx.emitMoveGpr(try mir_config.regFromId(id), reg),
                .slot => try ctx.storeSlotGprUsing(reg, try ctx.valueDisp(dst), scratch),
                .fpr, .unused => return error.Unsupported,
            }
        },
        .fpr => |fpr| {
            const ty = ctx.func.vregs[dst].ty;
            if (ty.bits != 32 and ty.bits != 64) return error.Unsupported;
            const location = try ctx.locationOf(dst);
            switch (location) {
                .fpr => |id| try ctx.moveFprBits(try mir_config.fprFromId(id), fpr, ty.bits),
                .slot => try ctx.storeSlotFprUsing(fpr, try ctx.valueDisp(dst), ty.bits, scratch),
                .gpr, .unused => return error.Unsupported,
            }
        },
    }
}

fn emitCallSymbol(ctx: anytype, symbol: []const u8) !void {
    _ = try mir_isel.requireInst(.AUIPC);
    const offset = ctx.enc.len();
    if (offset > std.math.maxInt(u32)) return error.OutputTooLarge;
    try encode.encode_AUIPC(ctx.enc, R.ra, 0);
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(offset),
        .symbol = symbol,
        .kind = .riscv_call_plt,
        .addend = 0,
    });
    try encode.encode_JALR(ctx.enc, R.ra, R.ra, 0);
}

fn emitCustomCall(ctx: anytype, inst: mir.Inst, target_conv: *const abi.Convention) !void {
    const target: mir.CallTarget = switch (inst.extra) {
        .call => |call| call,
        else => return error.Unsupported,
    };
    try validateCallArgsMir(ctx, inst.operands, target_conv.args, target_conv.fp_args);
    var excluded = @as([32]bool, @splat(false));
    for (target_conv.args) |reg| excluded[reg] = true;
    if (ctx.hardening.keep_frame_pointer and ctx.dynamic) excluded[frame_link.dynamic_base] = true;
    const scratch = abi.pickScratch(&excluded, &.{}, null) orelse return error.Unsupported;

    var int_index: usize = 0;
    var float_index: usize = 0;
    for (inst.operands) |arg| {
        const ty = ctx.func.vregs[arg].ty;
        switch (ty.kind) {
            .float => {
                const fpr = target_conv.fp_args[float_index];
                float_index += 1;
                try loadArgFpr(ctx, arg, fpr, scratch);
            },
            .int, .ptr, .ref => {
                const reg = target_conv.args[int_index];
                int_index += 1;
                try loadArgGpr(ctx, arg, reg, scratch);
                try ctx.extendForAbi(reg, ty);
            },
            else => return error.Unsupported,
        }
    }

    switch (target) {
        .symbol => |symbol| try emitCallSymbol(ctx, symbol),
        .indirect => |callee| {
            const target_reg = abi.pickScratch(&excluded, &.{}, scratch) orelse return error.Unsupported;
            try loadArgGpr(ctx, callee, target_reg, scratch);
            _ = try mir_isel.requireOpName("call", 1, &.{.JALR});
            try encode.encode_JALR(ctx.enc, R.ra, target_reg, 0);
        },
    }

    try ctx.stackmap.record(ctx.enc.len());
    try frame_link.restoreDynamicBase(ctx, target_conv);
    if (inst.ty.kind == .void) return;
    const dst = inst.dst orelse return error.MissingSlot;
    const loc = try abi.returnLocationForMir(target_conv, inst.ty);
    try storeCallResult(ctx, dst, loc, scratch);
}

fn collectPreservedGprs(preserved: []const abi.Preserved, excluded: *[32]bool) void {
    for (preserved) |item| {
        switch (item) {
            .gpr => |reg| excluded[reg] = true,
            .fpr => {},
        }
    }
}

fn emitTailCall(ctx: anytype, inst: mir.Inst) !void {
    const target: mir.CallTarget = switch (inst.extra) {
        .call => |call| call,
        else => return error.Unsupported,
    };
    var target_conv_var = try resolveCallConvention(ctx, inst.call_cc);
    const target_ptr: ?*const abi.Convention = if (target_conv_var) |*conv| conv else null;
    const target_gprs: []const encode.Reg = if (target_ptr) |conv| conv.args else &abi.int_arg_regs;
    const target_fprs: []const encode.FReg = if (target_ptr) |conv| conv.fp_args else &abi.float_arg_regs;

    if (ctx.func.ret_arity != 1) return error.Unsupported;
    const current_loc = try abi.returnLocationForMir(ctx.customPtr(), ctx.func.ret_ty);
    const target_loc = try abi.returnLocationForMir(target_ptr, inst.ty);
    if (!abi.returnLocEql(current_loc, target_loc)) return error.Unsupported;
    if (abi.locationPreserved(ctx.obligations, target_loc)) return error.Unsupported;

    try validateCallArgsMir(ctx, inst.operands, target_gprs, target_fprs);
    var int_index: usize = 0;
    var float_index: usize = 0;
    for (inst.operands) |arg| {
        const ty = ctx.func.vregs[arg].ty;
        switch (ty.kind) {
            .float => {
                const fpr = target_fprs[float_index];
                float_index += 1;
                if (abi.preservedHasFpr(ctx.obligations, fpr)) return error.Unsupported;
            },
            .int, .ptr, .ref => {
                const reg = target_gprs[int_index];
                int_index += 1;
                if (abi.preservedHasGpr(ctx.obligations, reg)) return error.Unsupported;
            },
            else => return error.Unsupported,
        }
    }

    if (!ctx.plan.isFast(ctx.current_block)) {
        try codegen.emitCanaryCheck(ctx);
    }

    var obligation_gprs = @as([32]bool, @splat(false));
    collectPreservedGprs(ctx.obligations, &obligation_gprs);

    const restore_scratch = abi.pickScratch(&obligation_gprs, &.{}, null) orelse return error.Unsupported;
    // NOTE: a realigned frame reads arguments first, since restoring moves `sp` off the working frame.
    if (ctx.realignment() == null) try ctx.loadSavedRegsWithScratch(restore_scratch);

    var arg_excluded = obligation_gprs;
    for (target_gprs) |reg| arg_excluded[reg] = true;
    const arg_scratch = abi.pickScratch(&arg_excluded, &.{}, null) orelse return error.Unsupported;

    int_index = 0;
    float_index = 0;
    for (inst.operands) |arg| {
        const ty = ctx.func.vregs[arg].ty;
        switch (ty.kind) {
            .float => {
                const fpr = target_fprs[float_index];
                float_index += 1;
                try loadArgFpr(ctx, arg, fpr, arg_scratch);
            },
            .int, .ptr, .ref => {
                const reg = target_gprs[int_index];
                int_index += 1;
                try loadArgGpr(ctx, arg, reg, arg_scratch);
                try ctx.extendForAbi(reg, ty);
            },
            else => return error.Unsupported,
        }
    }

    var indirect_reg: ?encode.Reg = null;
    switch (target) {
        .symbol => {},
        .indirect => |callee| {
            const reg = abi.pickScratch(&arg_excluded, &.{}, arg_scratch) orelse return error.Unsupported;
            try loadArgGpr(ctx, callee, reg, arg_scratch);
            indirect_reg = reg;
        },
    }

    var frame_excluded = arg_excluded;
    if (indirect_reg) |reg| frame_excluded[reg] = true;
    const frame_scratch = abi.pickScratch(&frame_excluded, &.{}, null) orelse return error.Unsupported;
    if (ctx.realignment() != null or ctx.dynamic) {
        try frame_link.returnToSaveArea(ctx, frame_scratch);
        try ctx.loadSavedRegsWithScratch(frame_scratch);
    }
    try ctx.loadSlotGprUsing(R.ra, ctx.ra_disp, frame_scratch);
    try ctx.loadSlotGprUsing(R.s0, ctx.s0_disp, frame_scratch);
    // NOTE: restored last, since the loads above are relative to it.
    if (ctx.hardening.keep_frame_pointer and ctx.dynamic) {
        const disp = ctx.callee_gpr_disp[ctx.callee_gpr_disp.len - 1];
        try ctx.loadSlotGprUsing(frame_link.dynamic_base, disp, frame_scratch);
    }
    try ctx.adjustSpWithScratch(@intCast(ctx.total_frame), frame_scratch);

    switch (target) {
        .symbol => |symbol| {
            _ = try mir_isel.requireInst(.AUIPC);
            const offset = ctx.enc.len();
            if (offset > std.math.maxInt(u32)) return error.OutputTooLarge;
            try encode.encode_AUIPC(ctx.enc, frame_scratch, 0);
            try ctx.relocs.append(ctx.gpa, .{
                .offset = @intCast(offset),
                .symbol = symbol,
                .kind = .riscv_call_plt,
                .addend = 0,
            });
            _ = try mir_isel.requireInst(.JALR);
            try encode.encode_JALR(ctx.enc, R.zero, frame_scratch, 0);
        },
        .indirect => {
            _ = try mir_isel.requireInst(.JALR);
            try encode.encode_JALR(ctx.enc, R.zero, indirect_reg.?, 0);
        },
    }
}

pub fn emitCall(ctx: anytype, inst: mir.Inst) !void {
    if (inst.tail) {
        try emitTailCall(ctx, inst);
        return;
    }
    switch (inst.call_cc) {
        .custom => {
            var conv = try resolveCallConvention(ctx, inst.call_cc);
            const conv_ptr: *const abi.Convention = if (conv) |*c| c else return error.Unsupported;
            try emitCustomCall(ctx, inst, conv_ptr);
            return;
        },
        .c => {},
        else => return error.Unsupported,
    }

    const target = switch (inst.extra) {
        .call => |t| t,
        else => return error.Unsupported,
    };

    var stack_pass = arg_places.Assigner.init(&mir_config.target_config);
    for (inst.operands, 0..) |arg, i| {
        const place = stack_pass.next(ctx.func.vregs[arg].ty.kind == .float, arg_places.markOf(inst.arg_places, i));
        if (place != .stack) continue;
        try ctx.loadRaw(arg, R.t0);
        try ctx.extendForAbi(R.t0, ctx.func.vregs[arg].ty);
        // NOTE: read from the frame before writing relative to `sp`.
        const base = ctx.base;
        ctx.base = R.sp;
        defer ctx.base = base;
        try ctx.storeSlotGpr(R.t0, @intCast(place.stack * arg_places.stack_slot_size));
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
            .fpr => |index| try ctx.loadFloat(arg, encode.FRegs.fa0 + @as(encode.FReg, @intCast(index))),
            .gpr => |index| {
                const reg = R.a0 + @as(encode.Reg, @intCast(index));
                try ctx.loadRaw(arg, reg);
                try ctx.extendForAbi(reg, ty);
            },
            .stack => {},
            .result_register => return error.Unsupported,
        }
    }

    _ = try mir_isel.requireOpName("call", 1, &.{.JALR});
    switch (target) {
        .symbol => |symbol| try emitCallSymbol(ctx, symbol),
        .indirect => |callee| {
            try ctx.loadGprWithScratch(callee, R.t0, R.t1);
            try encode.encode_JALR(ctx.enc, R.ra, R.t0, 0);
        },
    }

    try ctx.stackmap.record(ctx.enc.len());

    if (inst.ty.kind == .void) return;
    const dst = inst.dst orelse return error.MissingSlot;
    switch (inst.ty.kind) {
        .float => try ctx.storeFloat(dst, encode.FRegs.fa0),
        .int => {
            try ctx.canonicalizeReg(R.a0, inst.ty.bits);
            try ctx.storeRaw(dst, R.a0);
        },
        .ptr, .ref => try ctx.storeRaw(dst, R.a0),
        else => return error.Unsupported,
    }
}

pub fn loadResults(ctx: anytype, inst: mir.Inst, keep_gprs: *u32, keep_fprs: *u32) !void {
    const results: usize = if (ctx.func.ret_ty.kind == .void) 0 else ctx.func.ret_arity;
    if (inst.operands.len != results) return error.Unsupported;

    var int_count: u8 = 0;
    var float_count: u8 = 0;
    for (inst.operands) |value| {
        const ty = ctx.func.vregs[value].ty;
        switch (ty.kind) {
            .float => {
                if (float_count >= 2) return error.Unsupported;
                const fpr = encode.FRegs.fa0 + @as(encode.FReg, @intCast(float_count));
                try ctx.loadFloat(value, fpr);
                keep_fprs.* |= hardening_emit.registerBit(fpr);
                float_count += 1;
            },
            .int, .ptr, .ref => {
                if (int_count >= 2) return error.Unsupported;
                const reg = R.a0 + @as(encode.Reg, @intCast(int_count));
                try ctx.loadRaw(value, reg);
                try ctx.extendForAbi(reg, ty);
                keep_gprs.* |= hardening_emit.registerBit(reg);
                int_count += 1;
            },
            else => return error.Unsupported,
        }
    }
}

pub fn emitCallResult(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const index = switch (inst.extra) {
        .result_register => |register| register,
        else => return error.Unsupported,
    };
    if (inst.ty.kind == .float) return ctx.storeFloat(dst, encode.FRegs.fa0 + @as(encode.FReg, @intCast(index)));
    if (inst.ty.kind != .int and !inst.ty.isPointer()) return error.Unsupported;

    const reg = R.a0 + @as(encode.Reg, @intCast(index));
    try ctx.canonicalizeReg(reg, inst.ty.bits);
    try ctx.storeRaw(dst, reg);
}
