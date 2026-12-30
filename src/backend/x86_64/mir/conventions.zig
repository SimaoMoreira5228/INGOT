const std = @import("std");
const arg_places = @import("../../../mir/arg_places.zig");
const ir = @import("../../../ir/mod.zig");
const mir = @import("../../../mir/mod.zig");
const regalloc = @import("../../../regalloc/mod.zig");
const encode = @import("x86_64_gen");
const abi = @import("../abi.zig");
const custom_calls = @import("../custom_calls.zig");
const mir_isel = @import("isel.zig");
const frame_emit = @import("frame_emit.zig");

const no_disp = @import("../../../mir/frame/layout.zig").no_disp;

pub const save_slot_size = 16;

// SECURITY: aligning by more than a page could step over the guard page.
const max_realignment = 4096;

pub const Conventions = struct {
    module: *const ir.Module,
    own: ?abi.Convention = null,
    // NOTE: set when a call passes a 256-bit vector on the stack, which frames are not aligned for.
    wide_stack: bool = false,
    saved: []const abi.Preserved = &.{},

    pub fn realignment(self: Conventions) ?u32 {
        const own = self.own orelse return if (self.wide_stack) 32 else null;
        return if (own.stack_align > 16) own.stack_align else null;
    }

    pub fn needsFullFrame(self: Conventions) bool {
        return self.own != null or self.saved.len > 0 or self.wide_stack;
    }
};

const base_spill_size = 16;

const c_saved = [_]abi.Preserved{
    .{ .gpr = .rbx },
    .{ .gpr = .rbp },
    .{ .gpr = .r12 },
    .{ .gpr = .r13 },
    .{ .gpr = .r14 },
    .{ .gpr = .r15 },
};

fn writesOnlyWhatItAllocates(func: *const mir.Function) bool {
    if (func.gc_strategy != null) return false;
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op == .call and inst.call_cc != .win64) return false;
        }
    }
    return true;
}

pub fn narrowSaved(
    arena: std.mem.Allocator,
    conventions: *Conventions,
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
) !void {
    const own = conventions.own orelse return;
    if (!own.positional or !writesOnlyWhatItAllocates(func)) return;

    var used_gprs: u32 = 0;
    var used_fprs: u32 = 0;
    for (alloc.locations) |location| {
        switch (location) {
            .gpr => |id| used_gprs |= @as(u32, 1) << @intCast(id),
            .fpr => |id| used_fprs |= @as(u32, 1) << @intCast(id),
            else => {},
        }
    }

    var saved: std.ArrayList(abi.Preserved) = .empty;
    for (own.preserved) |item| {
        const written = switch (item) {
            .gpr => |reg| (reg == .rsi or reg == .rdi) and used_gprs & (@as(u32, 1) << @intCast(@backingInt(reg))) != 0,
            .xmm => |xmm| used_fprs & (@as(u32, 1) << @intCast(xmm)) != 0,
        };
        if (written) try saved.append(arena, item);
    }
    conventions.saved = saved.items;
}

pub fn supportsSignature(func: *const ir.Function) bool {
    return func.cc != .custom or !func.ret_type.isTuple();
}

// NOTE: the realigning prologue overwrites `rbp` before the parameters are stored.
fn passesFramePointer(own: abi.Convention) bool {
    for (own.args) |reg| {
        if (reg == .rbp) return true;
    }
    for (own.returns_gpr) |reg| {
        if (reg == .rbp) return true;
    }
    return false;
}

fn resolve(arena: std.mem.Allocator, module: *const ir.Module, cc: ir.CallingConvention) !abi.Convention {
    return abi.resolve(arena, module, cc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unsupported,
    };
}

fn mentionsRegister(regs: []const encode.Reg, wanted: encode.Reg) bool {
    for (regs) |reg| {
        if (reg == wanted) return true;
    }
    return false;
}

fn usesRegister(own: abi.Convention, wanted: encode.Reg) bool {
    return mentionsRegister(own.args, wanted) or mentionsRegister(own.returns_gpr, wanted);
}

// NOTE: a frame register must survive every call and return.
pub fn frameRegisterSafe(
    arena: std.mem.Allocator,
    conventions: Conventions,
    func: *const mir.Function,
    wanted: encode.Reg,
) !bool {
    if (conventions.own) |own| {
        if (usesRegister(own, wanted)) return false;
    }
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .call or !inst.call_cc.hasRegisterAssignment()) continue;
            const target = resolve(arena, conventions.module, inst.call_cc) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return false,
            };
            if (usesRegister(target, wanted)) return false;
        }
    }
    return true;
}

