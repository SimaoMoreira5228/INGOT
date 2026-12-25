const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const mir = @import("../../../mir/mod.zig");
const ct = @import("../types.zig");
const encode = @import("riscv64_gen");
const mir_config = @import("config.zig");
const mir_ops = @import("ops.zig");
const mir_isel = @import("isel.zig");
const mir_lower = @import("../../../mir/lower/mod.zig");
const mir_opt = @import("../../../mir/opt/mod.zig");
const mir_sched = @import("../../../sched/mod.zig");
const mir_target = @import("../../../mir/target.zig");
const regalloc = @import("../../../regalloc/mod.zig");
const mir_frame = @import("../../../mir/frame/layout.zig");
const mir_analysis = @import("../../../mir/analysis.zig");
const mir_edges = @import("edges.zig");
const shared_edges = @import("../../../mir/edges.zig");
const shrink = @import("../../../mir/frame/shrink.zig");
const mir_emit = @import("emit.zig");
const hardening_mod = @import("../../../mir/frame/hardening.zig");
const mir_debug = @import("../../../mir/debug.zig");
const debug_info = @import("../../../emit/dwarf/debug_info.zig");
const runtime_stackmap = @import("../../../runtime/stackmap.zig");
const arg_places = @import("../../../mir/arg_places.zig");
const ir_escape = @import("../../../ir/escape.zig");
const mir_stackmap = @import("../../../mir/stackmap.zig");
const hardening_emit = @import("../hardening.zig");
const abi = @import("../abi.zig");

const Error = ct.Error;
const FunctionInfo = ct.FunctionInfo;
const no_disp = mir_frame.no_disp;
const Emitter = mir_emit.Emitter;
const R = encode.Regs;

fn spillParams(self: *Emitter) Error!void {
    if (self.customPtr()) |conv| {
        try spillParamsFrom(self, conv.args, conv.fp_args);
    } else {
        try spillCParams(self);
    }
}

fn spillCParams(self: *Emitter) Error!void {
    var assigner = arg_places.Assigner.init(&mir_config.target_config);
    for (self.func.params) |vreg| {
        const ty = self.func.vregs[vreg].ty;
        switch (assigner.next(ty.kind == .float)) {
            .fpr => |index| try spillFloatParam(self, vreg, abi.float_arg_regs[index]),
            .gpr => |index| if (ty.kind == .float) {
                try self.storeRaw(vreg, abi.int_arg_regs[index]);
            } else {
                try spillIntParam(self, vreg, abi.int_arg_regs[index]);
            },
            .stack => {},
        }
    }

    // NOTE: register parameters move first, since loading a stack one may overwrite an argument register.
    var stack_pass = arg_places.Assigner.init(&mir_config.target_config);
    for (self.func.params) |vreg| {
        const place = stack_pass.next(self.func.vregs[vreg].ty.kind == .float);
        if (place == .stack) try loadStackParam(self, vreg, place.stack);
    }
}

fn loadStackParam(self: *Emitter, vreg: mir.VReg, index: usize) Error!void {
    const disp: i32 = @intCast(self.total_frame + index * arg_places.stack_slot_size);
    const ty = self.func.vregs[vreg].ty;
    try self.loadSlotGprUsing(self.spill_scratch, disp, self.spill_addr_scratch);
    if (ty.kind == .int) try self.canonicalizeReg(self.spill_scratch, ty.bits);
    try self.storeRaw(vreg, self.spill_scratch);
}

fn spillFloatParam(self: *Emitter, vreg: mir.VReg, src: encode.FReg) Error!void {
    const ty = self.func.vregs[vreg].ty;
    if (ty.bits != 32 and ty.bits != 64) return error.Unsupported;
    switch (try self.locationOf(vreg)) {
        .fpr => |id| try self.moveFprBits(try mir_config.fprFromId(id), src, ty.bits),
        .slot => try self.storeSlotFprUsing(src, try self.valueDisp(vreg), ty.bits, self.spill_addr_scratch),
        .gpr, .unused => return error.Unsupported,
    }
}

