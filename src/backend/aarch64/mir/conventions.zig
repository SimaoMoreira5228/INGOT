const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const mir = @import("../../../mir/mod.zig");
const encode = @import("aarch64_gen");
const abi = @import("../abi.zig");
const custom_calls = @import("../custom_calls.zig");
const mir_isel = @import("isel.zig");
const mir_emit = @import("emit.zig");
const codegen = @import("codegen.zig");
const hardening_emit = @import("../hardening.zig");

const Emitter = mir_emit.Emitter;
const Error = @import("../types.zig").Error;
const R = encode.Regs;
const no_disp = @import("../../../mir/frame/layout.zig").no_disp;

pub const save_slot_size = 16;

pub const Conventions = struct {
    module: *const ir.Module,
    own: ?abi.Convention = null,
    saved: []const abi.Preserved = &.{},

    pub fn needsFullFrame(self: Conventions) bool {
        return self.own != null or self.saved.len > 0;
    }
};

fn resolve(arena: std.mem.Allocator, module: *const ir.Module, cc: ir.CallingConvention) !abi.Convention {
    return abi.resolve(arena, module, cc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unsupported,
    };
}

pub fn supportsSignature(func: *const ir.Function) bool {
    const name = switch (func.cc) {
        .custom => |name| name,
        else => return true,
    };
    if (func.ret_type.isTuple()) return false;
    const desc = func.module.findCallConv(name, .aarch64) orelse return true;
    return desc.stack_align <= 16;
}

pub fn analyze(arena: std.mem.Allocator, func: *const ir.Function) !Conventions {
    var result = Conventions{ .module = func.module };
    if (func.cc == .custom) {
        const own = try resolve(arena, func.module, func.cc);
        result.own = own;
        result.saved = own.preserved;
        return result;
    }
    for (func.values.items) |value| {
        const info = switch (value.extra) {
            .call => |call| call,
            else => continue,
        };
        if (info.cc == .custom) {
            result.saved = try abi.cPreserved(arena);
            break;
        }
    }
    return result;
}

// NOTE: a register that carries a result or a tail argument must not be restored over by the epilogue.
pub fn releaseOutgoingRegisters(
    arena: std.mem.Allocator,
    conventions: Conventions,
    func: *const mir.Function,
    callee_used: []bool,
    callee_ids: []const u8,
    callee_fpr_used: []bool,
    callee_fpr_ids: []const u8,
) !void {
    const own = conventions.own orelse return;
    for (own.returns_gpr) |reg| {
        release(reg, callee_used, callee_ids);
    }
    for (own.returns_fpr) |fpr| {
        release(fpr, callee_fpr_used, callee_fpr_ids);
    }
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .call or !inst.tail or inst.call_cc != .custom) continue;
            const target = try resolve(arena, conventions.module, inst.call_cc);
            for (target.args) |reg| {
                release(reg, callee_used, callee_ids);
            }
            for (target.fp_args) |fpr| {
                release(fpr, callee_fpr_used, callee_fpr_ids);
            }
        }
    }
}

fn release(reg: u8, used_flags: []bool, ids: []const u8) void {
    for (ids, used_flags) |id, *used| {
        if (id == reg) used.* = false;
    }
}

// NOTE: the prologue and large slot offsets use x16 and x17, which would destroy arguments passed there.
pub fn validateFrame(conventions: Conventions, total_frame: u64) Error!void {
    const own = conventions.own orelse return;
    if (total_frame <= 4095) return;
    for (own.args) |reg| {
        if (reg == R.x16 or reg == R.x17) return error.Unsupported;
    }
}

fn saveAddress(self: *Emitter, index: usize) Error!i32 {
    if (self.frame.save_disp == no_disp) return error.MissingSlot;
    return self.frame.save_disp + @as(i32, @intCast(index * save_slot_size));
}

pub fn saveRegisters(self: *Emitter) Error!void {
    for (self.conventions.saved, 0..) |item, index| {
        const disp = try saveAddress(self, index);
        switch (item) {
            .gpr => |reg| try self.storeSlotGpr(reg, disp),
            .fpr => |fpr| {
                try self.emitSpOffset(R.x17, disp);
                try encode.encode_STRQrt(self.enc, fpr, R.x17, 0);
            },
        }
    }
}