pub fn dropFrameRegister(
    arena: std.mem.Allocator,
    conventions: *Conventions,
    reg: encode.Reg,
) !void {
    var count: usize = 0;
    for (conventions.saved) |item| {
        const same = switch (item) {
            .gpr => |candidate| candidate == reg,
            else => false,
        };
        if (!same) count += 1;
    }
    if (count == conventions.saved.len) return;
    const filtered = try arena.alloc(abi.Preserved, count);
    var index: usize = 0;
    for (conventions.saved) |item| {
        const same = switch (item) {
            .gpr => |candidate| candidate == reg,
            else => false,
        };
        if (same) continue;
        filtered[index] = item;
        index += 1;
    }
    conventions.saved = filtered;
}

pub fn analyze(arena: std.mem.Allocator, func: *const ir.Function) !Conventions {
    var result = Conventions{ .module = func.module };
    if (func.cc.hasRegisterAssignment()) {
        const own = try resolve(arena, func.module, func.cc);
        result.own = own;
        result.saved = own.preserved;
        if (own.stack_align > max_realignment) return error.Unsupported;
        if (result.realignment() != null and passesFramePointer(own)) return error.Unsupported;
        return result;
    }
    for (func.values.items) |value| {
        const info = switch (value.extra) {
            .call => |call| call,
            else => continue,
        };
        if (info.cc.hasRegisterAssignment()) {
            result.saved = &c_saved;
            break;
        }
    }
    return result;
}

// NOTE: the epilogue must not pop over a register carrying a result or tail argument.
pub fn releaseOutgoingRegisters(
    arena: std.mem.Allocator,
    conventions: Conventions,
    func: *const mir.Function,
    callee_used: []bool,
    callee_ids: []const u8,
) !void {
    const own = conventions.own orelse return;
    for (own.returns_gpr) |reg| {
        releaseRegister(reg, callee_used, callee_ids);
    }
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .call or !inst.tail or !inst.call_cc.hasRegisterAssignment()) continue;
            const target = try resolve(arena, conventions.module, inst.call_cc);
            for (target.args) |reg| {
                releaseRegister(reg, callee_used, callee_ids);
            }
        }
    }
}

fn releaseRegister(reg: encode.Reg, callee_used: []bool, callee_ids: []const u8) void {
    for (callee_ids, callee_used) |id, *used| {
        if (id == @backingInt(reg)) used.* = false;
    }
}

fn saveAddress(ctx: anytype, index: usize) !i32 {
    if (ctx.frame.save_disp == no_disp) return error.MissingSlot;
    return ctx.frame.save_disp + @as(i32, @intCast(index * save_slot_size));
}

fn savedItem(ctx: anytype, index: usize) ?abi.Preserved {
    const item = ctx.conventions.saved[index];
    switch (item) {
        .gpr => |reg| if (ctx.base != .rsp and reg == ctx.base) return null,
        else => {},
    }
    return item;
}

pub fn saveRegisters(ctx: anytype) !void {
    for (0..ctx.conventions.saved.len) |index| {
        const item = savedItem(ctx, index) orelse continue;
        const disp = try saveAddress(ctx, index);
        switch (item) {
            .gpr => |reg| try encode.encode_MOV64mr(ctx.enc, reg, .{ .base = ctx.base, .disp = disp }),
            .xmm => |xmm| try encode.encode_MOVDQUmr(ctx.enc, xmm, .{ .base = ctx.base, .disp = disp }),
        }
        ctx.marks.save(ctx.enc.len());
    }
}

pub fn restoreRegisters(ctx: anytype) !void {
    if (ctx.conventions.realignment() != null) return;
    try restoreSaved(ctx);
}

pub fn restoreSaved(ctx: anytype) !void {
    for (0..ctx.conventions.saved.len) |index| {
        const item = savedItem(ctx, index) orelse continue;
        const disp = try saveAddress(ctx, index);
        switch (item) {
            .gpr => |reg| try encode.encode_MOV64rm(ctx.enc, reg, .{ .base = ctx.base, .disp = disp }),
            .xmm => |xmm| try encode.encode_MOVDQUrm(ctx.enc, xmm, .{ .base = ctx.base, .disp = disp }),
        }
    }
}

// NOTE: register parameters are stored first, since copying a stack one goes through `rax`.
fn storeStackParams(ctx: anytype, first: usize) !void {
    if (ctx.func.params.len <= first) return;
    for (ctx.func.params[first..], first..) |vreg, index| {
        const incoming = try frame_emit.incomingAddress(ctx, index);
        try encode.encode_MOV64rm(ctx.enc, .rax, incoming);
        try encode.encode_MOV64mr(ctx.enc, .rax, .{ .base = ctx.base, .disp = try ctx.valueDisp(vreg) });
    }
}

