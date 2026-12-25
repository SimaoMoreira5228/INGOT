const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const encode = @import("aarch64_gen");
const mir_isel = @import("../mir/isel.zig");
const move_imm = @import("../move_imm.zig");
const lower = @import("lower.zig");
const abi = @import("../abi.zig");
const ct = @import("../types.zig");
const debug_info = @import("../../../emit/dwarf/debug_info.zig");
const hardening_mod = @import("../../../mir/frame/hardening.zig");
const hardening_emit = @import("../hardening.zig");
const legacy_frame = @import("frame.zig");

const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const Edge = ir.Edge;
const Reg = encode.Reg;
const R = encode.Regs;
const Condition = encode.Condition;
const Error = ct.Error;
const Reloc = ct.Reloc;
const no_slot = ct.no_slot;
const no_label = ct.no_label;
const max_frame_size = ct.max_frame_size;
const alignUpU64 = ct.alignUpU64;

const Fixup = struct {
    patch: usize,
    label: u32,
    base: u32,
    shift: u5,
    mask: u32,
};

pub const FnCompiler = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    func: *Function,
    enc: *encode.Encoder,
    relocs: *std.ArrayList(Reloc),
    traps: *std.ArrayList(ct.TrapInfo),
    slots: []u32,
    alloca_offsets: []u32,
    temp_slots: []u32,
    labels: std.ArrayList(usize),
    fixups: std.ArrayList(Fixup),
    block_labels: []u32,
    frame_size: u32,
    custom: ?abi.Convention,
    preserved: []abi.Preserved,
    preserve_slots: []u32,
    recorder: debug_info.Recorder,
    // NOTE: where the instruction being emitted came from, for its trap entries.
    location: ir.SourceLoc = .{},
    pic: bool = false,
    hardening: ct.HardeningOptions,
    guard: ?hardening_mod.Guard = null,
    canary_slot: u32 = no_slot,

    pub fn layout(self: *FnCompiler) Error!u32 {
        var has_alloca = false;
        var has_tail_call = false;
        for (self.func.values.items) |v| {
            if (!ct.typeSupported(v.ty)) return error.Unsupported;
            if (v.op == .alloca) has_alloca = true;
            if (v.op == .call) {
                const info = switch (v.extra) {
                    .call => |c| c,
                    else => return error.Unsupported,
                };
                if (info.tail) has_tail_call = true;
            }
        }
        // NOTE: pointers into an alloca frame cannot survive tail-call frame teardown.
        if (has_alloca and has_tail_call) return error.Unsupported;

        var cursor: u64 = 0;
        for (self.func.values.items) |v| {
            if (v.id >= self.slots.len) return error.MissingSlot;
            if (v.ty.isVoid()) continue;
            cursor = alignUpU64(cursor, 8);
            cursor += 8;
            if (cursor > max_frame_size) return error.OutputTooLarge;
            self.slots[v.id] = @intCast(cursor);
        }

        for (self.temp_slots) |*slot| {
            cursor = alignUpU64(cursor, 8);
            cursor += 8;
            if (cursor > max_frame_size) return error.OutputTooLarge;
            slot.* = @intCast(cursor);
        }

        for (self.func.values.items) |v| {
            if (v.op != .alloca) continue;
            const info = switch (v.extra) {
                .alloca => |a| a,
                else => return error.Unsupported,
            };
            if (info.elem_ty.isVoid() or !ct.typeSupported(info.elem_ty)) return error.Unsupported;
            if (info.alignment == 0 or !std.math.isPowerOfTwo(info.alignment)) return error.Unsupported;
            if (info.alignment > 16) return error.Unsupported;

            const elem_size = ct.typeSize(info.elem_ty);
            var count: u64 = 1;
            if (v.operands.len == 1) {
                const count_value = v.operands[0];
                if (count_value.op != .const_int) return error.Unsupported;
                if (!count_value.ty.isInt()) return error.Unsupported;
                if (count_value.ty.bits > 64) return error.Unsupported;
                const bytes = switch (count_value.extra) {
                    .int_const => |b| b,
                    else => return error.Unsupported,
                };
                const raw = ir.intConstToU64(bytes) orelse return error.Unsupported;
                if (raw > std.math.maxInt(u32)) return error.Unsupported;
                count = @intCast(raw);
            }

            const total = std.math.mul(u64, elem_size, count) catch return error.OutputTooLarge;
            const bytes = @max(total, 1);
            cursor = std.math.add(u64, cursor, bytes) catch return error.OutputTooLarge;
            cursor = alignUpU64(cursor, info.alignment);
            if (cursor > max_frame_size) return error.OutputTooLarge;
            if (v.id >= self.alloca_offsets.len) return error.MissingSlot;
            self.alloca_offsets[v.id] = @intCast(cursor);
        }

        if (self.preserved.len > 0) {
            self.preserve_slots = try self.arena.alloc(u32, self.preserved.len);
            for (self.preserved, 0..) |item, i| {
                const slot_size: u64 = switch (item) {
                    .gpr => 8,
                    .fpr => 16,
                };
                cursor = alignUpU64(cursor, slot_size);
                cursor += slot_size;
                if (cursor > max_frame_size) return error.OutputTooLarge;
                self.preserve_slots[i] = @intCast(cursor);
            }
        }

        if (self.hardening.stack_protector and has_alloca) {
            cursor = alignUpU64(cursor, 8);
            cursor += 8;
            if (cursor > max_frame_size) return error.OutputTooLarge;
            self.canary_slot = @intCast(cursor);
            self.guard = hardening_mod.platformGuard(.aarch64, self.hardening.runtime);
        }

        const frame_align: u64 = if (self.custom) |conv|
            @max(@as(u64, 16), @as(u64, conv.stack_align))
        else
            16;
        const frame = alignUpU64(cursor, frame_align);
        if (frame > max_frame_size) return error.OutputTooLarge;
        self.frame_size = @intCast(frame);
        return self.frame_size;
    }

    fn slotOffsetSp(self: *const FnCompiler, v: *const Value) Error!u32 {
        if (v.id >= self.slots.len) return error.MissingSlot;
        const offset = self.slots[v.id];
        if (offset == no_slot) return error.MissingSlot;
        if (offset > self.frame_size) return error.MissingSlot;
        return self.frame_size - offset;
    }

    fn allocaOffsetSp(self: *const FnCompiler, v: *const Value) Error!u32 {
        if (v.id >= self.alloca_offsets.len) return error.MissingSlot;
        const offset = self.alloca_offsets[v.id];
        if (offset == no_slot) return error.MissingSlot;
        if (offset > self.frame_size) return error.MissingSlot;
        return self.frame_size - offset;
    }

    fn tempOffsetSp(self: *const FnCompiler, index: usize) Error!u32 {
        if (index >= self.temp_slots.len) return error.InvalidEdgeArg;
        const offset = self.temp_slots[index];
        if (offset == no_slot) return error.MissingSlot;
        if (offset > self.frame_size) return error.MissingSlot;
        return self.frame_size - offset;
    }

    fn preserveOffsetSp(self: *const FnCompiler, index: usize) Error!u32 {
        if (index >= self.preserve_slots.len) return error.MissingSlot;
        const offset = self.preserve_slots[index];
        if (offset == no_slot) return error.MissingSlot;
        if (offset > self.frame_size) return error.MissingSlot;
        return self.frame_size - offset;
    }

    fn addSpOffset(self: *FnCompiler, scratch: Reg, offset: u32) Error!void {
        try encode.encode_ADD64ri(self.enc, scratch, R.sp, 0);
        var remaining: u32 = offset;
        while (remaining >= 4096) {
            const chunk: u32 = @min(remaining >> 12, 4095);
            try encode.encode_ADD64riLsl12(self.enc, scratch, scratch, @intCast(chunk));
            remaining -= chunk << 12;
        }
        if (remaining > 0) {
            try encode.encode_ADD64ri(self.enc, scratch, scratch, @intCast(remaining));
        }
    }

    pub fn subConstant(self: *FnCompiler, reg: Reg, value: u32) Error!void {
        var remaining: u32 = value;
        while (remaining >= 4096) {
            const chunk: u32 = @min(remaining >> 12, 4095);
            try encode.encode_SUB64riLsl12(self.enc, reg, reg, @intCast(chunk));
            remaining -= chunk << 12;
        }
        if (remaining > 0) {
            try encode.encode_SUB64ri(self.enc, reg, reg, @intCast(remaining));
        }
    }

    pub fn loadSlotAtScratch(self: *FnCompiler, offset: u32, reg: Reg, scratch: Reg) Error!void {
        if (offset <= 32760) {
            try encode.encode_LDR64rt(self.enc, reg, R.sp, offset);
            return;
        }
        try self.addSpOffset(scratch, offset);
        try encode.encode_LDR64rt(self.enc, reg, scratch, 0);
    }

    pub fn storeSlotAtScratch(self: *FnCompiler, offset: u32, reg: Reg, scratch: Reg) Error!void {
        if (offset <= 32760) {
            try encode.encode_STR64rt(self.enc, reg, R.sp, offset);
            return;
        }
        try self.addSpOffset(scratch, offset);
        try encode.encode_STR64rt(self.enc, reg, scratch, 0);
    }

    fn loadSlotAt(self: *FnCompiler, offset: u32, reg: Reg) Error!void {
        try self.loadSlotAtScratch(offset, reg, R.x30);
    }

    fn storeSlotAt(self: *FnCompiler, offset: u32, reg: Reg) Error!void {
        try self.storeSlotAtScratch(offset, reg, R.x30);
    }

    pub fn loadValueToRegScratch(self: *FnCompiler, v: *const Value, reg: Reg, scratch: Reg) Error!void {
        const offset = try self.slotOffsetSp(v);
        try self.loadSlotAtScratch(offset, reg, scratch);
    }

    pub fn loadValueToReg(self: *FnCompiler, v: *const Value, reg: Reg) Error!void {
        try self.loadValueToRegScratch(v, reg, R.x30);
    }

    pub fn storeRegToScratch(self: *FnCompiler, v: *const Value, reg: Reg, scratch: Reg) Error!void {
        const offset = try self.slotOffsetSp(v);
        try self.storeSlotAtScratch(offset, reg, scratch);
    }

    pub fn storeRegTo(self: *FnCompiler, v: *const Value, reg: Reg) Error!void {
        try self.storeRegToScratch(v, reg, R.x30);
    }

    pub fn loadFloatToRegScratch(
        self: *FnCompiler,
        v: *const Value,
        fpr: encode.FReg,
        scratch: Reg,
    ) Error!void {
        if (!v.ty.isFloat()) return error.Unsupported;
        if (v.ty.bits != 32 and v.ty.bits != 64) return error.Unsupported;
        try self.loadValueToRegScratch(v, scratch, scratch);
        if (v.ty.bits == 32) {
            try encode.encode_FMOVSGpr(self.enc, fpr, scratch);
        } else {
            try encode.encode_FMOVDGpr(self.enc, fpr, scratch);
        }
    }

    pub fn loadFloatToReg(self: *FnCompiler, v: *const Value, fpr: encode.FReg) Error!void {
        try self.loadFloatToRegScratch(v, fpr, R.x9);
    }

    fn storeFloatSlotAt(self: *FnCompiler, offset: u32, fpr: encode.FReg, bits: u16) Error!void {
        if (bits == 32) {
            if (offset <= 16380) {
                try encode.encode_STRSrt(self.enc, fpr, R.sp, offset);
                return;
            }
            try self.addSpOffset(R.x30, offset);
            try encode.encode_STRSrt(self.enc, fpr, R.x30, 0);
            return;
        }
        if (bits == 64) {
            if (offset <= 32760) {
                try encode.encode_STRDrt(self.enc, fpr, R.sp, offset);
                return;
            }
            try self.addSpOffset(R.x30, offset);
            try encode.encode_STRDrt(self.enc, fpr, R.x30, 0);
            return;
        }
        return error.Unsupported;
    }

    pub fn savePreserved(self: *FnCompiler) Error!void {
        for (self.preserved, 0..) |item, i| {
            const offset = try self.preserveOffsetSp(i);
            switch (item) {
                .gpr => |reg| try self.storeSlotAtScratch(offset, reg, R.x30),
                .fpr => |fpr| {
                    if (offset <= 65520) {
                        try encode.encode_STRQrt(self.enc, fpr, R.sp, offset);
                    } else {
                        try self.addSpOffset(R.x30, offset);
                        try encode.encode_STRQrt(self.enc, fpr, R.x30, 0);
                    }
                },
            }
        }
    }

    pub fn restorePreserved(self: *FnCompiler) Error!void {
        for (self.preserved, 0..) |item, i| {
            const offset = try self.preserveOffsetSp(i);
            switch (item) {
                .gpr => |reg| try self.loadSlotAtScratch(offset, reg, R.x30),
                .fpr => |fpr| {
                    if (offset <= 65520) {
                        try encode.encode_LDRQrt(self.enc, fpr, R.sp, offset);
                    } else {
                        try self.addSpOffset(R.x30, offset);
                        try encode.encode_LDRQrt(self.enc, fpr, R.x30, 0);
                    }
                },
            }
        }
    }

    pub fn storeFloatFromReg(self: *FnCompiler, v: *const Value, fpr: encode.FReg) Error!void {
        if (!v.ty.isFloat()) return error.Unsupported;
        if (v.ty.bits != 32 and v.ty.bits != 64) return error.Unsupported;
        if (v.ty.bits == 32) {
            try encode.encode_FMOVGprS(self.enc, R.x9, fpr);
        } else {
            try encode.encode_FMOVGprD(self.enc, R.x9, fpr);
        }
        try self.storeRegTo(v, R.x9);
    }

    pub fn zeroExtendReg(self: *FnCompiler, reg: Reg, bits: u16) Error!void {
        if (!ct.intWidthValid(bits)) return error.Unsupported;
        if (bits == 64) return;
        try encode.encode_UBFM32(self.enc, reg, reg, 0, @intCast(bits - 1));
    }

    pub fn signExtend64Reg(self: *FnCompiler, reg: Reg, bits: u16) Error!void {
        if (!ct.intWidthValid(bits)) return error.Unsupported;
        if (bits == 64) return;
        try encode.encode_SBFM64(self.enc, reg, reg, 0, @intCast(bits - 1));
    }

    pub fn spillParams(self: *FnCompiler) Error!void {
        if (self.custom != null) return self.spillCustomParams();
        return self.spillCParams();
    }

    fn spillCParams(self: *FnCompiler) Error!void {
        var int_i: usize = 0;
        var float_i: usize = 0;
        for (self.func.params.items) |param| {
            switch (param.ty.kind) {
                .float => {
                    if (param.ty.bits != 32 and param.ty.bits != 64) return error.Unsupported;
                    if (float_i >= abi.float_arg_regs.len) return error.Unsupported;
                    const fpr = abi.float_arg_regs[float_i];
                    float_i += 1;
                    if (param.ty.bits == 32) {
                        try encode.encode_FMOVGprS(self.enc, R.x9, fpr);
                    } else {
                        try encode.encode_FMOVGprD(self.enc, R.x9, fpr);
                    }
                    try self.storeRegTo(param, R.x9);
                },
                .ptr, .ref => {
                    if (int_i >= abi.int_arg_regs.len) return error.Unsupported;
                    const reg = abi.int_arg_regs[int_i];
                    int_i += 1;
                    try self.storeRegTo(param, reg);
                },
                .int => {
                    if (int_i >= abi.int_arg_regs.len) return error.Unsupported;
                    if (!ct.intWidthValid(param.ty.bits)) return error.Unsupported;
                    const reg = abi.int_arg_regs[int_i];
                    int_i += 1;
                    if (param.ty.bits == 64) {
                        try self.storeRegTo(param, reg);
                    } else {
                        try encode.encode_ORR64rr(self.enc, R.x9, 31, reg);
                        try self.zeroExtendReg(R.x9, param.ty.bits);
                        try self.storeRegTo(param, R.x9);
                    }
                },
                else => return error.Unsupported,
            }
        }
    }

    fn spillCustomParams(self: *FnCompiler) Error!void {
        const conv = self.custom.?;
        var int_i: usize = 0;
        var float_i: usize = 0;
        for (self.func.params.items) |param| {
            const offset = try self.slotOffsetSp(param);
            switch (param.ty.kind) {
                .float => {
                    if (param.ty.bits != 32 and param.ty.bits != 64) return error.Unsupported;
                    if (float_i >= conv.fp_args.len) return error.Unsupported;
                    const fpr = conv.fp_args[float_i];
                    float_i += 1;
                    try self.storeFloatSlotAt(offset, fpr, param.ty.bits);
                },
                .ptr, .ref => {
                    if (int_i >= conv.args.len) return error.Unsupported;
                    const reg = conv.args[int_i];
                    int_i += 1;
                    try self.storeSlotAtScratch(offset, reg, R.x30);
                },
                .int => {
                    if (!ct.intWidthValid(param.ty.bits)) return error.Unsupported;
                    if (int_i >= conv.args.len) return error.Unsupported;
                    const reg = conv.args[int_i];
                    int_i += 1;
                    try self.storeSlotAtScratch(offset, reg, R.x30);
                },
                else => return error.Unsupported,
            }
        }

        for (self.func.params.items) |param| {
            if (param.ty.kind != .int or param.ty.bits == 64) continue;
            const offset = try self.slotOffsetSp(param);
            try self.loadSlotAtScratch(offset, R.x9, R.x30);
            try self.zeroExtendReg(R.x9, param.ty.bits);
            try self.storeSlotAtScratch(offset, R.x9, R.x30);
        }
    }

    pub fn emitPrologue(self: *FnCompiler, frame: u32) Error!void {
        return legacy_frame.emitPrologue(self, frame);
    }

    fn emitEpilogue(self: *FnCompiler) Error!void {
        return legacy_frame.emitEpilogue(self);
    }

    pub fn newLabel(self: *FnCompiler) Error!u32 {
        if (self.labels.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;
        const id: u32 = @intCast(self.labels.items.len);
        try self.labels.append(self.arena, no_label);
        return id;
    }

    pub fn bindLabel(self: *FnCompiler, label: u32) Error!void {
        if (label >= self.labels.items.len) return error.UnboundLabel;
        self.labels.items[label] = self.enc.len();
    }

    pub fn emitTrap(self: *FnCompiler, code: u16) Error!void {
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

    fn blockLabel(self: *const FnCompiler, block: *const Block) Error!u32 {
        if (block.id >= self.block_labels.len) return error.InvalidBlock;
        const label = self.block_labels[block.id];
        if (label == no_slot) return error.InvalidBlock;
        return label;
    }

    fn addFixup(self: *FnCompiler, patch: usize, label: u32, base: u32, shift: u5, mask: u32) Error!void {
        try self.fixups.append(self.arena, .{
            .patch = patch,
            .label = label,
            .base = base,
            .shift = shift,
            .mask = mask,
        });
    }

    pub fn emitJmp(self: *FnCompiler, label: u32) Error!void {
        const patch = self.enc.len();
        try encode.encode_B(self.enc, 0);
        try self.addFixup(patch, label, 0x14000000, 0, 0x03FFFFFF);
    }

    pub fn emitBcc(self: *FnCompiler, cond: Condition, label: u32) Error!void {
        const patch = self.enc.len();
        try encode.encode_BCC(self.enc, cond, 0);
        const base = 0x54000000 | @as(u32, @backingInt(cond));
        try self.addFixup(patch, label, base, 5, 0x7FFFF);
    }

    pub fn emitCbz(self: *FnCompiler, reg: Reg, label: u32) Error!void {
        const patch = self.enc.len();
        try encode.encode_CBZ(self.enc, reg, 0);
        try self.addFixup(patch, label, 0xB4000000 | @as(u32, reg), 5, 0x7FFFF);
    }

    pub fn emitCbnz(self: *FnCompiler, reg: Reg, label: u32) Error!void {
        const patch = self.enc.len();
        try encode.encode_CBNZ(self.enc, reg, 0);
        try self.addFixup(patch, label, 0xB5000000 | @as(u32, reg), 5, 0x7FFFF);
    }

    pub fn resolveFixups(self: *FnCompiler) Error!void {
        for (self.labels.items) |target| {
            if (target == no_label) return error.UnboundLabel;
        }
        for (self.fixups.items) |fixup| {
            if (fixup.label >= self.labels.items.len) return error.UnboundLabel;
            const target = self.labels.items[fixup.label];
            if (target > @as(usize, std.math.maxInt(i64)) or fixup.patch > @as(usize, std.math.maxInt(i64))) {
                return error.OutputTooLarge;
            }
            const delta: i64 = @as(i64, @intCast(target)) - @as(i64, @intCast(fixup.patch));
            if (@rem(delta, 4) != 0) return error.OutputTooLarge;
            const word_offset = @divTrunc(delta, 4);
            const bits: u6 = if (fixup.mask == 0x03FFFFFF) 26 else 19;
            const limit: i64 = @as(i64, 1) << (bits - 1);
            if (word_offset < -limit or word_offset > limit - 1) return error.OutputTooLarge;
            const encoded: u32 = @as(u32, @bitCast(@as(i32, @intCast(word_offset)))) & fixup.mask;
            const word = fixup.base | (encoded << fixup.shift);
            encode.patchWord(self.enc, fixup.patch, word);
        }
    }

    pub fn emitBlocks(self: *FnCompiler) Error!void {
        const entry = self.func.entry orelse return error.MissingEntry;
        try self.emitBlock(entry);
        for (self.func.blocks.items) |block| {
            if (block == entry) continue;
            try self.emitBlock(block);
        }
    }

    fn emitBlock(self: *FnCompiler, block: *Block) Error!void {
        try self.bindLabel(try self.blockLabel(block));
        var current = block.first;
        while (current) |v| : (current = v.next) {
            self.location = v.source_loc orelse .{};
            try self.recorder.record(self.enc.len(), v.source_loc);
            try self.lowerInstruction(v);
        }
        const last = block.last orelse return error.MissingTerminator;
        if (!last.isTerminator()) return error.MissingTerminator;
    }

    fn copyEdgeArgs(self: *FnCompiler, edge: Edge) Error!void {
        const target = edge.block;
        if (edge.args.len != target.params.items.len) return error.InvalidEdgeArg;
        if (edge.args.len > self.temp_slots.len) return error.InvalidEdgeArg;

        for (edge.args, 0..) |maybe_arg, i| {
            const arg = maybe_arg orelse return error.InvalidEdgeArg;
            const temp_offset = try self.tempOffsetSp(i);
            try self.loadValueToReg(arg, R.x9);
            try self.storeSlotAt(temp_offset, R.x9);
        }
        for (target.params.items, 0..) |param, i| {
            const temp_offset = try self.tempOffsetSp(i);
            try self.loadSlotAt(temp_offset, R.x9);
            try self.storeRegTo(param, R.x9);
        }
    }

    fn lowerInstruction(self: *FnCompiler, v: *Value) Error!void {
        switch (v.op) {
            .va_start, .va_arg, .va_area => return error.Unsupported,
            .param => {},
            .const_int,
            .const_float,
            .const_null,
            .add,
            .sub,
            .mul,
            .umulh,
            .udiv,
            .sdiv,
            .urem,
            .srem,
            .and_,
            .or_,
            .xor,
            .shl,
            .lshr,
            .ashr,
            .fadd,
            .fsub,
            .fmul,
            .fdiv,
            .fneg,
            .fabs,
            .icmp,
            .fcmp,
            .sext,
            .zext,
            .trunc,
            .bitcast,
            .sitofp,
            .uitofp,
            .fptosi,
            .fptoui,
            .fpext,
            .fptrunc,
            .select,
            .freeze,
            .ptradd,
            .ref_derive,
            => try lower.lowerScalar(self, v),
            .alloca => try self.lowerAlloca(v),
            .load => try lower.lowerLoad(self, v),
            .store => try lower.lowerStore(self, v),
            .call => try lower.lowerCall(self, v),
            .global_addr => try lower.lowerGlobalAddr(self, v),
            .br => try self.lowerBr(v),
            .brif => try self.lowerBrIf(v),
            .switch_ => return error.Unsupported,
            .ret => try self.lowerRet(v),
            .unreachable_ => try self.emitTrap(v.trap_code),
            .trap => try self.emitTrap(v.trap_code),
            .popcount,
            .byteswap,
            .safepoint_poll,
            .gc_load_ref,
            .gc_store_ref,
            .atomic_load,
            .atomic_store,
            .atomic_rmw,
            .atomic_cmpxchg,
            .fence,
            => return error.Unsupported,
            .check_null => try lower.lowerCheckNull(self, v),
            .check_bounds => try lower.lowerCheckBounds(self, v),
            .udiv_safe, .sdiv_safe, .urem_safe, .srem_safe => try lower.lowerScalar(self, v),
            .add_ovf_s,
            .add_ovf_u,
            .sub_ovf_s,
            .sub_ovf_u,
            .mul_ovf_s,
            .mul_ovf_u,
            .add_trap_s,
            .add_trap_u,
            .sub_trap_s,
            .sub_trap_u,
            .mul_trap_s,
            .mul_trap_u,
            .extract,
            .splat,
            .insert,
            .shuffle,
            => return error.Unsupported,
        }
    }

    fn lowerAlloca(self: *FnCompiler, v: *Value) Error!void {
        const offset = try self.allocaOffsetSp(v);
        if (offset <= 4095) {
            try encode.encode_ADD64ri(self.enc, R.x9, R.sp, @intCast(offset));
        } else {
            try encode.encode_ADD64ri(self.enc, R.x16, R.sp, 0);
            try move_imm.emit(self.enc, R.x17, offset);
            try encode.encode_ADD64rr(self.enc, R.x9, R.x16, R.x17);
        }
        try self.storeRegTo(v, R.x9);
        if (self.hardening.init_locals_zero) {
            const bytes = try hardening_mod.allocaBytes(v);
            try hardening_emit.emitZeroMemory(self, R.x9, bytes);
        }
    }

    fn lowerBr(self: *FnCompiler, v: *Value) Error!void {
        const edge = switch (v.extra) {
            .br => |e| e,
            else => return error.Unsupported,
        };
        try self.copyEdgeArgs(edge);
        try self.emitJmp(try self.blockLabel(edge.block));
    }

    fn lowerBrIf(self: *FnCompiler, v: *Value) Error!void {
        const info = switch (v.extra) {
            .brif => |b| b,
            else => return error.Unsupported,
        };
        const cond = v.operands[0];
        try self.loadValueToReg(cond, R.x9);
        const else_local = try self.newLabel();
        try self.emitCbz(R.x9, else_local);
        try self.copyEdgeArgs(info.then_edge);
        try self.emitJmp(try self.blockLabel(info.then_edge.block));
        try self.bindLabel(else_local);
        try self.copyEdgeArgs(info.else_edge);
        try self.emitJmp(try self.blockLabel(info.else_edge.block));
    }

    fn lowerRet(self: *FnCompiler, v: *Value) Error!void {
        if (v.prev) |prev| {
            if (prev.op == .call) {
                const info = switch (prev.extra) {
                    .call => |c| c,
                    else => return error.Unsupported,
                };
                if (info.tail) return;
            }
        }

        if (self.canary_slot != no_slot) {
            const guard = self.guard orelse return error.MissingSlot;
            if (self.canary_slot > self.frame_size) return error.MissingSlot;
            try hardening_emit.emitLegacyCanaryCheck(self, guard, self.frame_size - self.canary_slot);
        }
        const ret_ty = self.func.ret_type;
        var preserve_gpr: ?Reg = null;
        var preserve_fpr: ?encode.FReg = null;
        if (self.custom) |conv| {
            const loc = try conv.returnLocation(ret_ty);
            switch (loc) {
                .void => {
                    if (v.operands.len != 0) return error.Unsupported;
                },
                .gpr => |reg| {
                    preserve_gpr = reg;
                    if (ret_ty.isVoid()) return error.Unsupported;
                    if (v.operands.len != 1) return error.Unsupported;
                    const value = v.operands[0];
                    switch (ret_ty.kind) {
                        .int => {
                            if (!ct.intWidthValid(ret_ty.bits)) return error.Unsupported;
                            try self.loadValueToReg(value, reg);
                            try self.zeroExtendReg(reg, ret_ty.bits);
                        },
                        .ptr, .ref => try self.loadValueToReg(value, reg),
                        else => return error.Unsupported,
                    }
                },
                .fpr => |fpr| {
                    preserve_fpr = fpr;
                    if (ret_ty.isVoid()) return error.Unsupported;
                    if (v.operands.len != 1) return error.Unsupported;
                    try self.loadFloatToReg(v.operands[0], fpr);
                },
            }
        } else if (!ret_ty.isVoid()) {
            if (!ct.typeSupported(ret_ty)) return error.Unsupported;
            if (v.operands.len != 1) return error.Unsupported;
            const value = v.operands[0];
            switch (ret_ty.kind) {
                .float => {
                    try self.loadFloatToReg(value, 0);
                    preserve_fpr = 0;
                },
                .int => {
                    try self.loadValueToReg(value, R.x0);
                    preserve_gpr = R.x0;
                },
                .ptr, .ref => {
                    try self.loadValueToReg(value, R.x0);
                    preserve_gpr = R.x0;
                },
                else => return error.Unsupported,
            }
        }
        try self.restorePreserved();
        try self.emitEpilogue();
        try hardening_emit.emitClearCallClobbered(self, hardening_emit.registerBit(preserve_gpr), hardening_emit.registerBit(preserve_fpr), self.preserved);
        try encode.encode_RET(self.enc);
    }
};