pub fn restoreRegisters(self: *Emitter) Error!void {
    for (self.conventions.saved, 0..) |item, index| {
        const disp = try saveAddress(self, index);
        switch (item) {
            .gpr => |reg| try self.loadSlotGpr(reg, disp),
            .fpr => |fpr| {
                try self.emitSpOffset(R.x17, disp);
                try encode.encode_LDRQrt(self.enc, fpr, R.x17, 0);
            },
        }
    }
}

pub fn storeParams(self: *Emitter, own: abi.Convention) Error!void {
    var int_index: usize = 0;
    var float_index: usize = 0;
    for (self.func.params) |vreg| {
        const ty = self.func.vregs[vreg].ty;
        const disp = try self.valueDisp(vreg);
        if (ty.kind == .float) {
            if (float_index >= own.fp_args.len) return error.Unsupported;
            try self.storeSlotFpr(own.fp_args[float_index], disp, ty.bits);
            float_index += 1;
        } else {
            if (int_index >= own.args.len) return error.Unsupported;
            try self.storeSlotGpr(own.args[int_index], disp);
            int_index += 1;
        }
    }

    for (self.func.params) |vreg| {
        const ty = self.func.vregs[vreg].ty;
        if (ty.kind != .int or ty.bits == 64) continue;
        const disp = try self.valueDisp(vreg);
        try self.loadSlotGpr(R.x16, disp);
        try self.canonicalizeReg(R.x16, ty.bits);
        try self.storeSlotGpr(R.x16, disp);
    }
}

fn contains(regs: []const encode.Reg, candidate: encode.Reg) bool {
    for (regs) |reg| {
        if (reg == candidate) return true;
    }
    return false;
}

pub const TailTarget = struct {
    hold: encode.Reg,
    branch: encode.Reg,
};

// NOTE: the target waits in a caller saved register and branches through x16 or x17 to satisfy `bti c`.
pub fn tailTarget(args: []const encode.Reg, preserved: []const abi.Preserved) Error!TailTarget {
    const holders = [_]encode.Reg{ R.x15, R.x14, R.x13, R.x12, R.x11, R.x10, R.x9 };
    const branches = [_]encode.Reg{ R.x16, R.x17 };
    for (holders) |hold| {
        if (contains(args, hold) or abi.preservedHasGpr(preserved, hold)) continue;
        for (branches) |branch| {
            if (contains(args, branch) or abi.preservedHasGpr(preserved, branch)) continue;
            return .{ .hold = hold, .branch = branch };
        }
    }
    return error.Unsupported;
}

pub fn branchToTail(self: *Emitter, target: mir.CallTarget, register: ?TailTarget) Error!void {
    try codegen.emitTailExit(self);
    switch (target) {
        .symbol => |symbol| try custom_calls.emitJumpSymbol(self, symbol),
        .indirect => {
            const chosen = register orelse return error.Unsupported;
            try encode.encode_ORR64rr(self.enc, chosen.branch, R.xzr, chosen.hold);
            try encode.encode_BR(self.enc, chosen.branch);
        },
    }
}

fn returnLocationOf(convention: ?abi.Convention, ty: *const ir.Type) Error!abi.ReturnLoc {
    if (convention) |conv| {
        return conv.returnLocation(ty) catch return error.Unsupported;
    }
    return switch (ty.kind) {
        .void => .void,
        .float => .{ .fpr = 0 },
        .int, .ptr, .ref => .{ .gpr = R.x0 },
        else => error.Unsupported,
    };
}

fn loadArguments(self: *Emitter, inst: mir.Inst, target: abi.Convention) Error!void {
    var int_index: usize = 0;
    var float_index: usize = 0;
    for (inst.operands) |arg| {
        if (self.func.vregs[arg].ty.kind == .float) {
            if (float_index >= target.fp_args.len) return error.Unsupported;
            const fpr = target.fp_args[float_index];
            float_index += 1;
            if (inst.tail and abi.preservedHasFpr(self.conventions.saved, fpr)) return error.Unsupported;
            try self.loadFloat(arg, fpr);
        } else {
            if (int_index >= target.args.len) return error.Unsupported;
            const reg = target.args[int_index];
            int_index += 1;
            if (inst.tail and abi.preservedHasGpr(self.conventions.saved, reg)) return error.Unsupported;
            try self.loadRaw(arg, reg);
        }
    }
}