pub fn storeParams(ctx: anytype, own: abi.Convention) !void {
    var int_index: usize = 0;
    var float_index: usize = 0;
    for (ctx.func.params, 0..) |vreg, position| {
        if (own.positional) {
            if (position >= own.args.len) break;
            int_index = position;
            float_index = position;
        }
        const ty = ctx.func.vregs[vreg].ty;
        const disp = try ctx.valueDisp(vreg);
        const slot = encode.AddrMode{ .base = ctx.base, .disp = disp };
        if (ty.kind == .float) {
            if (float_index >= own.fp_args.len) return error.Unsupported;
            const xmm = own.fp_args[float_index];
            float_index += 1;
            if (ty.bits == 32) {
                try encode.encode_MOVSSmr(ctx.enc, xmm, slot);
            } else {
                try encode.encode_MOVSDmr(ctx.enc, xmm, slot);
            }
        } else {
            if (int_index >= own.args.len) return error.Unsupported;
            try encode.encode_MOV64mr(ctx.enc, own.args[int_index], slot);
            int_index += 1;
        }
    }
    if (own.positional) try storeStackParams(ctx, own.args.len);

    for (ctx.func.params) |vreg| {
        const ty = ctx.func.vregs[vreg].ty;
        if (ty.kind != .int or ty.bits == 64) continue;
        const slot = encode.AddrMode{ .base = ctx.base, .disp = try ctx.valueDisp(vreg) };
        try encode.encode_MOV64rm(ctx.enc, .rax, slot);
        try ctx.canonicalizeRax(ty.bits);
        try encode.encode_MOV64mr(ctx.enc, .rax, slot);
    }
}

pub fn targetRegister(args: []const encode.Reg, preserved: []const abi.Preserved) !encode.Reg {
    const candidates = [_]encode.Reg{ .r11, .r10, .rax, .rcx, .rdx, .rsi, .rdi, .r8, .r9 };
    next: for (candidates) |candidate| {
        for (args) |arg| {
            if (arg == candidate) continue :next;
        }
        if (custom_calls.preservedHasGpr(preserved, candidate)) continue;
        return candidate;
    }
    return error.Unsupported;
}

fn ownReturnLocation(ctx: anytype) !abi.ReturnLoc {
    if (ctx.conventions.own) |own| {
        return own.returnLocation(ctx.return_type);
    }
    return custom_calls.cReturnLocation(ctx.return_type);
}

fn loadArguments(ctx: anytype, inst: mir.Inst, target: abi.Convention) !void {
    var int_index: usize = 0;
    var float_index: usize = 0;
    // NOTE: stack arguments go first, since copying one may overwrite an argument register.
    if (target.positional and inst.operands.len > target.args.len) {
        if (inst.tail) return error.Unsupported;
        for (inst.operands[target.args.len..], target.args.len..) |arg, position| {
            const outgoing = encode.AddrMode{ .base = .rsp, .disp = @intCast(position * arg_places.stack_slot_size) };
            try ctx.loadRaw(arg, .rax);
            try encode.encode_MOV64mr(ctx.enc, .rax, outgoing);
        }
    }

    for (inst.operands, 0..) |arg, position| {
        if (target.positional) {
            if (position >= target.args.len) break;
            int_index = position;
            float_index = position;
        }
        if (ctx.func.vregs[arg].ty.isWide()) return error.Unsupported;
        if (ctx.func.vregs[arg].ty.kind == .float) {
            if (float_index >= target.fp_args.len) return error.Unsupported;
            const xmm = target.fp_args[float_index];
            float_index += 1;
            if (inst.tail and custom_calls.preservedHasXmm(ctx.conventions.saved, xmm)) return error.Unsupported;
            try ctx.loadFloat(arg, xmm);
            // NOTE: a variadic callee reads floats from the integer register of the same position.
            if (target.positional) try ctx.loadRaw(arg, target.args[position]);
        } else {
            if (int_index >= target.args.len) return error.Unsupported;
            const reg = target.args[int_index];
            int_index += 1;
            if (inst.tail and custom_calls.preservedHasGpr(ctx.conventions.saved, reg)) return error.Unsupported;
            try ctx.loadRaw(arg, reg);
        }
    }
}

