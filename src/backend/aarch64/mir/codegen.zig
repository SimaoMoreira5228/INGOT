const std = @import("std");
const mir_vector = @import("vector.zig");
const ir = @import("../../../ir/mod.zig");
const mir = @import("../../../mir/mod.zig");
const ct = @import("../types.zig");
const encode = @import("aarch64_gen");
const mir_config = @import("config.zig");
const mir_ops = @import("ops.zig");
const compare_branch = @import("../../../mir/compare_branch.zig");
const mir_isel = @import("isel.zig");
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
const hardening_emit = @import("../hardening.zig");
const mir_debug = @import("../../../mir/debug.zig");
const debug_info = @import("../../../emit/dwarf/debug_info.zig");
const runtime_stackmap = @import("../../../runtime/stackmap.zig");
const mir_stackmap = @import("../../../mir/stackmap.zig");

const Error = ct.Error;
const FunctionInfo = ct.FunctionInfo;
const no_disp = mir_frame.no_disp;
const Emitter = mir_emit.Emitter;
const R = encode.Regs;
const frame_register = R.x28;
const conventions_emit = @import("conventions.zig");
const ir_escape = @import("../../../ir/escape.zig");
const arg_places = @import("../../../mir/arg_places.zig");
const mir_convention = @import("../../../mir/convention.zig");
const int_arg_regs = [_]encode.Reg{
    R.x0, R.x1, R.x2, R.x3, R.x4, R.x5, R.x6, R.x7,
};

