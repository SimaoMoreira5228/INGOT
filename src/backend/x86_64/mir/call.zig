const std = @import("std");
const arg_places = @import("../../../mir/arg_places.zig");
const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const mir_config = @import("config.zig");
const custom_calls = @import("../custom_calls.zig");
const mir_isel = @import("isel.zig");
const vector_move = @import("vector_move.zig");
const frame_emit = @import("frame_emit.zig");
const mir_x87 = @import("x87.zig");
const conventions = @import("conventions.zig");

const report_emit = @import("report.zig");
const parallel = @import("parallel.zig");

const int_arg_regs = [_]encode.Reg{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 };

fn passesYmmInRegisters(ctx: anytype, inst: mir.Inst) bool {
    var assigner = arg_places.Assigner.init(&mir_config.target_config);
    for (inst.operands, 0..) |arg, i| {
        const ty = ctx.func.vregs[arg].ty;
        if (assigner.nextFor(ty, arg_places.markOf(inst.arg_places, i)) == .fpr and ty.isYmm()) return true;
    }
    return false;
}

pub fn emitCall(ctx: anytype, inst: mir.Inst) !void {
    const target = switch (inst.extra) {
        .call => |t| t,
        else => return error.Unsupported,
    };

    if (inst.call_cc.hasRegisterAssignment()) {
        try conventions.emitCustomCall(ctx, inst);
        return;
    }
    if (inst.tail) {
        try frame_emit.prepareTailCall(ctx);
    }

    var stack_pass = arg_places.Assigner.init(&mir_config.target_config);
    for (inst.operands, 0..) |arg, i| {
        const mark = arg_places.markOf(inst.arg_places, i);
        const place = stack_pass.nextFor(ctx.func.vregs[arg].ty, mark);
        if (place != .stack) continue;
        // NOTE: a tail call would have to write into the caller's own incoming area.
        if (inst.tail) return error.Unsupported;
        if (mark == .block) {
            try copyStackBlock(ctx, arg, place.stack, mark.block.bytes);
        } else {
            try storeStackArgument(ctx, arg, place.stack);
        }
    }

    // NOTE: register moves must happen in parallel, before the loads from memory.
    var moves: [int_arg_regs.len + 1]parallel.Move = undefined;
    var move_count: usize = 0;
    var loads: [int_arg_regs.len + 1]struct { vreg: mir.VReg, reg: encode.Reg } = undefined;
    var load_count: usize = 0;
    var indirect: encode.Reg = .r11;
    if (inst.tail and target == .indirect) {
        indirect = try conventions.targetRegister(&int_arg_regs, ctx.conventions.saved);
    }

    var assigner = arg_places.Assigner.init(&mir_config.target_config);
    for (inst.operands, 0..) |arg, i| {
        const ty = ctx.func.vregs[arg].ty;
        switch (ty.kind) {
            .float => if (ty.bits != 32 and ty.bits != 64) return error.Unsupported,
            .int, .ptr, .ref, .vector, .x87 => {},
            else => return error.Unsupported,
        }
        switch (assigner.nextFor(ty, arg_places.markOf(inst.arg_places, i))) {
            .fpr => |index| if (ty.kind == .vector) {
                try ctx.loadVector(arg, @intCast(index));
            } else {
                try ctx.loadFloat(arg, @intCast(index));
            },
            .gpr => |index| {
                const reg = int_arg_regs[index];
                if (inst.tail and custom_calls.preservedHasGpr(ctx.conventions.saved, reg)) return error.Unsupported;
                switch (try ctx.locationOf(arg)) {
                    .gpr => |id| {
                        moves[move_count] = .{ .dst = reg, .src = try mir_config.regFromId(id) };
                        move_count += 1;
                    },
                    else => {
                        loads[load_count] = .{ .vreg = arg, .reg = reg };
                        load_count += 1;
                    },
                }
            },
            .stack => {},
            .result_register => return error.Unsupported,
        }
    }
    const float_count = assigner.float_used;
    if (target == .indirect) {
        switch (try ctx.locationOf(target.indirect)) {
            .gpr => |id| {
                moves[move_count] = .{ .dst = indirect, .src = try mir_config.regFromId(id) };
                move_count += 1;
            },
            else => {
                loads[load_count] = .{ .vreg = target.indirect, .reg = indirect };
                load_count += 1;
            },
        }
    }
    try report_emit.note(ctx, .register_copy, "argument", parallel.copies(moves[0..move_count]));
    try parallel.emit(ctx.enc, moves[0..move_count]);
    for (loads[0..load_count]) |load| try ctx.loadRaw(load.vreg, load.reg);

    // NOTE: a variadic callee reads the number of vector registers from `al`. A stray value only
    // makes it save registers it need not, so floats alone force a count on an unmarked call.
    if (float_count != 0) {
        _ = try mir_isel.requireInst(.MOV32ri);
        try encode.encode_MOV32ri(ctx.enc, .rax, @intCast(float_count));
    } else if (inst.variadic_call) {
        _ = try mir_isel.requireInst(.XOR32rr);
        try encode.encode_XOR32rr(ctx.enc, .rax, .rax);
    }
    if (inst.tail) {
        try ctx.leaveYmm(passesYmmInRegisters(ctx, inst));
        try emitTailJump(ctx, target, indirect);
        return;
    }
    try ctx.leaveYmm(passesYmmInRegisters(ctx, inst));
    switch (target) {
        .symbol => |symbol| {
            _ = try mir_isel.requireOpName("call", 1, &.{.CALLrel32});
            try custom_calls.emitCallSymbol(ctx, symbol);
        },
        .indirect => {
            _ = try mir_isel.requireOpName("call", 1, &.{.CALL64r});
            try encode.encode_CALL64r(ctx.enc, indirect);
        },
    }

    try ctx.stackmap.record(ctx.enc.len());

    if (inst.ty.kind == .void) return;
    const dst = inst.dst orelse return error.MissingSlot;
    switch (inst.ty.kind) {
        .float => try ctx.storeXmm(dst, 0),
        .vector => try ctx.storeVector(dst, 0),
        .x87 => try mir_x87.popCallResult(ctx, dst),
        .int, .ptr, .ref => try storeResult(ctx, dst, inst.ty),
        else => return error.Unsupported,
    }
}