pub fn emitCustomCall(ctx: anytype, inst: mir.Inst) !void {
    const callee = switch (inst.extra) {
        .call => |call| call,
        else => return error.Unsupported,
    };
    const target = try resolve(ctx.arena, ctx.conventions.module, inst.call_cc);

    var result_location: abi.ReturnLoc = .void;
    if (inst.ty.kind != .void) {
        if (inst.ty.kind == .float or inst.ty.isVector()) {
            result_location = .{ .xmm = target.firstReturnXmm() orelse return error.Unsupported };
        } else {
            result_location = .{ .gpr = target.firstReturnGpr() orelse return error.Unsupported };
        }
    }

    if (inst.tail) {
        if (!custom_calls.returnLocEql(try ownReturnLocation(ctx), result_location)) return error.Unsupported;
        try frame_emit.prepareTailCall(ctx);
    }
    try loadArguments(ctx, inst, target);

    var indirect: ?encode.Reg = null;
    switch (callee) {
        .symbol => {},
        .indirect => |vreg| {
            const preserved: []const abi.Preserved = if (inst.tail) ctx.conventions.saved else &.{};
            const reg = try targetRegister(target.args, preserved);
            try ctx.loadRaw(vreg, reg);
            indirect = reg;
        },
    }

    if (inst.tail) {
        if (!ctx.plan.isFast(ctx.current_block)) {
            try frame_emit.emitEpilogue(ctx);
        }
        try ctx.leaveYmm(false);
        switch (callee) {
            .symbol => |symbol| try custom_calls.emitJumpSymbol(ctx, symbol),
            .indirect => try encode.encode_JMP64r(ctx.enc, indirect.?),
        }
        return;
    }

    // NOTE: a convention need not preserve the register a dynamic frame is addressed from.
    const spills_base = ctx.base != .rsp and !custom_calls.preservedHasGpr(target.preserved, ctx.base);
    if (spills_base) try spillBase(ctx);

    try ctx.leaveYmm(false);
    switch (callee) {
        .symbol => |symbol| {
            _ = try mir_isel.requireOpName("call", 1, &.{.CALLrel32});
            try custom_calls.emitCallSymbol(ctx, symbol);
        },
        .indirect => {
            _ = try mir_isel.requireOpName("call", 1, &.{.CALL64r});
            try encode.encode_CALL64r(ctx.enc, indirect.?);
        },
    }
    try ctx.stackmap.record(ctx.enc.len());
    if (spills_base) try reloadBase(ctx);

    if (inst.ty.kind == .void) return;
    const dst = inst.dst orelse return error.MissingSlot;
    switch (result_location) {
        .void => return error.Unsupported,
        .xmm => |xmm| if (inst.ty.isVector()) {
            try ctx.storeVector(dst, xmm);
        } else {
            try ctx.storeXmm(dst, xmm);
        },
        .gpr => |reg| {
            if (inst.ty.kind == .int) try ctx.canonicalizeReg(reg, inst.ty.bits);
            try ctx.storeRaw(dst, reg);
        },
    }
}

fn spillBase(ctx: anytype) !void {
    try encode.encode_SUB64ri8(ctx.enc, .rsp, base_spill_size);
    try encode.encode_MOV64mr(ctx.enc, ctx.base, .{ .base = .rsp, .disp = 0 });
}

fn reloadBase(ctx: anytype) !void {
    try encode.encode_MOV64rm(ctx.enc, ctx.base, .{ .base = .rsp, .disp = 0 });
    try encode.encode_ADD64ri8(ctx.enc, .rsp, base_spill_size);
}

pub fn emitCustomReturn(ctx: anytype, inst: mir.Inst, own: abi.Convention) !void {
    try frame_emit.emitCanaryCheck(ctx);
    try restoreRegisters(ctx);

    var preserve_gpr: ?encode.Reg = null;
    var preserve_xmm: ?u8 = null;
    if (ctx.func.ret_ty.kind != .void) {
        if (ctx.func.ret_arity != 1 or inst.operands.len != 1) return error.Unsupported;
        const value = inst.operands[0];
        switch (try own.returnLocation(ctx.return_type)) {
            .void => return error.Unsupported,
            .gpr => |reg| {
                if (own.isPreservedGpr(reg)) return error.Unsupported;
                if (ctx.func.ret_ty.kind == .int) {
                    try ctx.loadCanonical(value, reg, ctx.func.ret_ty.bits);
                } else {
                    try ctx.loadRaw(value, reg);
                }
                preserve_gpr = reg;
            },
            .xmm => |xmm| {
                if (own.isPreservedXmm(xmm)) return error.Unsupported;
                if (ctx.func.ret_ty.isVector()) {
                    try ctx.loadVector(value, xmm);
                } else {
                    try ctx.loadFloat(value, xmm);
                }
                preserve_xmm = xmm;
            },
        }
    }

    try frame_emit.emitEpilogue(ctx);
    try frame_emit.emitClearCallClobbered(ctx, preserve_gpr, preserve_xmm);
    try ctx.leaveYmm(false);
    try encode.encode_RET64(ctx.enc);
}
