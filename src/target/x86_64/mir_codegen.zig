const std = @import("std");
const ir = @import("../../ir/ir.zig");
const mir = @import("../../mir/mir.zig");
const ct = @import("codegen_types.zig");
const encode = @import("encode.zig");
const mir_lower = @import("mir_lower.zig");
const mir_ops = @import("mir_ops.zig");
const mir_opt = @import("mir_opt.zig");
const regalloc = @import("mir_regalloc.zig");
const mir_frame = @import("mir_frame.zig");
const mir_analysis = @import("mir_analysis.zig");
const mir_edges = @import("mir_edges.zig");
const mir_layout = @import("mir_layout.zig");

const Error = ct.Error;
const FunctionInfo = ct.FunctionInfo;
const no_disp = mir_frame.no_disp;
const FrameInfo = mir_frame.FrameInfo;
const int_arg_regs = [_]encode.Reg{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 };

const Fixup = struct {
    patch: usize,
    label: u32,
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
    use_counts: []const u32,
    fallthrough_block: ?u32 = null,
    override_vreg: ?mir.VReg = null,
    override_location: regalloc.Location = .unused,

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
            .gpr => |reg| if (reg != dst) try self.enc.movRR64(dst, reg),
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
                    try self.enc.movRM32(dst, .rsp, disp);
                } else {
                    try self.enc.movRM64(dst, .rsp, disp);
                }
            },
            .unused => return error.MissingSlot,
        }
    }

    pub fn storeRaw(self: *Emitter, vreg: mir.VReg, src: encode.Reg) Error!void {
        const location = try self.locationOf(vreg);
        const ty = self.func.vregs[vreg].ty;
        switch (location) {
            .gpr => |reg| if (reg != src) try self.enc.movRR64(reg, src),
            .xmm => |xmm| {
                if (ty.bits == 32) {
                    try self.enc.movdGprToXmm32(xmm, src);
                } else {
                    try self.enc.movqGprToXmm64(xmm, src);
                }
            },
            .slot => {
                const disp = try self.valueDisp(vreg);
                try self.enc.movMR64(.rsp, disp, src);
            },
            .unused => return error.MissingSlot,
        }
    }

    pub fn loadFloat(self: *Emitter, vreg: mir.VReg, dst_xmm: u8) Error!void {
        const location = try self.locationOf(vreg);
        const ty = self.func.vregs[vreg].ty;
        const is_f32 = ty.bits == 32;
        switch (location) {
            .xmm => |xmm| if (xmm != dst_xmm) try self.enc.sseMov(is_f32, dst_xmm, xmm),
            .slot => {
                const disp = try self.valueDisp(vreg);
                if (is_f32) {
                    try self.enc.movssLoad(dst_xmm, .rsp, disp);
                } else {
                    try self.enc.movsdLoad(dst_xmm, .rsp, disp);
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
            .xmm => |xmm| if (xmm != src_xmm) try self.enc.sseMov(is_f32, xmm, src_xmm),
            .slot => {
                const disp = try self.valueDisp(vreg);
                if (is_f32) {
                    try self.enc.movssStore(src_xmm, .rsp, disp);
                } else {
                    try self.enc.movsdStore(src_xmm, .rsp, disp);
                }
            },
            .gpr => return error.Unsupported,
            .unused => return error.MissingSlot,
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
                        .xmm => |dst| if (dst != xmm) try self.enc.sseMov(is_f32, dst, xmm),
                        .slot => {
                            const disp = try self.valueDisp(vreg);
                            if (is_f32) {
                                try self.enc.movssStore(xmm, .rsp, disp);
                            } else {
                                try self.enc.movsdStore(xmm, .rsp, disp);
                            }
                        },
                        .gpr => return error.Unsupported,
                        .unused => return error.MissingSlot,
                    }
                },
                .ptr, .ref => {
                    if (int_index >= int_arg_regs.len) return error.Unsupported;
                    const src = int_arg_regs[int_index];
                    int_index += 1;
                    switch (location) {
                        .gpr => |dst| if (dst != src) try self.enc.movRR64(dst, src),
                        .slot => {
                            const disp = try self.valueDisp(vreg);
                            try self.enc.movMR64(.rsp, disp, src);
                        },
                        .xmm => return error.Unsupported,
                        .unused => return error.MissingSlot,
                    }
                },
                .int => {
                    if (int_index >= int_arg_regs.len) return error.Unsupported;
                    const src = int_arg_regs[int_index];
                    int_index += 1;
                    switch (location) {
                        .gpr => |dst| {
                            if (dst != src) try self.enc.movRR64(dst, src);
                            try self.canonicalizeReg(dst, ty.bits);
                        },
                        .slot => {
                            const disp = try self.valueDisp(vreg);
                            if (ty.bits == 64) {
                                try self.enc.movMR64(.rsp, disp, src);
                            } else {
                                try self.enc.movRR64(.rax, src);
                                try self.canonicalizeRax(ty.bits);
                                try self.enc.movMR64(.rsp, disp, .rax);
                            }
                        },
                        .xmm => return error.Unsupported,
                        .unused => return error.MissingSlot,
                    }
                },
                else => return error.Unsupported,
            }
        }
    }

    fn emitPrologue(self: *Emitter) Error!void {
        for (regalloc.callee_gprs, 0..) |reg, i| {
            if (!self.alloc.callee_used[i]) continue;
            try self.enc.pushReg(reg);
        }
        if (self.frame.frame_size > 0) {
            try self.enc.subRspImm32(self.frame.frame_size);
        }
        try self.storeParams();
    }

    fn emitEpilogue(self: *Emitter) Error!void {
        if (self.frame.frame_size > 0) {
            try self.enc.addRspImm32(self.frame.frame_size);
        }
        var i = regalloc.callee_gprs.len;
        while (i > 0) {
            i -= 1;
            if (!self.alloc.callee_used[i]) continue;
            try self.enc.popReg(regalloc.callee_gprs[i]);
        }
    }

    fn edgeTargetLabel(self: *Emitter, edge: mir.Edge) Error!u32 {
        if (edge.target >= self.func.blocks.len) return error.InvalidBlock;
        return edge.target;
    }

    fn emitEdgeCopies(self: *Emitter, edge: mir.Edge) Error!void {
        return mir_edges.emitEdgeCopies(self, edge);
    }

    fn edgeHasCopies(self: *const Emitter, edge: mir.Edge) Error!bool {
        return mir_edges.edgeHasCopies(self, edge);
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
        try self.emitEpilogue();
        try self.enc.ret();
    }

    fn invertCondition(cond: encode.Condition) encode.Condition {
        return switch (cond) {
            .e => .ne,
            .ne => .e,
            .b => .ae,
            .ae => .b,
            .be => .a,
            .a => .be,
            .l => .ge,
            .ge => .l,
            .le => .g,
            .g => .le,
            .o => .no,
            .no => .o,
            .s => .ns,
            .ns => .s,
            .p => .np,
            .np => .p,
        };
    }

    fn emitFusedBranch(
        self: *Emitter,
        cond: encode.Condition,
        info: mir.BrIfInfo,
    ) Error!void {
        const then_label = try self.edgeTargetLabel(info.then_edge);
        const else_target = try self.edgeTargetLabel(info.else_edge);

        if (self.fallthrough_block != null and self.fallthrough_block.? == else_target) {
            if (!try self.edgeHasCopies(info.then_edge)) {
                try self.emitJcc(cond, then_label);
                try self.emitEdgeCopies(info.else_edge);
                return;
            }
            const else_label = try self.newLabel();
            try self.emitJcc(invertCondition(cond), else_label);
            try self.emitEdgeCopies(info.then_edge);
            try self.emitJmp(then_label);
            try self.bindLabel(else_label);
            try self.emitEdgeCopies(info.else_edge);
            return;
        }

        if (self.fallthrough_block != null and self.fallthrough_block.? == then_label) {
            if (!try self.edgeHasCopies(info.else_edge)) {
                try self.emitJcc(invertCondition(cond), else_target);
                try self.emitEdgeCopies(info.then_edge);
                return;
            }
            const then_local = try self.newLabel();
            try self.emitJcc(cond, then_local);
            try self.emitEdgeCopies(info.else_edge);
            try self.emitJmp(else_target);
            try self.bindLabel(then_local);
            try self.emitEdgeCopies(info.then_edge);
            return;
        }

        const else_label = try self.newLabel();
        try self.emitJcc(invertCondition(cond), else_label);
        try self.emitEdgeCopies(info.then_edge);
        try self.emitJmp(then_label);
        try self.bindLabel(else_label);
        try self.emitEdgeCopies(info.else_edge);
        try self.emitJmp(else_target);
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
                    try self.enc.testRR64(reg, reg);
                } else {
                    try self.loadRaw(cond, .rax);
                    try self.enc.testRR64(.rax, .rax);
                }
                try self.emitFusedBranch(.ne, info);
            },
            .ret => try self.emitRet(inst),
            .unreachable_ => try self.emitTrap(0),
            else => return error.Unsupported,
        }
    }

    fn callArgIntIndex(func: *const mir.Function, call: mir.Inst, vreg: mir.VReg) ?usize {
        var int_index: usize = 0;
        for (call.operands) |arg| {
            if (arg >= func.vregs.len) return null;
            const ty = func.vregs[arg].ty;
            switch (ty.kind) {
                .float => {},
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

    fn emitFusedCallArg(self: *Emitter, inst: mir.Inst, next: mir.Inst) Error!bool {
        if (next.op != .call) return false;
        if (!fusableCallArgOp(inst.op)) return false;
        const dst = inst.dst orelse return false;
        if (dst >= self.use_counts.len or self.use_counts[dst] != 1) return false;
        if (dst >= self.func.vregs.len) return false;
        if (self.func.vregs[dst].ty.isFloat()) return false;
        const int_index = callArgIntIndex(self.func, next, dst) orelse return false;
        if (int_index >= 2) return false;
        const arg_reg = int_arg_regs[int_index];

        self.override_vreg = dst;
        self.override_location = .{ .gpr = arg_reg };
        defer {
            self.override_vreg = null;
            self.override_location = .unused;
        }
        try mir_ops.emitInst(self, inst);
        try mir_ops.emitInst(self, next);
        return true;
    }

    fn emitBlock(self: *Emitter, block_index: u32) Error!void {
        if (block_index >= self.func.blocks.len) return error.InvalidBlock;
        const block = &self.func.blocks[block_index];
        try self.bindBlock(block_index);

        var terminated = false;
        var index: usize = 0;
        while (index < block.insts.len) {
            const inst = block.insts[index];
            if (inst.op.isTerminator()) {
                try self.emitTerminator(inst);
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
                            const cond = try mir_ops.emitIcmpFlags(self, inst);
                            try self.emitFusedBranch(cond, info);
                            terminated = true;
                            break;
                        }
                    }
                }
            }
            if (index + 1 < block.insts.len) {
                const next = block.insts[index + 1];
                if (try self.emitFusedCallArg(inst, next)) {
                    index += 2;
                    continue;
                }
            }
            try mir_ops.emitInst(self, inst);
            index += 1;
        }
        if (!terminated) return error.MissingTerminator;
    }

    fn emitBlocks(self: *Emitter) Error!void {
        const order = try mir_layout.blockOrder(self.arena, self.func);
        for (order, 0..) |block_index, order_index| {
            self.fallthrough_block = if (order_index + 1 < order.len) order[order_index + 1] else null;
            try self.emitBlock(block_index);
        }
    }
};

pub fn supports(func: *const ir.Function) bool {
    return mir_lower.supports(func);
}

fn computeUseCounts(arena: std.mem.Allocator, func: *const mir.Function) ![]u32 {
    const counts = try arena.alloc(u32, func.vregs.len);
    @memset(counts, 0);
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            mir_analysis.addInstUses(counts, inst);
        }
    }
    return counts;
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
    try mir_opt.optimize(arena, mir_func);
    const alloc = try regalloc.allocate(arena, mir_func);

    var max_params: usize = 0;
    for (mir_func.blocks) |block| {
        max_params = @max(max_params, block.params.len);
    }
    const frame = try mir_frame.layoutFrame(arena, mir_func, &alloc, max_params);
    const use_counts = try computeUseCounts(arena, mir_func);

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
        .use_counts = use_counts,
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