fn storeResult(ctx: anytype, dst: mir.VReg, ty: mir.MirType) !void {
    if (ctx.use_counts[dst] == 0) return;
    const bits: u16 = if (ty.isPointer()) 64 else ty.bits;
    if (try ctx.gprLocation(dst)) |reg| return ctx.zeroExtend(reg, .rax, bits);
    try ctx.canonicalizeRax(bits);
    try ctx.storeRaw(dst, .rax);
}

fn emitTailJump(ctx: anytype, target: mir.CallTarget, indirect: encode.Reg) !void {
    if (!ctx.plan.isFast(ctx.current_block)) {
        try frame_emit.emitEpilogue(ctx);
    }
    switch (target) {
        .symbol => |symbol| try custom_calls.emitJumpSymbol(ctx, symbol),
        .indirect => try encode.encode_JMP64r(ctx.enc, indirect),
    }
}

pub fn storeParams(ctx: anytype) !void {
    // NOTE: stores to memory must precede the parallel register moves.
    var moves: [int_arg_regs.len]parallel.Move = undefined;
    var move_count: usize = 0;
    var assigner = arg_places.Assigner.init(&mir_config.target_config);
    for (ctx.func.params, 0..) |vreg, i| {
        if (vreg >= ctx.func.vregs.len) return error.MissingSlot;
        const ty = ctx.func.vregs[vreg].ty;
        const location = try ctx.locationOf(vreg);
        const place = assigner.nextFor(ty, arg_places.markOf(ctx.func.param_places, i));
        if (place == .stack) continue;
        switch (ty.kind) {
            .vector => {
                const xmm: u8 = @intCast(place.fpr);
                switch (location) {
                    .fpr => |dst| if (dst != xmm) try vector_move.register(ctx, ty.isYmm(), dst, xmm),
                    .slot => {
                        const disp = try ctx.valueDisp(vreg);
                        try vector_move.store(ctx, ty.isYmm(), .{ .base = .rsp, .disp = disp }, xmm);
                    },
                    .gpr => return error.Unsupported,
                    .unused => return error.MissingSlot,
                }
            },
            .float => {
                if (ty.bits != 32 and ty.bits != 64) return error.Unsupported;
                const xmm: u8 = @intCast(place.fpr);
                const is_f32 = ty.bits == 32;
                switch (location) {
                    .fpr => |dst| if (dst != xmm) {
                        if (is_f32) {
                            try encode.encode_MOVSSrr(ctx.enc, dst, xmm);
                        } else {
                            try encode.encode_MOVSDrr(ctx.enc, dst, xmm);
                        }
                    },
                    .slot => {
                        const disp = try ctx.valueDisp(vreg);
                        if (is_f32) {
                            try encode.encode_MOVSSmr(ctx.enc, xmm, .{ .base = .rsp, .disp = disp });
                        } else {
                            try encode.encode_MOVSDmr(ctx.enc, xmm, .{ .base = .rsp, .disp = disp });
                        }
                    },
                    .gpr => return error.Unsupported,
                    .unused => return error.MissingSlot,
                }
            },
            .ptr, .ref => {
                const src = int_arg_regs[place.gpr];
                switch (location) {
                    .gpr => |id| {
                        moves[move_count] = .{ .dst = try mir_config.regFromId(id), .src = src };
                        move_count += 1;
                    },
                    .slot => {
                        const disp = try ctx.valueDisp(vreg);
                        try encode.encode_MOV64mr(ctx.enc, src, .{ .base = .rsp, .disp = disp });
                    },
                    .fpr => return error.Unsupported,
                    .unused => return error.MissingSlot,
                }
            },
            .int => {
                const src = int_arg_regs[place.gpr];
                switch (location) {
                    .gpr => |id| {
                        moves[move_count] = .{ .dst = try mir_config.regFromId(id), .src = src };
                        move_count += 1;
                    },
                    .slot => {
                        const disp = try ctx.valueDisp(vreg);
                        if (ty.bits == 64) {
                            try encode.encode_MOV64mr(ctx.enc, src, .{ .base = .rsp, .disp = disp });
                        } else {
                            try encode.encode_MOV64rr(ctx.enc, .rax, src);
                            try ctx.canonicalizeRax(ty.bits);
                            try encode.encode_MOV64mr(ctx.enc, .rax, .{ .base = .rsp, .disp = disp });
                        }
                    },
                    .fpr => return error.Unsupported,
                    .unused => return error.MissingSlot,
                }
            },
            else => return error.Unsupported,
        }
    }

    try report_emit.note(ctx, .register_copy, "parameter", parallel.copies(moves[0..move_count]));
    try parallel.emit(ctx.enc, moves[0..move_count]);
    var narrow = arg_places.Assigner.init(&mir_config.target_config);
    for (ctx.func.params, 0..) |vreg, i| {
        const ty = ctx.func.vregs[vreg].ty;
        const place = narrow.nextFor(ty, arg_places.markOf(ctx.func.param_places, i));
        if (place == .stack or ty.kind != .int) continue;
        switch (try ctx.locationOf(vreg)) {
            .gpr => |id| try ctx.canonicalizeReg(try mir_config.regFromId(id), ty.bits),
            else => {},
        }
    }

    // NOTE: register parameters move first, since loading a stack one may overwrite an argument register.
    var stack_pass = arg_places.Assigner.init(&mir_config.target_config);
    for (ctx.func.params, 0..) |vreg, i| {
        const mark = arg_places.markOf(ctx.func.param_places, i);
        const place = stack_pass.nextFor(ctx.func.vregs[vreg].ty, mark);
        if (place != .stack) continue;
        if (mark == .block) {
            try takeBlockAddress(ctx, vreg, place.stack);
        } else {
            try loadStackParam(ctx, vreg, place.stack);
        }
    }
}

