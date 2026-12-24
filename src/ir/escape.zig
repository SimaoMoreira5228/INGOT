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

fn escapes(derived: []const bool, user: *const Value) bool {
    for (user.operands, 0..) |operand, index| {
        if (derivesFrom(derived, operand) and !keepsAddressLocal(user, index)) return true;
    }
    for (user.frame_state) |operand| {
        if (derivesFrom(derived, operand)) return true;
    }
    return switch (user.extra) {
        .br => |edge| anyDerived(derived, edge.args),
        .brif => |branch| anyDerived(derived, branch.then_edge.args) or anyDerived(derived, branch.else_edge.args),
        else => false,
    };
}

// NOTE: a tail call releases the frame first, so no address of it may be reachable by the callee.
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
