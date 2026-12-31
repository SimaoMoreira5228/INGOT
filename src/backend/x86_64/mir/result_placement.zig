const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const memory_operand = @import("memory_operand.zig");

const int_arg_regs = [_]encode.Reg{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 };

fn argumentIndex(func: *const mir.Function, call: mir.Inst, vreg: mir.VReg) ?usize {
    var int_index: usize = 0;
    for (call.operands) |arg| {
        const ty = func.vregs[arg].ty;
        switch (ty.kind) {
            .float, .vector, .x87 => {},
            .int, .ptr, .ref => {
                if (arg == vreg) return int_index;
                int_index += 1;
            },
            else => return null,
        }
    }
    return null;
}

fn livesIn(ctx: anytype, vreg: mir.VReg, reg: encode.Reg) !bool {
    return switch (try ctx.locationOf(vreg)) {
        .gpr => |id| id == @backingInt(reg),
        else => false,
    };
}

fn argumentRegister(ctx: anytype, inst: mir.Inst, call: mir.Inst, dst: mir.VReg) !?encode.Reg {
    switch (inst.op) {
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
        .rotl,
        .sext,
        .zext,
        .trunc,
        .bitcast,
        .ptradd,
        .load,
        .global_addr,
        => {},
        else => return null,
    }
    if (call.arg_places.len != 0) return null;
    const int_index = argumentIndex(ctx.func, call, dst) orelse return null;
    if (int_index >= 2) return null;
    const arg_reg = int_arg_regs[int_index];

    // NOTE: writing the register early must not destroy a value the instruction or call reads.
    for (inst.operands) |operand| {
        if (try livesIn(ctx, operand, arg_reg)) return null;
    }
    if (inst.addr_index) |index| {
        if (try livesIn(ctx, index, arg_reg)) return null;
    }
    for (call.operands) |operand| {
        if (operand != dst and try livesIn(ctx, operand, arg_reg)) return null;
    }
    if (call.extra == .call and call.extra.call == .indirect) {
        if (try livesIn(ctx, call.extra.call.indirect, arg_reg)) return null;
    }
    return arg_reg;
}

// NOTE: `rax` holds no value, but is scratch to some emitters; list an operation here only if its
// emitter still works when the result is `rax`.
fn returnRegister(ctx: anytype, inst: mir.Inst, ret: mir.Inst, dst: mir.VReg) ?encode.Reg {
    if (ctx.conventions.own != null) return null;
    if (ctx.func.ret_arity != 1 or ret.operands.len != 1 or ret.operands[0] != dst) return null;

    switch (inst.op) {
        .const_int,
        .const_null,
        .mov,
        .freeze,
        .add,
        .sub,
        .mul,
        .udiv,
        .sdiv,
        .urem,
        .srem,
        .udiv_safe,
        .sdiv_safe,
        .urem_safe,
        .srem_safe,
        .and_,
        .or_,
        .xor,
        .shl,
        .lshr,
        .ashr,
        .rotl,
        .umulh,
        .popcount,
        .byteswap,
        .ctz,
        .clz,
        .icmp,
        .fcmp,
        .sext,
        .zext,
        .trunc,
        .fptosi,
        .fptoui,
        .select,
        .ptradd,
        .load,
        .global_addr,
        .call,
        .call_result,
        => return .rax,
        .bitcast => return if (ctx.func.vregs[inst.operands[0]].ty.isVector()) null else .rax,
        else => return null,
    }
}

// NOTE: `xmm0` is a scratch register; list an operation here only if its emitter still works when the
// result is `xmm0`.
fn returnsFloat(ctx: anytype, inst: mir.Inst, ret: mir.Inst, dst: mir.VReg) bool {
    if (ctx.conventions.own != null) return false;
    if (ctx.func.ret_arity != 1 or ret.operands.len != 1 or ret.operands[0] != dst) return false;

    return switch (inst.op) {
        .const_float,
        .mov,
        .freeze,
        .fadd,
        .fsub,
        .fmul,
        .fdiv,
        .fneg,
        .fabs,
        .fpext,
        .fptrunc,
        .sitofp,
        .uitofp,
        .select,
        .load,
        .call_result,
        => true,
        else => false,
    };
}

fn reads(inst: mir.Inst, vreg: mir.VReg) bool {
    return std.mem.findScalar(mir.VReg, inst.operands, vreg) != null;
}

// NOTE: a value only the next instruction reads is made where that instruction wants it.
pub fn place(ctx: anytype, insts: []const mir.Inst, roles: []const memory_operand.Role, index: usize) !void {
    if (ctx.override_vreg) |placed| {
        if (reads(insts[index], placed)) return;
        ctx.override_vreg = null;
        ctx.override_location = .unused;
    }

    if (ctx.func.gc_strategy != null or ctx.conventions.needsFullFrame()) return;
    if (index + 1 >= insts.len or roles[index + 1] != .normal) return;
    const inst = insts[index];
    const next = insts[index + 1];
    const dst = inst.dst orelse return;
    if (ctx.use_counts[dst] != 1) return;
    switch (ctx.func.vregs[dst].ty.kind) {
        .int, .ptr, .ref => {},
        .float => {
            if (next.op != .ret or !returnsFloat(ctx, inst, next, dst)) return;
            ctx.override_vreg = dst;
            ctx.override_location = .{ .fpr = 0 };
            return;
        },
        else => return,
    }
    if (ctx.func.vregs[dst].ty.isWide()) return;

    const reg = switch (next.op) {
        // NOTE: a load read from memory has registers in its address that are not among the operands.
        .call => if (roles[index] == .normal) try argumentRegister(ctx, inst, next, dst) else null,
        .ret => returnRegister(ctx, inst, next, dst),
        else => null,
    } orelse return;

    ctx.override_vreg = dst;
    ctx.override_location = .{ .gpr = @backingInt(reg) };
}
