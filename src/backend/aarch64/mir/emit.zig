const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const mir = @import("../../../mir/mod.zig");
const ct = @import("../types.zig");
const encode = @import("aarch64_gen");
const mir_config = @import("config.zig");
const regalloc = @import("../../../regalloc/mod.zig");
const mir_frame = @import("../../../mir/frame/layout.zig");
const shrink = @import("../../../mir/frame/shrink.zig");
const jump_table = @import("../../../mir/jump_table.zig");
const mir_edges = @import("edges.zig");
const debug_info = @import("../../../emit/dwarf/debug_info.zig");
const conventions_emit = @import("conventions.zig");
const hardening_mod = @import("../../../mir/frame/hardening.zig");
const runtime_stackmap = @import("../../../runtime/stackmap.zig");
const mir_stackmap = @import("../../../mir/stackmap.zig");

const Error = ct.Error;
const no_disp = mir_frame.no_disp;
const FrameInfo = mir_frame.FrameInfo;
const R = encode.Regs;
const int_arg_regs = [_]encode.Reg{
    R.x0, R.x1, R.x2, R.x3, R.x4, R.x5, R.x6, R.x7,
};

const FixupKind = enum {
    branch,
    cond,
    cbz,
    cbnz,
    word,
};

const Fixup = struct {
    patch: usize,
    label: u32,
    kind: FixupKind,
    cond: encode.Condition = .eq,
    reg: encode.Reg = 0,
};

