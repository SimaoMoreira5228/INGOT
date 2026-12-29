const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const mir = @import("../../../mir/mod.zig");
const ct = @import("../types.zig");
const encode = @import("riscv64_gen");
const mir_config = @import("config.zig");
const mir_ops = @import("ops.zig");
const mir_isel = @import("isel.zig");
const mir_memory = @import("memory.zig");
const mir_lower = @import("../../../mir/lower/mod.zig");
const mir_opt = @import("../../../mir/opt/mod.zig");
const mir_sched = @import("../../../sched/mod.zig");
const mir_target = @import("../../../mir/target.zig");
const regalloc = @import("../../../regalloc/mod.zig");
const mir_frame = @import("../../../mir/frame/layout.zig");
const mir_analysis = @import("../../../mir/analysis.zig");
const shared_edges = @import("../../../mir/edges.zig");
const shrink = @import("../../../mir/frame/shrink.zig");
const jump_table = @import("../../../mir/jump_table.zig");
const switch_dispatch = @import("switch_dispatch.zig");
const mir_emit = @import("emit.zig");
const hardening_mod = @import("../../../mir/frame/hardening.zig");
const mir_debug = @import("../../../mir/debug.zig");
const debug_info = @import("../../../emit/dwarf/debug_info.zig");
const runtime_stackmap = @import("../../../runtime/stackmap.zig");
const arg_places = @import("../../../mir/arg_places.zig");
const mir_call = @import("call.zig");
const mir_varargs = @import("varargs.zig");
const frame_link = @import("frame_link.zig");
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
    for (self.func.params, 0..) |vreg, i| {
        const ty = self.func.vregs[vreg].ty;
        switch (assigner.next(ty.kind == .float, arg_places.markOf(self.func.param_places, i))) {
            .fpr => |index| try spillFloatParam(self, vreg, abi.float_arg_regs[index]),
            .gpr => |index| if (ty.kind == .float) {
                try self.storeRaw(vreg, abi.int_arg_regs[index]);
            } else {
                try spillIntParam(self, vreg, abi.int_arg_regs[index]);
            },
            .stack => {},
            .result_register => return error.Unsupported,
        }
    }

    // NOTE: register parameters move first, since loading a stack one may overwrite an argument register.
    var stack_pass = arg_places.Assigner.init(&mir_config.target_config);
    for (self.func.params, 0..) |vreg, i| {
        const place = stack_pass.next(self.func.vregs[vreg].ty.kind == .float, arg_places.markOf(self.func.param_places, i));
        if (place == .stack) try loadStackParam(self, vreg, place.stack);
    }
}

