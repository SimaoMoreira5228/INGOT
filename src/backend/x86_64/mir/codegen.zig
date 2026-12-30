const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const mir = @import("../../../mir/mod.zig");
const ct = @import("../types.zig");
const encode = @import("x86_64_gen");
const inline_asm = @import("inline_asm.zig");
const loop_align = @import("loop_align.zig");
const jump_reach = @import("jump_reach.zig");
const mir_config = @import("config.zig");
const mir_ops = @import("ops.zig");
const compare_branch = @import("../../../mir/compare_branch.zig");
const memory_operand = @import("memory_operand.zig");
const bit_test = @import("bit_test.zig");
const mir_isel = @import("isel.zig");
const mir_vector_op = @import("vector_op.zig");
const vector_move = @import("vector_move.zig");
const mir_lower = @import("../../../mir/lower/mod.zig");
const mir_opt = @import("../../../mir/opt/mod.zig");
const early_return = @import("../../../mir/opt/early_return.zig");
const mir_sched = @import("../../../sched/mod.zig");
const mir_target = @import("../../../mir/target.zig");
const regalloc = @import("../../../regalloc/mod.zig");
const mir_frame = @import("../../../mir/frame/layout.zig");
const mir_analysis = @import("../../../mir/analysis.zig");
const mir_edges = @import("edges.zig");
const shared_edges = @import("../../../mir/edges.zig");
const shrink = @import("../../../mir/frame/shrink.zig");
const jump_table = @import("../../../mir/jump_table.zig");
const switch_dispatch = @import("switch_dispatch.zig");
const unwind_mod = @import("../unwind.zig");
const mir_debug = @import("../../../mir/debug.zig");
const debug_info = @import("../../../emit/dwarf/debug_info.zig");
const runtime_stackmap = @import("../../../runtime/stackmap.zig");
const mir_stackmap = @import("../../../mir/stackmap.zig");
const hardening_mod = @import("../../../mir/frame/hardening.zig");
const frame_emit = @import("frame_emit.zig");
const conventions_emit = @import("conventions.zig");
const ir_escape = @import("../../../ir/escape.zig");
const arg_places = @import("../../../mir/arg_places.zig");
const mir_convention = @import("../../../mir/convention.zig");
const branch_emit = @import("branch.zig");
const report_emit = @import("report.zig");
const codegen_report = @import("../../../diagnostics/codegen_report.zig");

const Error = ct.Error;
const FunctionInfo = ct.FunctionInfo;
const no_disp = mir_frame.no_disp;
const FrameInfo = mir_frame.FrameInfo;
const int_arg_regs = [_]encode.Reg{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 };

fn hasAssignedCall(func: *const mir.Function) bool {
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op == .call and inst.call_cc.hasRegisterAssignment()) return true;
        }
    }
    return false;
}

// NOTE: without calls only the parameters hold the argument registers, so the ones above them are free.
fn firstFreeVector(func: *const mir.Function) ?usize {
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op == .call or inst.op == .asm_) return null;
        }
    }

    var params: usize = 0;
    for (func.params) |param| {
        const ty = func.vregs[param].ty;
        if (ty.isFloat() or ty.isVector()) params += 1;
    }
    return std.math.clamp(params, mir_config.first_leaf_fpr, mir_config.park_fpr);
}

const Fixup = struct {
    patch: usize,
    label: u32,
    base: ?usize = null,
    // NOTE: set only for a one-byte displacement.
    short_jump: ?usize = null,
};

const frame_register = mir_config.regFromId(mir_config.callee_gprs[mir_config.callee_gprs.len - 1]) catch unreachable;

