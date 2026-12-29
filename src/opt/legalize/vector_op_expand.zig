const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const edit = @import("../../ir/edit.zig");
const Cursor = @import("cursor.zig").Cursor;

const Type = types.Type;
const Value = ir.Value;

pub const Error = error{Unsupported} || std.mem.Allocator.Error;

pub const Native = *const fn (features: ir.TargetFeatures, op: ir.VectorOp, operand: *const Type, result: *const Type) bool;

pub fn none(_: ir.TargetFeatures, _: ir.VectorOp, _: *const Type, _: *const Type) bool {
    return false;
}

pub fn run(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    module_features: ir.TargetFeatures,
    native: Native,
    avx2_native: Native,
) Error!void {
    for (module.functions.items) |func| {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const features: ir.TargetFeatures = @bitCast(module_features.bits() | func.features.bits());
        const supported = if (features.avx2) avx2_native else native;

        var work: std.ArrayList(*Value) = .empty;
        for (func.blocks.items) |block| {
            var next = block.first;
            while (next) |value| : (next = value.next) {
                if (value.op != .vector_op) continue;
                if (supported(features, value.extra.vector.op, value.operands[0].ty, value.ty)) continue;
                try work.append(arena, value);
            }
        }
        if (work.items.len == 0) continue;

        var forwards: ir.Forwarding = .{};
        for (work.items) |value| {
            var expansion = Expansion{
                .cursor = .{ .func = func, .block = value.block.?, .before = value, .loc = value.source_loc },
                .value = value,
                .a = forwards.resolve(value.operands[0]),
                .b = forwards.resolve(value.operands[value.operands.len - 1]),
                .op = value.extra.vector.op,
                .imm = value.extra.vector.imm,
                .supported = supported,
                .features = features,
            };
            try forwards.put(arena, value, try expansion.expand());
        }
        forwards.apply(func);
        for (work.items) |value| edit.removeInstruction(value.block.?, value);
        edit.compactValues(func);
    }
}

