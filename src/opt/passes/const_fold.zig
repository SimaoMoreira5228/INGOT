const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const val = @import("../../interp/value.zig");
const checked = @import("../../interp/checked.zig");

const Type = types.Type;
const Value = ir.Value;
const Forwards = ir.Forwarding;

const ScalarOp = enum {
    int_binary,
    int_unary,
    int_div,
    int_shift,
    safe_div,
    float_binary,
    float_unary,
    icmp,
    fcmp,
    int_conv,
    bitcast,
    int_to_float,
    float_to_int,
    float_conv,
};

pub fn foldConstants(temp: std.mem.Allocator, func: *ir.Function) !bool {
    const results = try temp.alloc(?val.Result, func.next_value_id);
    for (results) |*slot| slot.* = null;

    var forwards: Forwards = .{};
    var changed = false;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            for (v.operands) |*operand| {
                operand.* = forwards.resolve(operand.*);
            }
            if (try foldValue(temp, func, v, results, &forwards)) changed = true;
        }
    }
    forwards.apply(func);
    return changed;
}

fn foldValue(
    temp: std.mem.Allocator,
    func: *ir.Function,
    v: *Value,
    results: []?val.Result,
    forwards: *Forwards,
) !bool {
    switch (v.op) {
        .select => return foldSelect(temp, forwards, v),
        .freeze => return foldFreeze(temp, forwards, v),
        .extract => return try foldExtract(temp, func, v, results),
        .load => return foldConstantLoad(func, v),
        else => {},
    }

    const group = classify(v.op) orelse return false;
    if (group == .bitcast and v.operands[0].ty.isVector()) return false;
    if (group == .safe_div and v.ty.isInt() and v.ty.bits > 128) return false;
    if (!loadConstantOperands(v.operands, results)) return false;

    const evaluated = evaluate(temp, group, v, results);
    clearOperandResults(v.operands, results);

    const res = evaluated catch return false;
    if (res.poison or res.ty.isTuple()) return false;
    return applyResult(func, v, res);
}

fn foldConstantLoad(func: *ir.Function, v: *Value) bool {
    if (v.secret or v.flags.volatile_ or v.frame_state.len != 0) return false;
    if (v.extra != .memory or v.extra.memory.volatile_) return false;
    if (!v.ty.isInt() and !v.ty.isFloat()) return false;
    if (v.ty.bits % 8 != 0 or v.ty.bits > 128) return false;

    var address = v.operands[0];
    var offset: u64 = 0;
    while (address.op == .ptradd) : (address = address.operands[0]) {
        const step = address.operands[1];
        if (step.op != .const_int or step.ty.bits != 64) return false;
        offset +%= ir.intConstToU64(step.extra.int_const) orelse return false;
    }
    if (address.op != .global_addr or address.extra != .global) return false;

    // NOTE: only a local definition is certain to be the one the program reads.
    const global = address.extra.global;
    if (!global.is_const or global.is_extern or global.thread_local or global.linkage != .local) return false;

    const size = v.ty.sizeBytes();
    const length = global.ty.sizeBytes();
    if (offset > length or size > length - offset) return false;
    for (global.relocs) |reloc| {
        if (reloc.offset < offset + size and offset < @as(u64, reloc.offset) + 8) return false;
    }

    var bytes: [16]u8 = @splat(0);
    const init = global.init orelse &.{};
    if (offset < init.len) {
        const present = @min(size, init.len - offset);
        @memcpy(bytes[0..present], init[@intCast(offset)..][0..present]);
    }
    return applyResult(func, v, .{ .ty = v.ty, .bits = std.mem.readInt(u128, &bytes, .little) });
}

fn classify(op: ir.Op) ?ScalarOp {
    return switch (op) {
        .add, .sub, .mul, .and_, .or_, .xor => .int_binary,
        .udiv, .sdiv, .urem, .srem => .int_div,
        .shl, .lshr, .ashr => .int_shift,
        .popcount, .byteswap, .ctz, .clz => .int_unary,
        .udiv_safe, .sdiv_safe, .urem_safe, .srem_safe => .safe_div,
        .fadd, .fsub, .fmul, .fdiv => .float_binary,
        .fneg, .fabs => .float_unary,
        .icmp => .icmp,
        .fcmp => .fcmp,
        .sext, .zext, .trunc => .int_conv,
        .bitcast => .bitcast,
        .sitofp, .uitofp => .int_to_float,
        .fptosi, .fptoui => .float_to_int,
        .fpext, .fptrunc => .float_conv,
        else => null,
    };
}

fn evaluate(
    temp: std.mem.Allocator,
    group: ScalarOp,
    v: *Value,
    results: []?val.Result,
) val.Error!val.Result {
    return switch (group) {
        .int_binary => val.evalIntBinary(results, v),
        .int_unary => val.evalIntUnary(results, v),
        .int_div => val.evalIntDiv(results, v),
        .int_shift => val.evalIntShift(results, v),
        .safe_div => checked.evalSafeDiv(temp, results, v),
        .float_binary => val.evalFloatBinary(results, v),
        .float_unary => val.evalFloatUnary(results, v),
        .icmp => val.evalIcmp(results, v),
        .fcmp => val.evalFcmp(results, v),
        .int_conv => val.evalIntConv(results, v),
        .bitcast => val.evalBitcast(results, v),
        .int_to_float => val.evalIntToFloat(temp, results, v),
        .float_to_int => val.evalFloatToInt(temp, results, v),
        .float_conv => val.evalFloatConv(results, v),
    };
}