fn spillIntParam(self: *Emitter, vreg: mir.VReg, src: encode.Reg) Error!void {
    const ty = self.func.vregs[vreg].ty;
    const narrow = ty.kind == .int and ty.bits != 64;
    if (ty.kind == .int and ty.bits != 1 and ty.bits != 8 and ty.bits != 16 and ty.bits != 32 and ty.bits != 64) {
        return error.Unsupported;
    }
    switch (try self.locationOf(vreg)) {
        .gpr => |id| {
            const dst = try mir_config.regFromId(id);
            try self.emitMoveGpr(dst, src);
            if (narrow) try self.canonicalizeReg(dst, ty.bits);
        },
        .slot => {
            const disp = try self.valueDisp(vreg);
            if (!narrow) return self.storeSlotGprUsing(src, disp, self.spill_addr_scratch);
            try self.emitMoveGpr(self.spill_scratch, src);
            try self.canonicalizeReg(self.spill_scratch, ty.bits);
            try self.storeSlotGprUsing(self.spill_scratch, disp, self.spill_addr_scratch);
        },
        .fpr, .unused => return error.Unsupported,
    }
}

fn spillParamsFrom(self: *Emitter, gpr_args: []const encode.Reg, fpr_args: []const encode.FReg) Error!void {
    var int_index: usize = 0;
    var float_index: usize = 0;
    for (self.func.params) |vreg| {
        if (vreg >= self.func.vregs.len) return error.MissingSlot;
        switch (self.func.vregs[vreg].ty.kind) {
            .float => {
                if (float_index >= fpr_args.len) return error.Unsupported;
                try spillFloatParam(self, vreg, fpr_args[float_index]);
                float_index += 1;
            },
            .int, .ptr, .ref => {
                if (int_index >= gpr_args.len) return error.Unsupported;
                try spillIntParam(self, vreg, gpr_args[int_index]);
                int_index += 1;
            },
            else => return error.Unsupported,
        }
    }
}

fn emitStackProbe(self: *Emitter, bytes: u32) Error!void {
    try self.loadImm(R.t0, bytes);
    try self.loadImm(R.t1, 4096);
    const loop = try self.newLabel();
    const final = try self.newLabel();
    try self.bindLabel(loop);
    try self.emitBranch(.geu, R.t1, R.t0, final);
    try encode.encode_SUB(self.enc, R.sp, R.sp, R.t1);
    try encode.encode_SD(self.enc, R.zero, R.sp, 0);
    try encode.encode_SUB(self.enc, R.t0, R.t0, R.t1);
    try self.emitJmp(loop);
    try self.bindLabel(final);
    try encode.encode_SUB(self.enc, R.sp, R.sp, R.t0);
    try encode.encode_SD(self.enc, R.zero, R.sp, 0);
}

fn emitLoadGuardAddress(self: *Emitter, reg: encode.Reg) Error!void {
    const guard = self.guard orelse return error.MissingSlot;
    const symbol = switch (guard) {
        .symbol => |name| name,
        .thread_pointer => return error.Unsupported,
    };
    _ = try mir_isel.requireInst(.AUIPC);
    const auipc_offset = self.enc.len();
    if (auipc_offset > std.math.maxInt(u32)) return error.OutputTooLarge;
    try encode.encode_AUIPC(self.enc, reg, 0);
    try self.relocs.append(self.gpa, .{
        .offset = @intCast(auipc_offset),
        .symbol = symbol,
        .kind = .riscv_pcrel_hi20,
        .addend = 0,
    });
    const add_offset = self.enc.len();
    if (add_offset > std.math.maxInt(u32)) return error.OutputTooLarge;
    try encode.encode_ADDI(self.enc, reg, reg, 0);
    try self.relocs.append(self.gpa, .{
        .offset = @intCast(add_offset),
        .symbol = symbol,
        .kind = .riscv_pcrel_lo12_i,
        .addend = 0,
        .anchor = @intCast(auipc_offset),
    });
}

