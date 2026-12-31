const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const known_bits = @import("../../analysis/known_bits.zig");

const Value = ir.Value;
const Function = ir.Function;

const max_slices = 8;
const max_depth = 24;

// NOTE: bits `at..at + len` of a value are bits `from..from + len` of `source`, and uncovered bits are zero.
const Slice = struct {
    at: u16,
    len: u16,
    from: u16,
    source: *Value,
};

const Slices = struct {
    items: [max_slices]Slice = undefined,
    len: usize = 0,
    joined: bool = false,

    fn whole(value: *Value) Slices {
        var slices = Slices{ .len = 1 };
        slices.items[0] = .{ .at = 0, .len = value.ty.bits, .from = 0, .source = value };
        return slices;
    }

    fn append(self: *Slices, slice: Slice) bool {
        if (self.len == max_slices) return false;
        self.items[self.len] = slice;
        self.len += 1;
        return true;
    }

    fn moved(self: Slices, up: u16, down: u16, width: u16) Slices {
        var result = Slices{ .joined = self.joined };
        for (self.items[0..self.len]) |slice| {
            const start = @as(u32, slice.at) + up;
            const low = @max(start, down);
            const high = @min(start + slice.len, @as(u32, down) + width);
            if (low >= high) continue;
            _ = result.append(.{
                .at = @intCast(low - down),
                .len = @intCast(high - low),
                .from = @intCast(slice.from + (low - start)),
                .source = slice.source,
            });
        }
        return result;
    }

    fn join(a: Slices, b: Slices) ?Slices {
        var result = a;
        result.joined = true;
        for (b.items[0..b.len]) |slice| {
            for (a.items[0..a.len]) |other| {
                if (slice.at < other.at + other.len and other.at < slice.at + slice.len) return null;
            }
            if (!result.append(slice)) return null;
        }
        result.coalesce();
        return result;
    }

    fn coalesce(self: *Slices) void {
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            var j: usize = 0;
            while (j < self.len) : (j += 1) {
                const a = &self.items[i];
                const b = self.items[j];
                if (i == j or a.source != b.source or a.at + a.len != b.at or a.from + a.len != b.from) continue;
                a.len += b.len;
                self.len -= 1;
                self.items[j] = self.items[self.len];
                if (i == self.len) i = j;
                j = 0;
            }
        }
    }
};

fn narrowInt(ty: *const ir.Type) bool {
    return ty.isInt() and ty.bits <= 64;
}

fn shiftAmount(value: *const Value) ?u16 {
    const amount = known_bits.constantOf(value.operands[1]) orelse return null;
    if (amount >= value.ty.bits) return null;
    return @intCast(amount);
}

fn collect(value: *Value, depth: u32) Slices {
    const leaf = Slices.whole(value);
    if (depth == max_depth or value.secret) return leaf;
    if (known_bits.constantOf(value) == 0) return .{};

    const width = value.ty.bits;
    switch (value.op) {
        .or_ => {
            const a = collect(value.operands[0], depth + 1);
            const b = collect(value.operands[1], depth + 1);
            return Slices.join(a, b) orelse leaf;
        },
        .shl => {
            const amount = shiftAmount(value) orelse return leaf;
            return collect(value.operands[0], depth + 1).moved(amount, 0, width);
        },
        .lshr => {
            const amount = shiftAmount(value) orelse return leaf;
            return collect(value.operands[0], depth + 1).moved(0, amount, width);
        },
        .zext, .trunc => {
            if (!narrowInt(value.operands[0].ty)) return leaf;
            return collect(value.operands[0], depth + 1).moved(0, 0, width);
        },
        else => return leaf,
    }
}

