const std = @import("std");
const ir = @import("../ir/mod.zig");
const known_bits = @import("known_bits.zig");

const Value = ir.Value;
const Function = ir.Function;

const all = std.math.maxInt(u64);

// NOTE: a clear bit is one that no execution can observe. Only integers of up to 64 bits are tracked.
pub const DemandedBits = struct {
    bits: []u64,

    pub fn of(self: DemandedBits, value: *const Value) u64 {
        if (value.id >= self.bits.len) return all;
        return self.bits[value.id];
    }

    fn demand(self: DemandedBits, value: *const Value, wanted: u64) bool {
        if (value.id >= self.bits.len) return false;
        const next = self.bits[value.id] | wanted;
        if (next == self.bits[value.id]) return false;
        self.bits[value.id] = next;
        return true;
    }
};

fn isTracked(value: *const Value) bool {
    return value.ty.isInt() and value.ty.bits <= 64;
}

// NOTE: carries only move upwards, so a result needs nothing above its highest demanded bit.
fn upToHighest(wanted: u64) u64 {
    if (wanted == 0) return 0;
    return @as(u64, all) >> @intCast(@clz(wanted));
}

fn operandDemand(user: *const Value, index: usize, wanted: u64) u64 {
    if (!isTracked(user)) {
        if (user.op != .store or index != 1 or !isTracked(user.operands[1])) return all;
        return known_bits.widthMask(user.operands[1].ty.bits);
    }
    // NOTE: flags such as `nsw` make the upper bits of the operands matter.
    if (ir.flagsToBits(user.flags) != 0) return all;
    const inside = wanted & known_bits.widthMask(user.ty.bits);
    return switch (user.op) {
        .and_ => inside & (known_bits.constantOf(user.operands[1 - index]) orelse all),
        .or_, .xor => inside,
        .add, .sub, .mul => upToHighest(inside),
        .trunc, .zext => if (isTracked(user.operands[index])) inside else all,
        .select => if (index == 0) all else inside,
        .shl => blk: {
            const amount = known_bits.constantOf(user.operands[1]) orelse break :blk all;
            if (index != 0 or amount >= user.ty.bits) break :blk all;
            break :blk inside >> @intCast(amount);
        },
        else => all,
    };
}

pub fn compute(temp: std.mem.Allocator, func: *Function) std.mem.Allocator.Error!DemandedBits {
    var limit: usize = 0;
    for (func.values.items) |value| {
        limit = @max(limit, value.id + 1);
    }
    const bits = try temp.alloc(u64, limit);
    @memset(bits, 0);
    const demanded = DemandedBits{ .bits = bits };

    var changed = true;
    while (changed) {
        changed = false;
        for (func.blocks.items) |block| {
            var current = block.last;
            while (current) |user| : (current = user.prev) {
                const wanted = demanded.of(user);
                for (user.operands, 0..) |operand, index| {
                    if (demanded.demand(operand, operandDemand(user, index, wanted))) changed = true;
                }
                for (user.frame_state) |operand| {
                    if (demanded.demand(operand, all)) changed = true;
                }
                var edges = user.edges();
                while (edges.next()) |edge| {
                    for (edge.args) |maybe_arg| {
                        if (maybe_arg) |arg| {
                            if (demanded.demand(arg, all)) changed = true;
                        }
                    }
                }
            }
        }
    }
    return demanded;
}
