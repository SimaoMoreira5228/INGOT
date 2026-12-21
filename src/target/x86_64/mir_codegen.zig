const std = @import("std");
const ir = @import("../../ir/ir.zig");
const mir = @import("../../mir/mir.zig");
const ct = @import("codegen_types.zig");
const encode = @import("encode.zig");
const mir_lower = @import("mir_lower.zig");
const mir_ops = @import("mir_ops.zig");
const regalloc = @import("mir_regalloc.zig");

const Error = ct.Error;
const FunctionInfo = ct.FunctionInfo;
const no_disp: i32 = std.math.minInt(i32);
const int_arg_regs = [_]encode.Reg{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 };

const Fixup = struct {
    patch: usize,
    label: u32,
};

const FrameInfo = struct {
    value_disp: []i32,
    alloca_disp: []i32,
    temp_disp: []i32,
    callee_disp: [regalloc.callee_gprs.len]i32,
    frame_size: u32,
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
    labels: std.ArrayList(usize),
    fixups: std.ArrayList(Fixup),

    pub fn allocaDisp(self: *const Emitter, vreg: mir.VReg) Error!i32 {
        if (vreg >= self.frame.alloca_disp.len) return error.MissingSlot;
        const disp = self.frame.alloca_disp[vreg];
        if (disp == no_disp) return error.MissingSlot;
        return disp;
    }

    pub fn locationOf(self: *const Emitter, vreg: mir.VReg) Error!regalloc.Location {
        if (vreg >= self.alloc.locations.len) return error.MissingSlot;
        return self.alloc.locations[vreg];
    }

    pub fn gprLocation(self: *Emitter, vreg: mir.VReg) Error!?encode.Reg {
        const location = try self.locationOf(vreg);
        return switch (location) {
            .gpr => |reg| reg,
            else => null,
        };
    }

    pub fn xmmLocation(self: *Emitter, vreg: mir.VReg) Error!?u8 {
        const location = try self.locationOf(vreg);
        return switch (location) {
            .xmm => |xmm| xmm,
            else => null,
        };
    }

    fn valueDisp(self: *const Emitter, vreg: mir.VReg) Error!i32 {
        if (vreg >= self.frame.value_disp.len) return error.MissingSlot;
        return self.frame.value_disp[vreg];
    }

    pub fn loadRaw(self: *Emitter, vreg: mir.VReg, dst: encode.Reg) Error!void {
        const location = try self.locationOf(vreg);
        const ty = self.func.vregs[vreg].ty;
        switch (location) {
            .gpr => |reg| try self.enc.movRR64(dst, reg),
            .xmm => |xmm| {
                if (ty.bits == 32) {
                    try self.enc.movdXmmToGpr32(dst, xmm);
                } else {
                    try self.enc.movqXmmToGpr64(dst, xmm);
                }
            },
            .slot => {
                const disp = try self.valueDisp(vreg);
                if (ty.isFloat() and ty.bits == 32) {
                    try self.enc.movRM32(dst, .rbp, disp);
                } else {
                    try self.enc.movRM64(dst, .rbp, disp);
                }
            },
        }
    }

    pub fn storeRaw(self: *Emitter, vreg: mir.VReg, src: encode.Reg) Error!void {
        const location = try self.locationOf(vreg);
        const ty = self.func.vregs[vreg].ty;
        switch (location) {
            .gpr => |reg| try self.enc.movRR64(reg, src),
            .xmm => |xmm| {
                if (ty.bits == 32) {
                    try self.enc.movdGprToXmm32(xmm, src);
                } else {
                    try self.enc.movqGprToXmm64(xmm, src);
                }
            },
            .slot => {
                const disp = try self.valueDisp(vreg);
                try self.enc.movMR64(.rbp, disp, src);
            },
        }
    }

    pub fn loadFloat(self: *Emitter, vreg: mir.VReg, dst_xmm: u8) Error!void {
        const location = try self.locationOf(vreg);
        const ty = self.func.vregs[vreg].ty;
        const is_f32 = ty.bits == 32;
        switch (location) {
            .xmm => |xmm| try self.enc.sseMov(is_f32, dst_xmm, xmm),
            .slot => {
                const disp = try self.valueDisp(vreg);
                if (is_f32) {
                    try self.enc.movssLoad(dst_xmm, .rbp, disp);
                } else {
                    try self.enc.movsdLoad(dst_xmm, .rbp, disp);
                }
            },
            .gpr => return error.Unsupported,
        }
    }

    pub fn storeXmm(self: *Emitter, vreg: mir.VReg, src_xmm: u8) Error!void {
        const location = try self.locationOf(vreg);
        const ty = self.func.vregs[vreg].ty;
        const is_f32 = ty.bits == 32;
        switch (location) {
            .xmm => |xmm| try self.enc.sseMov(is_f32, xmm, src_xmm),
            .slot => {
                const disp = try self.valueDisp(vreg);
                if (is_f32) {
                    try self.enc.movssStore(src_xmm, .rbp, disp);
                } else {
                    try self.enc.movsdStore(src_xmm, .rbp, disp);
                }
            },
            .gpr => return error.Unsupported,
        }
    }

    pub fn canonicalizeReg(self: *Emitter, reg: encode.Reg, bits: u16) Error!void {
        switch (bits) {
            1 => try self.enc.andRegImm32(reg, 1),
            8 => try self.enc.movzxRR8(reg, reg),
            16 => try self.enc.movzxRR16(reg, reg),
            32 => try self.enc.movRR32(reg, reg),
            64 => {},
            else => return error.Unsupported,
        }
    }

    pub fn canonicalizeRax(self: *Emitter, bits: u16) Error!void {
        try self.canonicalizeReg(.rax, bits);
    }

    pub fn signExtend64(self: *Emitter, reg: encode.Reg, bits: u16) Error!void {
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

    fn emitTrap(self: *Emitter, code: u16) Error!void {
        const offset = self.enc.len();
        if (offset > std.math.maxInt(u32)) return error.OutputTooLarge;
        try self.traps.append(self.gpa, .{
            .offset = @intCast(offset),
            .code = code,
        });
        try self.enc.ud2();
    }

    fn bindBlock(self: *Emitter, block_index: u32) Error!void {
        if (block_index >= self.func.blocks.len) return error.InvalidBlock;
        if (block_index >= self.labels.items.len) return error.InvalidBlock;
        self.labels.items[block_index] = self.enc.len();
    }

    pub fn emitJmp(self: *Emitter, label: u32) Error!void {
        const patch = try self.enc.jmpRel32Placeholder();
        try self.fixups.append(self.arena, .{ .patch = patch, .label = label });
    }

    pub fn emitJcc(self: *Emitter, cond: encode.Condition, label: u32) Error!void {
        const patch = try self.enc.jccRel32Placeholder(cond);
        try self.fixups.append(self.arena, .{ .patch = patch, .label = label });
    }

    fn resolveFixups(self: *Emitter) Error!void {
        for (self.labels.items) |target| {
            if (target == ct.no_label) return error.UnboundLabel;
        }
        for (self.fixups.items) |fixup| {
            if (fixup.label >= self.labels.items.len) return error.UnboundLabel;
            const target = self.labels.items[fixup.label];
            const patch_i64: i64 = @intCast(fixup.patch);
            const target_i64: i64 = @intCast(target);
            const disp = target_i64 - (patch_i64 + 4);
            if (disp < std.math.minInt(i32) or disp > std.math.maxInt(i32)) {
                return error.OutputTooLarge;
            }
            self.enc.patchRel32(fixup.patch, @intCast(disp));
        }
    }

    fn storeParams(self: *Emitter) Error!void {
        var int_index: usize = 0;
        var float_index: usize = 0;
        for (self.func.params) |vreg| {
            if (vreg >= self.func.vregs.len) return error.MissingSlot;
            const ty = self.func.vregs[vreg].ty;
            const location = try self.locationOf(vreg);
            switch (ty.kind) {
                .float => {
                    if (ty.bits != 32 and ty.bits != 64) return error.Unsupported;
                    if (float_index >= 8) return error.Unsupported;
                    const xmm: u8 = @intCast(float_index);
                    float_index += 1;
                    const is_f32 = ty.bits == 32;
                    switch (location) {
                        .xmm => |dst| try self.enc.sseMov(is_f32, dst, xmm),
                        .slot => {
                            const disp = try self.valueDisp(vreg);
                            if (is_f32) {
                                try self.enc.movssStore(xmm, .rbp, disp);
                            } else {
                                try self.enc.movsdStore(xmm, .rbp, disp);
                            }
                        },
                        .gpr => return error.Unsupported,
                    }
                },
                .ptr, .ref => {
                    if (int_index >= int_arg_regs.len) return error.Unsupported;
                    const src = int_arg_regs[int_index];
                    int_index += 1;
                    switch (location) {
                        .gpr => |dst| try self.enc.movRR64(dst, src),
                        .slot => {
                            const disp = try self.valueDisp(vreg);
                            try self.enc.movMR64(.rbp, disp, src);
                        },
                        .xmm => return error.Unsupported,
                    }
                },
                .int => {
                    if (int_index >= int_arg_regs.len) return error.Unsupported;
                    const src = int_arg_regs[int_index];
                    int_index += 1;
                    switch (location) {
                        .gpr => |dst| {
                            try self.enc.movRR64(dst, src);
                            try self.canonicalizeReg(dst, ty.bits);
                        },
                        .slot => {
                            const disp = try self.valueDisp(vreg);
                            if (ty.bits == 64) {
                                try self.enc.movMR64(.rbp, disp, src);
                            } else {
                                try self.enc.movRR64(.rax, src);
                                try self.canonicalizeRax(ty.bits);
                                try self.enc.movMR64(.rbp, disp, .rax);
                            }
                        },
                        .xmm => return error.Unsupported,
                    }
                },
                else => return error.Unsupported,
            }
        }
    }

    fn saveCallee(self: *Emitter) Error!void {
        for (regalloc.callee_gprs, 0..) |reg, i| {
            const disp = self.frame.callee_disp[i];
            if (disp == no_disp) continue;
            try self.enc.movMR64(.rbp, disp, reg);
        }
    }

    fn restoreCallee(self: *Emitter) Error!void {
        for (regalloc.callee_gprs, 0..) |reg, i| {
            const disp = self.frame.callee_disp[i];
            if (disp == no_disp) continue;
            try self.enc.movRM64(reg, .rbp, disp);
        }
    }

    fn emitPrologue(self: *Emitter) Error!void {
        try self.enc.pushReg(.rbp);
        try self.enc.movRR64(.rbp, .rsp);
        if (self.frame.frame_size > 0) {
            try self.enc.subRspImm32(self.frame.frame_size);
        }
        try self.saveCallee();
        try self.storeParams();
    }

    const LocRef = union(enum) {
        gpr: encode.Reg,
        xmm: u8,
        disp: i32,
    };

    const EdgeMove = struct {
        src: LocRef,
        dst: LocRef,
        ty: mir.MirType,
    };

    fn refEql(a: LocRef, b: LocRef) bool {
        return switch (a) {
            .gpr => |ar| switch (b) {
                .gpr => |br| ar == br,
                else => false,
            },
            .xmm => |ax| switch (b) {
                .xmm => |bx| ax == bx,
                else => false,
            },
            .disp => |ad| switch (b) {
                .disp => |bd| ad == bd,
                else => false,
            },
        };
    }

    fn locRefOf(self: *const Emitter, vreg: mir.VReg) Error!LocRef {
        const location = try self.locationOf(vreg);
        return switch (location) {
            .gpr => |reg| .{ .gpr = reg },
            .xmm => |xmm| .{ .xmm = xmm },
            .slot => .{ .disp = try self.valueDisp(vreg) },
        };
    }

    fn emitLocMove(self: *Emitter, src: LocRef, dst: LocRef, ty: mir.MirType) Error!void {
        if (refEql(src, dst)) return;
        const is_f32 = ty.bits == 32;

        if (ty.isFloat()) {
            switch (src) {
                .xmm => |source| switch (dst) {
                    .xmm => |dest| try self.enc.sseMov(is_f32, dest, source),
                    .disp => |dest| {
                        if (is_f32) {
                            try self.enc.movssStore(source, .rbp, dest);
                        } else {
                            try self.enc.movsdStore(source, .rbp, dest);
                        }
                    },
                    .gpr => return error.Unsupported,
                },
                .disp => |source| switch (dst) {
                    .xmm => |dest| {
                        if (is_f32) {
                            try self.enc.movssLoad(dest, .rbp, source);
                        } else {
                            try self.enc.movsdLoad(dest, .rbp, source);
                        }
                    },
                    .disp => |dest| {
                        if (is_f32) {
                            try self.enc.movssLoad(0, .rbp, source);
                            try self.enc.movssStore(0, .rbp, dest);
                        } else {
                            try self.enc.movsdLoad(0, .rbp, source);
                            try self.enc.movsdStore(0, .rbp, dest);
                        }
                    },
                    .gpr => return error.Unsupported,
                },
                .gpr => return error.Unsupported,
            }
            return;
        }

        switch (src) {
            .gpr => |source| switch (dst) {
                .gpr => |dest| try self.enc.movRR64(dest, source),
                .disp => |dest| try self.enc.movMR64(.rbp, dest, source),
                .xmm => return error.Unsupported,
            },
            .disp => |source| switch (dst) {
                .gpr => |dest| try self.enc.movRM64(dest, .rbp, source),
                .disp => |dest| {
                    try self.enc.movRM64(.rax, .rbp, source);
                    try self.enc.movMR64(.rbp, dest, .rax);
                },
                .xmm => return error.Unsupported,
            },
            .xmm => return error.Unsupported,
        }
    }

    fn edgeTargetLabel(self: *Emitter, edge: mir.Edge) Error!u32 {
        if (edge.target >= self.func.blocks.len) return error.InvalidBlock;
        return edge.target;
    }

    fn emitEdgeCopies(self: *Emitter, edge: mir.Edge) Error!void {
        if (edge.target >= self.func.blocks.len) return error.InvalidBlock;
        const target = &self.func.blocks[edge.target];
        if (edge.args.len != target.params.len) return error.InvalidEdgeArg;
        if (edge.args.len > self.frame.temp_disp.len) return error.InvalidEdgeArg;

        var pending: std.ArrayList(EdgeMove) = .empty;
        for (edge.args, 0..) |arg, i| {
            const param = target.params[i];
            if (arg >= self.func.vregs.len or param >= self.func.vregs.len) {
                return error.InvalidEdgeArg;
            }
            const arg_ty = self.func.vregs[arg].ty;
            const param_ty = self.func.vregs[param].ty;
            if (arg_ty.isFloat() != param_ty.isFloat()) return error.InvalidEdgeArg;
            if (arg_ty.isFloat() and arg_ty.bits != param_ty.bits) return error.InvalidEdgeArg;

            const src = try self.locRefOf(arg);
            const dst = try self.locRefOf(param);
            if (refEql(src, dst)) continue;
            try pending.append(self.arena, .{
                .src = src,
                .dst = dst,
                .ty = param_ty,
            });
        }

        var temp_used: usize = 0;
        while (pending.items.len > 0) {
            var ready: ?usize = null;
            for (pending.items, 0..) |move, move_index| {
                var blocked = false;
                for (pending.items) |other| {
                    if (refEql(other.src, move.dst)) {
                        blocked = true;
                        break;
                    }
                }
                if (!blocked) {
                    ready = move_index;
                    break;
                }
            }

            if (ready) |move_index| {
                const move = pending.swapRemove(move_index);
                try self.emitLocMove(move.src, move.dst, move.ty);
                continue;
            }

            if (temp_used >= self.frame.temp_disp.len) return error.InvalidEdgeArg;
            const move = pending.items[0];
            const temp_disp = self.frame.temp_disp[temp_used];
            temp_used += 1;
            try self.emitLocMove(move.dst, .{ .disp = temp_disp }, move.ty);
            const temp_ref = LocRef{ .disp = temp_disp };
            for (pending.items) |*item| {
                if (refEql(item.src, move.dst)) {
                    item.src = temp_ref;
                }
            }
        }
    }

    fn emitRet(self: *Emitter, inst: mir.Inst) Error!void {
        if (self.func.ret_ty.kind != .void) {
            if (inst.operands.len != 1) return error.Unsupported;
            const value = inst.operands[0];
            switch (self.func.ret_ty.kind) {
                .float => try self.loadFloat(value, 0),
                .int, .ptr, .ref => try self.loadRaw(value, .rax),
                else => return error.Unsupported,
            }
        }
        try self.restoreCallee();
        try self.enc.movRR64(.rsp, .rbp);
        try self.enc.popReg(.rbp);
        try self.enc.ret();
    }

    fn emitTerminator(self: *Emitter, inst: mir.Inst) Error!void {
        switch (inst.op) {
            .br => {
                const edge = switch (inst.extra) {
                    .edge => |e| e,
                    else => return error.Unsupported,
                };
                const label = try self.edgeTargetLabel(edge);
                try self.emitEdgeCopies(edge);
                try self.emitJmp(label);
            },
            .brif => {
                const info = switch (inst.extra) {
                    .brif => |b| b,
                    else => return error.Unsupported,
                };
                const then_label = try self.edgeTargetLabel(info.then_edge);
                const else_target = try self.edgeTargetLabel(info.else_edge);
                const cond = inst.operands[0];
                try self.loadRaw(cond, .rax);
                try self.enc.testRR64(.rax, .rax);
                const else_label = try self.newLabel();
                try self.emitJcc(.e, else_label);
                try self.emitEdgeCopies(info.then_edge);
                try self.emitJmp(then_label);
                try self.bindLabel(else_label);
                try self.emitEdgeCopies(info.else_edge);
                try self.emitJmp(else_target);
            },
            .ret => try self.emitRet(inst),
            .unreachable_ => try self.emitTrap(0),
            else => return error.Unsupported,
        }
    }

    fn emitBlock(self: *Emitter, block_index: u32) Error!void {
        if (block_index >= self.func.blocks.len) return error.InvalidBlock;
        const block = &self.func.blocks[block_index];
        try self.bindBlock(block_index);

        var terminated = false;
        for (block.insts) |inst| {
            if (inst.op.isTerminator()) {
                try self.emitTerminator(inst);
                terminated = true;
                break;
            }
            try mir_ops.emitInst(self, inst);
        }
        if (!terminated) return error.MissingTerminator;
    }

    fn emitBlocks(self: *Emitter) Error!void {
        const entry = self.func.entry;
        if (entry >= self.func.blocks.len) return error.InvalidBlock;
        try self.emitBlock(entry);
        for (self.func.blocks, 0..) |_, block_index| {
            if (block_index == entry) continue;
            try self.emitBlock(@intCast(block_index));
        }
    }
};

pub fn supports(func: *const ir.Function) bool {
    return mir_lower.supports(func);
}

fn layoutFrame(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    max_params: usize,
) Error!FrameInfo {
    const vcount = func.vregs.len;
    const value_disp = try arena.alloc(i32, vcount);
    @memset(value_disp, no_disp);
    const alloca_disp = try arena.alloc(i32, vcount);
    @memset(alloca_disp, no_disp);

    var cursor: u64 = 0;
    for (func.vregs, 0..) |info, vreg| {
        if (info.ty.kind == .void) continue;
        cursor = ct.alignUpU64(cursor, 8);
        cursor += 8;
        if (cursor > ct.max_frame_size) return error.OutputTooLarge;
        value_disp[vreg] = -@as(i32, @intCast(cursor));
    }

    const temp_disp = try arena.alloc(i32, max_params);
    for (temp_disp) |*disp| {
        cursor = ct.alignUpU64(cursor, 8);
        cursor += 8;
        if (cursor > ct.max_frame_size) return error.OutputTooLarge;
        disp.* = -@as(i32, @intCast(cursor));
    }

    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .alloca) continue;
            const dst = inst.dst orelse return error.MissingSlot;
            if (dst >= alloca_disp.len) return error.MissingSlot;
            const info = switch (inst.extra) {
                .alloca => |a| a,
                else => return error.Unsupported,
            };
            cursor = std.math.add(u64, cursor, info.bytes) catch return error.OutputTooLarge;
            cursor = ct.alignUpU64(cursor, info.alignment);
            if (cursor > ct.max_frame_size) return error.OutputTooLarge;
            alloca_disp[dst] = -@as(i32, @intCast(cursor));
        }
    }

    var callee_disp: [regalloc.callee_gprs.len]i32 = @splat(no_disp);
    for (alloc.callee_used, 0..) |used, i| {
        if (!used) continue;
        cursor = ct.alignUpU64(cursor, 8);
        cursor += 8;
        if (cursor > ct.max_frame_size) return error.OutputTooLarge;
        callee_disp[i] = -@as(i32, @intCast(cursor));
    }

    const frame = ct.alignUpU64(cursor, 16);
    if (frame > ct.max_frame_size) return error.OutputTooLarge;

    return .{
        .value_disp = value_disp,
        .alloca_disp = alloca_disp,
        .temp_disp = temp_disp,
        .callee_disp = callee_disp,
        .frame_size = @intCast(frame),
    };
}

pub fn compileFunction(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    func: *const ir.Function,
    enc: *encode.Encoder,
    relocs: *std.ArrayList(ct.Reloc),
    traps: *std.ArrayList(ct.TrapInfo),
) Error!FunctionInfo {
    const mir_func = try mir_lower.lower(arena, func);
    const alloc = try regalloc.allocate(arena, mir_func);

    var max_params: usize = 0;
    for (mir_func.blocks) |block| {
        max_params = @max(max_params, block.params.len);
    }
    const frame = try layoutFrame(arena, mir_func, &alloc, max_params);

    try enc.padTo(16);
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
        .labels = .empty,
        .fixups = .empty,
    };
    for (mir_func.blocks) |_| {
        try self.labels.append(arena, ct.no_label);
    }

    try self.emitPrologue();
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
