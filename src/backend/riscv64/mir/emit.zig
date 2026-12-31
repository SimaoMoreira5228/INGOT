const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const mir = @import("../../../mir/mod.zig");
const abi = @import("../abi.zig");
const ct = @import("../types.zig");
const encode = @import("riscv64_gen");
const mir_config = @import("config.zig");
const mir_isel = @import("isel.zig");
const mir_edges = @import("edges.zig");
const shared_edges = @import("../../../mir/edges.zig");
const regalloc = @import("../../../regalloc/mod.zig");
const mir_frame = @import("../../../mir/frame/layout.zig");
const shrink = @import("../../../mir/frame/shrink.zig");
const jump_table = @import("../../../mir/jump_table.zig");
const debug_info = @import("../../../emit/dwarf/debug_info.zig");
const hardening_mod = @import("../../../mir/frame/hardening.zig");
const runtime_stackmap = @import("../../../runtime/stackmap.zig");
const mir_stackmap = @import("../../../mir/stackmap.zig");

const Error = ct.Error;
const no_disp = mir_frame.no_disp;
const FrameInfo = mir_frame.FrameInfo;
const R = encode.Regs;

pub const BranchCond = enum {
    eq,
    ne,
    lt,
    ge,
    ltu,
    geu,
};

pub fn invertBranch(cond: BranchCond) BranchCond {
    return switch (cond) {
        .eq => .ne,
        .ne => .eq,
        .lt => .ge,
        .ge => .lt,
        .ltu => .geu,
        .geu => .ltu,
    };
}

const FixupKind = enum {
    jal,
    branch,
    word,
};

const Fixup = struct {
    patch: usize,
    label: u32,
    kind: FixupKind,
    cond: BranchCond = .eq,
    rs1: encode.Reg = 0,
    rs2: encode.Reg = 0,
};

fn fitsImm12(value: i64) bool {
    return value >= -2048 and value <= 2047;
}