fn spillParams(self: *Emitter) Error!void {
    var assigner = arg_places.Assigner.init(&mir_config.target_config);
    for (self.func.params, 0..) |vreg, i| {
        if (vreg >= self.func.vregs.len) return error.MissingSlot;
        const ty = self.func.vregs[vreg].ty;
        const location = try self.locationOf(vreg);
        const place = assigner.next(ty.kind == .float, arg_places.markOf(self.func.param_places, i));
        if (place == .stack) continue;
        switch (ty.kind) {
            .float => {
                if (ty.bits != 32 and ty.bits != 64) return error.Unsupported;
                const src: encode.FReg = @intCast(place.fpr);
                switch (location) {
                    .fpr => |id| {
                        const dst = try mir_config.fprFromId(id);
                        try self.moveFprBits(dst, src, ty.bits);
                    },
                    .slot => try self.storeSlotFpr(src, try self.valueDisp(vreg), ty.bits),
                    .gpr, .unused => return error.Unsupported,
                }
            },
            .ptr, .ref => {
                const src = if (place == .result_register) R.x8 else int_arg_regs[place.gpr];
                switch (location) {
                    .gpr => |id| {
                        const dst = try mir_config.regFromId(id);
                        try self.emitMoveGpr(dst, src);
                    },
                    .slot => try self.storeSlotGpr(src, try self.valueDisp(vreg)),
                    .fpr, .unused => return error.Unsupported,
                }
            },
            .int => {
                if (ty.bits != 1 and ty.bits != 8 and ty.bits != 16 and ty.bits != 32 and ty.bits != 64) {
                    return error.Unsupported;
                }
                const src = if (place == .result_register) R.x8 else int_arg_regs[place.gpr];
                switch (location) {
                    .gpr => |id| {
                        const dst = try mir_config.regFromId(id);
                        try self.emitMoveGpr(dst, src);
                        try self.canonicalizeReg(dst, ty.bits);
                    },
                    .slot => {
                        try self.emitMoveGpr(R.x16, src);
                        try self.canonicalizeReg(R.x16, ty.bits);
                        try self.storeSlotGpr(R.x16, try self.valueDisp(vreg));
                    },
                    .fpr, .unused => return error.Unsupported,
                }
            },
            else => return error.Unsupported,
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
    const frame_linkage = 16;
    const above = frame_linkage + index * arg_places.stack_slot_size;
    const disp: i32 = @intCast(self.total_frame + above);
    const ty = self.func.vregs[vreg].ty;
    switch (try self.locationOf(vreg)) {
        .gpr => |id| {
            const dst = try mir_config.regFromId(id);
            try self.loadSlotGpr(dst, disp);
            if (ty.kind == .int) try self.canonicalizeReg(dst, ty.bits);
        },
        .fpr => |id| {
            const dst = try mir_config.fprFromId(id);
            try self.loadSlotFprUsing(dst, disp, ty.bits, R.x17);
        },
        .slot => {
            try self.loadSlotGpr(R.x16, disp);
            if (ty.kind == .int) try self.canonicalizeReg(R.x16, ty.bits);
            try self.storeSlotGpr(R.x16, try self.valueDisp(vreg));
        },
        .unused => return error.MissingSlot,
    }
}

fn subSp(self: *Emitter, bytes: u32) Error!void {
    if (bytes == 0) return;
    if (bytes <= 4095) {
        try encode.encode_SUB64ri(self.enc, R.sp, R.sp, @intCast(bytes));
        return;
    }
    try encode.encode_ADD64ri(self.enc, R.x16, R.sp, 0);
    try self.emitSubConstant(R.x16, bytes);
    try encode.encode_ADD64ri(self.enc, R.sp, R.x16, 0);
}

fn addSp(self: *Emitter, bytes: u32) Error!void {
    if (bytes == 0) return;
    if (bytes <= 4095) {
        try encode.encode_ADD64ri(self.enc, R.sp, R.sp, @intCast(bytes));
        return;
    }
    try encode.encode_ADD64ri(self.enc, R.x16, R.sp, 0);
    try self.emitAddConstant(R.x16, bytes);
    try encode.encode_ADD64ri(self.enc, R.sp, R.x16, 0);
}

fn emitFramePrologue(self: *Emitter) Error!void {
    try encode.encode_STP64pre(self.enc, R.x29, R.x30, R.sp, -16);
    try encode.encode_ADD64ri(self.enc, R.x29, R.sp, 0);
    if (self.hardening.stack_clash and self.total_frame > 4096) {
        try hardening_emit.emitStackProbe(self, self.total_frame, R.x16);
    } else {
        try subSp(self, self.total_frame);
    }

    for (mir_config.callee_gprs, 0..) |id, i| {
        if (!self.alloc.callee_used[i]) continue;
        const reg = try mir_config.regFromId(id);
        try self.storeSlotGpr(reg, self.callee_gpr_disp[i]);
    }
    for (mir_config.callee_fprs, 0..) |id, i| {
        if (!self.alloc.callee_fpr_used[i]) continue;
        const fpr = try mir_config.fprFromId(id);
        try self.storeSlotFpr(fpr, self.callee_fpr_disp[i], 64);
    }
}

fn emitParams(self: *Emitter) Error!void {
    if (self.conventions.own) |own| {
        try conventions_emit.storeParams(self, own);
    } else {
        try spillParams(self);
    }
}

fn emitPrologue(self: *Emitter) Error!void {
    try emitFramePrologue(self);
    if (self.dynamic) {
        try encode.encode_ADD64ri(self.enc, frame_register, R.sp, 0);
        self.base = frame_register;
    }
    try conventions_emit.saveRegisters(self);
    try conventions_emit.realignFrame(self);
    try emitParams(self);
    if (self.guard) |guard| try hardening_emit.emitMirCanaryInit(self, guard);
}

fn emitFrameEpilogue(self: *Emitter) Error!void {
    // NOTE: the frame register is restored here, so read relative to `sp`.
    const base = self.base;
    defer self.base = base;
    if (self.dynamic) {
        try encode.encode_ADD64ri(self.enc, R.sp, self.base, 0);
        self.base = R.sp;
    }
    if (self.conventions.realignment() != null) {
        try conventions_emit.returnToSaveArea(self);
        try conventions_emit.restoreSaved(self);
    }
    for (mir_config.callee_gprs, 0..) |id, i| {
        if (!self.alloc.callee_used[i]) continue;
        const reg = try mir_config.regFromId(id);
        try self.loadSlotGpr(reg, self.callee_gpr_disp[i]);
    }
    for (mir_config.callee_fprs, 0..) |id, i| {
        if (!self.alloc.callee_fpr_used[i]) continue;
        const fpr = try mir_config.fprFromId(id);
        try self.loadSlotFpr(fpr, self.callee_fpr_disp[i], 64);
    }
    try addSp(self, self.total_frame);
    try encode.encode_LDP64post(self.enc, R.x29, R.x30, R.sp, 16);
}

pub fn prepareTailCall(self: *Emitter) Error!void {
    if (self.plan.isFast(self.current_block)) return;
    if (self.guard) |guard| try hardening_emit.emitMirCanaryCheck(self, guard);
    try conventions_emit.restoreRegisters(self);
}

pub fn emitTailExit(self: *Emitter) Error!void {
    if (!self.plan.isFast(self.current_block)) {
        try emitFrameEpilogue(self);
    }
    if (self.hardening.pac) {
        _ = try mir_isel.requireInst(.AUTIASP);
        try encode.encode_AUTIASP(self.enc);
    }
}

fn emitRet(self: *Emitter, inst: mir.Inst) Error!void {
    _ = try mir_isel.requireOpName("ret", 0, &.{.RET});
    if (self.conventions.own) |own| {
        try conventions_emit.emitCustomReturn(self, inst, own);
        return;
    }
    var keep_gprs: u32 = 0;
    var keep_fprs: u32 = 0;
    const results: usize = if (self.func.ret_ty.kind == .void) 0 else self.func.ret_arity;
    if (inst.operands.len != results) return error.Unsupported;

    var int_count: u8 = 0;
    var float_count: u8 = 0;
    for (inst.operands) |value| {
        const ty = self.func.vregs[value].ty;
        switch (ty.kind) {
            .float => {
                if (float_count >= 4) return error.Unsupported;
                try self.loadFloat(value, @intCast(float_count));
                keep_fprs |= hardening_emit.registerBit(float_count);
                float_count += 1;
            },
            .int, .ptr, .ref => {
                if (int_count >= 2) return error.Unsupported;
                const reg: encode.Reg = @intCast(int_count);
                try self.loadRaw(value, reg);
                if (ty.kind == .int) try self.canonicalizeReg(reg, ty.bits);
                keep_gprs |= hardening_emit.registerBit(reg);
                int_count += 1;
            },
            else => return error.Unsupported,
        }
    }
    if (!self.plan.isFast(self.current_block)) {
        if (self.guard) |guard| try hardening_emit.emitMirCanaryCheck(self, guard);
        try conventions_emit.restoreRegisters(self);
        try emitFrameEpilogue(self);
    }
    if (self.hardening.pac) {
        _ = try mir_isel.requireInst(.AUTIASP);
        try encode.encode_AUTIASP(self.enc);
    }
    try hardening_emit.emitClearCallClobbered(self, keep_gprs, keep_fprs, self.conventions.saved);
    try encode.encode_RET(self.enc);
}

fn emitFusedBranch(
    self: *Emitter,
    cond: encode.Condition,
    info: mir.BrIfInfo,
) Error!void {
    _ = try mir_isel.requireOpName("brif", 2, &.{.BCC});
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
    const jump_cond = if (shape.inverted) encode.invertCondition(cond) else cond;

    if (!shape.taken.has_copies) {
        try self.emitBcc(jump_cond, shape.taken.label);
        try self.emitEdgeCopies(shape.other.edge);
        if (self.fallthrough_block == null or self.fallthrough_block.? != shape.other.label) {
            try self.emitJmp(shape.other.label);
        }
        return;
    }

    const trampoline = try self.newLabel();
    try self.emitBcc(jump_cond, trampoline);
    try self.emitEdgeCopies(shape.other.edge);
    try self.emitJmp(shape.other.label);
    try self.bindLabel(trampoline);
    try self.emitEdgeCopies(shape.taken.edge);
    if (self.fallthrough_block == null or self.fallthrough_block.? != shape.taken.label) {
        try self.emitJmp(shape.taken.label);
    }
}

fn emitSimpleBranch(self: *Emitter, inst: mir.Inst) Error!void {
    const info = switch (inst.extra) {
        .brif => |b| b,
        else => return error.Unsupported,
    };
    const cond_vreg = inst.operands[0];
    const cond_reg: encode.Reg = if (try self.gprLocation(cond_vreg)) |reg| reg else blk: {
        try self.loadRaw(cond_vreg, R.x16);
        break :blk R.x16;
    };
    try encode.encode_CMP64rr(self.enc, cond_reg, R.xzr);
    try emitFusedBranch(self, .ne, info);
}

fn emitTerminator(self: *Emitter, inst: mir.Inst) Error!void {
    switch (inst.op) {
        .br => {
            _ = try mir_isel.requireOpName("br", 1, &.{.B});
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
            if (self.guard) |guard| try hardening_emit.emitMirCanaryInit(self, guard);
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
                if (dst < self.use_counts.len and self.use_counts[dst] == 1) {
                    if (compare_branch.find(block.insts, index)) |position| {
                        const info = switch (block.insts[position].extra) {
                            .brif => |b| b,
                            else => return error.Unsupported,
                        };
                        const cond = try mir_ops.emitIcmpFlags(self, inst);
                        for (block.insts[index + 1 .. position]) |constant| {
                            try mir_ops.emitInst(self, constant);
                        }
                        try emitFusedBranch(self, cond, info);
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
        if (inst.tail) {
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
    if (!conventions_emit.supportsSignature(func)) return false;
    return ir_escape.tailCallsKeepFrameUnreachable(func) and mir_lower.supports(func, &mir_config.lower_config);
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
    const conventions = try conventions_emit.analyze(arena, func);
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
    const want_canary = hardening.stack_protector and hardening_mod.mirNeedsCanary(mir_func);
    if (conventions.needsFullFrame() or want_canary) {
        const shape = mir_convention.Frame{
            .custom_function = conventions.own != null,
            .clobbers_before_tail = conventions.saved.len > 0 or want_canary,
        };
        try mir_convention.forceSlots(arena, mir_func, shape, stackmap_pre.forced);
    }
    // NOTE: a call preserves only the low half of `v8` to `v15`, so no vector may wait there.
    var allocation_config = target_config.*;
    if (mir_vector.usesVectors(mir_func)) {
        allocation_config.fpr_pool = allocation_config.fpr_pool[0..allocation_config.fpr_caller_count];
    }
    const dynamic = mir_func.hasDynamicFrame();
    if (dynamic) {
        if (conventions.needsFullFrame() or mir_func.gc_strategy != null) return error.Unsupported;
        allocation_config = allocation_config.withoutLastCalleeGpr();
    }
    var alloc = try regalloc.allocateWithOptions(
        arena,
        mir_func,
        &allocation_config,
        .{ .opt_level = opt_level, .force_slots = stackmap_pre.forced },
    );
    if (dynamic) {
        const used = try arena.alloc(bool, target_config.callee_gprs.len);
        @memcpy(used[0..alloc.callee_used.len], alloc.callee_used);
        used[used.len - 1] = true;
        alloc.callee_used = used;
    }
    try conventions_emit.releaseOutgoingRegisters(
        arena,
        conventions,
        mir_func,
        alloc.callee_used,
        &mir_config.callee_gprs,
        alloc.callee_fpr_used,
        &mir_config.callee_fprs,
    );

    var max_params: usize = 0;
    for (mir_func.blocks) |block| {
        max_params = @max(max_params, block.params.len);
    }
    const frame = try mir_frame.layoutFrameWithCanary(
        arena,
        mir_func,
        &alloc,
        max_params,
        target_config,
        want_canary,
        @intCast(conventions.saved.len * conventions_emit.save_slot_size),
    );
    const guard: ?hardening_mod.Guard = if (want_canary)
        hardening_mod.platformGuard(.aarch64, hardening.runtime)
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
    const total_frame = alignUp(cursor, 16);
    if (total_frame > ct.max_frame_size) return error.OutputTooLarge;

    try conventions_emit.validateFrame(conventions, total_frame);

    const stack_params = arg_places.hasStackParams(mir_func, target_config);
    const full_frame = conventions.needsFullFrame() or stack_params or mir_func.variadic or dynamic;
    const plan: shrink.Plan = if (full_frame or hardening.keep_frame_pointer)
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
        .pic = pic,
        .func = mir_func,
        .alloc = &alloc,
        .frame = frame,
        .plan = plan,
        .start = start,
        .callee_gpr_disp = callee_gpr_disp,
        .callee_fpr_disp = callee_fpr_disp,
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
        .conventions = conventions,
        .dynamic = dynamic,
        .return_type = func.ret_type,
    };
    for (mir_func.blocks) |_| {
        try self.labels.append(arena, ct.no_label);
    }

    if (hardening.bti) {
        _ = try mir_isel.requireInst(.BTI);
        try encode.encode_BTI(enc);
    }
    if (func.debug) |described| {
        var declared = described.loc;
        declared.prologue = true;
        try self.recorder.record(enc.len(), declared);
    }
    if (hardening.pac) {
        _ = try mir_isel.requireInst(.PACIASP);
        try encode.encode_PACIASP(enc);
    }
    if (plan.frameless or plan.prologue_block != null) {
        try emitParams(&self);
    } else {
        try emitPrologue(&self);
    }
    self.prologue_end = enc.len() - start;
    try emitBlocks(&self);
    try self.resolveFixups();

    const end = enc.len();
    const size = end - start;
    if (size > std.math.maxInt(u32)) return error.OutputTooLarge;
    var unwind = try buildUnwind(
        &alloc,
        callee_gpr_disp,
        callee_fpr_disp,
        total_frame,
        plan.frameless,
        self.prologue_end,
    );
    const realigned = conventions.realignment() != null;
    if (realigned) unwind.anchor_slot = @intCast(total_frame);
    for (conventions.saved, 0..) |item, index| {
        const slot = frame.save_disp + @as(i32, @intCast(index * conventions_emit.save_slot_size));
        const offset: i32 = @as(i32, @intCast(16 + total_frame)) - slot;
        const register: u16 = switch (item) {
            .gpr => |reg| reg,
            .fpr => |fpr| 64 + @as(u16, fpr),
        };
        try unwind.addSavedReg(register, offset);
    }
    if (dynamic) unwind.cfa_register = frame_register;
    if (hardening.pac) {
        unwind.ra_signed_from = hardening.signedPrologueBytes();
    }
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
    total_frame: u64,
    frameless: bool,
    prologue_end: usize,
) Error!ct.UnwindInfo {
    var unwind: ct.UnwindInfo = .{};
    if (frameless) {
        unwind.cfa_offset = 0;
        unwind.prologue_end = 0;
        return unwind;
    }
    if (total_frame + 16 > std.math.maxInt(u32)) return error.OutputTooLarge;
    unwind.cfa_offset = @intCast(16 + total_frame);
    if (prologue_end > std.math.maxInt(u32)) return error.OutputTooLarge;
    unwind.prologue_end = @intCast(prologue_end);
    try unwind.addSavedReg(29, 16);
    try unwind.addSavedReg(30, 8);
    for (alloc.callee_used, 0..) |used, i| {
        if (!used) continue;
        if (callee_gpr_disp[i] < 0) return error.MissingSlot;
        const offset: i32 = @as(i32, @intCast(16 + total_frame)) - callee_gpr_disp[i];
        try unwind.addSavedReg(@intCast(mir_config.callee_gprs[i]), offset);
    }
    for (alloc.callee_fpr_used, 0..) |used, i| {
        if (!used) continue;
        if (callee_fpr_disp[i] < 0) return error.MissingSlot;
        const offset: i32 = @as(i32, @intCast(16 + total_frame)) - callee_fpr_disp[i];
        try unwind.addSavedReg(64 + @as(u16, mir_config.callee_fprs[i]), offset);
    }
    return unwind;
}