fn storeStackArgument(ctx: anytype, vreg: mir.VReg, index: usize) !void {
    const address = encode.AddrMode{ .base = .rsp, .disp = @intCast(index * arg_places.stack_slot_size) };
    if (ctx.func.vregs[vreg].ty.isWide()) {
        try ctx.loadVector(vreg, 0);
        try vector_move.store(ctx, ctx.func.vregs[vreg].ty.isYmm(), address, 0);
        return;
    }
    switch (try ctx.locationOf(vreg)) {
        .fpr => |src| if (ctx.func.vregs[vreg].ty.bits == 32) {
            try encode.encode_MOVSSmr(ctx.enc, src, address);
        } else {
            try encode.encode_MOVSDmr(ctx.enc, src, address);
        },
        else => {
            try ctx.loadRaw(vreg, .rax);
            try encode.encode_MOV64mr(ctx.enc, .rax, address);
        },
    }
}

// NOTE: the argument registers may already hold values, so the three `rep movsb` needs are kept in the red
// zone, which leaves `rsp` where the destination is addressed from.
fn copyStackBlock(ctx: anytype, source: mir.VReg, index: usize, bytes: u32) !void {
    const slot = arg_places.stack_slot_size;
    const saved = [_]encode.Reg{ .rsi, .rdi, .rcx };
    try ctx.loadRaw(source, .rax);
    for (saved, 1..) |reg, depth| {
        try encode.encode_MOV64mr(ctx.enc, reg, .{ .base = .rsp, .disp = -@as(i32, @intCast(depth * slot)) });
    }
    try encode.encode_MOV64rr(ctx.enc, .rsi, .rax);
    try encode.encode_LEA64rm(ctx.enc, .rdi, .{ .base = .rsp, .disp = @intCast(index * slot) });
    try encode.encode_MOV32ri(ctx.enc, .rcx, @intCast(bytes));
    // rep movsb
    try ctx.enc.byte(0xf3);
    try ctx.enc.byte(0xa4);
    for (saved, 1..) |reg, depth| {
        try encode.encode_MOV64rm(ctx.enc, reg, .{ .base = .rsp, .disp = -@as(i32, @intCast(depth * slot)) });
    }
}