fn emitCanaryInit(self: *Emitter) Error!void {
    if (self.frame.canary_disp == no_disp) return;
    try emitLoadGuardAddress(self, R.t0);
    try encode.encode_LD(self.enc, R.t0, R.t0, 0);
    try self.storeSlotGpr(R.t0, self.frame.canary_disp);
}

pub fn emitCanaryCheck(self: *Emitter) Error!void {
    if (self.frame.canary_disp == no_disp) return;
    try self.loadSlotGprUsing(R.t0, self.frame.canary_disp, R.t1);
    try emitLoadGuardAddress(self, R.t1);
    try encode.encode_LD(self.enc, R.t1, R.t1, 0);
    const ok = try self.newLabel();
    try self.emitBranch(.eq, R.t0, R.t1, ok);
    _ = try mir_isel.requireInst(.EBREAK);
    try encode.encode_EBREAK(self.enc);
    try self.bindLabel(ok);
}

fn emitFramePrologue(self: *Emitter) Error!void {
    if (self.hardening.stack_clash and self.total_frame > 4096) {
        try emitStackProbe(self, self.total_frame);
    } else {
        try self.adjustSpWithScratch(-@as(i64, self.total_frame), self.prologue_scratch);
    }
    try self.storeSlotGprUsing(R.ra, self.ra_disp, self.prologue_scratch);
    try self.storeSlotGprUsing(R.s0, self.s0_disp, self.prologue_scratch);
    try self.emitMoveGpr(R.s0, R.sp);

    for (mir_config.callee_gprs, 0..) |id, i| {
        if (!self.alloc.callee_used[i]) continue;
        const reg = try mir_config.regFromId(id);
        try self.storeSlotGprUsing(reg, self.callee_gpr_disp[i], self.prologue_scratch);
    }
    for (mir_config.callee_fprs, 0..) |id, i| {
        if (!self.alloc.callee_fpr_used[i]) continue;
        const fpr = try mir_config.fprFromId(id);
        try self.storeSlotFprUsing(fpr, self.callee_fpr_disp[i], 64, self.prologue_scratch);
    }
    try self.storeSavedRegsWithScratch(self.prologue_scratch);
}

fn emitPrologue(self: *Emitter) Error!void {
    try emitFramePrologue(self);
    try spillParams(self);
    try emitCanaryInit(self);
}

fn emitFrameEpilogue(self: *Emitter) Error!void {
    for (mir_config.callee_gprs, 0..) |id, i| {
        if (!self.alloc.callee_used[i]) continue;
        const reg = try mir_config.regFromId(id);
        try self.loadSlotGprUsing(reg, self.callee_gpr_disp[i], self.epilogue_scratch);
    }
    for (mir_config.callee_fprs, 0..) |id, i| {
        if (!self.alloc.callee_fpr_used[i]) continue;
        const fpr = try mir_config.fprFromId(id);
        try self.loadSlotFprUsing(fpr, self.callee_fpr_disp[i], 64, self.epilogue_scratch);
    }
    try self.loadSavedRegsWithScratch(self.epilogue_scratch);
    try self.loadSlotGprUsing(R.ra, self.ra_disp, self.epilogue_scratch);
    try self.loadSlotGprUsing(R.s0, self.s0_disp, self.epilogue_scratch);
    try self.adjustSpWithScratch(@intCast(self.total_frame), self.epilogue_scratch);
}

fn emitEdgeCopies(self: *Emitter, edge: mir.Edge) Error!void {
    return mir_edges.emitEdgeCopies(self, edge);
}

