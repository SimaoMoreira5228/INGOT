const std = @import("std");
const ir = @import("../../ir/ir.zig");
const types = @import("../../ir/types.zig");
const verifier = @import("../../ir/verifier.zig");
const opt = @import("../../opt/optimize.zig");
const encode = @import("encode.zig");
const lower = @import("lower.zig");

const Type = types.Type;
const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const Edge = ir.Edge;
const Reg = encode.Reg;
const Condition = encode.Condition;

pub const CompileOptions = struct {
    opt_level: u8 = 0,
    debug_info: bool = false,
};

pub const FunctionInfo = struct {
    name: []const u8,
    offset: u32,
    size: u32,
};

pub const RelocKind = enum {
    call32,
    pc32,
};

pub const Reloc = struct {
    offset: u32,
    symbol: []const u8,
    kind: RelocKind,
    addend: i64 = -4,
};

pub const GlobalInfo = struct {
    name: []const u8,
    offset: u32,
    size: u32,
    alignment: u32,
};

pub const CompiledModule = struct {
    text: []u8,
    functions: []FunctionInfo,
    relocs: []Reloc,
    data: []u8,
    globals: []GlobalInfo,
};

pub const Error = error{
    Unsupported,
    OutputTooLarge,
    MissingSlot,
    InvalidEdgeArg,
    InvalidBlock,
    UnboundLabel,
} || verifier.Error || std.mem.Allocator.Error;

const no_slot: u32 = std.math.maxInt(u32);
const no_label: usize = std.math.maxInt(usize);
const max_frame_size: u64 = @intCast(std.math.maxInt(i32) - 16);
const int_arg_regs = [_]Reg{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 };

const Fixup = struct {
    patch: usize,
    label: u32,
};

fn alignUpU64(value: u64, alignment: u64) u64 {
    return (value + alignment - 1) & ~(alignment - 1);
}

fn typeSupported(ty: *const Type) bool {
    return switch (ty.kind) {
        .void => true,
        .int => ty.bits == 1 or ty.bits == 8 or ty.bits == 16 or ty.bits == 32 or ty.bits == 64,
        .float => ty.bits == 32 or ty.bits == 64,
        .ptr, .ref => true,
        .vector, .bf16, .tuple => false,
    };
}

fn typeSize(ty: *const Type) u64 {
    return switch (ty.kind) {
        .int => (@as(u64, ty.bits) + 7) / 8,
        .float => ty.bits / 8,
        .ptr, .ref => 8,
        else => 0,
    };
}

