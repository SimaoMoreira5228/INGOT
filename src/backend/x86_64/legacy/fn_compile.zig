const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const types = @import("../../../ir/types.zig");
const encode = @import("x86_64_gen");
const lower = @import("lower.zig");
const mir_isel = @import("../mir/isel.zig");
const abi = @import("../abi.zig");
const ct = @import("../types.zig");
const debug_info = @import("../../../emit/dwarf/debug_info.zig");
const hardening_mod = @import("../../../mir/frame/hardening.zig");
const hardening = @import("../hardening.zig");

const Type = types.Type;
const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const Edge = ir.Edge;
const Reg = encode.Reg;
const Condition = encode.Condition;
const Error = ct.Error;
const Reloc = ct.Reloc;
const no_slot = ct.no_slot;
const no_label = ct.no_label;
const max_frame_size = ct.max_frame_size;
const alignUpU64 = ct.alignUpU64;
const typeSupported = ct.typeSupported;
const typeSize = ct.typeSize;
const int_arg_regs = lower.int_arg_regs;

const Fixup = struct {
    patch: usize,
    label: u32,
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
    hardening: ct.HardeningOptions,
    guard: ?hardening_mod.Guard = null,
    canary_slot: u32 = no_slot,

    pub fn layout(self: *FnCompiler) Error!u32 {
        for (self.func.values.items) |v| {
            if (!typeSupported(v.ty)) return error.Unsupported;
        }

        var has_alloca = false;
        var has_tail_call = false;
        for (self.func.values.items) |v| {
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
            if (info.elem_ty.isVoid() or !typeSupported(info.elem_ty)) return error.Unsupported;
            if (info.alignment == 0 or !std.math.isPowerOfTwo(info.alignment)) return error.Unsupported;
            if (info.alignment > 16) return error.Unsupported;

            const elem_size = typeSize(info.elem_ty);
            var count: u64 = 1;
            if (v.operands.len == 1) {
                const count_value = v.operands[0];
                if (count_value.op != .const_int) return error.Unsupported;
                if (!typeSupported(count_value.ty) or count_value.ty.bits > 64) return error.Unsupported;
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
            self.alloca_offsets[v.id] = @intCast(cursor);
        }

        if (self.preserved.len > 0) {
            self.preserve_slots = try self.arena.alloc(u32, self.preserved.len);
            for (self.preserved, 0..) |item, i| {
                const slot_size: u64 = switch (item) {
                    .gpr => 8,
                    .xmm => 16,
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
            self.guard = hardening_mod.platformGuard(.x86_64, self.hardening.runtime);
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

    pub fn dispOf(self: *const FnCompiler, v: *const Value) Error!i32 {
        if (v.id >= self.slots.len) return error.MissingSlot;
        const offset = self.slots[v.id];
        if (offset == no_slot) return error.MissingSlot;
        return -@as(i32, @intCast(offset));
    }

    pub fn allocaDisp(self: *const FnCompiler, v: *const Value) Error!i32 {
        if (v.id >= self.alloca_offsets.len) return error.MissingSlot;
        const offset = self.alloca_offsets[v.id];
        if (offset == no_slot) return error.MissingSlot;
        return -@as(i32, @intCast(offset));
    }

    pub fn loadValueToReg(self: *FnCompiler, v: *const Value, reg: Reg) Error!void {
        try encode.encode_MOV64rm(self.enc, reg, .{ .base = .rbp, .disp = try self.dispOf(v) });
    }

    pub fn storeRegTo(self: *FnCompiler, v: *const Value, reg: Reg) Error!void {
        try encode.encode_MOV64mr(self.enc, reg, .{ .base = .rbp, .disp = try self.dispOf(v) });
    }

    pub fn storeRax(self: *FnCompiler, v: *const Value) Error!void {
        try self.storeRegTo(v, .rax);
    }

    pub fn loadFloatToXmm(self: *FnCompiler, v: *const Value, xmm: u8) Error!void {
        const disp = try self.dispOf(v);
        if (v.ty.bits == 32) {
            try encode.encode_MOVSSrm(self.enc, xmm, .{ .base = .rbp, .disp = disp });
        } else {
            try encode.encode_MOVSDrm(self.enc, xmm, .{ .base = .rbp, .disp = disp });
        }
    }

    pub fn storeXmmTo(self: *FnCompiler, v: *const Value, xmm: u8) Error!void {
        if (v.ty.bits == 32) {
            try encode.encode_MOVDXmmGpr32(self.enc, .rax, xmm);
        } else {
            try encode.encode_MOVQXmmGpr64(self.enc, .rax, xmm);
        }
        try self.storeRax(v);
    }

    pub fn storeXmm0To(self: *FnCompiler, v: *const Value) Error!void {
        try self.storeXmmTo(v, 0);
    }

    pub fn canonicalizeReg(self: *FnCompiler, reg: Reg, bits: u16) Error!void {
        switch (bits) {
            1 => {
                _ = try mir_isel.requirePattern(.and_, 32, null, &.{.AND32ri8});
                try encode.encode_AND32ri8(self.enc, reg, 1);
            },
            8 => {
                _ = try mir_isel.requireCast(.zext, 8, 32, &.{.MOVZX32r8});
                try encode.encode_MOVZX32r8(self.enc, reg, reg);
            },
            16 => {
                _ = try mir_isel.requireCast(.zext, 16, 32, &.{.MOVZX32r16});
                try encode.encode_MOVZX32r16(self.enc, reg, reg);
            },
            32 => {
                _ = try mir_isel.requireInst(.MOV32rr);
                try encode.encode_MOV32rr(self.enc, reg, reg);
            },
            64 => {},
            else => return error.Unsupported,
        }
    }

    pub fn canonicalizeRax(self: *FnCompiler, bits: u16) Error!void {
        try self.canonicalizeReg(.rax, bits);
    }

    pub fn signExtend64(self: *FnCompiler, reg: Reg, bits: u16) Error!void {
        switch (bits) {
            1 => {
                _ = try mir_isel.requirePattern(.shl, 64, null, &.{.SHL64ri8});
                try encode.encode_SHL64ri8(self.enc, reg, 63);
                _ = try mir_isel.requirePattern(.ashr, 64, null, &.{.SAR64ri8});
                try encode.encode_SAR64ri8(self.enc, reg, 63);
            },
            8 => {
                _ = try mir_isel.requireCast(.sext, 8, 64, &.{.MOVSX64r8});
                try encode.encode_MOVSX64r8(self.enc, reg, reg);
            },
            16 => {
                _ = try mir_isel.requireCast(.sext, 16, 64, &.{.MOVSX64r16});
                try encode.encode_MOVSX64r16(self.enc, reg, reg);
            },
            32 => {
                _ = try mir_isel.requireCast(.sext, 32, 64, &.{.MOVSXD64});
                try encode.encode_MOVSXD64(self.enc, reg, reg);
            },
            64 => {},
            else => return error.Unsupported,
        }
    }

    fn isArgReg(self: *const FnCompiler, reg: Reg) bool {
        if (self.custom) |conv| {
            for (conv.args) |arg| {
                if (arg == reg) return true;
            }
            return false;
        }
        for (int_arg_regs) |arg| {
            if (arg == reg) return true;
        }
        return false;
    }

    fn isPreservedReg(self: *const FnCompiler, reg: Reg) bool {
        for (self.preserved) |item| {
            switch (item) {
                .gpr => |preserved| if (preserved == reg) return true,
                .xmm => {},
            }
        }
        return false;
    }

    fn stackProbeScratch(self: *const FnCompiler, slot: usize) Error!Reg {
        const candidates = [_]Reg{ .r11, .r10, .rax, .rcx, .rdx, .rsi, .rdi, .r8, .r9 };
        var found: usize = 0;
        for (candidates) |reg| {
            if (self.isArgReg(reg) or self.isPreservedReg(reg)) continue;
            if (found == slot) return reg;
            found += 1;
        }
        return error.Unsupported;
    }

    fn emitCanaryInit(self: *FnCompiler) Error!void {
        if (self.canary_slot == no_slot) return;
        const guard = self.guard orelse return error.MissingSlot;
        const disp: i32 = -@as(i32, @intCast(self.canary_slot));
        try hardening.emitCanaryInit(self, guard, .rbp, disp);
    }

    fn emitCanaryCheck(self: *FnCompiler) Error!void {
        if (self.canary_slot == no_slot) return;
        const guard = self.guard orelse return error.MissingSlot;
        const disp: i32 = -@as(i32, @intCast(self.canary_slot));
        try hardening.emitCanaryCheck(self, guard, .rbp, disp);
    }

    pub fn emitPrologue(self: *FnCompiler, frame: u32) Error!void {
        if (self.hardening.cet) {
            _ = try mir_isel.requireInst(.ENDBR64);
            try encode.encode_ENDBR64(self.enc);
        }
        try encode.encode_PUSH64r(self.enc, .rbp);
        try encode.encode_MOV64rr(self.enc, .rbp, .rsp);
        if (frame > 0) {
            if (self.hardening.stack_clash and frame > 4096) {
                const counter = try self.stackProbeScratch(0);
                const zero = try self.stackProbeScratch(1);
                try hardening.emitStackProbe(self, frame, counter, zero);
            } else if (frame <= 127) {
                try encode.encode_SUB64ri8(self.enc, .rsp, @intCast(frame));
            } else {
                try encode.encode_SUB64ri32(self.enc, .rsp, @bitCast(frame));
            }
        }
        if (self.custom) |conv| {
            if (conv.stack_align > 16) {
                const align_value: i32 = @intCast(conv.stack_align);
                try encode.encode_AND64ri32(self.enc, .rsp, -align_value);
            }
        }
        try self.spillParams();
        try self.emitCanaryInit();
    }

    fn savePreserved(self: *FnCompiler) Error!void {
        for (self.preserved, 0..) |item, i| {
            const disp: i32 = -@as(i32, @intCast(self.preserve_slots[i]));
            switch (item) {
                .gpr => |reg| try encode.encode_MOV64mr(self.enc, reg, .{ .base = .rbp, .disp = disp }),
                .xmm => |xmm| try encode.encode_MOVDQUmr(self.enc, xmm, .{ .base = .rbp, .disp = disp }),
            }
        }
    }

    pub fn restorePreserved(self: *FnCompiler) Error!void {
        for (self.preserved, 0..) |item, i| {
            const disp: i32 = -@as(i32, @intCast(self.preserve_slots[i]));
            switch (item) {
                .gpr => |reg| try encode.encode_MOV64rm(self.enc, reg, .{ .base = .rbp, .disp = disp }),
                .xmm => |xmm| try encode.encode_MOVDQUrm(self.enc, xmm, .{ .base = .rbp, .disp = disp }),
            }
        }
    }

    fn spillParams(self: *FnCompiler) Error!void {
        if (self.custom != null) return self.spillCustomParams();

        var int_i: usize = 0;
        var float_i: usize = 0;
        for (self.func.params.items) |param| {
            const disp = try self.dispOf(param);
            switch (param.ty.kind) {
                .float => {
                    const xmm: u8 = @intCast(float_i);
                    float_i += 1;
                    if (param.ty.bits == 32) {
                        try encode.encode_MOVDXmmGpr32(self.enc, .rax, xmm);
                    } else {
                        try encode.encode_MOVQXmmGpr64(self.enc, .rax, xmm);
                    }
                    try encode.encode_MOV64mr(self.enc, .rax, .{ .base = .rbp, .disp = disp });
                },
                .ptr, .ref => {
                    const reg = int_arg_regs[int_i];
                    int_i += 1;
                    try encode.encode_MOV64mr(self.enc, reg, .{ .base = .rbp, .disp = disp });
                },
                .int => {
                    const reg = int_arg_regs[int_i];
                    int_i += 1;
                    if (param.ty.bits == 64) {
                        try encode.encode_MOV64mr(self.enc, reg, .{ .base = .rbp, .disp = disp });
                    } else {
                        try encode.encode_MOV64rr(self.enc, .rax, reg);
                        try self.canonicalizeRax(param.ty.bits);
                        try encode.encode_MOV64mr(self.enc, .rax, .{ .base = .rbp, .disp = disp });
                    }
                },
                else => return error.Unsupported,
            }
        }
        try self.savePreserved();
    }

    fn spillCustomParams(self: *FnCompiler) Error!void {
        const conv = self.custom.?;
        var int_i: usize = 0;
        var float_i: usize = 0;
        for (self.func.params.items) |param| {
            const disp = try self.dispOf(param);
            switch (param.ty.kind) {
                .float => {
                    const xmm = conv.fp_args[float_i];
                    float_i += 1;
                    if (param.ty.bits == 32) {
                        try encode.encode_MOVSSmr(self.enc, xmm, .{ .base = .rbp, .disp = disp });
                    } else {
                        try encode.encode_MOVSDmr(self.enc, xmm, .{ .base = .rbp, .disp = disp });
                    }
                },
                .ptr, .ref => {
                    const reg = conv.args[int_i];
                    int_i += 1;
                    try encode.encode_MOV64mr(self.enc, reg, .{ .base = .rbp, .disp = disp });
                },
                .int => {
                    const reg = conv.args[int_i];
                    int_i += 1;
                    try encode.encode_MOV64mr(self.enc, reg, .{ .base = .rbp, .disp = disp });
                },
                else => return error.Unsupported,
            }
        }
        try self.savePreserved();

        for (self.func.params.items) |param| {
            if (param.ty.kind != .int or param.ty.bits == 64) continue;
            const disp = try self.dispOf(param);
            try encode.encode_MOV64rm(self.enc, .rax, .{ .base = .rbp, .disp = disp });
            try self.canonicalizeReg(.rax, param.ty.bits);
            try encode.encode_MOV64mr(self.enc, .rax, .{ .base = .rbp, .disp = disp });
        }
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
        try encode.encode_UD2(self.enc);
    }

    fn blockLabel(self: *const FnCompiler, block: *const Block) Error!u32 {
        if (block.id >= self.block_labels.len) return error.InvalidBlock;
        const label = self.block_labels[block.id];
        if (label == no_slot) return error.InvalidBlock;
        return label;
    }

    pub fn emitJmp(self: *FnCompiler, label: u32) Error!void {
        try encode.encode_JMPrel32(self.enc, 0);
        const patch = self.enc.len() - 4;
        try self.fixups.append(self.arena, .{ .patch = patch, .label = label });
    }

    pub fn emitJcc(self: *FnCompiler, cond: Condition, label: u32) Error!void {
        try encode.encode_JCCrel32(self.enc, cond, 0);
        const patch = self.enc.len() - 4;
        try self.fixups.append(self.arena, .{ .patch = patch, .label = label });
    }

    pub fn resolveFixups(self: *FnCompiler) Error!void {
        for (self.labels.items) |target| {
            if (target == no_label) return error.UnboundLabel;
        }
        for (self.fixups.items) |fixup| {
            if (fixup.label >= self.labels.items.len) return error.UnboundLabel;
            const target = self.labels.items[fixup.label];
            const patch_i64: i64 = @intCast(fixup.patch);
            const target_i64: i64 = @intCast(target);
            const disp = target_i64 - (patch_i64 + 4);
            if (disp < std.math.minInt(i32) or disp > std.math.maxInt(i32)) return error.OutputTooLarge;
            encode.patchRel32(self.enc, fixup.patch, @intCast(disp));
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
            try self.loadValueToReg(arg, .rax);
            try encode.encode_MOV64mr(self.enc, .rax, .{ .base = .rbp, .disp = -@as(i32, @intCast(self.temp_slots[i])) });
        }
        for (target.params.items, 0..) |param, i| {
            try encode.encode_MOV64rm(self.enc, .rax, .{ .base = .rbp, .disp = -@as(i32, @intCast(self.temp_slots[i])) });
            try self.storeRax(param);
        }
    }

    fn lowerInstruction(self: *FnCompiler, v: *Value) Error!void {
        try mir_isel.validateFallbackValue(v);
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
            .load => try self.lowerLoad(v),
            .store => try self.lowerStore(v),
            .call => try lower.lowerCall(self, v),
            .global_addr => try self.lowerGlobalAddr(v),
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
        const disp = try self.allocaDisp(v);
        try encode.encode_LEA64rm(self.enc, .rax, .{ .base = .rbp, .disp = disp });
        try self.storeRax(v);
        if (self.hardening.init_locals_zero) {
            const bytes = try hardening_mod.allocaBytes(v);
            try hardening.emitZeroMemoryFromRax(self, bytes);
        }
    }

    fn lowerLoad(self: *FnCompiler, v: *Value) Error!void {
        if (v.ty.isVoid()) return error.Unsupported;
        const ptr = v.operands[0];
        try self.loadValueToReg(ptr, .rcx);
        switch (v.ty.kind) {
            .int => switch (v.ty.bits) {
                1 => {
                    try encode.encode_MOVZX32m8(self.enc, .rax, .{ .base = .rcx, .disp = 0 });
                    try encode.encode_AND32ri8(self.enc, .rax, 1);
                },
                8 => try encode.encode_MOVZX32m8(self.enc, .rax, .{ .base = .rcx, .disp = 0 }),
                16 => try encode.encode_MOVZX32m16(self.enc, .rax, .{ .base = .rcx, .disp = 0 }),
                32 => try encode.encode_MOV32rm(self.enc, .rax, .{ .base = .rcx, .disp = 0 }),
                64 => try encode.encode_MOV64rm(self.enc, .rax, .{ .base = .rcx, .disp = 0 }),
                else => return error.Unsupported,
            },
            .ptr, .ref => try encode.encode_MOV64rm(self.enc, .rax, .{ .base = .rcx, .disp = 0 }),
            .float => switch (v.ty.bits) {
                32 => try encode.encode_MOV32rm(self.enc, .rax, .{ .base = .rcx, .disp = 0 }),
                64 => try encode.encode_MOV64rm(self.enc, .rax, .{ .base = .rcx, .disp = 0 }),
                else => return error.Unsupported,
            },
            else => return error.Unsupported,
        }
        try self.storeRax(v);
    }

    fn lowerStore(self: *FnCompiler, v: *Value) Error!void {
        const ptr = v.operands[0];
        const value = v.operands[1];
        if (value.ty.isVoid()) return error.Unsupported;
        try self.loadValueToReg(ptr, .rcx);
        try self.loadValueToReg(value, .rax);
        switch (value.ty.kind) {
            .int => switch (value.ty.bits) {
                1, 8 => try encode.encode_MOV8mr(self.enc, .rax, .{ .base = .rcx, .disp = 0 }),
                16 => try encode.encode_MOV16mr(self.enc, .rax, .{ .base = .rcx, .disp = 0 }),
                32 => try encode.encode_MOV32mr(self.enc, .rax, .{ .base = .rcx, .disp = 0 }),
                64 => try encode.encode_MOV64mr(self.enc, .rax, .{ .base = .rcx, .disp = 0 }),
                else => return error.Unsupported,
            },
            .ptr, .ref => try encode.encode_MOV64mr(self.enc, .rax, .{ .base = .rcx, .disp = 0 }),
            .float => switch (value.ty.bits) {
                32 => try encode.encode_MOV32mr(self.enc, .rax, .{ .base = .rcx, .disp = 0 }),
                64 => try encode.encode_MOV64mr(self.enc, .rax, .{ .base = .rcx, .disp = 0 }),
                else => return error.Unsupported,
            },
            else => return error.Unsupported,
        }
    }

    fn lowerGlobalAddr(self: *FnCompiler, v: *Value) Error!void {
        const global = switch (v.extra) {
            .global => |g| g,
            else => return error.Unsupported,
        };
        if (global.name.len == 0) return error.Unsupported;
        try encode.encode_LEA64rip(self.enc, .rax, 0);
        const field = self.enc.len() - 4;
        if (field > std.math.maxInt(u32)) return error.OutputTooLarge;
        try self.relocs.append(self.gpa, .{
            .offset = @intCast(field),
            .symbol = global.name,
            .kind = .pc32,
            .addend = -4,
        });
        try self.storeRax(v);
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
        try self.loadValueToReg(cond, .rax);
        try encode.encode_TEST64rr(self.enc, .rax, .rax);
        const else_local = try self.newLabel();
        try self.emitJcc(.e, else_local);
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

        try self.emitCanaryCheck();
        var preserve_gpr: ?Reg = null;
        var preserve_xmm: ?u8 = null;
        if (self.custom) |conv| {
            const loc = try conv.returnLocation(self.func.ret_type);
            switch (loc) {
                .void => {},
                .gpr => |reg| {
                    preserve_gpr = reg;
                    const value = v.operands[0];
                    switch (self.func.ret_type.kind) {
                        .int => {
                            try self.loadValueToReg(value, reg);
                            try self.canonicalizeReg(reg, self.func.ret_type.bits);
                        },
                        .ptr, .ref => try self.loadValueToReg(value, reg),
                        else => return error.Unsupported,
                    }
                },
                .xmm => |xmm| {
                    preserve_xmm = xmm;
                    try self.loadFloatToXmm(v.operands[0], xmm);
                },
            }
        } else if (!self.func.ret_type.isVoid()) {
            const value = v.operands[0];
            if (self.func.ret_type.kind == .float) {
                try self.loadFloatToXmm(value, 0);
                preserve_xmm = 0;
            } else {
                try self.loadValueToReg(value, .rax);
                preserve_gpr = .rax;
            }
        }
        try self.restorePreserved();
        try encode.encode_MOV64rr(self.enc, .rsp, .rbp);
        try encode.encode_POP64r(self.enc, .rbp);
        try hardening.emitClearCallClobbered(self, hardening.registerBit(preserve_gpr), hardening.registerBit(preserve_xmm), self.preserved);
        try encode.encode_RET64(self.enc);
    }
};