const Expansion = struct {
    cursor: Cursor,
    value: *Value,
    a: *Value,
    b: *Value,
    op: ir.VectorOp,
    imm: u8,
    supported: Native,
    features: ir.TargetFeatures,

    fn emit(self: *Expansion, op: ir.Op, ty: *const Type, operands: []const *Value, extra: ir.Extra) Error!*Value {
        const made = try self.cursor.emit(op, ty, operands, extra);
        made.secret = self.value.secret;
        return made;
    }

    fn int(self: *Expansion, bits: u32) Error!*const Type {
        return self.cursor.ctx().typeInt(bits) catch return error.OutOfMemory;
    }

    fn number(self: *Expansion, ty: *const Type, value: u64) Error!*Value {
        return self.cursor.constant(ty, value);
    }

    fn signed(self: *Expansion, ty: *const Type, value: i64) Error!*Value {
        return self.number(ty, @bitCast(value));
    }

    fn binary(self: *Expansion, op: ir.Op, x: *Value, y: *Value) Error!*Value {
        return self.emit(op, x.ty, &.{ x, y }, .none);
    }

    fn cast(self: *Expansion, op: ir.Op, x: *Value, to: *const Type) Error!*Value {
        if (x.ty == to) return x;
        return self.emit(op, to, &.{x}, .none);
    }

    fn compare(self: *Expansion, op: ir.Op, order: ir.CmpPred, x: *Value, y: *Value) Error!*Value {
        return self.emit(op, try self.int(1), &.{ x, y }, .{ .cmp = order });
    }

    fn pick(self: *Expansion, condition: *Value, yes: *Value, no: *Value) Error!*Value {
        return self.emit(.select, yes.ty, &.{ condition, yes, no }, .none);
    }

    fn lesser(self: *Expansion, order: ir.CmpPred, x: *Value, y: *Value) Error!*Value {
        return self.pick(try self.compare(.icmp, order, x, y), x, y);
    }

    fn lane(self: *Expansion, vector: *Value, index: usize) Error!*Value {
        const extra: ir.Extra = .{ .extract_index = @intCast(index) };
        return self.emit(.extract, vector.ty.elem.?, &.{vector}, extra);
    }

    fn assemble(self: *Expansion, lanes: []const *Value) Error!*Value {
        var result = try self.emit(.splat, self.value.ty, &.{lanes[0]}, .none);
        for (lanes[1..], 1..) |scalar, index| {
            const extra: ir.Extra = .{ .insert_lane = @intCast(index) };
            result = try self.emit(.insert, self.value.ty, &.{ result, scalar }, extra);
        }
        return result;
    }

    fn expand(self: *Expansion) Error!*Value {
        switch (self.op) {
            .move_mask => return self.moveMask(),
            .test_zero, .test_carry => return self.testBits(),
            // NOTE: a processor with the narrow instruction need not have the wide one.
            .clmul => if (self.value.ty.lanes == 4) {
                const half = self.cursor.ctx().typeVector(2, self.value.ty.elem.?, false) catch return error.Unsupported;
                if (self.supported(self.features, .clmul, half, half)) return self.carrylessHalves(half);
            },
            else => {},
        }

        const lanes = try self.cursor.ctx().alloc.alloc(*Value, self.value.ty.lanes);
        for (lanes, 0..) |*out, index| out.* = try self.laneResult(index);
        return self.assemble(lanes);
    }

    fn laneBits(self: *Expansion, vector: *Value, index: usize) Error!*Value {
        const scalar = try self.lane(vector, index);
        if (!scalar.ty.isFloat()) return scalar;
        return self.cast(.bitcast, scalar, try self.int(scalar.ty.bits));
    }

    fn moveMask(self: *Expansion) Error!*Value {
        const ty = self.value.ty;
        var mask = try self.number(ty, 0);
        for (0..self.a.ty.lanes) |index| {
            var bit = try self.laneBits(self.a, index);
            bit = try self.binary(.lshr, bit, try self.number(bit.ty, bit.ty.bits - 1));
            if (bit.ty.bits != ty.bits) bit = try self.cast(if (bit.ty.bits < ty.bits) .zext else .trunc, bit, ty);
            bit = try self.binary(.shl, bit, try self.number(ty, index));
            mask = try self.binary(.or_, mask, bit);
        }
        return mask;
    }

    fn testBits(self: *Expansion) Error!*Value {
        const elem = try self.int(self.a.ty.elem.?.bits);
        var seen = try self.number(elem, 0);
        for (0..self.a.ty.lanes) |index| {
            var x = try self.laneBits(self.a, index);
            if (self.op == .test_carry) x = try self.binary(.xor, x, try self.signed(elem, -1));
            const both = try self.binary(.and_, x, try self.laneBits(self.b, index));
            seen = try self.binary(.or_, seen, both);
        }
        const clear = try self.compare(.icmp, .eq, seen, try self.number(elem, 0));
        return self.cast(.zext, clear, self.value.ty);
    }

    fn indexed(self: *Expansion, vector: *Value, base: usize, index: *Value) Error!*Value {
        const ctx = self.cursor.ctx();
        const pointer = ctx.typePtr(0) catch return error.OutOfMemory;
        const nothing = ctx.typeVoid() catch return error.OutOfMemory;
        const elem = vector.ty.elem.?;
        const word = try self.int(64);

        const slot = try self.emit(.alloca, pointer, &.{}, .{ .alloca = .{ .elem_ty = vector.ty, .alignment = 16 } });
        _ = try self.emit(.store, nothing, &.{ slot, vector }, .{ .memory = .{} });

        var at = try self.cast(.zext, index, word);
        at = try self.binary(.add, at, try self.number(word, base));
        at = try self.binary(.mul, at, try self.number(word, elem.sizeBytes()));
        const address = try self.emit(.ptradd, pointer, &.{ slot, at }, .none);
        return self.emit(.load, elem, &.{address}, .{ .memory = .{} });
    }

    fn widened(self: *Expansion, vector: *Value, index: usize, sign: bool, bits: u32) Error!*Value {
        return self.cast(if (sign) .sext else .zext, try self.lane(vector, index), try self.int(bits));
    }

    fn clamped(self: *Expansion, wide: *Value, sign: bool, bits: u16) Error!*Value {
        const one: i64 = 1;
        const shift: u6 = @intCast(if (sign) bits - 1 else bits);
        const high = try self.signed(wide.ty, (one << shift) - 1);
        const low = try self.signed(wide.ty, if (sign) -(one << shift) else 0);
        const capped = try self.lesser(.slt, wide, high);
        const floored = try self.lesser(.sgt, capped, low);
        return self.cast(.trunc, floored, try self.int(bits));
    }

    fn saturating(self: *Expansion, index: usize) Error!*Value {
        const bits = self.a.ty.elem.?.bits;
        const sign = self.op == .add_sat_s or self.op == .sub_sat_s;
        const x = try self.widened(self.a, index, sign, 32);
        const y = try self.widened(self.b, index, sign, 32);
        const adding = self.op == .add_sat_s or self.op == .add_sat_u;
        return self.clamped(try self.binary(if (adding) .add else .sub, x, y), sign, bits);
    }

    fn halved(self: *Expansion, index: usize) Error!*Value {
        const sign = self.op == .mul_high_s or self.op == .mul_round_s;
        const x = try self.widened(self.a, index, sign, 32);
        const y = try self.widened(self.b, index, sign, 32);
        const ty = x.ty;
        if (self.op == .avg_u) {
            var sum = try self.binary(.add, x, y);
            sum = try self.binary(.add, sum, try self.number(ty, 1));
            sum = try self.binary(.lshr, sum, try self.number(ty, 1));
            return self.cast(.trunc, sum, try self.int(self.a.ty.elem.?.bits));
        }

        var product = try self.binary(.mul, x, y);
        if (self.op == .mul_round_s) {
            product = try self.binary(.ashr, product, try self.number(ty, 14));
            product = try self.binary(.add, product, try self.number(ty, 1));
            product = try self.binary(.ashr, product, try self.number(ty, 1));
        } else {
            product = try self.binary(.lshr, product, try self.number(ty, 16));
        }
        return self.cast(.trunc, product, try self.int(16));
    }

    // NOTE: shifts and xors, one step for each bit of the second factor.
    fn carryless(self: *Expansion, index: usize) Error!*Value {
        const x = try self.lane(self.a, index & ~@as(usize, 1));
        const y = try self.lane(self.b, index & ~@as(usize, 1));
        const upper = index & 1 != 0;
        const zero = try self.number(x.ty, 0);
        var product = zero;
        for (@intFromBool(upper)..64) |bit| {
            const chosen = try self.binary(.and_, try self.binary(.lshr, y, try self.number(y.ty, bit)), try self.number(y.ty, 1));
            const mask = try self.binary(.sub, zero, chosen);
            const moved = if (upper)
                try self.binary(.lshr, x, try self.number(x.ty, 64 - bit))
            else
                try self.binary(.shl, x, try self.number(x.ty, bit));
            product = try self.binary(.xor, product, try self.binary(.and_, moved, mask));
        }
        return product;
    }

    fn carrylessHalves(self: *Expansion, half: *const Type) Error!*Value {
        var products: [2]*Value = undefined;
        for (&products, 0..) |*product, side| {
            const picked: []const u32 = if (side == 0) &.{ 0, 1 } else &.{ 2, 3 };
            const a = try self.shuffled(half, self.a, self.a, picked);
            const b = try self.shuffled(half, self.b, self.b, picked);
            product.* = try self.emit(.vector_op, half, &.{ a, b }, .{ .vector = .{ .op = .clmul, .imm = 0 } });
        }
        return self.shuffled(self.value.ty, products[0], products[1], &.{ 0, 1, 2, 3 });
    }

    fn shuffled(self: *Expansion, ty: *const Type, a: *Value, b: *Value, picked: []const u32) Error!*Value {
        const lanes = try self.cursor.ctx().alloc.dupe(u32, picked);
        return self.emit(.shuffle, ty, &.{ a, b }, .{ .shuffle = lanes });
    }

    fn signOf(self: *Expansion, index: usize) Error!*Value {
        const x = try self.lane(self.a, index);
        const y = try self.lane(self.b, index);
        const zero = try self.number(x.ty, 0);
        const negated = try self.binary(.sub, zero, x);
        const kept = try self.pick(try self.compare(.icmp, .eq, y, zero), zero, x);
        return self.pick(try self.compare(.icmp, .slt, y, zero), negated, kept);
    }

    // NOTE: IR shifts wrap the amount, where these clear the lane or fill it with the sign.
    fn shifted(self: *Expansion, x: *Value, count: *Value) Error!*Value {
        const width = try self.number(count.ty, x.ty.bits);
        const inside = try self.compare(.icmp, .ult, count, width);
        const last = try self.number(count.ty, x.ty.bits - 1);
        var amount = try self.pick(inside, count, last);
        if (amount.ty.bits != x.ty.bits) {
            amount = try self.cast(if (amount.ty.bits > x.ty.bits) .trunc else .zext, amount, x.ty);
        }

        const op: ir.Op = switch (self.op) {
            .shl_each, .shl_all => .shl,
            .lshr_each, .lshr_all => .lshr,
            else => .ashr,
        };
        const moved = try self.binary(op, x, amount);
        if (op == .ashr) return moved;
        return self.pick(inside, moved, try self.number(x.ty, 0));
    }

    fn call(self: *Expansion, name: []const u8, x: *Value) Error!*Value {
        return self.emit(.call, x.ty, &.{x}, .{ .call = .{ .callee = .{ .symbol = name } } });
    }

    fn mathCall(self: *Expansion, x: *Value) Error!*Value {
        const single = x.ty.bits == 32;
        const name: []const u8 = if (self.op == .sqrt)
            (if (single) "sqrtf" else "sqrt")
        else switch (self.imm) {
            0 => if (single) "nearbyintf" else "nearbyint",
            1 => if (single) "floorf" else "floor",
            2 => if (single) "ceilf" else "ceil",
            else => if (single) "truncf" else "trunc",
        };
        return self.call(name, x);
    }

    fn floatConstant(self: *Expansion, ty: *const Type, value: f64) Error!*Value {
        const bits: u64 = if (ty.bits == 32) @as(u32, @bitCast(@as(f32, @floatCast(value)))) else @bitCast(value);
        return self.emit(.const_float, ty, &.{}, .{ .float_const = bits });
    }

    fn converted(self: *Expansion, index: usize) Error!*Value {
        const x = try self.lane(self.a, index);
        const to = self.value.ty.elem.?;
        if (x.ty.isInt()) return self.cast(.sitofp, x, to);
        if (to.isFloat()) return self.cast(if (to.bits > x.ty.bits) .fpext else .fptrunc, x, to);

        const whole = if (self.op == .convert_trunc)
            x
        else
            try self.call(if (x.ty.bits == 32) "nearbyintf" else "nearbyint", x);
        const low = try self.compare(.fcmp, .oge, whole, try self.floatConstant(x.ty, -2147483648.0));
        const high = try self.compare(.fcmp, .olt, whole, try self.floatConstant(x.ty, 2147483648.0));
        const inside = try self.binary(.and_, low, high);
        const safe = try self.pick(inside, whole, try self.floatConstant(x.ty, 0));
        const made = try self.cast(.fptosi, safe, to);
        return self.pick(inside, made, try self.number(to, 0x80000000));
    }

    fn predicate(self: *Expansion, x: *Value, y: *Value) Error!*Value {
        const Test = struct { ir.CmpPred, bool };
        const table = [_]Test{
            .{ .oeq, false }, .{ .olt, false }, .{ .ole, false }, .{ .uno, false },
            .{ .oeq, true },  .{ .olt, true },  .{ .ole, true },  .{ .ord, false },
            .{ .one, true },  .{ .oge, true },  .{ .ogt, true },  .{ .oeq, false },
            .{ .one, false }, .{ .oge, false }, .{ .ogt, false }, .{ .oeq, false },
        };
        const chosen = self.imm & 15;
        const one = try self.int(1);
        if (chosen == 11) return self.number(one, 0);
        if (chosen == 15) return self.number(one, 1);

        const made = try self.compare(.fcmp, table[chosen][0], x, y);
        if (!table[chosen][1]) return made;
        return self.binary(.xor, made, try self.number(one, 1));
    }

    fn packed_(self: *Expansion, index: usize) Error!*Value {
        const bits = self.value.ty.elem.?.bits;
        const in_lane: usize = 128 / @as(usize, self.a.ty.elem.?.bits);
        const base = index / (in_lane * 2) * in_lane;
        const within = index % (in_lane * 2);
        const source = if (within < in_lane) self.a else self.b;
        const x = try self.widened(source, base + within % in_lane, true, 64);
        return self.clamped(x, self.op == .pack_s, bits);
    }

    fn pairProduct(self: *Expansion, index: usize, first_signed: bool, second_signed: bool, bits: u32) Error!*Value {
        const x = try self.widened(self.a, index, first_signed, bits);
        const y = try self.widened(self.b, index, second_signed, bits);
        return self.binary(.mul, x, y);
    }

    fn absoluteDifference(self: *Expansion, index: usize) Error!*Value {
        const word = try self.int(64);
        var sum = try self.number(word, 0);
        for (8 * index..8 * index + 8) |at| {
            const x = try self.widened(self.a, at, false, 64);
            const y = try self.widened(self.b, at, false, 64);
            const forward = try self.binary(.sub, x, y);
            const backward = try self.binary(.sub, y, x);
            const distance = try self.pick(try self.compare(.icmp, .ugt, x, y), forward, backward);
            sum = try self.binary(.add, sum, distance);
        }
        return sum;
    }

    fn laneResult(self: *Expansion, index: usize) Error!*Value {
        const out = self.value.ty.elem.?;
        switch (self.op) {
            .add_sat_s, .add_sat_u, .sub_sat_s, .sub_sat_u => return self.saturating(index),
            .avg_u, .mul_high_s, .mul_high_u, .mul_round_s => return self.halved(index),
            .min_s, .min_u, .max_s, .max_u => {
                const order: ir.CmpPred = switch (self.op) {
                    .min_s => .slt,
                    .min_u => .ult,
                    .max_s => .sgt,
                    else => .ugt,
                };
                return self.lesser(order, try self.lane(self.a, index), try self.lane(self.b, index));
            },
            .fmin, .fmax => {
                const x = try self.lane(self.a, index);
                const y = try self.lane(self.b, index);
                const order: ir.CmpPred = if (self.op == .fmin) .olt else .ogt;
                return self.pick(try self.compare(.fcmp, order, x, y), x, y);
            },
            .sign => return self.signOf(index),
            .abs => {
                const x = try self.lane(self.a, index);
                const zero = try self.number(x.ty, 0);
                const negative = try self.compare(.icmp, .slt, x, zero);
                return self.pick(negative, try self.binary(.sub, zero, x), x);
            },
            .shuffle_bytes => {
                const chosen = try self.lane(self.b, index);
                const low = try self.binary(.and_, chosen, try self.number(chosen.ty, 15));
                const taken = try self.indexed(self.a, index & ~@as(usize, 15), low);
                const zero = try self.number(chosen.ty, 0);
                const cleared = try self.compare(.icmp, .slt, chosen, zero);
                return self.pick(cleared, zero, taken);
            },
            .clmul => return self.carryless(index),
            .permute => {
                const chosen = try self.lane(self.b, index);
                const mask = try self.number(chosen.ty, self.value.ty.lanes - 1);
                return self.indexed(self.a, 0, try self.binary(.and_, chosen, mask));
            },
            .shl_each, .lshr_each, .ashr_each => {
                return self.shifted(try self.lane(self.a, index), try self.lane(self.b, index));
            },
            .shl_all, .lshr_all, .ashr_all => return self.shifted(try self.lane(self.a, index), self.b),
            .sqrt, .round => return self.mathCall(try self.lane(self.a, index)),
            .pack_s, .pack_u => return self.packed_(index),
            .mul_add_words, .mul_add_bytes => {
                const bytes = self.op == .mul_add_bytes;
                const first = try self.pairProduct(2 * index, !bytes, true, 32);
                const second = try self.pairProduct(2 * index + 1, !bytes, true, 32);
                const sum = try self.binary(.add, first, second);
                return if (bytes) self.clamped(sum, true, 16) else sum;
            },
            .mul_even_s, .mul_even_u => {
                const sign = self.op == .mul_even_s;
                return self.pairProduct(2 * index, sign, sign, 64);
            },
            .sum_abs_diff => return self.absoluteDifference(index),
            .extend_s => return self.cast(.sext, try self.lane(self.a, index), out),
            .extend_u => return self.cast(.zext, try self.lane(self.a, index), out),
            .convert, .convert_trunc => return self.converted(index),
            .fcompare => {
                const holds = try self.predicate(try self.lane(self.a, index), try self.lane(self.b, index));
                return self.cast(.sext, holds, out);
            },
            .move_mask, .test_zero, .test_carry => unreachable,
        }
    }
};
