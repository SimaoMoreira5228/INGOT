const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const gf2 = @import("gf2.zig");
const pattern = @import("pattern.zig");
const Input = @import("evaluate.zig").Input;

const Value = ir.Value;
const Type = ir.Type;
const Word = gf2.Word;
const Builder = pattern.Builder;

const max_index_bits = 64;

// NOTE: `(input << shift) & mask`, shifting right if `shift` is negative.
const Term = struct {
    input: u8,
    shift: i8,
    mask: u64,
};

// NOTE: an affine function as direct shifts of the inputs and lookups indexed by XORs of input bits.
pub const Plan = struct {
    width: u16,
    constant: u64,
    shifts: std.ArrayList(Term) = .empty,
    index: std.ArrayList(Term) = .empty,
    columns: [max_index_bits]u64 = undefined,
    index_bits: u8 = 0,

    pub fn elementBytes(self: *const Plan) u8 {
        var used = self.constant;
        for (self.columns[0..self.index_bits]) |column| {
            used |= column;
        }
        const bits = 64 - @as(u16, @clz(used));
        return @intCast(std.math.ceilPowerOfTwoAssert(u16, @max(bits, 8)) / 8);
    }

    fn chunkCount(self: *const Plan) u8 {
        return (self.index_bits + 7) / 8;
    }

    fn chunkBits(self: *const Plan, chunk: u8) u4 {
        return @intCast(@min(8, self.index_bits - chunk * 8));
    }

    pub fn tableBytes(self: *const Plan) usize {
        var total: usize = 0;
        for (0..self.chunkCount()) |chunk| {
            total += (@as(usize, 1) << self.chunkBits(@intCast(chunk))) * self.elementBytes();
        }
        return total;
    }

    // NOTE: a rough count of the instructions `emit` creates.
    pub fn cost(self: *const Plan) usize {
        return 3 * self.shifts.items.len + 3 * self.index.items.len + 6 * @as(usize, self.chunkCount());
    }
};

fn addTerm(temp: std.mem.Allocator, terms: *std.ArrayList(Term), input: u8, shift: i8, mask: u64) !void {
    for (terms.items) |*term| {
        if (term.input != input or term.shift != shift) continue;
        term.mask |= mask;
        return;
    }
    try terms.append(temp, .{ .input = input, .shift = shift, .mask = mask });
}

fn isShared(word: Word, input_bit: usize) bool {
    for (word.columns, 0..) |column, other| {
        if (other != input_bit and column == word.columns[input_bit]) return true;
    }
    return false;
}

// NOTE: null if the function needs a wider index than is supported.
pub fn plan(temp: std.mem.Allocator, word: Word, width: u16, inputs: []const Input) !?Plan {
    var result = Plan{ .width = width, .constant = word.constant };

    var direct: std.ArrayList(Term) = .empty;
    for (inputs, 0..) |input, input_index| {
        for (0..input.width) |bit| {
            const position = input.first + bit;
            const column = word.columns[position];
            if (@popCount(column) != 1 or isShared(word, position)) continue;
            const shift = @as(i8, @intCast(@ctz(column))) - @as(i8, @intCast(bit));
            try addTerm(temp, &direct, @intCast(input_index), shift, column);
        }
    }

    var direct_bits: u128 = 0;
    for (direct.items) |term| {
        if (@popCount(term.mask) < 2) continue;
        try result.shifts.append(temp, term);
    }
    for (word.columns, 0..) |column, position| {
        if (@popCount(column) != 1 or isShared(word, position)) continue;
        const input = inputOf(inputs, position);
        const bit = position - inputs[input].first;
        const shift = @as(i8, @intCast(@ctz(column))) - @as(i8, @intCast(bit));
        for (result.shifts.items) |term| {
            if (term.input != input or term.shift != shift) continue;
            direct_bits |= @as(u128, 1) << @intCast(position);
        }
    }

    // NOTE: the input with the most table bits goes first, so that its bits land on consecutive index bits.
    const order = try temp.alloc(u8, inputs.len);
    const weights = try temp.alloc(u8, inputs.len);
    for (inputs, 0..) |input, input_index| {
        order[input_index] = @intCast(input_index);
        weights[input_index] = 0;
        for (input.first..input.first + input.width) |position| {
            if (word.columns[position] == 0) continue;
            if ((direct_bits >> @intCast(position)) & 1 != 0) continue;
            weights[input_index] += 1;
        }
    }
    std.mem.sort(u8, order, weights, heavierFirst);

    for (order) |input_index| {
        const input = inputs[input_index];
        for (0..input.width) |bit| {
            const position = input.first + bit;
            const column = word.columns[position];
            if (column == 0 or (direct_bits >> @intCast(position)) & 1 != 0) continue;

            const used = result.columns[0..result.index_bits];
            const index_bit = std.mem.findScalar(u64, used, column) orelse blk: {
                if (result.index_bits == max_index_bits) return null;
                result.columns[result.index_bits] = column;
                result.index_bits += 1;
                break :blk result.index_bits - 1;
            };
            const shift = @as(i8, @intCast(index_bit)) - @as(i8, @intCast(bit));
            try addTerm(temp, &result.index, input_index, shift, @as(u64, 1) << @intCast(index_bit));
        }
    }
    return result;
}

