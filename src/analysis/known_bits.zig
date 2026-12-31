const std = @import("std");
const ir = @import("../ir/mod.zig");

const Value = ir.Value;
const Function = ir.Function;

const max_depth = 8;
const max_visits = 96;

pub fn widthMask(bits: u16) u64 {
    if (bits >= 64) return std.math.maxInt(u64);
    return (@as(u64, 1) << @intCast(bits)) - 1;
}

pub fn constantOf(value: *const Value) ?u64 {
    if (value.op != .const_int or !value.ty.isInt() or value.ty.bits > 64) return null;
    var bytes: [8]u8 = @splat(0);
    const stored = value.extra.int_const;
    const used = @min(bytes.len, stored.len);
    @memcpy(bytes[0..used], stored[0..used]);
    return std.mem.readInt(u64, &bytes, .little) & widthMask(value.ty.bits);
}

fn highZeros(count: u16, bits: u16) u64 {
    if (count == 0) return 0;
    if (count >= bits) return widthMask(bits);
    return widthMask(bits) & ~widthMask(bits - count);
}

fn leadingZeros(zeros: u64, bits: u16) u16 {
    const unknown = ~zeros & widthMask(bits);
    return bits - @as(u16, 64 - @clz(unknown));
}

const Query = struct {
    func: ?*Function,
    visits: u32 = 0,

    // NOTE: predecessor lists must be current.
    fn zeros(self: *Query, value: *const Value, depth: u32) u64 {
        if (!value.ty.isInt() or value.ty.bits > 64) return 0;
        const bits = value.ty.bits;
        const mask = widthMask(bits);
        if (constantOf(value)) |number| return ~number & mask;
        if (depth >= max_depth or self.visits >= max_visits) return 0;
        self.visits += 1;

        return switch (value.op) {
            .and_ => self.operand(value, 0, depth) | self.operand(value, 1, depth),
            .or_, .xor => self.operand(value, 0, depth) & self.operand(value, 1, depth),
            .select => self.operand(value, 1, depth) & self.operand(value, 2, depth),
            .shl, .lshr, .ashr => self.shifted(value, depth),
            .zext => self.extended(value, depth, false),
            .sext => self.extended(value, depth, true),
            .trunc => self.operand(value, 0, depth) & mask,
            .udiv => highZeros(leadingZeros(self.operand(value, 0, depth), bits), bits),
            .urem => highZeros(@max(
                leadingZeros(self.operand(value, 0, depth), bits),
                leadingZeros(self.operand(value, 1, depth), bits),
            ), bits),
            .add => self.sum(value, depth),
            .param => self.incoming(value, depth),
            else => 0,
        };
    }

    fn operand(self: *Query, value: *const Value, index: usize, depth: u32) u64 {
        return self.zeros(value.operands[index], depth + 1);
    }

    fn shifted(self: *Query, value: *const Value, depth: u32) u64 {
        const bits = value.ty.bits;
        const known = self.operand(value, 0, depth);
        // NOTE: an arithmetic shift of a value with a clear sign bit is a logical one.
        if (value.op == .ashr and leadingZeros(known, bits) == 0) return 0;
        const amount = constantOf(value.operands[1]) orelse {
            return if (value.op == .shl) 0 else highZeros(leadingZeros(known, bits), bits);
        };
        if (amount >= bits) return 0;
        const count: u6 = @intCast(amount);
        if (value.op != .shl) return (known >> count) | highZeros(@intCast(amount), bits);
        return ((known << count) | widthMask(@intCast(amount))) & widthMask(bits);
    }

    fn extended(self: *Query, value: *const Value, depth: u32, signed: bool) u64 {
        const source = value.operands[0];
        if (!source.ty.isInt() or source.ty.bits > value.ty.bits) return 0;
        const known = self.operand(value, 0, depth);
        const sign = @as(u64, 1) << @intCast(source.ty.bits - 1);
        if (signed and known & sign == 0) return known;
        return known | (widthMask(value.ty.bits) & ~widthMask(source.ty.bits));
    }

    fn sum(self: *Query, value: *const Value, depth: u32) u64 {
        const bits = value.ty.bits;
        const lhs = self.operand(value, 0, depth);
        const rhs = self.operand(value, 1, depth);
        const high = @min(leadingZeros(lhs, bits), leadingZeros(rhs, bits));
        const low = @min(@ctz(~lhs), @ctz(~rhs));
        return highZeros(high -| 1, bits) | (widthMask(@intCast(@min(low, bits))));
    }

    fn incoming(self: *Query, value: *const Value, depth: u32) u64 {
        const func = self.func orelse return 0;
        const block = value.block orelse return 0;
        if (block == func.entry or block.preds.items.len == 0) return 0;

        var known = widthMask(value.ty.bits);
        for (block.preds.items) |pred| {
            const terminator = pred.block.last orelse return 0;
            const edge = func.edgePtr(terminator, pred.edge) orelse return 0;
            if (value.param_index >= edge.args.len) return 0;
            const argument = edge.args[value.param_index] orelse return 0;
            if (argument == value) continue;
            known &= self.zeros(argument, depth + 1);
            if (known == 0) break;
        }
        return known;
    }
};

pub fn knownZeros(func: *Function, value: *const Value) u64 {
    var query = Query{ .func = func };
    return query.zeros(value, 0);
}

// NOTE: assumes nothing of block parameters, so predecessor lists may be stale.
pub fn knownZerosWithinBlocks(value: *const Value) u64 {
    var query = Query{ .func = null };
    return query.zeros(value, 0);
}