fn loadReturnGpr(self: *Emitter, vreg: mir.VReg, dst: encode.Reg) Error!void {
    const location = try self.locationOf(vreg);
    switch (location) {
        .gpr => |id| try self.emitMoveGpr(dst, try mir_config.regFromId(id)),
        .slot => try self.loadSlotGprUsing(dst, try self.valueDisp(vreg), self.epilogue_scratch),
        .fpr, .unused => return error.Unsupported,
    }
}

fn loadReturnFpr(self: *Emitter, vreg: mir.VReg, dst: encode.FReg) Error!void {
    const ty = self.func.vregs[vreg].ty;
    if (ty.bits != 32 and ty.bits != 64) return error.Unsupported;
    const location = try self.locationOf(vreg);
    switch (location) {
        .fpr => |id| try self.moveFprBits(dst, try mir_config.fprFromId(id), ty.bits),
        .slot => try self.loadSlotFprUsing(dst, try self.valueDisp(vreg), ty.bits, self.epilogue_scratch),
        .gpr, .unused => return error.Unsupported,
    }
}

fn emitRet(self: *Emitter, inst: mir.Inst) Error!void {
    _ = try mir_isel.requireOpName("ret", 0, &.{.RET});
    const ret_ty = self.func.ret_ty;
    var preserve_gpr: ?encode.Reg = null;
    var preserve_gpr2: ?encode.Reg = null;
    var preserve_fpr: ?encode.FReg = null;
    if (self.customPtr()) |custom| {
        if (self.func.ret_arity != 1) return error.Unsupported;
        if (ret_ty.kind == .void) {
            if (inst.operands.len != 0) return error.Unsupported;
        } else {
            if (inst.operands.len != 1) return error.Unsupported;
            const value = inst.operands[0];
            const loc = try abi.returnLocationForMir(custom, ret_ty);
            switch (loc) {
                .void => return error.Unsupported,
                .gpr => |reg| {
                    try loadReturnGpr(self, value, reg);
                    switch (ret_ty.kind) {
                        .int => try self.canonicalizeReg(reg, ret_ty.bits),
                        .ptr, .ref => {},
                        else => return error.Unsupported,
                    }
                    preserve_gpr = reg;
                },
                .fpr => |fpr| {
                    try loadReturnFpr(self, value, fpr);
                    preserve_fpr = fpr;
                },
            }
        }
    } else if (ret_ty.kind != .void) {
        if (self.func.ret_arity == 2) {
            if (inst.operands.len != 2) return error.Unsupported;
            try self.loadRaw(inst.operands[1], R.a1);
            try self.canonicalizeReg(R.a1, self.func.vregs[inst.operands[1]].ty.bits);
            try self.loadRaw(inst.operands[0], R.a0);
            try self.canonicalizeReg(R.a0, ret_ty.bits);
            preserve_gpr = R.a0;
            preserve_gpr2 = R.a1;
        } else {
            if (inst.operands.len != 1) return error.Unsupported;
            const value = inst.operands[0];
            switch (ret_ty.kind) {
                .float => {
                    try self.loadFloat(value, encode.FRegs.fa0);
                    preserve_fpr = encode.FRegs.fa0;
                },
                .int => {
                    try self.loadRaw(value, R.a0);
                    if (ret_ty.bits == 32) {
                        try self.signExtend64(R.a0, 32);
                    } else {
                        try self.canonicalizeReg(R.a0, ret_ty.bits);
                    }
                    preserve_gpr = R.a0;
                },
                .ptr, .ref => {
                    try self.loadRaw(value, R.a0);
                    preserve_gpr = R.a0;
                },
                else => return error.Unsupported,
            }
        }
    } else if (inst.operands.len != 0) {
        return error.Unsupported;
    }
    if (!self.plan.isFast(self.current_block)) {
        try emitCanaryCheck(self);
        try emitFrameEpilogue(self);
    }
    try hardening_emit.emitClearCallClobbered(self, preserve_gpr, preserve_gpr2, preserve_fpr);
    try encode.encode_RET(self.enc);
}