fn heavierFirst(weights: []u8, a: u8, b: u8) bool {
    return weights[a] > weights[b];
}

fn inputOf(inputs: []const Input, position: usize) u8 {
    for (inputs, 0..) |input, index| {
        if (position >= input.first and position < input.first + input.width) return @intCast(index);
    }
    unreachable;
}

pub const Emitter = struct {
    builder: Builder,
    inputs: []const Input,
    loc: ?ir.SourceLoc,

    pub fn emit(self: *Emitter, temp: std.mem.Allocator, planned: *const Plan, ty: *const Type) !?*Value {
        var result: ?*Value = null;
        var constant = planned.constant;

        if (planned.index_bits != 0) {
            const table = (try self.lookup(temp, planned)) orelse return null;
            result = try self.convert(table, ty);
            constant = 0;
        }
        for (planned.shifts.items) |term| {
            const shifted = try self.shift(term, ty);
            const masked = try self.mask(shifted.value, shifted.possible, term.mask);
            result = try self.combine(result, masked);
        }
        if (result == null) return try self.builder.constant(ty, constant, self.loc);
        if (constant == 0) return result;
        const value = try self.builder.constant(ty, constant, self.loc);
        return try self.combine(result, value);
    }

    fn combine(self: *Emitter, left: ?*Value, right: *Value) !*Value {
        const value = left orelse return right;
        return self.builder.binary(.xor, value.ty, value, right, self.loc);
    }

    fn convert(self: *Emitter, value: *Value, ty: *const Type) !*Value {
        if (value.ty.bits == ty.bits) return value;
        const op: ir.Op = if (value.ty.bits < ty.bits) .zext else .trunc;
        return self.builder.emit(op, ty, &.{value}, .none, self.loc);
    }

    const Shifted = struct {
        value: *Value,
        // NOTE: the bits that may be set.
        possible: u64,
    };

    fn shift(self: *Emitter, term: Term, ty: *const Type) !Shifted {
        var value = self.inputs[term.input].value;
        var possible = pattern.widthMask(value.ty.bits);
        if (term.shift < 0) {
            const amount: u6 = @intCast(-@as(i16, term.shift));
            const count = try self.builder.constant(value.ty, amount, self.loc);
            value = try self.builder.binary(.lshr, value.ty, value, count, self.loc);
            possible >>= amount;
        }
        value = try self.convert(value, ty);
        possible &= pattern.widthMask(ty.bits);
        if (term.shift > 0) {
            const amount: u6 = @intCast(term.shift);
            const count = try self.builder.constant(ty, amount, self.loc);
            value = try self.builder.binary(.shl, ty, value, count, self.loc);
            possible = (possible << amount) & pattern.widthMask(ty.bits);
        }
        return .{ .value = value, .possible = possible };
    }

    fn mask(self: *Emitter, value: *Value, possible: u64, wanted: u64) !*Value {
        if (possible & ~wanted == 0) return value;
        const constant = try self.builder.constant(value.ty, wanted, self.loc);
        return self.builder.binary(.and_, value.ty, value, constant, self.loc);
    }

    // NOTE: terms with the same mask are XORed before it is applied once.
    fn buildIndex(self: *Emitter, temp: std.mem.Allocator, planned: *const Plan, ty: *const Type) !*Value {
        const terms = planned.index.items;
        const done = try temp.alloc(bool, terms.len);
        @memset(done, false);

        var result: ?*Value = null;
        for (terms, 0..) |term, first| {
            if (done[first]) continue;
            var group: ?*Value = null;
            var possible: u64 = 0;
            for (terms[first..], first..) |other, other_index| {
                if (other.mask != term.mask) continue;
                const shifted = try self.shift(other, ty);
                group = try self.combine(group, shifted.value);
                possible |= shifted.possible;
                done[other_index] = true;
            }
            const masked = try self.mask(group.?, possible, term.mask);
            result = try self.combine(result, masked);
        }
        return result.?;
    }

    fn lookup(self: *Emitter, temp: std.mem.Allocator, planned: *const Plan) !?*Value {
        const func = self.builder.func;
        const ctx = func.module.ctx;
        const element_bytes = planned.elementBytes();
        const element_ty = try pattern.intType(func, @as(u16, element_bytes) * 8);
        const index_ty = try pattern.intType(func, if (planned.index_bits > 32) 64 else 32);
        const i64_ty = try pattern.intType(func, 64);
        const ptr_ty = ctx.typePtr(0) catch return error.OutOfMemory;
        const index = try self.buildIndex(temp, planned, index_ty);

        var result: ?*Value = null;
        for (0..planned.chunkCount()) |chunk_index| {
            const chunk: u8 = @intCast(chunk_index);
            const global = (try tableFor(temp, func, planned, chunk)) orelse return null;

            var byte = index;
            if (chunk != 0) {
                const count = try self.builder.constant(index_ty, @as(u64, chunk) * 8, self.loc);
                byte = try self.builder.binary(.lshr, index_ty, byte, count, self.loc);
            }
            if (chunk + 1 != planned.chunkCount()) {
                const low = try self.builder.constant(index_ty, 0xff, self.loc);
                byte = try self.builder.binary(.and_, index_ty, byte, low, self.loc);
            }

            var offset = try self.convert(byte, i64_ty);
            if (element_bytes > 1) {
                const scale = try self.builder.constant(i64_ty, std.math.log2_int(u8, element_bytes), self.loc);
                offset = try self.builder.binary(.shl, i64_ty, offset, scale, self.loc);
            }
            const base = try self.builder.emit(.global_addr, ptr_ty, &.{}, .{ .global = global }, self.loc);
            const address = try self.builder.emit(.ptradd, ptr_ty, &.{ base, offset }, .none, self.loc);
            const info = ir.MemoryInfo{
                .alignment = element_bytes,
                .volatile_ = false,
                .alias_class = 0,
                .scope = 0,
                .scope_kind = .none,
            };
            const loaded = try self.builder.emit(.load, element_ty, &.{address}, .{ .memory = info }, self.loc);
            result = try self.combine(result, loaded);
        }
        return result;
    }

    // NOTE: the constant part is folded into the first table.
    fn tableFor(temp: std.mem.Allocator, func: *ir.Function, planned: *const Plan, chunk: u8) !?*ir.Global {
        const element_bytes: usize = planned.elementBytes();
        const columns = planned.columns[@as(usize, chunk) * 8 ..][0..planned.chunkBits(chunk)];
        const table = try temp.alloc(u8, (@as(usize, 1) << planned.chunkBits(chunk)) * element_bytes);

        for (0..table.len / element_bytes) |entry| {
            var value: u64 = if (chunk == 0) planned.constant else 0;
            for (columns, 0..) |column, bit| {
                if ((entry >> @intCast(bit)) & 1 != 0) value ^= column;
            }
            for (0..element_bytes) |byte| {
                table[entry * element_bytes + byte] = @truncate(value >> @intCast(byte * 8));
            }
        }

        const module = func.module;
        const i8_ty = try pattern.intType(func, 8);
        const table_ty = module.ctx.typeVector(@intCast(table.len), i8_ty, false) catch return error.OutOfMemory;
        const hash = std.hash.Wyhash.hash(element_bytes, table);
        const name = try std.fmt.allocPrint(temp, "__ingot_table_{x}", .{hash});

        if (module.global_map.get(name)) |existing| {
            if (!existing.is_const or existing.is_extern or existing.linkage != .local) return null;
            if (existing.alignment != element_bytes or !existing.ty.eql(table_ty)) return null;
            const init = existing.init orelse return null;
            return if (std.mem.eql(u8, init, table)) existing else null;
        }

        const global = module.createGlobal(name, table_ty, false) catch return error.OutOfMemory;
        global.is_const = true;
        global.linkage = .local;
        global.alignment = @intCast(element_bytes);
        global.init = module.ctx.alloc.dupe(u8, table) catch return error.OutOfMemory;
        return global;
    }
};