pub const Emitter = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    enc: *encode.Encoder,
    relocs: *std.ArrayList(ct.Reloc),
    traps: *std.ArrayList(ct.TrapInfo),
    func: *const mir.Function,
    optimize_size: bool,
    alloc: *const regalloc.Alloc,
    frame: FrameInfo,
    plan: shrink.Plan,
    start: usize,
    labels: std.ArrayList(usize),
    fixups: std.ArrayList(Fixup),
    reach: *jump_reach.Reach,
    switches: jump_table.Plan = undefined,
    use_counts: []const u32,
    // NOTE: the load that the instruction being emitted reads straight from memory.
    folded: ?mir.Inst = null,
    // NOTE: the `and` whose flags the compare being emitted takes without keeping the result.
    tested: ?mir.Inst = null,
    unread: std.DynamicBitSetUnmanaged = .{},
    recorder: debug_info.Recorder,
    report: ?*codegen_report.Report = null,
    location: ir.SourceLoc = .{},
    pic: bool = false,
    stackmap: runtime_stackmap.Builder,
    root_sites: []const mir_stackmap.RootSite,
    hardening: ct.HardeningOptions,
    base: encode.Reg = .rsp,
    guard: ?hardening_mod.Guard = null,
    conventions: conventions_emit.Conventions,
    return_type: *const ir.Type,
    current_block: u32 = 0,
    // NOTE: null while the parameters are taken.
    current_op: ?mir.Op = null,
    prologue_end: usize = 0,
    shared_return: ?frame_emit.SharedReturn = null,
    marks: unwind_mod.PrologueMarks = .{},
    fallthrough_block: ?u32 = null,
    jump_targets: []const u32 = &.{},
    override_vreg: ?mir.VReg = null,
    override_location: regalloc.Location = .unused,
    uses_ymm: bool = false,

    pub fn recordLine(self: *Emitter, loc: ?ir.SourceLoc) Error!void {
        self.location = loc orelse .{};
        try self.recorder.record(self.enc.len(), loc);
    }

    pub fn allocaDisp(self: *const Emitter, vreg: mir.VReg) Error!i32 {
        if (vreg >= self.frame.alloca_disp.len) return error.MissingSlot;
        const disp = self.frame.alloca_disp[vreg];
        if (disp == no_disp) return error.MissingSlot;
        return disp;
    }

    pub fn maybeAllocaDisp(self: *const Emitter, vreg: mir.VReg) ?i32 {
        if (vreg >= self.frame.alloca_disp.len) return null;
        const disp = self.frame.alloca_disp[vreg];
        if (disp == no_disp) return null;
        return disp;
    }

    pub fn locationOf(self: *const Emitter, vreg: mir.VReg) Error!regalloc.Location {
        if (self.override_vreg) |override| {
            if (override == vreg) return self.override_location;
        }
        if (vreg >= self.alloc.locations.len) return error.MissingSlot;
        const location = self.alloc.locations[vreg];
        switch (location) {
            .unused => return error.MissingSlot,
            else => {},
        }
        return location;
    }

    pub fn gprLocation(self: *Emitter, vreg: mir.VReg) Error!?encode.Reg {
        const location = try self.locationOf(vreg);
        return switch (location) {
            .gpr => |id| try mir_config.regFromId(id),
            else => null,
        };
    }

    pub fn xmmLocation(self: *Emitter, vreg: mir.VReg) Error!?u8 {
        const location = try self.locationOf(vreg);
        return switch (location) {
            .fpr => |xmm| xmm,
            else => null,
        };
    }

    // NOTE: whether moving `vreg` to or from `reg` takes a register move.
    pub fn isElsewhere(self: *const Emitter, vreg: mir.VReg, reg: encode.Reg) Error!bool {
        return switch (try self.locationOf(vreg)) {
            .gpr => |id| try mir_config.regFromId(id) != reg,
            else => false,
        };
    }

    pub fn valueDisp(self: *const Emitter, vreg: mir.VReg) Error!i32 {
        if (vreg >= self.frame.value_disp.len) return error.MissingSlot;
        const disp = self.frame.value_disp[vreg];
        if (disp == no_disp) return error.MissingSlot;
        return disp;
    }

    pub fn loadRaw(self: *Emitter, vreg: mir.VReg, dst: encode.Reg) Error!void {
        const location = try self.locationOf(vreg);
        const ty = self.func.vregs[vreg].ty;
        switch (location) {
            .gpr => |id| {
                try mir_isel.requireRawGprMove();
                const reg = try mir_config.regFromId(id);
                if (reg != dst) try encode.encode_MOV64rr(self.enc, dst, reg);
            },
            .fpr => |xmm| {
                try mir_isel.requireRawFprMove(true, ty.bits);
                if (ty.bits == 32) {
                    try encode.encode_MOVDXmmGpr32(self.enc, dst, xmm);
                } else {
                    try encode.encode_MOVQXmmGpr64(self.enc, dst, xmm);
                }
            },
            .slot => {
                const disp = try self.valueDisp(vreg);
                const float32 = ty.isFloat() and ty.bits == 32;
                try mir_isel.requireSlotRawLoad(float32);
                if (float32) {
                    try encode.encode_MOV32rm(self.enc, dst, .{ .base = self.base, .disp = disp });
                } else {
                    try encode.encode_MOV64rm(self.enc, dst, .{ .base = self.base, .disp = disp });
                }
            },
            .unused => return error.MissingSlot,
        }
    }

    pub fn storeRaw(self: *Emitter, vreg: mir.VReg, src: encode.Reg) Error!void {
        const location = try self.locationOf(vreg);
        const ty = self.func.vregs[vreg].ty;
        switch (location) {
            .gpr => |id| {
                try mir_isel.requireRawGprMove();
                const reg = try mir_config.regFromId(id);
                if (reg != src) try encode.encode_MOV64rr(self.enc, reg, src);
            },
            .fpr => |xmm| {
                try mir_isel.requireRawFprMove(false, ty.bits);
                if (ty.bits == 32) {
                    try encode.encode_MOVDGprXmm32(self.enc, xmm, src);
                } else {
                    try encode.encode_MOVQGprXmm64(self.enc, xmm, src);
                }
            },
            .slot => {
                const disp = try self.valueDisp(vreg);
                try mir_isel.requireSlotRawStore();
                try encode.encode_MOV64mr(self.enc, src, .{ .base = self.base, .disp = disp });
            },
            .unused => return error.MissingSlot,
        }
    }

    pub fn loadFloat(self: *Emitter, vreg: mir.VReg, dst_xmm: u8) Error!void {
        const location = try self.locationOf(vreg);
        const ty = self.func.vregs[vreg].ty;
        const is_f32 = ty.bits == 32;
        switch (location) {
            .fpr => |xmm| if (xmm != dst_xmm) {
                try mir_isel.requireFloatMove(true, false, ty.bits);
                if (is_f32) {
                    try encode.encode_MOVSSrr(self.enc, dst_xmm, xmm);
                } else {
                    try encode.encode_MOVSDrr(self.enc, dst_xmm, xmm);
                }
            },
            .slot => {
                const disp = try self.valueDisp(vreg);
                try mir_isel.requireFloatMove(true, true, ty.bits);
                if (is_f32) {
                    try encode.encode_MOVSSrm(self.enc, dst_xmm, .{ .base = self.base, .disp = disp });
                } else {
                    try encode.encode_MOVSDrm(self.enc, dst_xmm, .{ .base = self.base, .disp = disp });
                }
            },
            .gpr => return error.Unsupported,
            .unused => return error.MissingSlot,
        }
    }

    pub fn storeXmm(self: *Emitter, vreg: mir.VReg, src_xmm: u8) Error!void {
        const location = try self.locationOf(vreg);
        const ty = self.func.vregs[vreg].ty;
        const is_f32 = ty.bits == 32;
        switch (location) {
            .fpr => |xmm| if (xmm != src_xmm) {
                try mir_isel.requireFloatMove(false, false, ty.bits);
                if (is_f32) {
                    try encode.encode_MOVSSrr(self.enc, xmm, src_xmm);
                } else {
                    try encode.encode_MOVSDrr(self.enc, xmm, src_xmm);
                }
            },
            .slot => {
                const disp = try self.valueDisp(vreg);
                try mir_isel.requireFloatMove(false, true, ty.bits);
                if (is_f32) {
                    try encode.encode_MOVSSmr(self.enc, src_xmm, .{ .base = self.base, .disp = disp });
                } else {
                    try encode.encode_MOVSDmr(self.enc, src_xmm, .{ .base = self.base, .disp = disp });
                }
            },
            .gpr => return error.Unsupported,
            .unused => return error.MissingSlot,
        }
    }

    pub fn scratchDisp(self: *const Emitter, offset: i32) Error!i32 {
        if (self.frame.scratch_disp == no_disp) return error.MissingSlot;
        return std.math.add(i32, self.frame.scratch_disp, offset) catch return error.OutputTooLarge;
    }

    pub fn loadVector(self: *Emitter, vreg: mir.VReg, dst_xmm: u8) Error!void {
        const location = try self.locationOf(vreg);
        const ymm = self.func.vregs[vreg].ty.isYmm();
        switch (location) {
            .fpr => |xmm| if (xmm != dst_xmm) try vector_move.register(self, ymm, dst_xmm, xmm),
            .slot => try vector_move.load(self, ymm, dst_xmm, .{ .base = self.base, .disp = try self.valueDisp(vreg) }),
            .gpr => return error.Unsupported,
            .unused => return error.MissingSlot,
        }
    }

    pub fn storeVector(self: *Emitter, vreg: mir.VReg, src_xmm: u8) Error!void {
        const location = try self.locationOf(vreg);
        const ymm = self.func.vregs[vreg].ty.isYmm();
        switch (location) {
            .fpr => |xmm| if (xmm != src_xmm) try vector_move.register(self, ymm, xmm, src_xmm),
            .slot => try vector_move.store(self, ymm, .{ .base = self.base, .disp = try self.valueDisp(vreg) }, src_xmm),
            .gpr => return error.Unsupported,
            .unused => return error.MissingSlot,
        }
    }

    // NOTE: dirty upper halves slow down legacy SSE code that callers and callees may run.
    pub fn leaveYmm(self: *Emitter, passes_ymm: bool) Error!void {
        if (self.uses_ymm and !passes_ymm) try encode.encode_VZEROUPPER(self.enc);
    }

    pub fn zeroExtend(self: *Emitter, reg: encode.Reg, source: encode.Reg, bits: u16) Error!void {
        switch (bits) {
            1 => {
                _ = try mir_isel.requirePattern(.and_, 32, null, &.{.AND32ri8});
                if (source != reg) try encode.encode_MOV64rr(self.enc, reg, source);
                try encode.encode_AND32ri8(self.enc, reg, 1);
            },
            8 => {
                _ = try mir_isel.requireCast(.zext, 8, 32, &.{.MOVZX32r8});
                try encode.encode_MOVZX32r8(self.enc, reg, source);
            },
            16 => {
                _ = try mir_isel.requireCast(.zext, 16, 32, &.{.MOVZX32r16});
                try encode.encode_MOVZX32r16(self.enc, reg, source);
            },
            32 => {
                _ = try mir_isel.requireInst(.MOV32rr);
                // NOTE: clears the upper half of a register that keeps its value.
                if (source == reg) try report_emit.note(self, .extension, if (self.current_op) |op| @tagName(op) else "parameter", 1);
                try encode.encode_MOV32rr(self.enc, reg, source);
            },
            64 => if (source != reg) try encode.encode_MOV64rr(self.enc, reg, source),
            else => return error.Unsupported,
        }
    }

    pub fn canonicalizeReg(self: *Emitter, reg: encode.Reg, bits: u16) Error!void {
        try self.zeroExtend(reg, reg, bits);
    }

    pub fn canonicalizeRax(self: *Emitter, bits: u16) Error!void {
        try self.canonicalizeReg(.rax, bits);
    }

    fn signExtendFrom(self: *Emitter, reg: encode.Reg, source: encode.Reg, bits: u16) Error!void {
        switch (bits) {
            1 => {
                _ = try mir_isel.requirePattern(.shl, 64, null, &.{.SHL64ri8});
                if (source != reg) try encode.encode_MOV64rr(self.enc, reg, source);
                try encode.encode_SHL64ri8(self.enc, reg, 63);
                _ = try mir_isel.requirePattern(.ashr, 64, null, &.{.SAR64ri8});
                try encode.encode_SAR64ri8(self.enc, reg, 63);
            },
            8 => {
                _ = try mir_isel.requireCast(.sext, 8, 64, &.{.MOVSX64r8});
                try encode.encode_MOVSX64r8(self.enc, reg, source);
            },
            16 => {
                _ = try mir_isel.requireCast(.sext, 16, 64, &.{.MOVSX64r16});
                try encode.encode_MOVSX64r16(self.enc, reg, source);
            },
            32 => {
                _ = try mir_isel.requireCast(.sext, 32, 64, &.{.MOVSXD64});
                try encode.encode_MOVSXD64(self.enc, reg, source);
            },
            64 => if (source != reg) try encode.encode_MOV64rr(self.enc, reg, source),
            else => return error.Unsupported,
        }
    }

    pub fn signExtend64(self: *Emitter, reg: encode.Reg, bits: u16) Error!void {
        try self.signExtendFrom(reg, reg, bits);
    }

    // NOTE: a value already in a register is extended from there, saving the copy.
    pub fn loadSigned(self: *Emitter, vreg: mir.VReg, dst: encode.Reg, bits: u16) Error!void {
        if (try self.gprLocation(vreg)) |source| return self.signExtendFrom(dst, source, bits);
        try self.loadRaw(vreg, dst);
        try self.signExtend64(dst, bits);
    }

    pub fn loadCanonical(self: *Emitter, vreg: mir.VReg, dst: encode.Reg, bits: u16) Error!void {
        if (try self.gprLocation(vreg)) |source| return self.zeroExtend(dst, source, bits);
        try self.loadRaw(vreg, dst);
        try self.canonicalizeReg(dst, bits);
    }

    pub fn newLabel(self: *Emitter) Error!u32 {
        if (self.labels.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;
        const label: u32 = @intCast(self.labels.items.len);
        try self.labels.append(self.arena, ct.no_label);
        return label;
    }

    pub fn bindLabel(self: *Emitter, label: u32) Error!void {
        if (label >= self.labels.items.len) return error.UnboundLabel;
        self.labels.items[label] = self.enc.len();
    }

    pub fn emitTrap(self: *Emitter, code: u16) Error!void {
        const offset = self.enc.len();
        if (offset > std.math.maxInt(u32)) return error.OutputTooLarge;
        try self.traps.append(self.gpa, .{
            .offset = @intCast(offset),
            .code = code,
            .file = self.location.file,
            .line = self.location.line,
            .column = self.location.column,
        });
        _ = try mir_isel.requireInst(.UD2);
        try encode.encode_UD2(self.enc);
    }

    fn bindBlock(self: *Emitter, block_index: u32) Error!void {
        if (block_index >= self.func.blocks.len) return error.InvalidBlock;
        if (block_index >= self.labels.items.len) return error.InvalidBlock;
        self.labels.items[block_index] = self.enc.len();
    }

    pub fn emitJmp(self: *Emitter, label: u32) Error!void {
        const jump = try self.reach.take(self.arena);
        if (jump.far) {
            _ = try mir_isel.requireOpName("br", 1, &.{.JMPrel32});
            try encode.encode_JMPrel32(self.enc, 0);
            return self.addFixup(self.enc.len() - 4, label, null);
        }
        try encode.encode_JMPrel8(self.enc, 0);
        try self.fixups.append(self.arena, .{ .patch = self.enc.len() - 1, .label = label, .short_jump = jump.index });
    }

    pub fn addFixup(self: *Emitter, patch: usize, label: u32, base: ?usize) Error!void {
        try self.fixups.append(self.arena, .{ .patch = patch, .label = label, .base = base });
    }

    pub fn emitJcc(self: *Emitter, cond: encode.Condition, label: u32) Error!void {
        const jump = try self.reach.take(self.arena);
        if (jump.far) {
            _ = try mir_isel.requireOpName("brif", 2, &.{.JCCrel32});
            try encode.encode_JCCrel32(self.enc, cond, 0);
            return self.addFixup(self.enc.len() - 4, label, null);
        }
        try encode.encode_JCCrel8(self.enc, cond, 0);
        try self.fixups.append(self.arena, .{ .patch = self.enc.len() - 1, .label = label, .short_jump = jump.index });
    }

    // NOTE: false if some jump did not reach, in which case the code has to be emitted again.
    fn resolveFixups(self: *Emitter) Error!bool {
        for (self.labels.items) |target| {
            if (target == ct.no_label) return error.UnboundLabel;
        }
        var reached = true;
        for (self.fixups.items) |fixup| {
            if (fixup.label >= self.labels.items.len) return error.UnboundLabel;
            const target_i64: i64 = @intCast(self.labels.items[fixup.label]);
            const patch_i64: i64 = @intCast(fixup.patch);
            if (fixup.short_jump) |jump| {
                if (std.math.cast(i8, target_i64 - (patch_i64 + 1))) |disp| {
                    self.enc.code.items[fixup.patch] = @bitCast(disp);
                } else {
                    self.reach.widen(jump);
                    reached = false;
                }
                continue;
            }
            const origin: i64 = if (fixup.base) |base| @intCast(base) else patch_i64 + 4;
            const disp = std.math.cast(i32, target_i64 - origin) orelse return error.OutputTooLarge;
            encode.patchRel32(self.enc, fixup.patch, disp);
        }
        return reached;
    }

    pub fn emitEdgeCopies(self: *Emitter, edge: mir.Edge) Error!void {
        return mir_edges.emitEdgeCopies(self, edge);
    }

    pub fn edgeHasCopies(self: *const Emitter, edge: mir.Edge) Error!bool {
        return mir_edges.edgeHasCopies(self, edge);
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
            .brif => {
                const info = switch (inst.extra) {
                    .brif => |b| b,
                    else => return error.Unsupported,
                };
                const cond = inst.operands[0];
                if (try self.gprLocation(cond)) |reg| {
                    try encode.encode_TEST64rr(self.enc, reg, reg);
                } else {
                    try self.loadRaw(cond, .rax);
                    try encode.encode_TEST64rr(self.enc, .rax, .rax);
                }
                try branch_emit.emitFusedBranch(self, .ne, info);
            },
            .ret => try frame_emit.emitRet(self, inst),
            .unreachable_ => try self.emitTrap(inst.trap_code),
            else => return error.Unsupported,
        }
    }

    fn callArgIntIndex(func: *const mir.Function, call: mir.Inst, vreg: mir.VReg) ?usize {
        var int_index: usize = 0;
        for (call.operands) |arg| {
            if (arg >= func.vregs.len) return null;
            const ty = func.vregs[arg].ty;
            switch (ty.kind) {
                .float, .vector, .x87 => {},
                .int, .ptr, .ref => {
                    if (arg == vreg) return int_index;
                    int_index += 1;
                },
                else => return null,
            }
        }
        return null;
    }

    fn fusableCallArgOp(op: mir.Op) bool {
        return switch (op) {
            .const_int,
            .const_null,
            .mov,
            .freeze,
            .add,
            .sub,
            .mul,
            .and_,
            .or_,
            .xor,
            .shl,
            .lshr,
            .ashr,
            .rotl,
            .sext,
            .zext,
            .trunc,
            .bitcast,
            .ptradd,
            .load,
            .global_addr,
            => true,
            else => false,
        };
    }

    fn lives(self: *const Emitter, vreg: mir.VReg, reg: encode.Reg) Error!bool {
        return switch (try self.locationOf(vreg)) {
            .gpr => |id| id == @backingInt(reg),
            else => false,
        };
    }

    fn emitFusedCallArg(self: *Emitter, inst: mir.Inst, next: mir.Inst) Error!bool {
        if (self.func.gc_strategy != null) return false;
        if (next.op != .call) return false;
        if (!fusableCallArgOp(inst.op)) return false;
        const dst = inst.dst orelse return false;
        if (dst >= self.use_counts.len or self.use_counts[dst] != 1) return false;
        if (dst >= self.func.vregs.len) return false;
        if (self.func.vregs[dst].ty.isFloat() or self.func.vregs[dst].ty.isWide()) return false;
        if (next.arg_places.len != 0) return false;
        const int_index = callArgIntIndex(self.func, next, dst) orelse return false;
        if (int_index >= 2) return false;
        const arg_reg = int_arg_regs[int_index];
        // NOTE: writing the register early must not destroy a value the instruction or call reads.
        for (inst.operands) |operand| {
            if (try self.lives(operand, arg_reg)) return false;
        }
        if (inst.addr_index) |index| {
            if (try self.lives(index, arg_reg)) return false;
        }
        for (next.operands) |operand| {
            if (operand != dst and try self.lives(operand, arg_reg)) return false;
        }
        if (next.extra == .call and next.extra.call == .indirect) {
            if (try self.lives(next.extra.call.indirect, arg_reg)) return false;
        }

        self.override_vreg = dst;
        self.override_location = .{ .gpr = @backingInt(arg_reg) };
        defer {
            self.override_vreg = null;
            self.override_location = .unused;
        }
        try mir_ops.emitInst(self, inst);
        try self.recordLine(next.source_loc);
        try mir_ops.emitInst(self, next);
        return true;
    }

    fn emitBlock(self: *Emitter, block_index: u32) Error!void {
        if (block_index >= self.func.blocks.len) return error.InvalidBlock;
        const block = &self.func.blocks[block_index];
        self.current_block = block_index;
        try self.bindBlock(block_index);
        if (self.plan.prologue_block) |prologue_block| {
            if (prologue_block == block_index) {
                try frame_emit.emitFramePrologue(self);
                try frame_emit.emitCanaryInit(self);
                self.prologue_end = self.enc.len() - self.start;
            }
        }

        if (self.switches.skipped[block_index]) return;

        const whole_instructions = block.insts.len - if (self.switches.tables[block_index] != null) @as(usize, 2) else 0;
        const roles = try memory_operand.plan(self, block.insts, whole_instructions);
        try bit_test.plan(self, block.insts, whole_instructions, roles);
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
            self.folded = null;
            self.tested = null;
            switch (roles[index]) {
                .normal => {},
                .absorbed => {
                    index += 1;
                    continue;
                },
                .updates => |update| {
                    try memory_operand.emitUpdate(self, inst, block.insts[update.operation], update.source);
                    index += 1;
                    continue;
                },
                .reads => |load| {
                    if (inst.op != .icmp) {
                        try memory_operand.emitOperation(self, inst, block.insts[load]);
                        index += 1;
                        continue;
                    }
                    self.folded = block.insts[load];
                },
                .tests => |mask| self.tested = block.insts[mask],
            }
            self.current_op = inst.op;
            try report_emit.instruction(self, inst);
            if (inst.op.isTerminator()) {
                try self.emitTerminator(inst);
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
                                try mir_ops.emitKeepingFlags(self, constant);
                            }
                            try branch_emit.emitFusedBranch(self, cond, info);
                            terminated = true;
                            break;
                        }
                        if (compare_branch.findSelect(block.insts, index)) |position| {
                            const select = block.insts[position];
                            if (!select.ty.isX87() and !select.ty.isWide()) {
                                const cond = try mir_ops.emitIcmpFlags(self, inst);
                                for (block.insts[index + 1 .. position]) |constant| {
                                    try mir_ops.emitKeepingFlags(self, constant);
                                }
                                try mir_ops.emitSelect(self, select, cond);
                                index = position + 1;
                                continue;
                            }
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
            const plain = self.func.gc_strategy == null and !self.conventions.needsFullFrame();
            if (index + 1 < block.insts.len and plain and roles[index + 1] == .normal) {
                const next = block.insts[index + 1];
                if (try self.emitFusedCallArg(inst, next)) {
                    if (next.tail) {
                        terminated = true;
                        break;
                    }
                    index += 2;
                    continue;
                }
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
        self.unread = try mir_vector_op.unreadConstants(self, self.use_counts);

        const order = threading.order;
        const loop_headers = try loop_align.smallLoopHeaders(self.arena, self.func, order, threading.targets);
        for (order, 0..) |block_index, order_index| {
            if (loop_headers[block_index] and !self.optimize_size) try loop_align.padToLine(self.enc);
            self.fallthrough_block = if (order_index + 1 < order.len) order[order_index + 1] else null;
            try self.emitBlock(block_index);
        }

        for (threading.targets, 0..) |target_block, block_index| {
            self.labels.items[block_index] = self.labels.items[target_block];
        }
    }
};

