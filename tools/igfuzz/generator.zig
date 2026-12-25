const std = @import("std");
const floats = @import("floats.zig");
const conventions = @import("conventions.zig");

const Allocator = std.mem.Allocator;

pub const Rng = struct {
    state: u64,

    pub fn init(seed: u64) Rng {
        return .{ .state = seed };
    }

    pub fn next(self: *Rng) u64 {
        self.state +%= 0x9e3779b97f4a7c15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    pub fn below(self: *Rng, limit: usize) usize {
        if (limit == 0) return 0;
        return @intCast(self.next() % limit);
    }

    pub fn between(self: *Rng, low: usize, high: usize) usize {
        return low + self.below(high - low);
    }

    pub fn chance(self: *Rng, numerator: usize, denominator: usize) bool {
        return self.below(denominator) < numerator;
    }

    pub fn signed(self: *Rng, low: i64, high: i64) i64 {
        const span: u64 = @intCast(high - low + 1);
        return low + @as(i64, @intCast(self.next() % span));
    }
};

pub const Kind = enum {
    i1,
    i7,
    i8,
    i16,
    i24,
    i32,
    i64,
    v4i32,
    v2i64,
    f32,
    f64,
};

pub const Val = struct {
    name: []const u8,
    kind: Kind,
};

// NOTE: kept apart, since a signed subtraction can leave a value that overflows as unsigned.
const signed_trapping_ops = [_][]const u8{ "add.trap.s", "sub.trap.s", "mul.trap.s" };
const unsigned_trapping_ops = [_][]const u8{ "add.trap.u", "mul.trap.u" };

const Helper = struct {
    name: []const u8,
    param_count: usize,
    clause: []const u8,
};

pub const arithmetic_kinds = [_]Kind{ .i7, .i8, .i16, .i24, .i32, .i64 };
const arithmetic_ops = [_][]const u8{ "add", "sub", "mul", "and", "or", "xor" };
const shift_ops = [_][]const u8{ "shl", "lshr", "ashr" };
const division_roots = [_][]const u8{ "udiv", "sdiv", "urem", "srem" };
const compare_predicates = [_][]const u8{ "eq", "ne", "slt", "sle", "sgt", "sge", "ult", "ule", "ugt", "uge" };

pub fn kindName(kind: Kind) []const u8 {
    return switch (kind) {
        .i1 => "i1",
        .i7 => "i7",
        .i8 => "i8",
        .i16 => "i16",
        .i24 => "i24",
        .i32 => "i32",
        .i64 => "i64",
        .v4i32 => "v4xi32",
        .v2i64 => "v2xi64",
        .f32 => "f32",
        .f64 => "f64",
    };
}

fn kindBits(kind: Kind) usize {
    return switch (kind) {
        .i1 => 1,
        .i7 => 7,
        .i8 => 8,
        .i16 => 16,
        .i24 => 24,
        .i32, .v4i32, .f32 => 32,
        .i64, .v2i64, .f64 => 64,
    };
}

// NOTE: the extremes are where extension, overflow and sign bugs show.
fn boundaryValue(rng: *Rng, bits: u7) i64 {
    const unused: u6 = @intCast(64 - bits);
    const lowest = @as(i64, std.math.minInt(i64)) >> unused;
    return switch (rng.below(6)) {
        0 => lowest,
        1 => ~lowest,
        2 => -1,
        3 => 0,
        4 => 1,
        else => @as(i64, @bitCast(rng.next())) >> unused,
    };
}

fn randomScalarValue(rng: *Rng, kind: Kind) i64 {
    if (kind != .i1 and rng.chance(1, 3)) return boundaryValue(rng, @intCast(kindBits(kind)));
    return switch (kind) {
        .i1 => @intFromBool(rng.chance(1, 2)),
        .i7 => rng.signed(-64, 63),
        .i8 => rng.signed(-100, 100),
        .i16 => rng.signed(-2000, 2000),
        .i24 => rng.signed(-100000, 100000),
        .i32 => rng.signed(-100000, 100000),
        .i64 => rng.signed(-1000000000, 1000000000),
        else => 0,
    };
}

pub fn chooseVal(values: []const Val, kind: Kind, rng: *Rng) ?Val {
    var count: usize = 0;
    for (values) |value| {
        if (value.kind == kind) count += 1;
    }
    if (count == 0) return null;

    var target = rng.below(count);
    for (values) |value| {
        if (value.kind != kind) continue;
        if (target == 0) return value;
        target -= 1;
    }
    return null;
}

fn cloneValues(alloc: Allocator, values: []const Val) !std.ArrayList(Val) {
    var copy: std.ArrayList(Val) = .empty;
    try copy.appendSlice(alloc, values);
    return copy;
}

pub const Fn = struct {
    alloc: Allocator,
    out: *std.ArrayList(u8),
    rng: *Rng,
    next_id: u32 = 0,
    next_label: u32 = 0,

    pub fn write(self: *Fn, text: []const u8) !void {
        try self.out.appendSlice(self.alloc, text);
    }

    pub fn print(self: *Fn, comptime fmt: []const u8, args: anytype) !void {
        try self.out.print(self.alloc, fmt, args);
    }

    pub fn newName(self: *Fn) ![]const u8 {
        const name = try std.fmt.allocPrint(self.alloc, "%v{d}", .{self.next_id});
        self.next_id += 1;
        return name;
    }

    fn newLabel(self: *Fn) ![]const u8 {
        const label = try std.fmt.allocPrint(self.alloc, "b{d}", .{self.next_label});
        self.next_label += 1;
        return label;
    }

    fn emitConst(self: *Fn, kind: Kind, value: i64, values: ?*std.ArrayList(Val)) !Val {
        const name = try self.newName();
        try self.print("    {s} = const.{s} {d}\n", .{ name, kindName(kind), value });
        const value_ref = Val{ .name = name, .kind = kind };
        if (values) |list| try list.append(self.alloc, value_ref);
        return value_ref;
    }

    pub fn pickVal(self: *Fn, values: *std.ArrayList(Val), kind: Kind) !Val {
        if (chooseVal(values.items, kind, self.rng)) |value| return value;
        return try self.emitConst(kind, randomScalarValue(self.rng, kind), values);
    }

    // NOTE: the optimizer cannot see through a volatile access, so it cannot fold what follows.
    fn emitOpaque(self: *Fn, kind: Kind, values: *std.ArrayList(Val)) !void {
        const constant = try self.emitConst(kind, randomScalarValue(self.rng, kind), null);
        const slot = try self.newName();
        try self.print("    {s} = alloca.{s}, align 8\n", .{ slot, kindName(kind) });
        try self.print("    store.{s} {s}, {s}, align 8, volatile\n", .{ kindName(kind), slot, constant.name });
        const loaded = try self.newName();
        try self.print("    {s} = load.{s} {s}, align 8, volatile\n", .{ loaded, kindName(kind), slot });
        try values.append(self.alloc, .{ .name = loaded, .kind = kind });
    }

    fn emitSeedConstants(self: *Fn, values: *std.ArrayList(Val)) !void {
        for (arithmetic_kinds) |kind| {
            _ = try self.emitConst(kind, randomScalarValue(self.rng, kind), values);
            try self.emitOpaque(kind, values);
        }
    }

    fn emitScalarOps(self: *Fn, values: *std.ArrayList(Val), count: usize) !void {
        var index: usize = 0;
        while (index < count) : (index += 1) {
            try self.emitScalarOp(values);
        }
    }

    fn emitScalarOp(self: *Fn, values: *std.ArrayList(Val)) !void {
        switch (self.rng.below(14)) {
            12 => try self.emitHeldCheck(values),
            13 => try self.emitTrappingArithmetic(values),
            0, 1, 2 => try self.emitArithmetic(values),
            3 => try self.emitShift(values),
            4 => try self.emitSafeDivision(values),
            5 => {
                _ = try self.emitCompareValue(values);
            },
            6 => try self.emitSelect(values),
            7 => try self.emitConversion(values),
            else => try floats.emitOp(self, values),
        }
    }

    fn emitArithmetic(self: *Fn, values: *std.ArrayList(Val)) !void {
        const kind = arithmetic_kinds[self.rng.below(arithmetic_kinds.len)];
        const op = arithmetic_ops[self.rng.below(arithmetic_ops.len)];
        const lhs = try self.pickVal(values, kind);
        const rhs = try self.pickVal(values, kind);
        const name = try self.newName();
        try self.print("    {s} = {s}.{s} {s}, {s}\n", .{ name, op, kindName(kind), lhs.name, rhs.name });
        try values.append(self.alloc, .{ .name = name, .kind = kind });
    }

    // NOTE: the operands are masked so that no check can fail, which makes any trap a miscompile.
    fn emitMasked(self: *Fn, values: *std.ArrayList(Val), mask: u64) !Val {
        const value = try self.pickVal(values, .i64);
        const limit = try self.emitConst(.i64, @intCast(mask), values);
        const name = try self.newName();
        try self.print("    {s} = and.i64 {s}, {s}\n", .{ name, value.name, limit.name });
        return .{ .name = name, .kind = .i64 };
    }

    fn emitHeldCheck(self: *Fn, values: *std.ArrayList(Val)) !void {
        const length = @as(u64, 1) << @intCast(1 + self.rng.below(12));
        const index = try self.emitMasked(values, length - 1);
        const bound = try self.emitConst(.i64, @intCast(length), values);
        try self.print("    check.bounds {s}, {s}, trap 1\n", .{ index.name, bound.name });
        try values.append(self.alloc, index);
    }

    // NOTE: a run of operations sharing a trap code is what check merging looks for.
    fn emitTrappingArithmetic(self: *Fn, values: *std.ArrayList(Val)) !void {
        var total = try self.emitMasked(values, 0xffff);
        const ops: []const []const u8 = if (self.rng.chance(1, 2)) &signed_trapping_ops else &unsigned_trapping_ops;
        for (0..1 + self.rng.below(3)) |_| {
            const operand = try self.emitMasked(values, 0xff);
            const op = ops[self.rng.below(ops.len)];
            const name = try self.newName();
            try self.print("    {s} = {s}.i64 {s}, {s}, trap 2\n", .{ name, op, total.name, operand.name });
            total = .{ .name = name, .kind = .i64 };
        }
        try values.append(self.alloc, total);
    }

    fn emitShift(self: *Fn, values: *std.ArrayList(Val)) !void {
        const kind = arithmetic_kinds[self.rng.below(arithmetic_kinds.len)];
        const op = shift_ops[self.rng.below(shift_ops.len)];
        const lhs = try self.pickVal(values, kind);
        const amount = self.rng.below(kindBits(kind));
        const name = try self.newName();
        try self.print("    {s} = {s}.{s} {s}, {d}\n", .{ name, op, kindName(kind), lhs.name, amount });
        try values.append(self.alloc, .{ .name = name, .kind = kind });
    }

    fn emitSafeDivision(self: *Fn, values: *std.ArrayList(Val)) !void {
        const kind = arithmetic_kinds[self.rng.below(arithmetic_kinds.len)];
        const root = division_roots[self.rng.below(division_roots.len)];
        const lhs = try self.pickVal(values, kind);
        const rhs = try self.pickVal(values, kind);
        const name = try self.newName();
        try self.print("    {s} = {s}.safe.{s} {s}, {s}\n", .{ name, root, kindName(kind), lhs.name, rhs.name });
        try values.append(self.alloc, .{ .name = name, .kind = kind });
    }

    fn emitCompareValue(self: *Fn, values: *std.ArrayList(Val)) !Val {
        const kind = arithmetic_kinds[self.rng.below(arithmetic_kinds.len)];
        const predicate = compare_predicates[self.rng.below(compare_predicates.len)];
        const lhs = try self.pickVal(values, kind);
        const rhs = try self.pickVal(values, kind);
        const name = try self.newName();
        try self.print("    {s} = icmp.{s}.{s} {s}, {s}\n", .{ name, predicate, kindName(kind), lhs.name, rhs.name });
        const result = Val{ .name = name, .kind = .i1 };
        try values.append(self.alloc, result);
        return result;
    }

    pub fn ensureCondition(self: *Fn, values: *std.ArrayList(Val)) !Val {
        if (chooseVal(values.items, .i1, self.rng)) |value| return value;
        return try self.emitCompareValue(values);
    }

    fn emitSelect(self: *Fn, values: *std.ArrayList(Val)) !void {
        const condition = try self.ensureCondition(values);
        const kind = arithmetic_kinds[self.rng.below(arithmetic_kinds.len)];
        const if_true = try self.pickVal(values, kind);
        const if_false = try self.pickVal(values, kind);
        const name = try self.newName();
        try self.print("    {s} = select {s}, {s}, {s}\n", .{ name, condition.name, if_true.name, if_false.name });
        try values.append(self.alloc, .{ .name = name, .kind = kind });
    }

    fn emitConversion(self: *Fn, values: *std.ArrayList(Val)) !void {
        const from_index = self.rng.below(arithmetic_kinds.len);
        const offset = 1 + self.rng.below(arithmetic_kinds.len - 1);
        const to_index = (from_index + offset) % arithmetic_kinds.len;
        const from_kind = arithmetic_kinds[from_index];
        const to_kind = arithmetic_kinds[to_index];
        const source = try self.pickVal(values, from_kind);
        const name = try self.newName();
        if (kindBits(to_kind) < kindBits(from_kind)) {
            try self.print("    {s} = trunc.{s} {s}\n", .{ name, kindName(to_kind), source.name });
        } else if (self.rng.chance(1, 2)) {
            try self.print("    {s} = sext.{s} {s}\n", .{ name, kindName(to_kind), source.name });
        } else {
            try self.print("    {s} = zext.{s} {s}\n", .{ name, kindName(to_kind), source.name });
        }
        try values.append(self.alloc, .{ .name = name, .kind = to_kind });
    }

    fn emitI64Binary(self: *Fn, values: *std.ArrayList(Val), op: []const u8) !Val {
        const lhs = try self.pickVal(values, .i64);
        const rhs = try self.pickVal(values, .i64);
        const name = try self.newName();
        try self.print("    {s} = {s}.i64 {s}, {s}\n", .{ name, op, lhs.name, rhs.name });
        const result = Val{ .name = name, .kind = .i64 };
        try values.append(self.alloc, result);
        return result;
    }

    fn emitVectorV4I32(self: *Fn, values: *std.ArrayList(Val)) !void {
        const scalar_a = try self.emitConst(.i32, randomScalarValue(self.rng, .i32), null);
        const scalar_b = try self.emitConst(.i32, randomScalarValue(self.rng, .i32), null);
        const splat_a = try self.newName();
        try self.print("    {s} = splat.v4xi32 {s}\n", .{ splat_a, scalar_a.name });
        const splat_b = try self.newName();
        try self.print("    {s} = splat.v4xi32 {s}\n", .{ splat_b, scalar_b.name });
        const insert_lane = self.rng.below(4);
        const inserted = try self.newName();
        try self.print("    {s} = insert.{d}.v4xi32 {s}, {s}\n", .{ inserted, insert_lane, splat_a, scalar_b.name });
        const op_a = arithmetic_ops[self.rng.below(arithmetic_ops.len)];
        const op_b = arithmetic_ops[self.rng.below(arithmetic_ops.len)];
        const first = try self.newName();
        try self.print("    {s} = {s}.v4xi32 {s}, {s}\n", .{ first, op_a, inserted, splat_b });
        const second = try self.newName();
        try self.print("    {s} = {s}.v4xi32 {s}, {s}\n", .{ second, op_b, first, splat_a });
        const shift_amount = 1 + self.rng.below(31);
        const shift_vec = try self.newName();
        try self.print("    {s} = splat.v4xi32 {d}\n", .{ shift_vec, shift_amount });
        const shift_op = shift_ops[self.rng.below(shift_ops.len)];
        const shifted = try self.newName();
        try self.print("    {s} = {s}.v4xi32 {s}, {s}\n", .{ shifted, shift_op, second, shift_vec });
        const mask = [_]usize{ self.rng.below(8), self.rng.below(8), self.rng.below(8), self.rng.below(8) };
        const shuffled = try self.newName();
        try self.print(
            "    {s} = shuffle.v4xi32 {s}, {s}, [{d}, {d}, {d}, {d}]\n",
            .{ shuffled, shifted, first, mask[0], mask[1], mask[2], mask[3] },
        );
        const slot = try self.newName();
        try self.print("    {s} = alloca.v4xi32, align 4\n", .{slot});
        try self.print("    store.v4xi32 {s}, {s}, align 4\n", .{ slot, shuffled });
        const loaded = try self.newName();
        try self.print("    {s} = load.v4xi32 {s}, align 4\n", .{ loaded, slot });
        const extract_lane = self.rng.below(4);
        const lane = try self.newName();
        try self.print("    {s} = extract.{d} {s}\n", .{ lane, extract_lane, loaded });
        const widened = try self.newName();
        if (self.rng.chance(1, 2)) {
            try self.print("    {s} = sext.i64 {s}\n", .{ widened, lane });
        } else {
            try self.print("    {s} = zext.i64 {s}\n", .{ widened, lane });
        }
        try values.append(self.alloc, .{ .name = widened, .kind = .i64 });
    }

    fn emitVectorV2I64(self: *Fn, values: *std.ArrayList(Val)) !void {
        const scalar_a = try self.emitConst(.i64, randomScalarValue(self.rng, .i64), null);
        const scalar_b = try self.emitConst(.i64, randomScalarValue(self.rng, .i64), null);
        const splat_a = try self.newName();
        try self.print("    {s} = splat.v2xi64 {s}\n", .{ splat_a, scalar_a.name });
        const splat_b = try self.newName();
        try self.print("    {s} = splat.v2xi64 {s}\n", .{ splat_b, scalar_b.name });
        const insert_lane = self.rng.below(2);
        const inserted = try self.newName();
        try self.print("    {s} = insert.{d}.v2xi64 {s}, {s}\n", .{ inserted, insert_lane, splat_a, scalar_b.name });
        const op_a = arithmetic_ops[self.rng.below(arithmetic_ops.len)];
        const op_b = arithmetic_ops[self.rng.below(arithmetic_ops.len)];
        const first = try self.newName();
        try self.print("    {s} = {s}.v2xi64 {s}, {s}\n", .{ first, op_a, inserted, splat_b });
        const second = try self.newName();
        try self.print("    {s} = {s}.v2xi64 {s}, {s}\n", .{ second, op_b, first, splat_a });
        const shift_amount = 1 + self.rng.below(63);
        const shift_vec = try self.newName();
        try self.print("    {s} = splat.v2xi64 {d}\n", .{ shift_vec, shift_amount });
        const shift_op = shift_ops[self.rng.below(shift_ops.len)];
        const shifted = try self.newName();
        try self.print("    {s} = {s}.v2xi64 {s}, {s}\n", .{ shifted, shift_op, second, shift_vec });
        const mask = [_]usize{ self.rng.below(4), self.rng.below(4) };
        const shuffled = try self.newName();
        try self.print(
            "    {s} = shuffle.v2xi64 {s}, {s}, [{d}, {d}]\n",
            .{ shuffled, shifted, first, mask[0], mask[1] },
        );
        const slot = try self.newName();
        try self.print("    {s} = alloca.v2xi64, align 8\n", .{slot});
        try self.print("    store.v2xi64 {s}, {s}, align 8\n", .{ slot, shuffled });
        const loaded = try self.newName();
        try self.print("    {s} = load.v2xi64 {s}, align 8\n", .{ loaded, slot });
        const extract_lane = self.rng.below(2);
        const lane = try self.newName();
        try self.print("    {s} = extract.{d} {s}\n", .{ lane, extract_lane, loaded });
        try values.append(self.alloc, .{ .name = lane, .kind = .i64 });
    }
};

const max_switch_cases = 12;

// NOTE: arms join in a block parameter, so each path feeds the result.
fn emitSwitch(f: *Fn, values: *std.ArrayList(Val)) !void {
    const kind = arithmetic_kinds[f.rng.below(arithmetic_kinds.len)];
    const selector = try f.pickVal(values, kind);
    const arm_count = 1 + f.rng.below(4);
    var labels: std.ArrayList([]const u8) = .empty;
    for (0..arm_count + 1) |_| {
        try labels.append(f.alloc, try f.newLabel());
    }
    const join_label = try f.newLabel();

    try f.print("    switch {s}, {s}", .{ selector.name, labels.items[arm_count] });
    var used: std.ArrayList(i64) = .empty;
    for (0..f.rng.below(max_switch_cases)) |_| {
        const number = if (f.rng.chance(1, 2)) f.rng.signed(-4, 8) else randomScalarValue(f.rng, kind);
        if (std.mem.findScalar(i64, used.items, number) != null) continue;
        try used.append(f.alloc, number);
        try f.print(", {d} {s}", .{ number, labels.items[f.rng.below(arm_count)] });
    }
    try f.write("\n");

    for (labels.items) |label| {
        try f.print("  {s}:\n", .{label});
        var arm_values = try cloneValues(f.alloc, values.items);
        try f.emitScalarOps(&arm_values, f.rng.between(1, 3));
        const result = try f.emitI64Binary(&arm_values, arithmetic_ops[f.rng.below(arithmetic_ops.len)]);
        try f.print("    br {s}({s})\n", .{ join_label, result.name });
    }

    const joined = try f.newName();
    try f.print("  {s}({s}: i64):\n", .{ join_label, joined });
    try values.append(f.alloc, .{ .name = joined, .kind = .i64 });
}

// NOTE: a value that never reaches the result hides whatever was wrong with it. Observing every value also
// demands every bit, which hides bugs that need unread bits, so only half of the functions do it.
fn mixAll(f: *Fn, values: []const Val, start: []const u8) ![]const u8 {
    if (f.rng.chance(1, 2)) return start;

    const factor = try f.newName();
    try f.print("    {s} = const.i64 1099511628211\n", .{factor});
    var total = start;
    for (values) |value| {
        const wide = switch (value.kind) {
            .i64 => value.name,
            .i1, .i7, .i8, .i16, .i24, .i32 => blk: {
                const name = try f.newName();
                try f.print("    {s} = zext.i64 {s}\n", .{ name, value.name });
                break :blk name;
            },
            .v4i32, .v2i64, .f32, .f64 => continue,
        };
        const scaled = try f.newName();
        try f.print("    {s} = mul.i64 {s}, {s}\n", .{ scaled, total, factor });
        const next = try f.newName();
        try f.print("    {s} = xor.i64 {s}, {s}\n", .{ next, scaled, wide });
        total = next;
    }
    return total;
}

// NOTE: a call repeats the clause of the definition it names.
fn chooseClause(rng: *Rng, features: Features) []const u8 {
    return switch (rng.below(if (features.win64) 3 else 2)) {
        0 => "",
        1 => conventions.clause,
        else => "win64 ",
    };
}

fn generateHelper(alloc: Allocator, out: *std.ArrayList(u8), rng: *Rng, index: usize, features: Features) !Helper {
    var f = Fn{ .alloc = alloc, .out = out, .rng = rng };
    const param_count = 1 + rng.below(3);
    const function_name = try std.fmt.allocPrint(alloc, "@helper{d}", .{index});
    const clause = chooseClause(rng, features);
    try f.print("func {s}{s}(", .{ clause, function_name });

    var values: std.ArrayList(Val) = .empty;
    for (0..param_count) |param_index| {
        if (param_index > 0) try f.write(", ");
        const param_name = try f.newName();
        try f.print("{s}: i64", .{param_name});
        try values.append(alloc, .{ .name = param_name, .kind = .i64 });
    }

    try f.write(") -> i64 {\n");
    try f.write("  entry:\n");
    try f.emitSeedConstants(&values);
    try f.emitScalarOps(&values, rng.between(3, 6));

    const condition = try f.emitCompareValue(&values);
    const then_label = try f.newLabel();
    const else_label = try f.newLabel();
    const join_label = try f.newLabel();
    try f.print("    brif {s}, {s}, {s}\n", .{ condition.name, then_label, else_label });

    try f.print("  {s}:\n", .{then_label});
    var then_values = try cloneValues(alloc, values.items);
    try f.emitScalarOps(&then_values, rng.between(1, 3));
    const then_result = try f.emitI64Binary(&then_values, "add");
    try f.print("    br {s}({s})\n", .{ join_label, then_result.name });

    try f.print("  {s}:\n", .{else_label});
    var else_values = try cloneValues(alloc, values.items);
    try f.emitScalarOps(&else_values, rng.between(1, 3));
    const else_result = try f.emitI64Binary(&else_values, "sub");
    try f.print("    br {s}({s})\n", .{ join_label, else_result.name });

    const join_param = try f.newName();
    try f.print("  {s}({s}: i64):\n", .{ join_label, join_param });
    try values.append(alloc, .{ .name = join_param, .kind = .i64 });
    if (rng.chance(1, 2)) try emitSwitch(&f, &values);
    try f.emitScalarOps(&values, rng.between(1, 3));
    const tail = try f.pickVal(&values, .i64);
    const result = try f.newName();
    try f.print("    {s} = add.i64 {s}, {s}\n", .{ result, join_param, tail.name });
    const everything = try mixAll(&f, values.items, result);
    try f.print("    ret {s}\n", .{everything});
    try f.write("}\n");

    return .{
        .name = function_name,
        .param_count = param_count,
        .clause = clause,
    };
}

fn generateMain(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    rng: *Rng,
    helpers: []const Helper,
    float_clause: []const u8,
    features: Features,
) !void {
    var f = Fn{ .alloc = alloc, .out = out, .rng = rng };
    try f.write("func @main() -> i64 {\n");
    try f.write("  entry:\n");

    var values: std.ArrayList(Val) = .empty;
    try f.emitSeedConstants(&values);

    const scalar_slot = try f.newName();
    try f.print("    {s} = alloca.i64, align 8\n", .{scalar_slot});
    const scalar_initial = try f.pickVal(&values, .i64);
    try f.print("    store.i64 {s}, {s}, align 8\n", .{ scalar_slot, scalar_initial.name });
    const scalar_loaded = try f.newName();
    try f.print("    {s} = load.i64 {s}, align 8\n", .{ scalar_loaded, scalar_slot });
    try values.append(alloc, .{ .name = scalar_loaded, .kind = .i64 });

    const array = try f.newName();
    try f.print("    {s} = alloca.i64 8, align 8\n", .{array});
    for (0..8) |index| {
        const offset = index * 8;
        const pointer = try f.newName();
        try f.print("    {s} = ptradd {s}, {d}\n", .{ pointer, array, offset });
        const stored = try f.pickVal(&values, .i64);
        try f.print("    store.i64 {s}, {s}, align 8\n", .{ pointer, stored.name });
    }

    for (0..2) |_| {
        const index = rng.below(8);
        const offset = index * 8;
        const pointer = try f.newName();
        try f.print("    {s} = ptradd {s}, {d}\n", .{ pointer, array, offset });
        const loaded = try f.newName();
        try f.print("    {s} = load.i64 {s}, align 8\n", .{ loaded, pointer });
        try values.append(alloc, .{ .name = loaded, .kind = .i64 });
    }

    try f.emitScalarOps(&values, rng.between(4, 8));
    if (rng.chance(1, 2)) try emitSwitch(&f, &values);

    for (helpers) |helper| {
        const name = try f.newName();
        try f.print("    {s} = call.i64 {s}{s}(", .{ name, helper.clause, helper.name });
        for (0..helper.param_count) |arg_index| {
            if (arg_index > 0) try f.write(", ");
            const argument = try f.pickVal(&values, .i64);
            try f.write(argument.name);
        }
        try f.write(")\n");
        try values.append(alloc, .{ .name = name, .kind = .i64 });
    }

    try floats.emitHelperCall(&f, &values, float_clause);
    try floats.emitObserve(&f, &values);
    try f.emitScalarOps(&values, rng.between(2, 4));
    if (features.vectors) {
        try f.emitVectorV4I32(&values);
        try f.emitVectorV2I64(&values);
        try floats.emitVector(&f, &values);
    }

    const condition = try f.emitCompareValue(&values);
    const then_label = try f.newLabel();
    const else_label = try f.newLabel();
    const join_label = try f.newLabel();
    try f.print("    brif {s}, {s}, {s}\n", .{ condition.name, then_label, else_label });

    try f.print("  {s}:\n", .{then_label});
    var then_values = try cloneValues(alloc, values.items);
    try f.emitScalarOps(&then_values, rng.between(1, 4));
    const then_result = try f.emitI64Binary(&then_values, "add");
    try f.print("    br {s}({s})\n", .{ join_label, then_result.name });

    try f.print("  {s}:\n", .{else_label});
    var else_values = try cloneValues(alloc, values.items);
    try f.emitScalarOps(&else_values, rng.between(1, 4));
    const else_result = try f.emitI64Binary(&else_values, "sub");
    try f.print("    br {s}({s})\n", .{ join_label, else_result.name });

    const join_param = try f.newName();
    try f.print("  {s}({s}: i64):\n", .{ join_label, join_param });
    try values.append(alloc, .{ .name = join_param, .kind = .i64 });
    try f.emitScalarOps(&values, rng.between(2, 4));

    const trip_count = 1 + rng.below(8);
    const limit = try f.emitConst(.i64, @intCast(trip_count), &values);
    const zero = try f.emitConst(.i64, 0, &values);
    const initial_acc = try f.pickVal(&values, .i64);
    const header_label = try f.newLabel();
    const body_label = try f.newLabel();
    const exit_label = try f.newLabel();
    try f.print("    br {s}({s}, {s})\n", .{ header_label, zero.name, initial_acc.name });

    const index_param = try f.newName();
    const acc_param = try f.newName();
    try f.print("  {s}({s}: i64, {s}: i64):\n", .{ header_label, index_param, acc_param });
    const loop_condition = try f.newName();
    try f.print("    {s} = icmp.slt.i64 {s}, {s}\n", .{ loop_condition, index_param, limit.name });
    try f.print("    brif {s}, {s}, {s}({s})\n", .{ loop_condition, body_label, exit_label, acc_param });

    try f.print("  {s}:\n", .{body_label});
    if (rng.chance(1, 2)) try f.print("    check.bounds {s}, {s}, trap 3\n", .{ index_param, limit.name });
    const offset_value = try f.newName();
    try f.print("    {s} = shl.i64 {s}, 3\n", .{ offset_value, index_param });
    const element_pointer = try f.newName();
    try f.print("    {s} = ptradd {s}, {s}\n", .{ element_pointer, array, offset_value });
    const element = try f.newName();
    try f.print("    {s} = load.i64 {s}, align 8\n", .{ element, element_pointer });
    const next_acc = try f.newName();
    try f.print("    {s} = add.i64 {s}, {s}\n", .{ next_acc, acc_param, element });
    try f.print("    store.i64 {s}, {s}, align 8\n", .{ element_pointer, next_acc });
    const next_index = try f.newName();
    try f.print("    {s} = add.i64 {s}, 1\n", .{ next_index, index_param });
    try f.print("    br {s}({s}, {s})\n", .{ header_label, next_index, next_acc });

    const exit_value = try f.newName();
    try f.print("  {s}({s}: i64):\n", .{ exit_label, exit_value });
    try values.append(alloc, .{ .name = exit_value, .kind = .i64 });
    try f.emitScalarOps(&values, rng.between(2, 4));

    for (0..3) |_| {
        try floats.emitObserve(&f, &values);
    }
    const observed = try f.pickVal(&values, .i64);
    const mixed = try f.newName();
    try f.print("    {s} = xor.i64 {s}, {s}\n", .{ mixed, exit_value, observed.name });

    const post_index = rng.below(8);
    const post_offset = post_index * 8;
    const post_pointer = try f.newName();
    try f.print("    {s} = ptradd {s}, {d}\n", .{ post_pointer, array, post_offset });
    const post_value = try f.newName();
    try f.print("    {s} = load.i64 {s}, align 8\n", .{ post_value, post_pointer });
    const result = try f.newName();
    try f.print("    {s} = add.i64 {s}, {s}\n", .{ result, mixed, post_value });
    const everything = try mixAll(&f, values.items, result);
    try f.print("    ret {s}\n", .{everything});
    try f.write("}\n");
}

pub const Features = struct {
    // NOTE: only the x86-64 backend compiles vector operations.
    vectors: bool = true,
    // NOTE: likewise `win64`.
    win64: bool = false,
};

fn generateText(alloc: Allocator, seed: u64, features: Features) ![]u8 {
    var rng = Rng.init(seed);
    var out: std.ArrayList(u8) = .empty;
    var helpers: std.ArrayList(Helper) = .empty;
    try conventions.write(alloc, &out, &rng);
    var float_helper = Fn{ .alloc = alloc, .out = &out, .rng = &rng };
    // NOTE: its mixed and numerous parameters reach the positional and stack paths of `win64`.
    const float_clause = if (features.win64 and rng.chance(1, 2)) "win64 " else "";
    try floats.writeHelper(&float_helper, float_clause);
    const helper_count = 1 + rng.below(3);
    for (0..helper_count) |index| {
        const helper = try generateHelper(alloc, &out, &rng, index, features);
        try helpers.append(alloc, helper);
    }
    try generateMain(alloc, &out, &rng, helpers.items, float_clause, features);
    return try out.toOwnedSlice(alloc);
}

pub fn generate(alloc: Allocator, seed: u64, features: Features) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const text = try generateText(arena_state.allocator(), seed, features);
    return try alloc.dupe(u8, text);
}