pub const Emitter = struct {
    gpa: std.mem.Allocator,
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
    conventions: conventions_emit.Conventions,
    // NOTE: what the frame is addressed from: `sp`, or `frame_register` once the prologue of a function that
    // moves `sp` has copied it there.
    base: encode.Reg = R.sp,
    dynamic: bool = false,
    return_type: *const ir.Type,
    current_block: u32 = 0,
    prologue_end: usize = 0,
    fallthrough_block: ?u32 = null,
    jump_targets: []const u32 = &.{},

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
        try encode.encode_ORR64rr(self.enc, dst, R.xzr, src);
    }

    pub fn moveFprBits(self: *Emitter, dst: encode.FReg, src: encode.FReg, bits: u16) Error!void {
        if (dst == src) return;
        switch (bits) {
            32 => {
                try encode.encode_FMOVGprS(self.enc, R.x16, src);
                try encode.encode_FMOVSGpr(self.enc, dst, R.x16);
            },
            64 => {
                try encode.encode_FMOVGprD(self.enc, R.x16, src);
                try encode.encode_FMOVDGpr(self.enc, dst, R.x16);
            },
            else => return error.Unsupported,
        }
    }

    fn scratchNot(reg: encode.Reg) encode.Reg {
        if (reg != R.x16) return R.x16;
        if (reg != R.x17) return R.x17;
        return R.x8;
    }

    pub fn emitAddConstant(self: *Emitter, reg: encode.Reg, value: u64) Error!void {
        var remaining = value;
        while (remaining >= 4096) {
            const chunk: u64 = @min(remaining >> 12, 4095);
            try encode.encode_ADD64riLsl12(self.enc, reg, reg, @intCast(chunk));
            remaining -= chunk << 12;
        }
        if (remaining > 0) {
            try encode.encode_ADD64ri(self.enc, reg, reg, @intCast(remaining));
        }
    }

    pub fn emitSubConstant(self: *Emitter, reg: encode.Reg, value: u64) Error!void {
        var remaining = value;
        while (remaining >= 4096) {
            const chunk: u64 = @min(remaining >> 12, 4095);
            try encode.encode_SUB64riLsl12(self.enc, reg, reg, @intCast(chunk));
            remaining -= chunk << 12;
        }
        if (remaining > 0) {
            try encode.encode_SUB64ri(self.enc, reg, reg, @intCast(remaining));
        }
    }

    pub fn emitSpOffset(self: *Emitter, scratch: encode.Reg, offset: i64) Error!void {
        try encode.encode_ADD64ri(self.enc, scratch, self.base, 0);
        if (offset >= 0) {
            const value: u64 = @intCast(offset);
            try self.emitAddConstant(scratch, value);
        } else {
            const magnitude: u64 = @intCast(-offset);
            try self.emitSubConstant(scratch, magnitude);
        }
    }

    pub fn loadSlotGprUsing(self: *Emitter, dst: encode.Reg, disp: i32, scratch: encode.Reg) Error!void {
        const offset: i64 = disp;
        if (offset >= 0 and offset <= 32760 and @rem(offset, 8) == 0) {
            try encode.encode_LDR64rt(self.enc, dst, self.base, @intCast(offset));
            return;
        }
        try self.emitSpOffset(scratch, offset);
        try encode.encode_LDR64rt(self.enc, dst, scratch, 0);
    }

    // NOTE: a load forms a far address in its own destination, so it never disturbs another register.
    pub fn loadSlotGpr(self: *Emitter, dst: encode.Reg, disp: i32) Error!void {
        try self.loadSlotGprUsing(dst, disp, dst);
    }

    pub fn storeSlotGprUsing(self: *Emitter, src: encode.Reg, disp: i32, scratch: encode.Reg) Error!void {
        const offset: i64 = disp;
        if (offset >= 0 and offset <= 32760 and @rem(offset, 8) == 0) {
            try encode.encode_STR64rt(self.enc, src, self.base, @intCast(offset));
            return;
        }
        try self.emitSpOffset(scratch, offset);
        try encode.encode_STR64rt(self.enc, src, scratch, 0);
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
        if (offset >= 0 and offset <= 16380 and @rem(offset, 4) == 0) {
            try encode.encode_LDR32rt(self.enc, dst, self.base, @intCast(offset));
            return;
        }
        try self.emitSpOffset(scratch, offset);
        try encode.encode_LDR32rt(self.enc, dst, scratch, 0);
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
            if (offset >= 0 and offset <= 16380 and @rem(offset, 4) == 0) {
                try encode.encode_LDRSrt(self.enc, dst, self.base, @intCast(offset));
                return;
            }
            try self.emitSpOffset(scratch, offset);
            try encode.encode_LDRSrt(self.enc, dst, scratch, 0);
            return;
        }
        if (bits != 64) return error.Unsupported;
        if (offset >= 0 and offset <= 32760 and @rem(offset, 8) == 0) {
            try encode.encode_LDRDrt(self.enc, dst, self.base, @intCast(offset));
            return;
        }
        try self.emitSpOffset(scratch, offset);
        try encode.encode_LDRDrt(self.enc, dst, scratch, 0);
    }

    pub fn loadSlotFpr(self: *Emitter, dst: encode.FReg, disp: i32, bits: u16) Error!void {
        try self.loadSlotFprUsing(dst, disp, bits, R.x16);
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
            if (offset >= 0 and offset <= 16380 and @rem(offset, 4) == 0) {
                try encode.encode_STRSrt(self.enc, src, self.base, @intCast(offset));
                return;
            }
            try self.emitSpOffset(scratch, offset);
            try encode.encode_STRSrt(self.enc, src, scratch, 0);
            return;
        }
        if (bits != 64) return error.Unsupported;
        if (offset >= 0 and offset <= 32760 and @rem(offset, 8) == 0) {
            try encode.encode_STRDrt(self.enc, src, self.base, @intCast(offset));
            return;
        }
        try self.emitSpOffset(scratch, offset);
        try encode.encode_STRDrt(self.enc, src, scratch, 0);
    }

    pub fn storeSlotFpr(self: *Emitter, src: encode.FReg, disp: i32, bits: u16) Error!void {
        try self.storeSlotFprUsing(src, disp, bits, R.x16);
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
                    try encode.encode_FMOVGprS(self.enc, dst, fpr);
                } else {
                    try encode.encode_FMOVGprD(self.enc, dst, fpr);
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
                    try self.loadSlotU32(dst, disp);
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
                    try encode.encode_FMOVSGpr(self.enc, fpr, src);
                } else {
                    try encode.encode_FMOVDGpr(self.enc, fpr, src);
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

    pub fn storeXmm(self: *Emitter, vreg: mir.VReg, src_fpr: encode.FReg) Error!void {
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
                const imms: u8 = @intCast(bits - 1);
                try encode.encode_UBFM32(self.enc, reg, reg, 0, imms);
            },
            64 => {},
            else => return error.Unsupported,
        }
    }

    pub fn signExtend64(self: *Emitter, reg: encode.Reg, bits: u16) Error!void {
        switch (bits) {
            1, 8, 16, 32 => {
                const imms: u8 = @intCast(bits - 1);
                try encode.encode_SBFM64(self.enc, reg, reg, 0, imms);
            },
            64 => {},
            else => return error.Unsupported,
        }
    }

    pub fn emitCset(self: *Emitter, reg: encode.Reg, cond: encode.Condition) Error!void {
        try encode.encode_CSET64(self.enc, reg, encode.invertCondition(cond));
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
        const patch = self.enc.len();
        try encode.encode_B(self.enc, 0);
        try self.fixups.append(self.arena, .{
            .patch = patch,
            .label = label,
            .kind = .branch,
        });
    }

    pub fn emitBcc(self: *Emitter, cond: encode.Condition, label: u32) Error!void {
        const patch = self.enc.len();
        try encode.encode_BCC(self.enc, cond, 0);
        try self.fixups.append(self.arena, .{
            .patch = patch,
            .label = label,
            .kind = .cond,
            .cond = cond,
        });
    }

    pub fn emitCbz(self: *Emitter, reg: encode.Reg, label: u32) Error!void {
        const patch = self.enc.len();
        try encode.encode_CBZ(self.enc, reg, 0);
        try self.fixups.append(self.arena, .{
            .patch = patch,
            .label = label,
            .kind = .cbz,
            .reg = reg,
        });
    }

    pub fn emitCbnz(self: *Emitter, reg: encode.Reg, label: u32) Error!void {
        const patch = self.enc.len();
        try encode.encode_CBNZ(self.enc, reg, 0);
        try self.fixups.append(self.arena, .{
            .patch = patch,
            .label = label,
            .kind = .cbnz,
            .reg = reg,
        });
    }

    pub fn edgeHasCopies(self: *const Emitter, edge: mir.Edge) Error!bool {
        return mir_edges.edgeHasCopies(self, edge);
    }

    pub fn emitEdgeCopies(self: *Emitter, edge: mir.Edge) Error!void {
        return mir_edges.emitEdgeCopies(self, edge);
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
        for (self.fixups.items) |fixup| {
            if (fixup.label >= self.labels.items.len) return error.UnboundLabel;
            const target = self.labels.items[fixup.label];
            const delta: i64 = @as(i64, @intCast(target)) - @as(i64, @intCast(fixup.patch));
            if (@rem(delta, 4) != 0) return error.OutputTooLarge;
            const word_offset: i64 = @divTrunc(delta, 4);
            const encoded: u32 = @bitCast(@as(i32, @intCast(word_offset)));
            const word = switch (fixup.kind) {
                .word => @as(u32, @bitCast(@as(i32, @intCast(delta)))),
                .branch => blk: {
                    if (word_offset < -(1 << 25) or word_offset > (1 << 25) - 1) {
                        return error.OutputTooLarge;
                    }
                    break :blk 0x14000000 | (encoded & 0x03ffffff);
                },
                .cond => blk: {
                    if (word_offset < -(1 << 18) or word_offset > (1 << 18) - 1) {
                        return error.OutputTooLarge;
                    }
                    const base = 0x54000000 | @as(u32, @intCast(@backingInt(fixup.cond)));
                    break :blk base | ((encoded & 0x7ffff) << 5);
                },
                .cbz => blk: {
                    if (word_offset < -(1 << 18) or word_offset > (1 << 18) - 1) {
                        return error.OutputTooLarge;
                    }
                    const base = 0xB4000000 | @as(u32, @intCast(fixup.reg));
                    break :blk base | ((encoded & 0x7ffff) << 5);
                },
                .cbnz => blk: {
                    if (word_offset < -(1 << 18) or word_offset > (1 << 18) - 1) {
                        return error.OutputTooLarge;
                    }
                    const base = 0xB5000000 | @as(u32, @intCast(fixup.reg));
                    break :blk base | ((encoded & 0x7ffff) << 5);
                },
            };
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
        try encode.encode_BRK(self.enc, code);
    }
};