fn foldSelect(temp: std.mem.Allocator, forwards: *Forwards, v: *Value) !bool {
    if (v.secret or v.frame_state.len != 0) return false;
    if (v.operands.len != 3) return false;
    const cond = v.operands[0];
    if (!isConstantValue(cond)) return false;
    if (!cond.ty.isInt() or cond.ty.bits != 1) return false;
    const bytes = switch (cond.extra) {
        .int_const => |b| b,
        else => return false,
    };
    if (bytes.len != 1) return false;
    const chosen = if ((bytes[0] & 1) != 0) v.operands[1] else v.operands[2];
    if (chosen == v) return false;
    try forwards.put(temp, v, chosen);
    return true;
}

fn foldFreeze(temp: std.mem.Allocator, forwards: *Forwards, v: *Value) !bool {
    if (v.secret or v.frame_state.len != 0) return false;
    if (v.operands.len != 1) return false;
    const operand = v.operands[0];
    if (!isConstantValue(operand)) return false;
    try forwards.put(temp, v, operand);
    return true;
}

fn foldExtract(
    temp: std.mem.Allocator,
    func: *ir.Function,
    v: *Value,
    results: []?val.Result,
) !bool {
    if (v.operands.len != 1) return false;
    const tuple_value = v.operands[0];
    if (!isOvfOp(tuple_value.op)) return false;
    if (tuple_value.operands.len != 2) return false;
    const index = switch (v.extra) {
        .extract_index => |i| i,
        else => return false,
    };

    if (!loadConstantOperands(tuple_value.operands, results)) return false;
    const tuple_result = checked.evalOvf(temp, results, tuple_value) catch {
        clearOperandResults(tuple_value.operands, results);
        return false;
    };
    clearOperandResults(tuple_value.operands, results);
    if (tuple_result.poison or !tuple_result.ty.isTuple()) return false;
    if (index >= tuple_result.elements.len) return false;
    const element = tuple_result.elements[index];
    if (element.poison or element.ty.isTuple()) return false;
    return applyResult(func, v, element);
}

fn isOvfOp(op: ir.Op) bool {
    return switch (op) {
        .add_ovf_s,
        .add_ovf_u,
        .sub_ovf_s,
        .sub_ovf_u,
        .mul_ovf_s,
        .mul_ovf_u,
        => true,
        else => false,
    };
}

fn isConstantValue(v: *const Value) bool {
    return switch (v.op) {
        .const_int, .const_float, .const_null => true,
        else => false,
    };
}

fn loadConstantOperands(operands: []const *Value, results: []?val.Result) bool {
    var loaded: usize = 0;
    for (operands) |operand| {
        if (!loadOne(operand, results)) {
            clearOperandResults(operands[0..loaded], results);
            return false;
        }
        loaded += 1;
    }
    return true;
}

fn loadOne(operand: *const Value, results: []?val.Result) bool {
    if (!isConstantValue(operand)) return false;
    const id: usize = @intCast(operand.id);
    if (id >= results.len) return false;
    const result = val.evalConst(@constCast(operand)) catch return false;
    if (result.poison) return false;
    results[id] = result;
    return true;
}

fn clearOperandResults(operands: []const *Value, results: []?val.Result) void {
    for (operands) |operand| {
        const id: usize = @intCast(operand.id);
        if (id < results.len) results[id] = null;
    }
}

fn applyResult(func: *ir.Function, v: *Value, res: val.Result) bool {
    if (res.ty.isInt()) return applyIntResult(func, v, res);
    if (res.ty.isFloat()) return applyFloatResult(v, res);
    if (res.ty.isPointer()) return applyPointerResult(v, res);
    return false;
}

fn applyIntResult(func: *ir.Function, v: *Value, res: val.Result) bool {
    if (res.ty.bits == 0 or res.ty.bits > 128) return false;
    const alloc = func.module.ctx.alloc;
    const size: usize = res.ty.sizeBytes();
    const bytes = alloc.alloc(u8, size) catch return false;
    @memset(bytes, 0);
    var i: usize = 0;
    while (i < size) : (i += 1) {
        const shift: u7 = @intCast(i * 8);
        bytes[i] = @truncate(res.bits >> shift);
    }
    ir.maskIntConstBytes(res.ty, bytes);
    v.op = .const_int;
    v.ty = res.ty;
    v.operands = &.{};
    v.flags = .{};
    v.trap_code = 0;
    v.extra = .{ .int_const = bytes };
    return true;
}

fn applyFloatResult(v: *Value, res: val.Result) bool {
    if (res.ty.bits == 0 or res.ty.bits > 64) return false;
    v.op = .const_float;
    v.ty = res.ty;
    v.operands = &.{};
    v.flags = .{};
    v.trap_code = 0;
    v.extra = .{ .float_const = @truncate(res.bits) };
    return true;
}

fn applyPointerResult(v: *Value, res: val.Result) bool {
    if (res.bits != 0) return false;
    v.op = .const_null;
    v.ty = res.ty;
    v.operands = &.{};
    v.flags = .{};
    v.trap_code = 0;
    v.extra = .none;
    return true;
}
