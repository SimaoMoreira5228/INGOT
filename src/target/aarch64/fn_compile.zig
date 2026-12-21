const std = @import("std");
const ir = @import("../../ir/ir.zig");
const encode = @import("encode.zig");
const lower = @import("lower.zig");
const abi = @import("abi.zig");
const ct = @import("codegen_types.zig");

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
    slots: []u32,
    alloca_offsets: []u32,
    temp_slots: []u32,
    labels: std.ArrayList(usize),
    fixups: std.ArrayList(Fixup),
    block_labels: []u32,
    frame_size: u32,

    pub fn layout(self: *FnCompiler) Error!u32 {
        for (self.func.values.items) |v| {
            if (!ct.typeSupported(v.ty)) return error.Unsupported;
            if (v.op == .call) {
                const info = switch (v.extra) {
                    .call => |c| c,
                    else => return error.Unsupported,
                };
                const args: []*Value = if (info.callee == .indirect) blk: {
                    if (v.operands.len == 0) return error.Unsupported;
                    break :blk v.operands[1..];
                } else v.operands;
                try abi.validateCall(info, args);
            }
        }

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

        const frame = alignUpU64(cursor, 16);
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

    fn loadSlotAt(self: *FnCompiler, offset: u32, reg: Reg) Error!void {
        if (offset <= 32760) {
            try self.enc.ldr64(reg, R.sp, offset);
            return;
        }
        try self.enc.addImm64(R.x16, R.sp, 0);
        try self.enc.movImm64(R.x17, offset);
        try self.enc.addReg64(R.x16, R.x16, R.x17);
        try self.enc.ldr64(reg, R.x16, 0);
    }

    fn storeSlotAt(self: *FnCompiler, offset: u32, reg: Reg) Error!void {
        if (offset <= 32760) {
            try self.enc.str64(reg, R.sp, offset);
            return;
        }
        try self.enc.addImm64(R.x16, R.sp, 0);
        try self.enc.movImm64(R.x17, offset);
        try self.enc.addReg64(R.x16, R.x16, R.x17);
        try self.enc.str64(reg, R.x16, 0);
    }

    pub fn loadValueToReg(self: *FnCompiler, v: *const Value, reg: Reg) Error!void {
        const offset = try self.slotOffsetSp(v);
        try self.loadSlotAt(offset, reg);
    }

    pub fn storeRegTo(self: *FnCompiler, v: *const Value, reg: Reg) Error!void {
        const offset = try self.slotOffsetSp(v);
        try self.storeSlotAt(offset, reg);
    }

    pub fn loadFloatToReg(self: *FnCompiler, v: *const Value, fpr: encode.FReg) Error!void {
        if (!v.ty.isFloat()) return error.Unsupported;
        if (v.ty.bits != 32 and v.ty.bits != 64) return error.Unsupported;
        try self.loadValueToReg(v, R.x9);
        if (v.ty.bits == 32) {
            try self.enc.fmovToS(fpr, R.x9);
        } else {
            try self.enc.fmovToD(fpr, R.x9);
        }
    }

    pub fn storeFloatFromReg(self: *FnCompiler, v: *const Value, fpr: encode.FReg) Error!void {
        if (!v.ty.isFloat()) return error.Unsupported;
        if (v.ty.bits != 32 and v.ty.bits != 64) return error.Unsupported;
        if (v.ty.bits == 32) {
            try self.enc.fmovFromS(R.x9, fpr);
        } else {
            try self.enc.fmovFromD(R.x9, fpr);
        }
        try self.storeRegTo(v, R.x9);
    }

    pub fn zeroExtendReg(self: *FnCompiler, reg: Reg, bits: u16) Error!void {
        if (!ct.intWidthValid(bits)) return error.Unsupported;
        if (bits == 64) return;
        try self.enc.ubfm32(reg, reg, 0, @intCast(bits - 1));
    }

    pub fn signExtend64Reg(self: *FnCompiler, reg: Reg, bits: u16) Error!void {
        if (!ct.intWidthValid(bits)) return error.Unsupported;
        if (bits == 64) return;
        try self.enc.sbfm64(reg, reg, 0, @intCast(bits - 1));
    }

    fn spillParams(self: *FnCompiler) Error!void {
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
                        try self.enc.fmovFromS(R.x9, fpr);
                    } else {
                        try self.enc.fmovFromD(R.x9, fpr);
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
                        try self.enc.movReg64(R.x9, reg);
                        try self.zeroExtendReg(R.x9, param.ty.bits);
                        try self.storeRegTo(param, R.x9);
                    }
                },
                else => return error.Unsupported,
            }
        }
    }

    pub fn emitPrologue(self: *FnCompiler, frame: u32) Error!void {
        try self.enc.saveFrame();
        try self.enc.addImm64(R.x29, R.sp, 0);
        if (frame > 0 and frame <= 4095) {
            try self.enc.subImm64(R.sp, R.sp, @intCast(frame));
        } else if (frame > 4095) {
            try self.enc.addImm64(R.x16, R.sp, 0);
            try self.enc.movImm64(R.x17, frame);
            try self.enc.subReg64(R.x16, R.x16, R.x17);
            try self.enc.addImm64(R.sp, R.x16, 0);
        }
        try self.spillParams();
    }

    fn emitEpilogue(self: *FnCompiler) Error!void {
        try self.enc.addImm64(R.sp, R.x29, 0);
        try self.enc.restoreFrame();
        try self.enc.ret();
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
        const patch = try self.enc.bPlaceholder();
        try self.addFixup(patch, label, 0x14000000, 0, 0x03FFFFFF);
    }

    pub fn emitBcc(self: *FnCompiler, cond: Condition, label: u32) Error!void {
        const patch = try self.enc.bcondPlaceholder(cond);
        const base = 0x54000000 | @as(u32, @backingInt(cond));
        try self.addFixup(patch, label, base, 5, 0x7FFFF);
    }

    pub fn emitCbz(self: *FnCompiler, reg: Reg, label: u32) Error!void {
        const patch = try self.enc.cbzPlaceholder(reg);
        try self.addFixup(patch, label, 0xB4000000 | @as(u32, reg), 5, 0x7FFFF);
    }

    pub fn emitCbnz(self: *FnCompiler, reg: Reg, label: u32) Error!void {
        const patch = try self.enc.cbnzPlaceholder(reg);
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
            self.enc.patchWord(fixup.patch, word);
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
            .param => {},
            .const_int,
            .const_float,
            .const_null,
            .add,
            .sub,
            .mul,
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
            => try lower.lowerScalar(self, v),
            .alloca => try self.lowerAlloca(v),
            .load => try self.lowerLoad(v),
            .store => try self.lowerStore(v),
            .call => try lower.lowerCall(self, v),
            .global_addr => try self.lowerGlobalAddr(v),
            .br => try self.lowerBr(v),
            .brif => try self.lowerBrIf(v),
            .ret => try self.lowerRet(v),
            .unreachable_ => try self.enc.brk(0),
            .trap => try self.enc.brk(v.trap_code),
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
            => return error.Unsupported,
        }
    }

    fn lowerAlloca(self: *FnCompiler, v: *Value) Error!void {
        const offset = try self.allocaOffsetSp(v);
        if (offset <= 4095) {
            try self.enc.addImm64(R.x9, R.sp, @intCast(offset));
        } else {
            try self.enc.addImm64(R.x16, R.sp, 0);
            try self.enc.movImm64(R.x17, offset);
            try self.enc.addReg64(R.x9, R.x16, R.x17);
        }
        try self.storeRegTo(v, R.x9);
    }

    fn lowerLoad(self: *FnCompiler, v: *Value) Error!void {
        if (v.ty.isVoid()) return error.Unsupported;
        const ptr = v.operands[0];
        try self.loadValueToReg(ptr, R.x9);
        switch (v.ty.kind) {
            .int => switch (v.ty.bits) {
                1 => {
                    try self.enc.ldr8(R.x10, R.x9, 0);
                    try self.zeroExtendReg(R.x10, 1);
                },
                8 => try self.enc.ldr8(R.x10, R.x9, 0),
                16 => try self.enc.ldr16(R.x10, R.x9, 0),
                32 => try self.enc.ldr32(R.x10, R.x9, 0),
                64 => try self.enc.ldr64(R.x10, R.x9, 0),
                else => return error.Unsupported,
            },
            .ptr, .ref => try self.enc.ldr64(R.x10, R.x9, 0),
            .float => switch (v.ty.bits) {
                32 => try self.enc.ldr32(R.x10, R.x9, 0),
                64 => try self.enc.ldr64(R.x10, R.x9, 0),
                else => return error.Unsupported,
            },
            else => return error.Unsupported,
        }
        try self.storeRegTo(v, R.x10);
    }

    fn lowerStore(self: *FnCompiler, v: *Value) Error!void {
        const ptr = v.operands[0];
        const value = v.operands[1];
        if (value.ty.isVoid()) return error.Unsupported;
        try self.loadValueToReg(ptr, R.x9);
        try self.loadValueToReg(value, R.x10);
        switch (value.ty.kind) {
            .int => switch (value.ty.bits) {
                1, 8 => try self.enc.str8(R.x10, R.x9, 0),
                16 => try self.enc.str16(R.x10, R.x9, 0),
                32 => try self.enc.str32(R.x10, R.x9, 0),
                64 => try self.enc.str64(R.x10, R.x9, 0),
                else => return error.Unsupported,
            },
            .ptr, .ref => try self.enc.str64(R.x10, R.x9, 0),
            .float => switch (value.ty.bits) {
                32 => try self.enc.str32(R.x10, R.x9, 0),
                64 => try self.enc.str64(R.x10, R.x9, 0),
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
        const adrp_off = try self.enc.adrpPlaceholder(R.x9);
        if (adrp_off > std.math.maxInt(u32)) return error.OutputTooLarge;
        try self.relocs.append(self.gpa, .{
            .offset = @intCast(adrp_off),
            .symbol = global.name,
            .kind = .adr_prel_pg_hi21,
            .addend = 0,
        });
        const add_off = try self.enc.addLo12Placeholder(R.x9, R.x9);
        if (add_off > std.math.maxInt(u32)) return error.OutputTooLarge;
        try self.relocs.append(self.gpa, .{
            .offset = @intCast(add_off),
            .symbol = global.name,
            .kind = .add_abs_lo12_nc,
            .addend = 0,
        });
        try self.storeRegTo(v, R.x9);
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
        const ret_ty = self.func.ret_type;
        if (!ret_ty.isVoid()) {
            if (!ct.typeSupported(ret_ty)) return error.Unsupported;
            if (v.operands.len != 1) return error.Unsupported;
            const value = v.operands[0];
            switch (ret_ty.kind) {
                .float => try self.loadFloatToReg(value, 0),
                .int => try self.loadValueToReg(value, R.x0),
                .ptr, .ref => try self.loadValueToReg(value, R.x0),
                else => return error.Unsupported,
            }
        }
        try self.emitEpilogue();
    }
};