fn passesWideAlignedOnStack(func: *const mir.Function) bool {
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (arg_places.passesWideAlignedOnStack(func, inst, &mir_config.target_config)) return true;
        }
    }
    return false;
}

fn hasYmm(func: *const mir.Function) bool {
    for (func.vregs) |info| {
        if (info.ty.isYmm()) return true;
    }
    return false;
}

pub fn supports(func: *const ir.Function, avx2: bool) bool {
    if (!conventions_emit.supportsSignature(func)) return false;
    return ir_escape.tailCallsKeepFrameUnreachable(func) and mir_lower.supports(func, &mir_config.lowerConfig(avx2));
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
    report: ?*codegen_report.Report,
    opt_level: u8,
    optimize_size: bool,
    target_config: *const mir_target.Config,
    requested: ct.HardeningOptions,
    pic: bool,
) Error!FunctionInfo {
    var hardening = requested;
    // NOTE: the frame address is read from the frame pointer.
    if (func.takesFrameAddress()) hardening.keep_frame_pointer = true;
    var conventions = try conventions_emit.analyze(arena, func);
    var lower_config = mir_config.lowerConfig(enc.vex);
    lower_config.pic = pic;
    const mir_func = try mir_lower.lower(arena, func, &lower_config);
    conventions.wide_stack = passesWideAlignedOnStack(mir_func);
    try mir_opt.optimize(arena, mir_func, &mir_config.opt_config);
    if (opt_level >= 1) {
        if (target_config.sched_model) |model| {
            const sched_config = mir_sched.Config.fromTarget(target_config);
            _ = try mir_sched.schedulePre(arena, mir_func, model, sched_config);
        }
    }
    if (opt_level >= 1) {
        try early_return.isolate(arena, mir_func);
        try compare_branch.sink(arena, mir_func);
    }
    const stackmap_pre = try mir_stackmap.analyzeForAlloc(arena, mir_func);
    const want_canary = hardening.stack_protector and hardening_mod.mirNeedsCanary(mir_func);
    if (conventions.needsFullFrame() or want_canary or mir_func.hasInlineAsm()) {
        const shape = mir_convention.Frame{
            .custom_function = conventions.own != null,
            .clobbers_before_tail = conventions.saved.len > 0 or want_canary,
        };
        try mir_convention.forceSlots(arena, mir_func, shape, stackmap_pre.forced);
    }
    const dynamic = mir_func.hasDynamicFrame();
    var registers = target_config.*;
    if (hardening.keep_frame_pointer) {
        registers.gpr_pool = &mir_config.gpr_pool_without_rbp;
        registers.leaf_gpr_pool = &mir_config.leaf_gpr_pool_without_rbp;
    }
    if (dynamic) {
        if (mir_func.gc_strategy != null or conventions.realignment() != null) return error.Unsupported;
        if (conventions.own != null and !conventions.own.?.positional) return error.Unsupported;
        if (!try conventions_emit.frameRegisterSafe(arena, conventions, mir_func, frame_register)) return error.Unsupported;
        registers = registers.withoutLastCalleeGpr();
    }
    // NOTE: argument registers may hold values only where calls and parameters use the moves of `call.zig`.
    if (conventions.own == null and mir_func.gc_strategy == null and !hasAssignedCall(mir_func)) {
        registers.gpr_pool = registers.leaf_gpr_pool;
        registers.gpr_caller_count = registers.leaf_gpr_caller_count;
        registers.scratch_pool = &mir_config.scratch_pool;

        if (firstFreeVector(mir_func)) |first| {
            registers.fpr_pool = mir_config.leaf_fpr_pool[first - mir_config.first_leaf_fpr ..];
            registers.fpr_caller_count = registers.fpr_pool.len;
        }
    }
    var alloc = try regalloc.allocateWithOptions(
        arena,
        mir_func,
        &registers,
        .{ .opt_level = opt_level, .force_slots = stackmap_pre.forced, .explain = report != null },
    );
    if (dynamic) {
        const used = try arena.alloc(bool, target_config.callee_gprs.len);
        @memcpy(used[0..alloc.callee_used.len], alloc.callee_used);
        used[used.len - 1] = true;
        alloc.callee_used = used;
    }
    if (try inline_asm.savedRegisters(arena, mir_func, alloc.callee_used)) |used| {
        if (dynamic and used[used.len - 1]) return error.Unsupported;
        alloc.callee_used = used;
    }
    try conventions_emit.narrowSaved(arena, &conventions, mir_func, &alloc);
    if (dynamic) try conventions_emit.dropFrameRegister(arena, &conventions, frame_register);
    try conventions_emit.releaseOutgoingRegisters(
        arena,
        conventions,
        mir_func,
        alloc.callee_used,
        &mir_config.callee_gprs,
    );
    if (hardening.keep_frame_pointer) {
        // NOTE: the frame layout counts pushes from `callee_used` to keep calls aligned.
        for (mir_config.callee_gprs, alloc.callee_used) |id, *used| {
            if (id == @backingInt(encode.Reg.rbp)) used.* = true;
        }
        try conventions_emit.dropFrameRegister(arena, &conventions, .rbp);
    }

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
        hardening_mod.platformGuard(.x86_64, hardening.runtime)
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
    const stack_params = arg_places.hasStackParams(mir_func, target_config);
    const full_frame = conventions.needsFullFrame() or stack_params or mir_func.variadic or dynamic;
    const plan: shrink.Plan = if (full_frame or hardening.keep_frame_pointer)
        .{}
    else
        try shrink.analyze(arena, mir_func, &alloc, &frame, target_config);

    if (!optimize_size) try encode.padTo(enc, 16);
    const start = enc.len();
    if (start > std.math.maxInt(u32)) return error.OutputTooLarge;

    var reach = jump_reach.Reach{};
    const reloc_count = relocs.items.len;
    const trap_count = traps.items.len;
    const site_count = stackmap_sites.items.len;
    const line_count = if (recorder.lines) |lines| lines.items.len else 0;
    var self: Emitter = undefined;
    while (true) {
        self = .{
            .gpa = gpa,
            .arena = arena,
            .enc = enc,
            .uses_ymm = hasYmm(mir_func),
            .relocs = relocs,
            .traps = traps,
            .pic = pic,
            .func = mir_func,
            .optimize_size = optimize_size,
            .alloc = &alloc,
            .frame = frame,
            .plan = plan,
            .start = start,
            .labels = .empty,
            .fixups = .empty,
            .reach = &reach,
            .use_counts = use_counts,
            .recorder = recorder,
            .report = report,
            .stackmap = .{
                .gpa = gpa,
                .sites = stackmap_sites,
                .frame_size = frame.frame_size,
                .enabled = mir_func.gc_strategy != null,
            },
            .root_sites = root_sites,
            .hardening = hardening,
            .guard = guard,
            .conventions = conventions,
            .base = if (dynamic) frame_register else .rsp,
            .return_type = func.ret_type,
        };
        for (mir_func.blocks) |_| {
            try self.labels.append(arena, ct.no_label);
        }

        // NOTE: a debugger goes past the frame setup only when the function starts with a line of its own.
        if (func.debug) |described| {
            var declared = described.loc;
            declared.prologue = true;
            try self.recorder.record(enc.len(), declared);
        }
        try frame_emit.emitPrologue(&self);
        self.prologue_end = enc.len() - start;
        try self.emitBlocks();
        if (try self.resolveFixups()) break;

        reach.rewind();
        if (report) |sites| sites.restart();
        enc.code.shrinkRetainingCapacity(start);
        relocs.shrinkRetainingCapacity(reloc_count);
        traps.shrinkRetainingCapacity(trap_count);
        stackmap_sites.shrinkRetainingCapacity(site_count);
        if (recorder.lines) |lines| lines.shrinkRetainingCapacity(line_count);
    }

    const end = enc.len();
    const size = end - start;
    if (size > std.math.maxInt(u32)) return error.OutputTooLarge;
    if (report) |sites| try sites.finish(func.name, size);
    const realigned = conventions.realignment() != null;
    const linked = frame_emit.linksFrame(&self);
    var unwind = try unwind_mod.buildMirUnwind(&alloc, frame.frame_size, self.prologue_end, linked, realigned);
    if (dynamic) {
        unwind.cfa_register = unwind_mod.dwarfReg(frame_register);
        unwind.cfa_register_end = @intCast(self.marks.cfa_register_end - start);
    }
    for (conventions.saved, 0..) |item, index| {
        if (linked and item == .gpr and item.gpr == .rbp) continue;
        const slot: u32 = @intCast(frame.save_disp + @as(i32, @intCast(index * conventions_emit.save_slot_size)));
        try unwind_mod.addPreserved(&unwind, item, @intCast(unwind.cfa_offset - slot));
    }
    self.marks.apply(&unwind, start);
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
        .late_spills = alloc.late_spills,
    };
}