pub fn compileModule(gpa: std.mem.Allocator, module: *ir.Module, options: CompileOptions) Error!CompiledModule {
    try verifier.verifyModule(gpa, module);
    if (options.opt_level > 0) {
        try opt.optimizeModule(gpa, module, options.opt_level);
        try verifier.verifyModule(gpa, module);
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var enc = encode.Encoder.init(gpa);
    errdefer enc.deinit();

    var functions: std.ArrayList(FunctionInfo) = .empty;
    errdefer functions.deinit(gpa);

    var relocs: std.ArrayList(Reloc) = .empty;
    errdefer relocs.deinit(gpa);

    for (module.functions.items) |func| {
        const info = try compileFunction(gpa, arena, func, &enc, &relocs);
        try functions.append(gpa, info);
    }

    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(gpa);
    var globals: std.ArrayList(GlobalInfo) = .empty;
    errdefer globals.deinit(gpa);
    try compileGlobals(gpa, module, &data, &globals);

    const text = try enc.code.toOwnedSlice(gpa);
    errdefer gpa.free(text);
    const func_slice = try functions.toOwnedSlice(gpa);
    errdefer gpa.free(func_slice);
    const reloc_slice = try relocs.toOwnedSlice(gpa);
    errdefer gpa.free(reloc_slice);
    const data_slice = try data.toOwnedSlice(gpa);
    errdefer gpa.free(data_slice);
    const global_slice = try globals.toOwnedSlice(gpa);

    return .{
        .text = text,
        .functions = func_slice,
        .relocs = reloc_slice,
        .data = data_slice,
        .globals = global_slice,
    };
}

fn compileGlobals(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    data: *std.ArrayList(u8),
    globals: *std.ArrayList(GlobalInfo),
) Error!void {
    for (module.globals.items) |global| {
        if (global.is_extern) continue;
        if (global.ty.isVoid()) return error.Unsupported;
        const is_vector = global.ty.isVector();
        if (is_vector) {
            if (global.ty.scalable) return error.Unsupported;
        } else if (!typeSupported(global.ty)) {
            return error.Unsupported;
        }
        const size: u64 = if (is_vector) global.ty.sizeBytes() else typeSize(global.ty);
        if (size == 0) return error.Unsupported;
        const alignment = global.alignment;
        if (alignment == 0 or !std.math.isPowerOfTwo(alignment) or alignment > 4096) return error.Unsupported;

        const offset = alignUpU64(data.items.len, alignment);
        if (offset > std.math.maxInt(u32) or size > std.math.maxInt(u32)) return error.OutputTooLarge;
        const new_len = std.math.add(usize, @intCast(offset), @intCast(size)) catch return error.OutputTooLarge;
        const old_len = data.items.len;
        try data.resize(gpa, new_len);
        @memset(data.items[old_len..new_len], 0);
        if (global.init) |init| {
            const count = @min(@as(usize, @intCast(size)), init.len);
            @memcpy(data.items[@intCast(offset)..][0..count], init[0..count]);
        }
        try globals.append(gpa, .{
            .name = global.name,
            .offset = @intCast(offset),
            .size = @intCast(size),
            .alignment = alignment,
        });
    }
}

fn compileFunction(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    func: *Function,
    enc: *encode.Encoder,
    relocs: *std.ArrayList(Reloc),
) Error!FunctionInfo {
    if (func.cc != .c) return error.Unsupported;
    if (!typeSupported(func.ret_type)) return error.Unsupported;

    var int_params: usize = 0;
    var float_params: usize = 0;
    for (func.params.items) |param| {
        if (!typeSupported(param.ty) or param.ty.isVoid()) return error.Unsupported;
        switch (param.ty.kind) {
            .float => {
                float_params += 1;
                if (float_params > 8) return error.Unsupported;
            },
            .int, .ptr, .ref => {
                int_params += 1;
                if (int_params > 6) return error.Unsupported;
            },
            else => return error.Unsupported,
        }
    }

    try enc.padTo(16);
    const start = enc.len();
    if (start > std.math.maxInt(u32)) return error.OutputTooLarge;

    const slots = try arena.alloc(u32, func.next_value_id);
    @memset(slots, no_slot);
    const alloca_offsets = try arena.alloc(u32, func.next_value_id);
    @memset(alloca_offsets, no_slot);
    const block_labels = try arena.alloc(u32, func.next_block_id);
    @memset(block_labels, no_slot);

    var max_params: usize = 0;
    for (func.blocks.items) |block| {
        max_params = @max(max_params, block.params.items.len);
    }
    const temp_slots = try arena.alloc(u32, max_params);

    var labels: std.ArrayList(usize) = .empty;
    for (func.blocks.items) |block| {
        if (block.id >= block_labels.len) return error.InvalidBlock;
        const label_id: u32 = @intCast(labels.items.len);
        block_labels[block.id] = label_id;
        try labels.append(arena, no_label);
    }

    var self = FnCompiler{
        .gpa = gpa,
        .arena = arena,
        .func = func,
        .enc = enc,
        .relocs = relocs,
        .slots = slots,
        .alloca_offsets = alloca_offsets,
        .temp_slots = temp_slots,
        .labels = labels,
        .fixups = .empty,
        .block_labels = block_labels,
        .frame_size = 0,
    };

    const frame = try self.layout();
    try self.emitPrologue(frame);
    try self.emitBlocks();
    try self.resolveFixups();

    const end = enc.len();
    const size = end - start;
    if (size > std.math.maxInt(u32)) return error.OutputTooLarge;

    return .{
        .name = func.name,
        .offset = @intCast(start),
        .size = @intCast(size),
    };
}

const FnCompiler = struct {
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

    fn layout(self: *FnCompiler) Error!u32 {
        for (self.func.values.items) |v| {
            if (!typeSupported(v.ty)) return error.Unsupported;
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

        const frame = alignUpU64(cursor, 16);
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
        try self.enc.movRM64(reg, .rbp, try self.dispOf(v));
    }

    pub fn storeRegTo(self: *FnCompiler, v: *const Value, reg: Reg) Error!void {
        try self.enc.movMR64(.rbp, try self.dispOf(v), reg);
    }

    pub fn storeRax(self: *FnCompiler, v: *const Value) Error!void {
        try self.storeRegTo(v, .rax);
    }

    pub fn loadFloatToXmm(self: *FnCompiler, v: *const Value, xmm: u8) Error!void {
        const disp = try self.dispOf(v);
        if (v.ty.bits == 32) {
            try self.enc.movssLoad(xmm, .rbp, disp);
        } else {
            try self.enc.movsdLoad(xmm, .rbp, disp);
        }
    }

    pub fn storeXmm0To(self: *FnCompiler, v: *const Value) Error!void {
        if (v.ty.bits == 32) {
            try self.enc.movdXmmToGpr32(.rax, 0);
        } else {
            try self.enc.movqXmmToGpr64(.rax, 0);
        }
        try self.storeRax(v);
    }

    pub fn canonicalizeRax(self: *FnCompiler, bits: u16) Error!void {
        switch (bits) {
            1 => try self.enc.andRegImm32(.rax, 1),
            8 => try self.enc.movzxRR8(.rax, .rax),
            16 => try self.enc.movzxRR16(.rax, .rax),
            32 => try self.enc.movRR32(.rax, .rax),
            64 => {},
            else => return error.Unsupported,
        }
    }

    pub fn signExtend64(self: *FnCompiler, reg: Reg, bits: u16) Error!void {
        switch (bits) {
            1 => {
                try self.enc.shlImm64(reg, 63);
                try self.enc.sarImm64(reg, 63);
            },
            8 => try self.enc.movsx64From8(reg, reg),
            16 => try self.enc.movsx64From16(reg, reg),
            32 => try self.enc.movsxd64(reg, reg),
            64 => {},
            else => return error.Unsupported,
        }
    }

    fn emitPrologue(self: *FnCompiler, frame: u32) Error!void {
        try self.enc.pushReg(.rbp);
        try self.enc.movRR64(.rbp, .rsp);
        if (frame > 0) try self.enc.subRspImm32(frame);
        try self.spillParams();
    }

    fn spillParams(self: *FnCompiler) Error!void {
        var int_i: usize = 0;
        var float_i: usize = 0;
        for (self.func.params.items) |param| {
            const disp = try self.dispOf(param);
            switch (param.ty.kind) {
                .float => {
                    const xmm: u8 = @intCast(float_i);
                    float_i += 1;
                    if (param.ty.bits == 32) {
                        try self.enc.movdXmmToGpr32(.rax, xmm);
                    } else {
                        try self.enc.movqXmmToGpr64(.rax, xmm);
                    }
                    try self.enc.movMR64(.rbp, disp, .rax);
                },
                .ptr, .ref => {
                    const reg = int_arg_regs[int_i];
                    int_i += 1;
                    try self.enc.movMR64(.rbp, disp, reg);
                },
                .int => {
                    const reg = int_arg_regs[int_i];
                    int_i += 1;
                    if (param.ty.bits == 64) {
                        try self.enc.movMR64(.rbp, disp, reg);
                    } else {
                        try self.enc.movRR64(.rax, reg);
                        try self.canonicalizeRax(param.ty.bits);
                        try self.enc.movMR64(.rbp, disp, .rax);
                    }
                },
                else => return error.Unsupported,
            }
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

    fn blockLabel(self: *const FnCompiler, block: *const Block) Error!u32 {
        if (block.id >= self.block_labels.len) return error.InvalidBlock;
        const label = self.block_labels[block.id];
        if (label == no_slot) return error.InvalidBlock;
        return label;
    }

    pub fn emitJmp(self: *FnCompiler, label: u32) Error!void {
        const patch = try self.enc.jmpRel32Placeholder();
        try self.fixups.append(self.arena, .{ .patch = patch, .label = label });
    }

    pub fn emitJcc(self: *FnCompiler, cond: Condition, label: u32) Error!void {
        const patch = try self.enc.jccRel32Placeholder(cond);
        try self.fixups.append(self.arena, .{ .patch = patch, .label = label });
    }

    fn resolveFixups(self: *FnCompiler) Error!void {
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
            self.enc.patchRel32(fixup.patch, @intCast(disp));
        }
    }

    fn emitBlocks(self: *FnCompiler) Error!void {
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
            try self.loadValueToReg(arg, .rax);
            try self.enc.movMR64(.rbp, -@as(i32, @intCast(self.temp_slots[i])), .rax);
        }
        for (target.params.items, 0..) |param, i| {
            try self.enc.movRM64(.rax, .rbp, -@as(i32, @intCast(self.temp_slots[i])));
            try self.storeRax(param);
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
            .call => try self.lowerCall(v),
            .global_addr => try self.lowerGlobalAddr(v),
            .br => try self.lowerBr(v),
            .brif => try self.lowerBrIf(v),
            .ret => try self.lowerRet(v),
            .unreachable_ => try self.enc.ud2(),
            .trap => try self.enc.ud2(),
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
        const disp = try self.allocaDisp(v);
        try self.enc.leaRM64(.rax, .rbp, disp);
        try self.storeRax(v);
    }

    fn lowerLoad(self: *FnCompiler, v: *Value) Error!void {
        if (v.ty.isVoid()) return error.Unsupported;
        const ptr = v.operands[0];
        try self.loadValueToReg(ptr, .rcx);
        switch (v.ty.kind) {
            .int => switch (v.ty.bits) {
                1 => {
                    try self.enc.movzxRM8(.rax, .rcx, 0);
                    try self.enc.andRegImm32(.rax, 1);
                },
                8 => try self.enc.movzxRM8(.rax, .rcx, 0),
                16 => try self.enc.movzxRM16(.rax, .rcx, 0),
                32 => try self.enc.movRM32(.rax, .rcx, 0),
                64 => try self.enc.movRM64(.rax, .rcx, 0),
                else => return error.Unsupported,
            },
            .ptr, .ref => try self.enc.movRM64(.rax, .rcx, 0),
            .float => switch (v.ty.bits) {
                32 => try self.enc.movRM32(.rax, .rcx, 0),
                64 => try self.enc.movRM64(.rax, .rcx, 0),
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
                1, 8 => try self.enc.movMR8(.rcx, 0, .rax),
                16 => try self.enc.movMR16(.rcx, 0, .rax),
                32 => try self.enc.movMR32(.rcx, 0, .rax),
                64 => try self.enc.movMR64(.rcx, 0, .rax),
                else => return error.Unsupported,
            },
            .ptr, .ref => try self.enc.movMR64(.rcx, 0, .rax),
            .float => switch (value.ty.bits) {
                32 => try self.enc.movMR32(.rcx, 0, .rax),
                64 => try self.enc.movMR64(.rcx, 0, .rax),
                else => return error.Unsupported,
            },
            else => return error.Unsupported,
        }
    }

    fn lowerCall(self: *FnCompiler, v: *Value) Error!void {
        const info = switch (v.extra) {
            .call => |c| c,
            else => return error.Unsupported,
        };
        if (info.cc != .c) return error.Unsupported;

        const arg_values: []*Value = if (info.callee == .indirect) v.operands[1..] else v.operands;
        var int_count: usize = 0;
        var float_count: usize = 0;
        for (arg_values) |arg| {
            switch (arg.ty.kind) {
                .float => {
                    float_count += 1;
                    if (float_count > 8) return error.Unsupported;
                },
                .int, .ptr, .ref => {
                    int_count += 1;
                    if (int_count > 6) return error.Unsupported;
                },
                else => return error.Unsupported,
            }
        }

        var int_i: usize = 0;
        var float_i: usize = 0;
        for (arg_values) |arg| {
            const disp = try self.dispOf(arg);
            switch (arg.ty.kind) {
                .float => {
                    const xmm: u8 = @intCast(float_i);
                    float_i += 1;
                    if (arg.ty.bits == 32) {
                        try self.enc.movssLoad(xmm, .rbp, disp);
                    } else {
                        try self.enc.movsdLoad(xmm, .rbp, disp);
                    }
                },
                .int, .ptr, .ref => {
                    const reg = int_arg_regs[int_i];
                    int_i += 1;
                    try self.enc.movRM64(reg, .rbp, disp);
                },
                else => return error.Unsupported,
            }
        }

        try self.enc.movRI32(.rax, @intCast(float_count));

        switch (info.callee) {
            .function => |callee| try self.emitCallSymbol(callee.name),
            .symbol => |name| {
                if (name.len == 0) return error.Unsupported;
                try self.emitCallSymbol(name);
            },
            .indirect => {
                const callee = v.operands[0];
                try self.loadValueToReg(callee, .r11);
                try self.enc.callReg(.r11);
            },
        }

        if (!v.ty.isVoid()) {
            switch (v.ty.kind) {
                .float => {
                    if (v.ty.bits == 32) {
                        try self.enc.movdXmmToGpr32(.rax, 0);
                    } else {
                        try self.enc.movqXmmToGpr64(.rax, 0);
                    }
                    try self.storeRax(v);
                },
                .int => {
                    try self.canonicalizeRax(v.ty.bits);
                    try self.storeRax(v);
                },
                .ptr, .ref => try self.storeRax(v),
                else => return error.Unsupported,
            }
        }
    }

    fn emitCallSymbol(self: *FnCompiler, symbol: []const u8) Error!void {
        const field = try self.enc.callRel32Placeholder();
        if (field > std.math.maxInt(u32)) return error.OutputTooLarge;
        try self.relocs.append(self.gpa, .{
            .offset = @intCast(field),
            .symbol = symbol,
            .kind = .call32,
            .addend = -4,
        });
    }

    fn lowerGlobalAddr(self: *FnCompiler, v: *Value) Error!void {
        const global = switch (v.extra) {
            .global => |g| g,
            else => return error.Unsupported,
        };
        if (global.name.len == 0) return error.Unsupported;
        const field = try self.enc.leaRipRel32Placeholder(.rax);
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
        try self.enc.testRR64(.rax, .rax);
        const else_local = try self.newLabel();
        try self.emitJcc(.e, else_local);
        try self.copyEdgeArgs(info.then_edge);
        try self.emitJmp(try self.blockLabel(info.then_edge.block));
        try self.bindLabel(else_local);
        try self.copyEdgeArgs(info.else_edge);
        try self.emitJmp(try self.blockLabel(info.else_edge.block));
    }

    fn lowerRet(self: *FnCompiler, v: *Value) Error!void {
        if (!self.func.ret_type.isVoid()) {
            const value = v.operands[0];
            if (self.func.ret_type.kind == .float) {
                try self.loadFloatToXmm(value, 0);
            } else {
                try self.loadValueToReg(value, .rax);
            }
        }
        try self.enc.movRR64(.rsp, .rbp);
        try self.enc.popReg(.rbp);
        try self.enc.ret();
    }
};