fn takeBlockAddress(ctx: anytype, vreg: mir.VReg, index: usize) !void {
    const address = try frame_emit.incomingAddress(ctx, index);
    switch (try ctx.locationOf(vreg)) {
        .gpr => |id| try encode.encode_LEA64rm(ctx.enc, try mir_config.regFromId(id), address),
        .slot => {
            try encode.encode_LEA64rm(ctx.enc, .rax, address);
            const home = encode.AddrMode{ .base = ctx.base, .disp = try ctx.valueDisp(vreg) };
            try encode.encode_MOV64mr(ctx.enc, .rax, home);
        },
        else => return error.Unsupported,
    }
}

fn loadStackParam(ctx: anytype, vreg: mir.VReg, index: usize) !void {
    const address = try frame_emit.incomingAddress(ctx, index);
    const ty = ctx.func.vregs[vreg].ty;
    if (ty.isWide()) {
        switch (try ctx.locationOf(vreg)) {
            .fpr => |dst| try vector_move.load(ctx, ty.isYmm(), dst, address),
            // NOTE: copied through `rax`, since every vector register may hold a parameter by now.
            .slot => for (0..ty.slotBytes() / 8) |part| {
                const offset: i32 = @intCast(part * 8);
                var source = address;
                source.disp += offset;
                try encode.encode_MOV64rm(ctx.enc, .rax, source);
                const disp = try ctx.valueDisp(vreg) + offset;
                try encode.encode_MOV64mr(ctx.enc, .rax, .{ .base = ctx.base, .disp = disp });
            },
            .gpr => return error.Unsupported,
            .unused => return error.MissingSlot,
        }
        return;
    }
    switch (try ctx.locationOf(vreg)) {
        .gpr => |id| {
            const dst = try mir_config.regFromId(id);
            try encode.encode_MOV64rm(ctx.enc, dst, address);
            if (ty.kind == .int) try ctx.canonicalizeReg(dst, ty.bits);
        },
        .fpr => |dst| if (ty.bits == 32) {
            try encode.encode_MOVSSrm(ctx.enc, dst, address);
        } else {
            try encode.encode_MOVSDrm(ctx.enc, dst, address);
        },
        .slot => {
            try encode.encode_MOV64rm(ctx.enc, .rax, address);
            if (ty.kind == .int) try ctx.canonicalizeRax(ty.bits);
            try encode.encode_MOV64mr(ctx.enc, .rax, .{ .base = ctx.base, .disp = try ctx.valueDisp(vreg) });
        },
        .unused => return error.MissingSlot,
    }
}

pub fn emitCallResult(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const index = switch (inst.extra) {
        .result_register => |register| register,
        else => return error.Unsupported,
    };
    if (inst.ty.kind == .float) return ctx.storeXmm(dst, index);
    if (inst.ty.kind == .vector) return ctx.storeVector(dst, index);
    if (inst.ty.kind != .int and !inst.ty.isPointer()) return error.Unsupported;

    const reg: encode.Reg = if (index == 0) .rax else .rdx;
    try ctx.canonicalizeReg(reg, inst.ty.bits);
    try report_emit.note(ctx, .register_copy, "result", @intFromBool(try ctx.isElsewhere(dst, reg)));
    try ctx.storeRaw(dst, reg);
}