const Rewriter = struct {
    func: *Function,
    before: *Value,

    fn emit(self: Rewriter, op: ir.Op, ty: *const ir.Type, operands: []const *Value, extra: ir.Extra) !*Value {
        const value = try self.func.newValue(op, ty, operands, .{}, extra);
        value.source_loc = self.before.source_loc;
        edit.insertBefore(self.before.block.?, self.before, value);
        return value;
    }

    fn constant(self: Rewriter, ty: *const ir.Type, number: u64) !*Value {
        const bytes = try self.func.module.ctx.alloc.alloc(u8, std.math.divCeil(u16, ty.bits, 8) catch unreachable);
        for (bytes, 0..) |*byte, i| {
            byte.* = @truncate(number >> @intCast(i * 8));
        }
        return self.emit(.const_int, ty, &.{}, .{ .int_const = bytes });
    }

    // NOTE: the bits `slice` puts into the value, built on their own.
    fn placed(self: Rewriter, slice: Slice) !?*Value {
        const ty = self.before.ty;
        var part = slice.source;
        if (!narrowInt(part.ty)) return null;
        const available = part.ty.bits - slice.from;
        if (slice.from != 0) {
            part = try self.emit(.lshr, part.ty, &.{ part, try self.constant(part.ty, slice.from) }, .none);
        }
        if (part.ty.bits != ty.bits) {
            const op: ir.Op = if (part.ty.bits > ty.bits) .trunc else .zext;
            part = try self.emit(op, ty, &.{part}, .none);
        }
        if (slice.len < @min(available, ty.bits - slice.at)) {
            part = try self.emit(.and_, ty, &.{ part, try self.constant(ty, known_bits.widthMask(slice.len)) }, .none);
        }
        if (slice.at == 0) return part;
        return try self.emit(.shl, ty, &.{ part, try self.constant(ty, slice.at) }, .none);
    }

    // NOTE: slices which kept the position they had in one source are that source under a single mask.
    fn masked(self: Rewriter, slices: Slices) !?*Value {
        const ty = self.before.ty;
        var source: ?*Value = null;
        var mask: u64 = 0;
        var kept: usize = 0;
        for (slices.items[0..slices.len]) |slice| {
            if (slice.source.ty != ty or slice.from != slice.at) continue;
            if (source != null and source != slice.source) continue;
            source = slice.source;
            mask |= known_bits.widthMask(slice.len) << @intCast(slice.at);
            kept += 1;
        }
        const whole = source orelse return null;
        if (kept != slices.len) {
            if (kept < 2) return null;
            for (slices.items[0..slices.len]) |slice| {
                if (!narrowInt(slice.source.ty)) return null;
            }
        }

        var result = whole;
        if (mask != known_bits.widthMask(ty.bits)) {
            result = try self.emit(.and_, ty, &.{ whole, try self.constant(ty, mask) }, .none);
        }
        for (slices.items[0..slices.len]) |slice| {
            if (slice.source == whole and slice.from == slice.at) continue;
            const part = try self.placed(slice) orelse return null;
            result = try self.emit(.or_, ty, &.{ result, part }, .none);
        }
        return result;
    }

    fn rebuild(self: Rewriter, slices: Slices) !?*Value {
        const value = self.before;
        if (slices.len == 0) return null;
        if (value.op == .or_) {
            if (try self.masked(slices)) |made| return made;
        }
        const slice = slices.items[0];
        if (slices.len != 1 or slice.at != 0 or !narrowInt(slice.source.ty)) return null;

        const source = slice.source;
        if (slice.len == value.ty.bits) {
            if (source.ty == value.ty) return source;
            if (source.ty.bits <= value.ty.bits or value.op != .trunc) return null;
            var shifted = source;
            if (slice.from != 0) {
                const amount = try self.constant(source.ty, slice.from);
                shifted = try self.emit(.lshr, source.ty, &.{ source, amount }, .none);
            }
            return try self.emit(.trunc, value.ty, &.{shifted}, .none);
        }
        if (value.op == .trunc or slice.from != 0 or slice.len != source.ty.bits) return null;
        return try self.emit(.zext, value.ty, &.{source}, .none);
    }
};

fn replacementFor(func: *Function, value: *Value) !?*Value {
    if (value.secret) return null;
    if (value.op == .bitcast) {
        const inner = value.operands[0];
        if (inner.ty == value.ty) return inner;
        if (inner.op != .bitcast or inner.operands[0].ty != value.ty) return null;
        return inner.operands[0];
    }
    if (!narrowInt(value.ty)) return null;
    if (value.op == .trunc) {
        const inner = value.operands[0];
        if ((inner.op == .zext or inner.op == .sext) and inner.operands[0].ty == value.ty) return inner.operands[0];
    }
    switch (value.op) {
        .or_, .lshr, .trunc => {},
        else => return null,
    }
    const slices = collect(value, 0);
    if (!slices.joined) return null;
    const rewriter = Rewriter{ .func = func, .before = value };
    return rewriter.rebuild(slices);
}

// NOTE: a value packed into a register and taken out again needs neither the shifts nor the masks.
pub fn forwardBitSlices(temp: std.mem.Allocator, func: *Function) !bool {
    var forwards: ir.Forwarding = .{};
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            for (value.operands) |*operand| {
                operand.* = forwards.resolve(operand.*);
            }
            const replacement = try replacementFor(func, value) orelse continue;
            if (replacement == value or replacement.secret != value.secret) continue;
            try forwards.put(temp, value, replacement);
        }
    }
    if (forwards.count == 0) return false;
    forwards.apply(func);
    return true;
}