fn loadStackParam(self: *Emitter, vreg: mir.VReg, index: usize) Error!void {
    const disp: i32 = @intCast(self.total_frame + self.va_save_bytes + index * arg_places.stack_slot_size);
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
    if (self.pic) return mir_memory.emitGotLoad(self, reg, symbol);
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

const anchor_size = 16;
// SECURITY: aligning by more than a page could step over the guard page.
const max_realignment = 4096;

fn emitFramePrologue(self: *Emitter) Error!void {
    try mir_varargs.emitSaveArea(self);
    if (self.hardening.stack_clash and self.total_frame > 4096) {
        try emitStackProbe(self, self.total_frame);
    } else {
        try self.adjustSpWithScratch(-@as(i64, self.total_frame), self.prologue_scratch);
    }
    try self.storeSlotGprUsing(R.ra, self.ra_disp, self.prologue_scratch);
    try self.storeSlotGprUsing(R.s0, self.s0_disp, self.prologue_scratch);
    try frame_link.setFramePointer(self);
    if (self.dynamic and !self.hardening.keep_frame_pointer) self.base = R.s0;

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
    if (self.dynamic and self.hardening.keep_frame_pointer) {
        try self.emitMoveGpr(frame_link.dynamic_base, R.sp);
        self.base = frame_link.dynamic_base;
    }
}

// NOTE: saved registers sit at fixed distances from `s0`; the unwind entry reads `s0` below the aligned frame.
fn realignFrame(self: *Emitter) Error!void {
    const alignment = self.realignment() orelse return;
    const bytes = self.total_frame + anchor_size;
    if (self.hardening.stack_clash and bytes > 4096) {
        try emitStackProbe(self, bytes);
    } else {
        try self.adjustSpWithScratch(-@as(i64, bytes), self.prologue_scratch);
    }
    try self.loadImm(self.prologue_scratch, @bitCast(-@as(i64, alignment)));
    try encode.encode_AND(self.enc, R.sp, R.sp, self.prologue_scratch);
    try self.storeSlotGprUsing(R.s0, @intCast(self.total_frame), self.prologue_scratch);
}

fn emitPrologue(self: *Emitter) Error!void {
    try emitFramePrologue(self);
    try realignFrame(self);
    try spillParams(self);
    try emitCanaryInit(self);
}

fn emitFrameEpilogue(self: *Emitter) Error!void {
    if (self.realignment() != null or self.dynamic) try frame_link.returnToSaveArea(self, self.epilogue_scratch);
    // NOTE: `s0` is restored here, so read relative to `sp`.
    const base = self.base;
    defer self.base = base;
    self.base = R.sp;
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
    if (self.va_save_bytes != 0) {
        try self.adjustSpWithScratch(@intCast(self.va_save_bytes), self.epilogue_scratch);
    }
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
    var keep_gprs: u32 = 0;
    var keep_fprs: u32 = 0;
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
                    keep_gprs = hardening_emit.registerBit(reg);
                },
                .fpr => |fpr| {
                    try loadReturnFpr(self, value, fpr);
                    keep_fprs = hardening_emit.registerBit(fpr);
                },
            }
        }
    } else {
        try mir_call.loadResults(self, inst, &keep_gprs, &keep_fprs);
    }
    if (!self.plan.isFast(self.current_block)) {
        try emitCanaryCheck(self);
        try emitFrameEpilogue(self);
    }
    try hardening_emit.emitClearCallClobbered(self, keep_gprs, keep_fprs);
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
            try self.emitEdgeCopies(edge);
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

    if (self.switches.skipped[block_index]) return;

    var terminated = false;
    var index: usize = 0;
    while (index < block.insts.len) {
        if (index + 2 == block.insts.len) {
            if (self.switches.tables[block_index]) |table| {
                try self.recordLine(block.insts[index].source_loc);
                try switch_dispatch.emit(self, table);
                terminated = true;
                break;
            }
        }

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
    self.switches = try jump_table.plan(self.arena, self.func, self.use_counts, self.plan.prologue_block);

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
    requested: ct.HardeningOptions,
    pic: bool,
) Error!FunctionInfo {
    var hardening = requested;
    // NOTE: the frame address is read from the frame pointer.
    if (func.takesFrameAddress()) hardening.keep_frame_pointer = true;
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
    if (custom_ptr) |conv| try frame_link.checkConvention(conv, hardening.keep_frame_pointer, false);
    const slot_mode = abi.needsSlotMode(func);
    const obligations: []const abi.Preserved = if (custom_ptr) |conv|
        conv.preserved
    else
        try abi.cPreserved(arena);
    var saved_regs: []const abi.Preserved = if (custom_ptr != null)
        obligations
    else if (abi.functionHasCustomNonTailCall(func))
        obligations
    else
        &.{};
    if (hardening.keep_frame_pointer) saved_regs = try abi.withoutGpr(arena, saved_regs, R.s0);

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

    var lower_config = mir_config.lower_config;
    lower_config.pic = pic;
    const mir_func = try mir_lower.lower(arena, func, &lower_config);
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
    const dynamic = mir_func.hasDynamicFrame();
    const reserves_base = dynamic and hardening.keep_frame_pointer;
    var registers = target_config.*;
    if (reserves_base) registers = registers.withoutLastCalleeGpr();
    var alloc = try regalloc.allocateWithOptions(
        arena,
        mir_func,
        &registers,
        .{ .opt_level = opt_level, .force_slots = forced_slots },
    );
    if (reserves_base) {
        const used = try arena.alloc(bool, target_config.callee_gprs.len);
        @memcpy(used[0..alloc.callee_used.len], alloc.callee_used);
        used[used.len - 1] = true;
        alloc.callee_used = used;
    }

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
    var ra_disp: i32 = @intCast(cursor);
    var s0_disp: i32 = @intCast(cursor + 8);
    if (!hardening.keep_frame_pointer) cursor += frame_link.link_bytes;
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
    if (hardening.keep_frame_pointer) cursor = alignUp(cursor, 8) + frame_link.link_bytes;
    const total_frame = alignUp(cursor, frame_align);
    if (total_frame > ct.max_frame_size) return error.OutputTooLarge;
    if (hardening.keep_frame_pointer) {
        ra_disp = @intCast(total_frame - 8);
        s0_disp = @intCast(total_frame - 16);
    }

    const realigned = custom_conv != null and custom_conv.?.stack_align > 16;
    if (dynamic and (custom_conv != null or mir_func.gc_strategy != null)) return error.Unsupported;
    if (realigned and custom_conv.?.stack_align > max_realignment) return error.Unsupported;
    const full_frame = arg_places.hasStackParams(mir_func, target_config) or mir_func.variadic or realigned or dynamic;
    const plan: shrink.Plan = if (full_frame or hardening.keep_frame_pointer)
        .{}
    else
        try shrink.analyze(arena, mir_func, &alloc, &frame, target_config);

    const marks = .{
        .code = enc.len(),
        .relocs = relocs.items.len,
        .traps = traps.items.len,
        .stackmap_sites = stackmap_sites.items.len,
        .lines = if (recorder.lines) |lines| lines.items.len else 0,
    };
    var self: Emitter = undefined;
    var start: usize = 0;
    var long_branches = false;
    while (true) {
        try encode.padTo(enc, 16);
        start = enc.len();
        if (start > std.math.maxInt(u32)) return error.OutputTooLarge;

        self = Emitter{
            .long_branches = long_branches,
            .gpa = gpa,
            .arena = arena,
            .enc = enc,
            .relocs = relocs,
            .traps = traps,
            .pic = pic,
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
            .va_save_bytes = mir_varargs.saveBytes(mir_func),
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
            .dynamic = dynamic,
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

        if (func.debug) |described| {
            var declared = described.loc;
            declared.prologue = true;
            try self.recorder.record(enc.len(), declared);
        }
        if (plan.frameless or plan.prologue_block != null) {
            try spillParams(&self);
        } else {
            try emitPrologue(&self);
        }
        self.prologue_end = enc.len() - start;
        try emitBlocks(&self);
        try self.resolveFixups();

        if (!self.branch_out_of_reach or long_branches) break;
        long_branches = true;
        enc.code.shrinkRetainingCapacity(marks.code);
        relocs.shrinkRetainingCapacity(marks.relocs);
        traps.shrinkRetainingCapacity(marks.traps);
        stackmap_sites.shrinkRetainingCapacity(marks.stackmap_sites);
        if (recorder.lines) |lines| lines.shrinkRetainingCapacity(marks.lines);
    }

    const end = enc.len();
    const size = end - start;
    if (size > std.math.maxInt(u32)) return error.OutputTooLarge;
    var unwind = try buildUnwind(
        &alloc,
        callee_gpr_disp,
        callee_fpr_disp,
        ra_disp,
        s0_disp,
        total_frame,
        self.va_save_bytes,
        plan.frameless,
        self.prologue_end,
        saved_regs,
        saved_disps,
    );
    if (realigned) {
        unwind.anchor_slot = @intCast(total_frame);
        const below_entry: u64 = if (hardening.keep_frame_pointer) 0 else total_frame;
        unwind.anchor_bias = @intCast(below_entry + self.va_save_bytes);
    }
    if (dynamic) unwind.cfa_register = if (hardening.keep_frame_pointer) frame_link.dynamic_base else R.s0;
    // NOTE: locations are relative to the entry `sp`, at no fixed distance in a realigned frame.
    if (recorder.locations) |locations| if (!realigned) {
        locations.* = .{
            .values = try mir_debug.collectMirLocations(
                arena,
                func,
                mir_func,
                &frame,
                @intCast(unwind.cfa_offset),
            ),
        };
    };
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
    va_save_bytes: u32,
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
    unwind.cfa_offset = @intCast(total_frame + va_save_bytes);
    if (prologue_end > std.math.maxInt(u32)) return error.OutputTooLarge;
    unwind.prologue_end = @intCast(prologue_end);
    if (ra_disp < 0 or s0_disp < 0) return error.MissingSlot;
    const frame_i32: i32 = @intCast(total_frame + va_save_bytes);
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
