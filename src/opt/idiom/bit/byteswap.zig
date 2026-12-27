const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const edit = @import("../../../ir/edit.zig");
const loop_legality = @import("../../../vec/loop/legality.zig");
const pattern = @import("pattern.zig");

const Value = ir.Value;
const Function = ir.Function;
const Builder = pattern.Builder;

const SwapTerm = struct {
    source: *Value,
    src_mask: u64,
    delta: i32,
};

fn analyzeTerm(value: *Value, width: u16, full_mask: u64, depth: usize) ?SwapTerm {
    if (depth > 32) return null;
    if (!value.ty.isInt() or value.ty.bits != width) return null;
    if (!loop_legality.cleanValue(value) or ir.flagsToBits(value.flags) != 0) return null;
    switch (value.op) {
        .and_ => {
            if (value.operands.len != 2) return null;
            var other: *Value = undefined;
            var mask_value: *Value = undefined;
            if (value.operands[1].op == .const_int) {
                other = value.operands[0];
                mask_value = value.operands[1];
            } else if (value.operands[0].op == .const_int) {
                other = value.operands[1];
                mask_value = value.operands[0];
            } else return null;
            if (!mask_value.ty.eql(value.ty)) return null;
            const mask_u = pattern.constU64(mask_value) orelse return null;
            var term = analyzeTerm(other, width, full_mask, depth + 1) orelse return null;
            const wanted = mask_u & full_mask;
            var kept: u64 = 0;
            var bit: u16 = 0;
            while (bit < width) : (bit += 1) {
                const source_bit: u64 = @as(u64, 1) << @intCast(bit);
                if ((term.src_mask & source_bit) == 0) continue;
                const dest = @as(i32, bit) + term.delta;
                if (dest < 0 or dest >= width) continue;
                const dest_bit: u64 = @as(u64, 1) << @intCast(@as(u16, @intCast(dest)));
                if ((wanted & dest_bit) != 0) kept |= source_bit;
            }
            if (kept == 0) return null;
            term.src_mask = kept;
            return term;
        },
        .shl, .lshr => {
            if (value.operands.len != 2) return null;
            if (!value.operands[1].ty.isInt() or !value.operands[1].ty.eql(value.ty)) return null;
            const amount_u = pattern.constU64(value.operands[1]) orelse return null;
            if (amount_u >= width) return null;
            const amount: i32 = @intCast(amount_u);
            var term = analyzeTerm(value.operands[0], width, full_mask, depth + 1) orelse return null;
            const shift: i32 = if (value.op == .shl) amount else -amount;
            var kept: u64 = 0;
            var bit: u16 = 0;
            while (bit < width) : (bit += 1) {
                const source_bit: u64 = @as(u64, 1) << @intCast(bit);
                if ((term.src_mask & source_bit) == 0) continue;
                const dest = @as(i32, bit) + term.delta + shift;
                if (dest < 0 or dest >= width) continue;
                kept |= source_bit;
            }
            if (kept == 0) return null;
            term.src_mask = kept;
            term.delta += shift;
            return term;
        },
        .const_int, .const_float, .const_null => return null,
        else => return .{ .source = value, .src_mask = full_mask, .delta = 0 },
    }
}

fn flattenOr(value: *Value, width: u16, terms: *[16]*Value, count: *usize, depth: usize) bool {
    if (depth > 32) return false;
    if (!value.ty.isInt() or value.ty.bits != width) return false;
    if (!loop_legality.cleanValue(value) or ir.flagsToBits(value.flags) != 0) return false;
    if (value.op == .or_ and value.operands.len == 2) {
        return flattenOr(value.operands[0], width, terms, count, depth + 1) and
            flattenOr(value.operands[1], width, terms, count, depth + 1);
    }
    if (count.* >= terms.len) return false;
    terms[count.*] = value;
    count.* += 1;
    return true;
}

fn detectByteSwap(root: *Value) ?*Value {
    if (root.op != .or_) return null;
    if (!root.ty.isInt()) return null;
    const width = root.ty.bits;
    if (width != 16 and width != 32 and width != 64) return null;
    if (!loop_legality.cleanValue(root) or ir.flagsToBits(root.flags) != 0) return null;
    if (root.operands.len != 2) return null;
    const full_mask = pattern.widthMask(width);
    var terms: [16]*Value = undefined;
    var term_count: usize = 0;
    if (!flattenOr(root, width, &terms, &term_count, 0)) return null;
    if (term_count < 2) return null;

    var source: ?*Value = null;
    var covered_src: u64 = 0;
    var covered_dst: u64 = 0;
    const bytes: u16 = width / 8;
    for (terms[0..term_count]) |leaf| {
        const term = analyzeTerm(leaf, width, full_mask, 0) orelse return null;
        if (term.src_mask == 0) return null;
        if (source == null) {
            source = term.source;
        } else if (source.? != term.source) {
            return null;
        }
        if ((covered_src & term.src_mask) != 0) return null;
        covered_src |= term.src_mask;
        var bit: u16 = 0;
        while (bit < width) : (bit += 1) {
            const source_bit: u64 = @as(u64, 1) << @intCast(bit);
            if ((term.src_mask & source_bit) == 0) continue;
            const dest = @as(i32, bit) + term.delta;
            if (dest < 0 or dest >= width) return null;
            const dest_bit: u64 = @as(u64, 1) << @intCast(@as(u16, @intCast(dest)));
            if ((covered_dst & dest_bit) != 0) return null;
            covered_dst |= dest_bit;
            const byte_index = bit / 8;
            const bit_in_byte = bit % 8;
            const expected: u16 = (bytes - 1 - byte_index) * 8 + bit_in_byte;
            if (dest != @as(i32, expected)) return null;
        }
    }
    if (covered_src != full_mask or covered_dst != full_mask) return null;
    return source.?;
}

pub fn rewriteOnce(temp: std.mem.Allocator, func: *Function) std.mem.Allocator.Error!bool {
    var changed = false;
    const values = try temp.dupe(*Value, func.values.items);
    defer temp.free(values);
    var uses = ir.UseIndex.init(temp);
    defer uses.deinit();
    var replaced: ir.Forwarding = .{};
    defer replaced.deinit(temp);
    for (values) |value| {
        const block = value.block orelse continue;
        if (block.func != func) continue;
        const source = detectByteSwap(value) orelse continue;
        var builder = Builder{ .func = func, .block = block, .before = value };
        const replacement = try builder.emit(.byteswap, value.ty, &.{source}, .none, value.source_loc);
        try uses.add(replacement);
        try uses.replace(func, value, replacement);
        try replaced.put(temp, value, replacement);
        edit.removeInstruction(block, value);
        changed = true;
    }
    edit.removeValues(func, &replaced);
    return changed;
}