fn emitSimpleBranch(self: *Emitter, inst: mir.Inst) Error!void {
    const info = switch (inst.extra) {
        .brif => |b| b,
        else => return error.Unsupported,
    };
    const cond_vreg = inst.operands[0];
    const cond_reg: encode.Reg = if (try self.gprLocation(cond_vreg)) |reg| reg else blk: {
        try self.loadRaw(cond_vreg, R.t0);
        break :blk R.t0;
    };
    try self.emitFusedBranch(.ne, cond_reg, R.zero, info);
}

fn emitTerminator(self: *Emitter, inst: mir.Inst) Error!void {
    switch (inst.op) {
        .br => {
            const edge = switch (inst.extra) {
                .edge => |e| e,
                else => return error.Unsupported,
            };
            if (edge.target >= self.func.blocks.len) return error.InvalidBlock;
            const label = self.jump_targets[edge.target];
            try emitEdgeCopies(self, edge);
            if (self.fallthrough_block == null or self.fallthrough_block.? != label) {
                try self.emitJmp(label);
            }
        },
        .brif => try emitSimpleBranch(self, inst),
        .ret => try emitRet(self, inst),
        .unreachable_ => try self.emitTrap(inst.trap_code),
        else => return error.Unsupported,
    }
}

fn emitBlock(self: *Emitter, block_index: u32) Error!void {
    if (block_index >= self.func.blocks.len) return error.InvalidBlock;
    const block = &self.func.blocks[block_index];
    if (block_index >= self.labels.items.len) return error.InvalidBlock;
    self.current_block = block_index;
    self.labels.items[block_index] = self.enc.len();
    if (self.plan.prologue_block) |prologue_block| {
        if (prologue_block == block_index) {
            try emitFramePrologue(self);
            try emitCanaryInit(self);
            self.prologue_end = self.enc.len() - self.start;
        }
    }

    var terminated = false;
    var index: usize = 0;
    while (index < block.insts.len) {
        const inst = block.insts[index];
        try self.recordLine(inst.source_loc);
        if (inst.op.isTerminator()) {
            try emitTerminator(self, inst);
            terminated = true;
            break;
        }
        if (inst.op == .icmp) {
            if (inst.dst) |dst| {
                if (dst < self.use_counts.len and self.use_counts[dst] == 1 and index + 1 < block.insts.len) {
                    const next = block.insts[index + 1];
                    if (next.op == .brif and next.operands.len > 0 and next.operands[0] == dst) {
                        const info = switch (next.extra) {
                            .brif => |b| b,
                            else => return error.Unsupported,
                        };
                        try mir_ops.emitIcmpBranch(self, inst, info);
                        terminated = true;
                        break;
                    }
                }
            }
        }
        if (inst.op.isCallLike()) self.stackmap.suppressed = inst.nogc;
        if (inst.isSafepoint() and self.func.gc_strategy != null) {
            const site = mir_stackmap.siteAt(
                self.root_sites,
                block_index,
                @intCast(index),
            ) orelse return error.MissingStackmapSite;
            self.stackmap.pending = site.roots;
            self.stackmap.pending_derived = site.derived;
        }
        try mir_ops.emitInst(self, inst);
        if (inst.op == .call and inst.tail) {
            terminated = true;
            break;
        }
        index += 1;
    }
    if (!terminated) return error.MissingTerminator;
}

fn emitBlocks(self: *Emitter) Error!void {
    const threading = try shared_edges.threadEmptyBlocks(
        self.arena,
        self.func,
        self.alloc,
        self.frame.value_disp,
        try shrink.blockOrder(self.arena, self.func, &self.plan),
        self.plan.prologue_block,
    );
    self.jump_targets = threading.targets;

    const order = threading.order;
    for (order, 0..) |block_index, order_index| {
        self.fallthrough_block = if (order_index + 1 < order.len) order[order_index + 1] else null;
        try emitBlock(self, block_index);
    }

    for (threading.targets, 0..) |target_block, block_index| {
        self.labels.items[block_index] = self.labels.items[target_block];
    }
}