pub const Emitter = struct {
    gpa: std.mem.Allocator,
    long_branches: bool = false,
    branch_out_of_reach: bool = false,
    arena: std.mem.Allocator,
    enc: *encode.Encoder,
    relocs: *std.ArrayList(ct.Reloc),
    traps: *std.ArrayList(ct.TrapInfo),
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    frame: FrameInfo,
    plan: shrink.Plan,
    start: usize,
    callee_gpr_disp: []i32,
    callee_fpr_disp: []i32,
    ra_disp: i32,
    s0_disp: i32,
    va_save_bytes: u32 = 0,
    total_frame: u32,
    labels: std.ArrayList(usize),
    fixups: std.ArrayList(Fixup),
    switches: jump_table.Plan = undefined,
    use_counts: []const u32,
    recorder: debug_info.Recorder,
    location: ir.SourceLoc = .{},
    pic: bool = false,
    stackmap: runtime_stackmap.Builder,
    root_sites: []const mir_stackmap.RootSite,
    hardening: ct.HardeningOptions,
    guard: ?hardening_mod.Guard = null,
    current_block: u32 = 0,
    prologue_end: usize = 0,
    fallthrough_block: ?u32 = null,
    jump_targets: []const u32 = &.{},
    func_cc: ir.CallingConvention = .c,
    custom: ?abi.Convention = null,
    base: encode.Reg = R.sp,
    dynamic: bool = false,
    module: *ir.Module = undefined,
    slot_mode: bool = false,
    saved_regs: []const abi.Preserved = &.{},
    saved_disps: []const i32 = &.{},
    obligations: []const abi.Preserved = &.{},
    prologue_scratch: encode.Reg = R.t0,
    spill_scratch: encode.Reg = R.t0,
    spill_addr_scratch: encode.Reg = R.t1,
    epilogue_scratch: encode.Reg = R.t0,

    pub fn customPtr(self: *const Emitter) ?*const abi.Convention {
        if (self.custom) |*conv| return conv;
        return null;
    }

    pub fn recordLine(self: *Emitter, loc: ?@import("../../../ir/mod.zig").SourceLoc) Error!void {
        self.location = loc orelse .{};
        try self.recorder.record(self.enc.len(), loc);
    }

    pub fn locationOf(self: *const Emitter, vreg: mir.VReg) Error!regalloc.Location {
        if (vreg >= self.alloc.locations.len) return error.MissingSlot;
        const location = self.alloc.locations[vreg];
        switch (location) {
            .unused => return error.MissingSlot,
            else => return location,
        }
    }

    pub fn gprLocation(self: *Emitter, vreg: mir.VReg) Error!?encode.Reg {
        const location = try self.locationOf(vreg);
        return switch (location) {
            .gpr => |id| try mir_config.regFromId(id),
            else => null,
        };
    }

    pub fn fprLocation(self: *Emitter, vreg: mir.VReg) Error!?encode.FReg {
        const location = try self.locationOf(vreg);
        return switch (location) {
            .fpr => |id| try mir_config.fprFromId(id),
            else => null,
        };
    }

    pub fn valueDisp(self: *const Emitter, vreg: mir.VReg) Error!i32 {
        if (vreg >= self.frame.value_disp.len) return error.MissingSlot;
        const disp = self.frame.value_disp[vreg];
        if (disp == no_disp) return error.MissingSlot;
        return disp;
    }

    pub fn allocaDisp(self: *const Emitter, vreg: mir.VReg) Error!i32 {
        if (vreg >= self.frame.alloca_disp.len) return error.MissingSlot;
        const disp = self.frame.alloca_disp[vreg];
        if (disp == no_disp) return error.MissingSlot;
        return disp;
    }

    pub fn emitMoveGpr(self: *Emitter, dst: encode.Reg, src: encode.Reg) Error!void {
        if (dst == src) return;
        try encode.encode_ADDI(self.enc, dst, src, 0);
    }

    pub fn moveFprBits(self: *Emitter, dst: encode.FReg, src: encode.FReg, bits: u16) Error!void {
        if (dst == src) return;
        switch (bits) {
            32 => try encode.encode_FSGNJ32(self.enc, dst, src, src),
            64 => try encode.encode_FSGNJ64(self.enc, dst, src, src),
            else => return error.Unsupported,
        }
    }

    fn scratchNot(reg: encode.Reg) encode.Reg {
        if (reg != R.t0) return R.t0;
        return R.t1;
    }

    pub fn loadImm(self: *Emitter, reg: encode.Reg, value: u64) Error!void {
        const signed: i64 = @bitCast(value);
        if (signed >= -2048 and signed <= 2047) {
            try encode.encode_ADDI(self.enc, reg, R.zero, @intCast(signed));
            return;
        }
        if (signed >= std.math.minInt(i32) and signed <= std.math.maxInt(i32)) {
            const raw: u64 = @bitCast(signed);
            const hi: u32 = @intCast(((raw +% 0x800) >> 12) & 0xFFFFF);
            const low_bits: u64 = raw & 0xFFF;
            const lo: i64 = if (low_bits >= 0x800) @as(i64, @intCast(low_bits)) - 0x1000 else @intCast(low_bits);
            const lui_unchecked: u32 = hi << 12;
            const lui_i32: i32 = @bitCast(lui_unchecked);
            const candidate: i64 = @as(i64, lui_i32) + lo;
            if (candidate == signed) {
                try encode.encode_LUI(self.enc, reg, hi);
                if (lo != 0) {
                    try encode.encode_ADDI(self.enc, reg, reg, @intCast(lo));
                }
                return;
            }
        }
        const top: u64 = value >> 55;
        try encode.encode_ADDI(self.enc, reg, R.zero, @intCast(top));
        var index: u6 = 5;
        while (index > 0) {
            index -= 1;
            const shift: u6 = @intCast(@as(u16, index) * 11);
            try encode.encode_SLLI(self.enc, reg, reg, 11);
            const chunk: u64 = (value >> shift) & 0x7FF;
            if (chunk != 0) {
                try encode.encode_ORI(self.enc, reg, reg, @intCast(chunk));
            }
        }
    }

    pub fn realignment(self: *const Emitter) ?u32 {
        const conv = self.custom orelse return null;
        return if (conv.stack_align > 16) conv.stack_align else null;
    }

    pub fn adjustSp(self: *Emitter, delta: i64) Error!void {
        try self.adjustSpWithScratch(delta, R.t0);
    }

    pub fn adjustSpWithScratch(self: *Emitter, delta: i64, scratch: encode.Reg) Error!void {
        if (delta == 0) return;
        if (fitsImm12(delta)) {
            try encode.encode_ADDI(self.enc, R.sp, R.sp, @intCast(delta));
            return;
        }
        try self.loadImm(scratch, @bitCast(delta));
        try encode.encode_ADD(self.enc, R.sp, R.sp, scratch);
    }

    pub fn storeSavedRegsWithScratch(self: *Emitter, scratch: encode.Reg) Error!void {
        for (self.saved_regs, self.saved_disps) |item, disp| {
            switch (item) {
                .gpr => |reg| try self.storeSlotGprUsing(reg, disp, scratch),
                .fpr => |fpr| try self.storeSlotFprUsing(fpr, disp, 64, scratch),
            }
        }
    }

    pub fn loadSavedRegsWithScratch(self: *Emitter, scratch: encode.Reg) Error!void {
        for (self.saved_regs, self.saved_disps) |item, disp| {
            switch (item) {
                .gpr => |reg| try self.loadSlotGprUsing(reg, disp, scratch),
                .fpr => |fpr| try self.loadSlotFprUsing(fpr, disp, 64, scratch),
            }
        }
    }

    pub fn loadSlotGprUsing(
        self: *Emitter,
        dst: encode.Reg,
        disp: i32,
        scratch: encode.Reg,
    ) Error!void {
        const offset: i64 = disp;
        if (fitsImm12(offset)) {
            try encode.encode_LD(self.enc, dst, self.base, @intCast(offset));
            return;
        }
        try self.loadImm(scratch, @bitCast(offset));
        try encode.encode_ADD(self.enc, scratch, self.base, scratch);
        try encode.encode_LD(self.enc, dst, scratch, 0);
    }

    // NOTE: a load forms a far address in its own destination, disturbing no other register.
    pub fn loadSlotGpr(self: *Emitter, dst: encode.Reg, disp: i32) Error!void {
        try self.loadSlotGprUsing(dst, disp, dst);
    }

    pub fn storeSlotGprUsing(
        self: *Emitter,
        src: encode.Reg,
        disp: i32,
        scratch: encode.Reg,
    ) Error!void {
        const offset: i64 = disp;
        if (fitsImm12(offset)) {
            try encode.encode_SD(self.enc, src, self.base, @intCast(offset));
            return;
        }
        const sc = if (scratch == src) scratchNot(src) else scratch;
        try self.loadImm(sc, @bitCast(offset));
        try encode.encode_ADD(self.enc, sc, self.base, sc);
        try encode.encode_SD(self.enc, src, sc, 0);
    }

    pub fn storeSlotGpr(self: *Emitter, src: encode.Reg, disp: i32) Error!void {
        try self.storeSlotGprUsing(src, disp, scratchNot(src));
    }

    pub fn loadSlotU32Using(
        self: *Emitter,
        dst: encode.Reg,
        disp: i32,
        scratch: encode.Reg,
    ) Error!void {
        const offset: i64 = disp;
        if (fitsImm12(offset)) {
            try encode.encode_LWU(self.enc, dst, self.base, @intCast(offset));
            return;
        }
        try self.loadImm(scratch, @bitCast(offset));
        try encode.encode_ADD(self.enc, scratch, self.base, scratch);
        try encode.encode_LWU(self.enc, dst, scratch, 0);
    }

    pub fn loadSlotU32(self: *Emitter, dst: encode.Reg, disp: i32) Error!void {
        try self.loadSlotU32Using(dst, disp, dst);
    }

    pub fn loadSlotFprUsing(
        self: *Emitter,
        dst: encode.FReg,
        disp: i32,
        bits: u16,
        scratch: encode.Reg,
    ) Error!void {
        const offset: i64 = disp;
        if (bits == 32) {
            if (fitsImm12(offset)) {
                try encode.encode_FLW(self.enc, dst, self.base, @intCast(offset));
                return;
            }
            try self.loadImm(scratch, @bitCast(offset));
            try encode.encode_ADD(self.enc, scratch, self.base, scratch);
            try encode.encode_FLW(self.enc, dst, scratch, 0);
            return;
        }
        if (bits != 64) return error.Unsupported;
        if (fitsImm12(offset)) {
            try encode.encode_FLD(self.enc, dst, self.base, @intCast(offset));
            return;
        }
        try self.loadImm(scratch, @bitCast(offset));
        try encode.encode_ADD(self.enc, scratch, self.base, scratch);
        try encode.encode_FLD(self.enc, dst, scratch, 0);
    }

    pub fn loadSlotFpr(self: *Emitter, dst: encode.FReg, disp: i32, bits: u16) Error!void {
        try self.loadSlotFprUsing(dst, disp, bits, R.t0);
    }

    pub fn storeSlotFprUsing(
        self: *Emitter,
        src: encode.FReg,
        disp: i32,
        bits: u16,
        scratch: encode.Reg,
    ) Error!void {
        const offset: i64 = disp;
        if (bits == 32) {
            if (fitsImm12(offset)) {
                try encode.encode_FSW(self.enc, src, self.base, @intCast(offset));
                return;
            }
            try self.loadImm(scratch, @bitCast(offset));
            try encode.encode_ADD(self.enc, scratch, self.base, scratch);
            try encode.encode_FSW(self.enc, src, scratch, 0);
            return;
        }
        if (bits != 64) return error.Unsupported;
        if (fitsImm12(offset)) {
            try encode.encode_FSD(self.enc, src, self.base, @intCast(offset));
            return;
        }
        try self.loadImm(scratch, @bitCast(offset));
        try encode.encode_ADD(self.enc, scratch, self.base, scratch);
        try encode.encode_FSD(self.enc, src, scratch, 0);
    }

    pub fn storeSlotFpr(self: *Emitter, src: encode.FReg, disp: i32, bits: u16) Error!void {
        try self.storeSlotFprUsing(src, disp, bits, R.t0);
    }

    pub fn loadRawWithScratch(
        self: *Emitter,
        vreg: mir.VReg,
        dst: encode.Reg,
        scratch: encode.Reg,
    ) Error!void {
        const location = try self.locationOf(vreg);
        const ty = self.func.vregs[vreg].ty;
        switch (location) {
            .gpr => |id| {
                const reg = try mir_config.regFromId(id);
                try self.emitMoveGpr(dst, reg);
            },
            .fpr => |id| {
                const fpr = try mir_config.fprFromId(id);
                if (ty.bits == 32) {
                    try encode.encode_FMV_X_W(self.enc, dst, fpr);
                    try self.canonicalizeReg(dst, 32);
                } else if (ty.bits == 64) {
                    try encode.encode_FMV_X_D(self.enc, dst, fpr);
                } else {
                    return error.Unsupported;
                }
            },
            .slot => {
                const disp = try self.valueDisp(vreg);
                if (ty.isFloat() and ty.bits == 32) {
                    try self.loadSlotU32Using(dst, disp, scratch);
                } else {
                    try self.loadSlotGprUsing(dst, disp, scratch);
                }
            },
            .unused => return error.MissingSlot,
        }
    }

    pub fn loadGprWithScratch(
        self: *Emitter,
        vreg: mir.VReg,
        dst: encode.Reg,
        scratch: encode.Reg,
    ) Error!void {
        const location = try self.locationOf(vreg);
        switch (location) {
            .gpr => |id| {
                const reg = try mir_config.regFromId(id);
                try self.emitMoveGpr(dst, reg);
            },
            .slot => {
                const disp = try self.valueDisp(vreg);
                const ty = self.func.vregs[vreg].ty;
                if (ty.isFloat() and ty.bits == 32) {
                    try self.loadSlotU32Using(dst, disp, scratch);
                } else {
                    try self.loadSlotGprUsing(dst, disp, scratch);
                }
            },
            .fpr => return error.Unsupported,
            .unused => return error.MissingSlot,
        }
    }

    pub fn loadRaw(self: *Emitter, vreg: mir.VReg, dst: encode.Reg) Error!void {
        try self.loadRawWithScratch(vreg, dst, dst);
    }

    pub fn storeRaw(self: *Emitter, vreg: mir.VReg, src: encode.Reg) Error!void {
        const location = try self.locationOf(vreg);
        const ty = self.func.vregs[vreg].ty;
        switch (location) {
            .gpr => |id| {
                const reg = try mir_config.regFromId(id);
                try self.emitMoveGpr(reg, src);
            },
            .fpr => |id| {
                const fpr = try mir_config.fprFromId(id);
                if (ty.bits == 32) {
                    try encode.encode_FMV_W_X(self.enc, fpr, src);
                } else if (ty.bits == 64) {
                    try encode.encode_FMV_D_X(self.enc, fpr, src);
                } else {
                    return error.Unsupported;
                }
            },
            .slot => {
                const disp = try self.valueDisp(vreg);
                try self.storeSlotGpr(src, disp);
            },
            .unused => return error.MissingSlot,
        }
    }

    pub fn loadFloat(self: *Emitter, vreg: mir.VReg, dst_fpr: encode.FReg) Error!void {
        const location = try self.locationOf(vreg);
        const ty = self.func.vregs[vreg].ty;
        if (!ty.isFloat()) return error.Unsupported;
        switch (location) {
            .fpr => |id| {
                const fpr = try mir_config.fprFromId(id);
                try self.moveFprBits(dst_fpr, fpr, ty.bits);
            },
            .slot => try self.loadSlotFpr(dst_fpr, try self.valueDisp(vreg), ty.bits),
            .gpr => return error.Unsupported,
            .unused => return error.MissingSlot,
        }
    }

    pub fn storeFloat(self: *Emitter, vreg: mir.VReg, src_fpr: encode.FReg) Error!void {
        const location = try self.locationOf(vreg);
        const ty = self.func.vregs[vreg].ty;
        if (!ty.isFloat()) return error.Unsupported;
        switch (location) {
            .fpr => |id| {
                const fpr = try mir_config.fprFromId(id);
                try self.moveFprBits(fpr, src_fpr, ty.bits);
            },
            .slot => try self.storeSlotFpr(src_fpr, try self.valueDisp(vreg), ty.bits),
            .gpr => return error.Unsupported,
            .unused => return error.MissingSlot,
        }
    }

    pub fn canonicalizeReg(self: *Emitter, reg: encode.Reg, bits: u16) Error!void {
        switch (bits) {
            1, 8, 16, 32 => {
                const shift: u8 = @intCast(64 - bits);
                try encode.encode_SLLI(self.enc, reg, reg, shift);
                try encode.encode_SRLI(self.enc, reg, reg, shift);
            },
            64 => {},
            else => return error.Unsupported,
        }
    }

    // NOTE: LP64D sign extends a 32-bit value whatever its signedness.
    pub fn extendForAbi(self: *Emitter, reg: encode.Reg, ty: mir.MirType) Error!void {
        if (ty.kind != .int) return;
        if (ty.bits == 32) {
            try encode.encode_ADDIW(self.enc, reg, reg, 0);
            return;
        }
        try self.canonicalizeReg(reg, ty.bits);
    }

    pub fn signExtend64(self: *Emitter, reg: encode.Reg, bits: u16) Error!void {
        switch (bits) {
            1, 8, 16, 32 => {
                const shift: u8 = @intCast(64 - bits);
                try encode.encode_SLLI(self.enc, reg, reg, shift);
                try encode.encode_SRAI(self.enc, reg, reg, shift);
            },
            64 => {},
            else => return error.Unsupported,
        }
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

    pub fn emitJmp(self: *Emitter, label: u32) Error!void {
        _ = try mir_isel.requireInst(.JAL);
        const patch = self.enc.len();
        try encode.encode_JAL(self.enc, R.zero, 0);
        try self.fixups.append(self.arena, .{
            .patch = patch,
            .label = label,
            .kind = .jal,
        });
    }

    pub fn emitBranch(
        self: *Emitter,
        cond: BranchCond,
        rs1: encode.Reg,
        rs2: encode.Reg,
        label: u32,
    ) Error!void {
        // NOTE: a conditional branch reaches only 4 KiB, so a long one skips over a jump.
        if (self.long_branches) {
            try self.encodeBranch(invertBranch(cond), rs1, rs2, 8);
            return self.emitJmp(label);
        }
        const patch = self.enc.len();
        try self.encodeBranch(cond, rs1, rs2, 0);
        try self.fixups.append(self.arena, .{
            .patch = patch,
            .label = label,
            .kind = .branch,
            .cond = cond,
            .rs1 = rs1,
            .rs2 = rs2,
        });
    }

    fn encodeBranch(
        self: *Emitter,
        cond: BranchCond,
        rs1: encode.Reg,
        rs2: encode.Reg,
        offset: i16,
    ) Error!void {
        switch (cond) {
            .eq => {
                _ = try mir_isel.requireInst(.BEQ);
                try encode.encode_BEQ(self.enc, rs1, rs2, offset);
            },
            .ne => {
                _ = try mir_isel.requireInst(.BNE);
                try encode.encode_BNE(self.enc, rs1, rs2, offset);
            },
            .lt => {
                _ = try mir_isel.requireInst(.BLT);
                try encode.encode_BLT(self.enc, rs1, rs2, offset);
            },
            .ge => {
                _ = try mir_isel.requireInst(.BGE);
                try encode.encode_BGE(self.enc, rs1, rs2, offset);
            },
            .ltu => {
                _ = try mir_isel.requireInst(.BLTU);
                try encode.encode_BLTU(self.enc, rs1, rs2, offset);
            },
            .geu => {
                _ = try mir_isel.requireInst(.BGEU);
                try encode.encode_BGEU(self.enc, rs1, rs2, offset);
            },
        }
    }

    pub fn edgeHasCopies(self: *const Emitter, edge: mir.Edge) Error!bool {
        return mir_edges.edgeHasCopies(self, edge);
    }

    pub fn emitEdgeCopies(self: *Emitter, edge: mir.Edge) Error!void {
        return mir_edges.emitEdgeCopies(self, edge);
    }

    pub fn emitFusedBranch(
        self: *Emitter,
        cond: BranchCond,
        rs1: encode.Reg,
        rs2: encode.Reg,
        info: mir.BrIfInfo,
    ) Error!void {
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
        const jump_cond = if (shape.inverted) invertBranch(cond) else cond;

        if (!shape.taken.has_copies) {
            try self.emitBranch(jump_cond, rs1, rs2, shape.taken.label);
            try self.emitEdgeCopies(shape.other.edge);
            if (self.fallthrough_block == null or self.fallthrough_block.? != shape.other.label) {
                try self.emitJmp(shape.other.label);
            }
            return;
        }

        const trampoline = try self.newLabel();
        try self.emitBranch(jump_cond, rs1, rs2, trampoline);
        try self.emitEdgeCopies(shape.other.edge);
        try self.emitJmp(shape.other.label);
        try self.bindLabel(trampoline);
        try self.emitEdgeCopies(shape.taken.edge);
        if (self.fallthrough_block == null or self.fallthrough_block.? != shape.taken.label) {
            try self.emitJmp(shape.taken.label);
        }
    }

    pub fn emitTableEntry(self: *Emitter, label: u32) Error!void {
        const patch = self.enc.len();
        try self.enc.code.appendNTimes(self.enc.gpa, 0, 4);
        try self.fixups.append(self.arena, .{ .patch = patch, .label = label, .kind = .word });
    }

    pub fn resolveFixups(self: *Emitter) Error!void {
        for (self.labels.items) |target| {
            if (target == ct.no_label) return error.UnboundLabel;
        }
        var tmp = encode.Encoder.init(self.gpa);
        defer tmp.deinit();
        for (self.fixups.items) |fixup| {
            if (fixup.label >= self.labels.items.len) return error.UnboundLabel;
            const target = self.labels.items[fixup.label];
            const delta: i64 = @as(i64, @intCast(target)) - @as(i64, @intCast(fixup.patch));
            if (@rem(delta, 2) != 0) return error.OutputTooLarge;
            tmp.code.clearRetainingCapacity();
            switch (fixup.kind) {
                .word => {
                    const distance = std.math.cast(i32, delta) orelse return error.OutputTooLarge;
                    encode.patchWord(self.enc, fixup.patch, @bitCast(distance));
                    continue;
                },
                .jal => {
                    if (delta < -1048576 or delta > 1048574) return error.OutputTooLarge;
                    encode.encode_JAL(&tmp, R.zero, @intCast(delta)) catch return error.OutputTooLarge;
                },
                .branch => {
                    if (delta < -4096 or delta > 4094) {
                        self.branch_out_of_reach = true;
                        return;
                    }
                    const imm: i16 = @intCast(delta);
                    switch (fixup.cond) {
                        .eq => encode.encode_BEQ(&tmp, fixup.rs1, fixup.rs2, imm) catch return error.OutputTooLarge,
                        .ne => encode.encode_BNE(&tmp, fixup.rs1, fixup.rs2, imm) catch return error.OutputTooLarge,
                        .lt => encode.encode_BLT(&tmp, fixup.rs1, fixup.rs2, imm) catch return error.OutputTooLarge,
                        .ge => encode.encode_BGE(&tmp, fixup.rs1, fixup.rs2, imm) catch return error.OutputTooLarge,
                        .ltu => encode.encode_BLTU(&tmp, fixup.rs1, fixup.rs2, imm) catch return error.OutputTooLarge,
                        .geu => encode.encode_BGEU(&tmp, fixup.rs1, fixup.rs2, imm) catch return error.OutputTooLarge,
                    }
                },
            }
            if (tmp.code.items.len != 4) return error.InvalidImmediate;
            const word = std.mem.readInt(u32, tmp.code.items[0..4], .little);
            encode.patchWord(self.enc, fixup.patch, word);
        }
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
        _ = try mir_isel.requireInst(.EBREAK);
        try encode.encode_EBREAK(self.enc);
    }
};