pub fn emitCustomCall(self: *Emitter, inst: mir.Inst) Error!void {
    const callee = switch (inst.extra) {
        .call => |call| call,
        else => return error.Unsupported,
    };
    const target = try resolve(self.arena, self.conventions.module, inst.call_cc);

    var result: abi.ReturnLoc = .void;
    if (inst.ty.kind == .float) {
        result = .{ .fpr = target.firstReturnFpr() orelse return error.Unsupported };
    } else if (inst.ty.kind != .void) {
        result = .{ .gpr = target.firstReturnGpr() orelse return error.Unsupported };
    }

    if (inst.tail) {
        const own = try returnLocationOf(self.conventions.own, self.return_type);
        if (!std.meta.eql(own, result)) return error.Unsupported;
        try codegen.prepareTailCall(self);
    }
    try loadArguments(self, inst, target);

    if (inst.tail) {
        var register: ?TailTarget = null;
        if (callee == .indirect) {
            register = try tailTarget(target.args, self.conventions.saved);
            try self.loadGprWithScratch(callee.indirect, register.?.hold, register.?.branch);
        }
        try branchToTail(self, callee, register);
        return;
    }

    switch (callee) {
        .symbol => |symbol| {
            _ = try mir_isel.requireOpName("call", 1, &.{.BL});
            try custom_calls.emitCallSymbol(self, symbol);
        },
        .indirect => |vreg| {
            _ = try mir_isel.requireOpName("call", 1, &.{.BLR});
            const reg = custom_calls.selectIndirectReg(target.args, &.{}, false) catch return error.Unsupported;
            try self.loadGprWithScratch(vreg, reg, if (reg == R.x16) R.x17 else R.x16);
            try encode.encode_BLR(self.enc, reg);
        },
    }
    try self.stackmap.record(self.enc.len());

    if (inst.ty.kind == .void) return;
    const dst = inst.dst orelse return error.MissingSlot;
    switch (result) {
        .void => return error.Unsupported,
        .fpr => |fpr| try self.storeXmm(dst, fpr),
        .gpr => |reg| {
            if (inst.ty.kind == .int) try self.canonicalizeReg(reg, inst.ty.bits);
            try self.storeRaw(dst, reg);
        },
    }
}

pub fn emitCustomReturn(self: *Emitter, inst: mir.Inst, own: abi.Convention) Error!void {
    if (self.guard) |guard| try hardening_emit.emitMirCanaryCheck(self, guard);
    try restoreRegisters(self);

    var preserve_gpr: ?encode.Reg = null;
    var preserve_fpr: ?encode.FReg = null;
    if (self.func.ret_ty.kind != .void) {
        if (self.func.ret_arity != 1 or inst.operands.len != 1) return error.Unsupported;
        const value = inst.operands[0];
        switch (try returnLocationOf(own, self.return_type)) {
            .void => return error.Unsupported,
            .gpr => |reg| {
                if (own.isPreservedGpr(reg)) return error.Unsupported;
                try self.loadRaw(value, reg);
                if (self.func.ret_ty.kind == .int) try self.canonicalizeReg(reg, self.func.ret_ty.bits);
                preserve_gpr = reg;
            },
            .fpr => |fpr| {
                if (own.isPreservedFpr(fpr)) return error.Unsupported;
                try self.loadFloat(value, fpr);
                preserve_fpr = fpr;
            },
        }
    }

    try codegen.emitTailExit(self);
    const saved = self.conventions.saved;
    try hardening_emit.emitClearCallClobbered(self, hardening_emit.registerBit(preserve_gpr), hardening_emit.registerBit(preserve_fpr), saved);
    try encode.encode_RET(self.enc);
}