pub fn supports(func: *const ir.Function) bool {
    if (!mir_lower.supports(func, &mir_config.lower_config)) return false;
    if (!ir_escape.tailCallsKeepFrameUnreachable(func)) return false;
    return true;
}

fn alignUp(value: u64, alignment: u64) u64 {
    return (value + alignment - 1) & ~(alignment - 1);
}

pub fn compileFunction(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    func: *const ir.Function,
    enc: *encode.Encoder,
    relocs: *std.ArrayList(ct.Reloc),
    traps: *std.ArrayList(ct.TrapInfo),
    stackmap_sites: *std.ArrayList(runtime_stackmap.Site),
    recorder: debug_info.Recorder,
    opt_level: u8,
    target_config: *const mir_target.Config,
    hardening: ct.HardeningOptions,
) Error!FunctionInfo {
    var custom_conv: ?abi.Convention = null;
    if (func.cc == .custom) {
        custom_conv = abi.resolve(arena, func.module, func.cc) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unsupported,
        };
    } else if (func.cc != .c) {
        return error.Unsupported;
    }
    const custom_ptr: ?*const abi.Convention = if (custom_conv) |*conv| conv else null;
    try abi.validateFunctionSignature(func, custom_ptr);
    const slot_mode = abi.needsSlotMode(func);
    const obligations: []const abi.Preserved = if (custom_ptr) |conv|
        conv.preserved
    else
        try abi.cPreserved(arena);
    const saved_regs: []const abi.Preserved = if (custom_ptr != null)
        obligations
    else if (abi.functionHasCustomNonTailCall(func))
        obligations
    else
        &.{};

    var prologue_scratch: encode.Reg = R.t0;
    var spill_scratch: encode.Reg = R.t0;
    var spill_addr_scratch: encode.Reg = R.t1;
    var epilogue_scratch: encode.Reg = R.t0;
    if (slot_mode) {
        var param_gprs = @as([32]bool, @splat(false));
        abi.collectParamArgRegs(custom_ptr, func, &param_gprs);
        var obligation_gprs = @as([32]bool, @splat(false));
        abi.collectObligationGprs(obligations, &obligation_gprs);

        var prologue_excluded = @as([32]bool, @splat(false));
        for (0..32) |index| {
            prologue_excluded[index] = param_gprs[index] or obligation_gprs[index];
        }
        prologue_scratch = abi.pickScratch(&prologue_excluded, obligations, null) orelse return error.Unsupported;
        spill_scratch = abi.pickScratch(&param_gprs, &.{}, null) orelse return error.Unsupported;
        spill_addr_scratch = abi.pickScratch(&param_gprs, &.{}, spill_scratch) orelse return error.Unsupported;

        var epilogue_excluded = obligation_gprs;
        abi.collectReturnGprs(custom_ptr, func, &epilogue_excluded);
        epilogue_scratch = abi.pickScratch(&epilogue_excluded, obligations, null) orelse return error.Unsupported;
    }

    const mir_func = try mir_lower.lower(arena, func, &mir_config.lower_config);
    try mir_opt.optimize(arena, mir_func, &mir_config.opt_config);
    if (opt_level >= 1) {
        if (target_config.sched_model) |model| {
            const sched_config = mir_sched.Config.fromTarget(target_config);
            _ = try mir_sched.schedulePre(arena, mir_func, model, sched_config);
        }
    }
    const stackmap_pre = try mir_stackmap.analyzeForAlloc(arena, mir_func);
    const forced_slots: ?[]const bool = if (slot_mode) blk: {
        const forced = try arena.alloc(bool, mir_func.vregs.len);
        @memset(forced, true);
        break :blk forced;
    } else stackmap_pre.forced;
    const alloc = try regalloc.allocateWithOptions(
        arena,
        mir_func,
        target_config,
        .{ .opt_level = opt_level, .force_slots = forced_slots },
    );

    var max_params: usize = 0;
    for (mir_func.blocks) |block| {
        max_params = @max(max_params, block.params.len);
    }
    const want_canary = hardening.stack_protector and hardening_mod.mirNeedsCanary(mir_func);
    const frame = try mir_frame.layoutFrameWithCanary(
        arena,
        mir_func,
        &alloc,
        max_params,
        target_config,
        want_canary,
        0,
    );
    const guard: ?hardening_mod.Guard = if (want_canary)
        hardening_mod.platformGuard(.riscv64, hardening.runtime)
    else
        null;
    if (opt_level >= 1) {
        if (target_config.sched_model) |model| {
            const sched_config = mir_sched.Config.fromTarget(target_config);
            _ = try mir_sched.schedulePost(arena, mir_func, &alloc, &frame, model, sched_config);
        }
    }
    const root_sites = try mir_stackmap.computeRootSites(
        arena,
        mir_func,
        frame.value_disp,
        alloc.locations,
    );
    const use_counts = try mir_analysis.computeUseCounts(arena, mir_func);

    const callee_gpr_disp = try arena.alloc(i32, mir_config.callee_gprs.len);
    @memset(callee_gpr_disp, no_disp);
    const callee_fpr_disp = try arena.alloc(i32, mir_config.callee_fprs.len);
    @memset(callee_fpr_disp, no_disp);
    var cursor: u64 = frame.frame_size;
    cursor = alignUp(cursor, 8);
    const ra_disp: i32 = @intCast(cursor);
    cursor += 8;
    const s0_disp: i32 = @intCast(cursor);
    cursor += 8;
    for (alloc.callee_used, 0..) |used, i| {
        if (!used) continue;
        cursor = alignUp(cursor, 8);
        callee_gpr_disp[i] = @intCast(cursor);
        cursor += 8;
    }
    for (alloc.callee_fpr_used, 0..) |used, i| {
        if (!used) continue;
        cursor = alignUp(cursor, 8);
        callee_fpr_disp[i] = @intCast(cursor);
        cursor += 8;
    }
    const saved_disps = try arena.alloc(i32, saved_regs.len);
    for (saved_disps) |*disp| {
        cursor = alignUp(cursor, 8);
        disp.* = @intCast(cursor);
        cursor += 8;
    }
    const frame_align: u64 = if (custom_ptr) |conv|
        @max(@as(u64, 16), @as(u64, conv.stack_align))
    else
        16;
    const total_frame = alignUp(cursor, frame_align);
    if (total_frame > ct.max_frame_size) return error.OutputTooLarge;

    const plan: shrink.Plan = if (arg_places.hasStackParams(mir_func, target_config))
        .{}
    else
        try shrink.analyze(arena, mir_func, &alloc, &frame, target_config);

    try encode.padTo(enc, 16);
    const start = enc.len();
    if (start > std.math.maxInt(u32)) return error.OutputTooLarge;

    var self = Emitter{
        .gpa = gpa,
        .arena = arena,
        .enc = enc,
        .relocs = relocs,
        .traps = traps,
        .func = mir_func,
        .alloc = &alloc,
        .frame = frame,
        .plan = plan,
        .start = start,
        .callee_gpr_disp = callee_gpr_disp,
        .callee_fpr_disp = callee_fpr_disp,
        .ra_disp = ra_disp,
        .s0_disp = s0_disp,
        .total_frame = @intCast(total_frame),
        .labels = .empty,
        .fixups = .empty,
        .use_counts = use_counts,
        .recorder = recorder,
        .stackmap = .{
            .gpa = gpa,
            .sites = stackmap_sites,
            .frame_size = @intCast(total_frame),
            .enabled = mir_func.gc_strategy != null,
        },
        .root_sites = root_sites,
        .hardening = hardening,
        .guard = guard,
        .func_cc = func.cc,
        .custom = custom_conv,
        .module = func.module,
        .slot_mode = slot_mode,
        .saved_regs = saved_regs,
        .saved_disps = saved_disps,
        .obligations = obligations,
        .prologue_scratch = prologue_scratch,
        .spill_scratch = spill_scratch,
        .spill_addr_scratch = spill_addr_scratch,
        .epilogue_scratch = epilogue_scratch,
    };
    for (mir_func.blocks) |_| {
        try self.labels.append(arena, ct.no_label);
    }

    if (plan.frameless or plan.prologue_block != null) {
        try spillParams(&self);
    } else {
        try emitPrologue(&self);
    }
    self.prologue_end = enc.len() - start;
    try emitBlocks(&self);
    try self.resolveFixups();

    const end = enc.len();
    const size = end - start;
    if (size > std.math.maxInt(u32)) return error.OutputTooLarge;
    const unwind = try buildUnwind(
        &alloc,
        callee_gpr_disp,
        callee_fpr_disp,
        ra_disp,
        s0_disp,
        total_frame,
        plan.frameless,
        self.prologue_end,
        saved_regs,
        saved_disps,
    );
    if (recorder.locations) |locations| {
        locations.* = .{
            .values = try mir_debug.collectMirLocations(
                arena,
                func,
                mir_func,
                &alloc,
                &frame,
                @intCast(unwind.cfa_offset),
                mir_config,
            ),
        };
    }
    return .{
        .name = func.name,
        .offset = @intCast(start),
        .size = @intCast(size),
        .unwind = unwind,
    };
}

