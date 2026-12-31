const std = @import("std");
const ir = @import("mod.zig");

const Function = ir.Function;
const Value = ir.Value;

fn derivesFrom(derived: []const bool, value: *const Value) bool {
    return value.id < derived.len and derived[value.id];
}

fn anyDerived(derived: []const bool, args: []const ?*Value) bool {
    for (args) |maybe_arg| {
        const arg = maybe_arg orelse continue;
        if (derivesFrom(derived, arg)) return true;
    }
    return false;
}

fn keepsAddressLocal(user: *const Value, operand: usize) bool {
    return operand == 0 and switch (user.op) {
        .load, .store, .ptradd => true,
        else => false,
    };
}

fn escapes(derived: []const bool, user: *Value) bool {
    for (user.operands, 0..) |operand, index| {
        if (derivesFrom(derived, operand) and !keepsAddressLocal(user, index)) return true;
    }
    for (user.frame_state) |operand| {
        if (derivesFrom(derived, operand)) return true;
    }
    var user_edges = user.edges();
    while (user_edges.next()) |edge| {
        if (anyDerived(derived, edge.args)) return true;
    }
    return false;
}

// NOTE: a tail call releases the frame first, so the callee may reach no address of it.
pub fn tailCallsKeepFrameUnreachable(func: *const Function) bool {
    const gpa = func.module.ctx.alloc;
    var has_tail = false;
    var has_alloca = false;
    for (func.values.items) |value| {
        switch (value.extra) {
            .call => |info| has_tail = has_tail or info.tail,
            .alloca => has_alloca = true,
            else => {},
        }
    }
    if (!has_tail or !has_alloca) return true;

    const derived = gpa.alloc(bool, func.next_value_id) catch return false;
    defer gpa.free(derived);
    @memset(derived, false);

    var changed = true;
    while (changed) {
        changed = false;
        for (func.values.items) |value| {
            if (derivesFrom(derived, value) or value.id >= derived.len) continue;
            const is_address = switch (value.op) {
                .alloca => true,
                .ptradd => derivesFrom(derived, value.operands[0]),
                else => false,
            };
            if (is_address) {
                derived[value.id] = true;
                changed = true;
            }
        }
    }

    for (func.values.items) |value| {
        if (escapes(derived, value)) return false;
    }
    return true;
}

const Local = struct {
    base: *const Value,
    offset: u64,
};

fn constantNumber(value: *const Value) ?u64 {
    if (value.op != .const_int or value.extra != .int_const) return null;
    return ir.intConstToU64(value.extra.int_const);
}

fn localAddress(value: *const Value) ?Local {
    if (value.op == .alloca) return .{ .base = value, .offset = 0 };
    if (value.op != .ptradd) return null;
    var local = localAddress(value.operands[0]) orelse return null;
    local.offset +|= constantNumber(value.operands[1]) orelse std.math.maxInt(u64);
    return local;
}

fn localBytes(alloca: *const Value) ?u64 {
    const element = alloca.extra.alloca.elem_ty.sizeBytes();
    if (alloca.operands.len == 0) return element;
    const count = constantNumber(alloca.operands[0]) orelse return null;
    return std.math.mul(u64, element, count) catch null;
}

fn staysInside(local: Local, user: *const Value, operand: usize) bool {
    if (operand != 0) return false;
    if (user.op == .ptradd) return constantNumber(user.operands[1]) != null;
    if (user.op != .load and user.op != .store) return false;
    const accessed = if (user.op == .load) user.ty else user.operands[1].ty;
    const size = localBytes(local.base) orelse return false;
    return local.offset +| accessed.sizeBytes() <= size;
}

// NOTE: a canary is due for what `-fstack-protector-strong` guards against: a local of unknown size, or one
// whose address is indexed or leaves the function. Accesses at constant offsets inside it cannot overrun.
pub fn mayOverrunFrame(func: *const Function) bool {
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |user| : (current = user.next) {
            if (user.op == .alloca and localBytes(user) == null) return true;
            for (user.operands, 0..) |operand, index| {
                const local = localAddress(operand) orelse continue;
                if (!staysInside(local, user, index)) return true;
            }
            for (user.frame_state) |operand| {
                if (localAddress(operand) != null) return true;
            }
            var edges = user.edges();
            while (edges.next()) |edge| {
                for (edge.args) |argument| {
                    const value = argument orelse continue;
                    if (localAddress(value) != null) return true;
                }
            }
        }
    }
    return false;
}