fn buildUnwind(
    alloc: *const regalloc.Alloc,
    callee_gpr_disp: []const i32,
    callee_fpr_disp: []const i32,
    ra_disp: i32,
    s0_disp: i32,
    total_frame: u64,
    frameless: bool,
    prologue_end: usize,
    saved_regs: []const abi.Preserved,
    saved_disps: []const i32,
) Error!ct.UnwindInfo {
    var unwind: ct.UnwindInfo = .{};
    if (frameless) {
        unwind.cfa_offset = 0;
        unwind.prologue_end = 0;
        return unwind;
    }
    if (total_frame > std.math.maxInt(u32)) return error.OutputTooLarge;
    unwind.cfa_offset = @intCast(total_frame);
    if (prologue_end > std.math.maxInt(u32)) return error.OutputTooLarge;
    unwind.prologue_end = @intCast(prologue_end);
    if (ra_disp < 0 or s0_disp < 0) return error.MissingSlot;
    const frame_i32: i32 = @intCast(total_frame);
    try unwind.addSavedReg(1, frame_i32 - ra_disp);
    try unwind.addSavedReg(8, frame_i32 - s0_disp);
    for (alloc.callee_used, 0..) |used, i| {
        if (!used) continue;
        if (callee_gpr_disp[i] < 0) return error.MissingSlot;
        try unwind.addSavedReg(@intCast(mir_config.callee_gprs[i]), frame_i32 - callee_gpr_disp[i]);
    }
    for (alloc.callee_fpr_used, 0..) |used, i| {
        if (!used) continue;
        if (callee_fpr_disp[i] < 0) return error.MissingSlot;
        try unwind.addSavedReg(32 + @as(u16, mir_config.callee_fprs[i]), frame_i32 - callee_fpr_disp[i]);
    }
    for (saved_regs, saved_disps) |item, disp| {
        if (disp < 0) return error.MissingSlot;
        switch (item) {
            .gpr => |reg| try unwind.addSavedReg(@as(u16, reg), frame_i32 - disp),
            .fpr => |fpr| try unwind.addSavedReg(32 + @as(u16, fpr), frame_i32 - disp),
        }
    }
    return unwind;
}
