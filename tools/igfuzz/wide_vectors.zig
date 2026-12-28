const std = @import("std");
const generator = @import("generator.zig");

const Fn = generator.Fn;
const Val = generator.Val;

const Shape = struct {
    lanes: u16,
    bits: u16,
    float: bool,

    fn name(self: Shape, f: *Fn) ![]const u8 {
        const kind: u8 = if (self.float) 'f' else 'i';
        return std.fmt.allocPrint(f.alloc, "v{d}x{c}{d}", .{ self.lanes, kind, self.bits });
    }

    fn mask(self: Shape, f: *Fn) ![]const u8 {
        return std.fmt.allocPrint(f.alloc, "v{d}xi1", .{self.lanes});
    }

    fn integers(self: Shape) Shape {
        return .{ .lanes = self.lanes, .bits = self.bits, .float = false };
    }
};

const shapes = [_]Shape{
    .{ .lanes = 32, .bits = 8, .float = false },
    .{ .lanes = 16, .bits = 16, .float = false },
    .{ .lanes = 8, .bits = 32, .float = false },
    .{ .lanes = 4, .bits = 64, .float = false },
    .{ .lanes = 16, .bits = 32, .float = false },
    .{ .lanes = 8, .bits = 64, .float = false },
    .{ .lanes = 16, .bits = 8, .float = false },
    .{ .lanes = 4, .bits = 32, .float = false },
    .{ .lanes = 8, .bits = 32, .float = true },
    .{ .lanes = 4, .bits = 64, .float = true },
    .{ .lanes = 16, .bits = 32, .float = true },
    .{ .lanes = 4, .bits = 32, .float = true },
};

const integer_ops = [_][]const u8{ "add", "sub", "mul", "and", "or", "xor" };
const shift_ops = [_][]const u8{ "shl", "lshr", "ashr" };
const float_ops = [_][]const u8{ "fadd", "fsub", "fmul", "fdiv" };
const integer_predicates = [_][]const u8{ "eq", "ne", "slt", "sle", "sgt", "sge", "ult", "ule", "ugt", "uge" };
const float_predicates = [_][]const u8{ "oeq", "one", "olt", "ole", "ogt", "oge", "ord", "uno" };

const Program = struct {
    f: *Fn,
    values: *std.ArrayList(Val),
    shape: Shape,
    pool: std.ArrayList([]const u8) = .empty,

    fn pick(self: *Program) []const u8 {
        return self.pool.items[self.f.rng.below(self.pool.items.len)];
    }

    fn constant(self: *Program, bits: u16, value: i64) ![]const u8 {
        const name = try self.f.newName();
        try self.f.print("    {s} = const.i{d} {d}\n", .{ name, bits, value });
        return name;
    }

    fn splat(self: *Program, shape: Shape, value: i64) ![]const u8 {
        const element = try self.constant(shape.bits, value);
        const name = try self.f.newName();
        try self.f.print("    {s} = splat.{s} {s}\n", .{ name, try shape.name(self.f), element });
        return name;
    }

    fn scalar(self: *Program, shape: Shape) ![]const u8 {
        const source = try self.f.pickVal(self.values, .i64);
        var name = source.name;
        if (shape.bits != 64) {
            name = try self.f.newName();
            try self.f.print("    {s} = trunc.i{d} {s}\n", .{ name, shape.bits, source.name });
        }
        if (!shape.float) return name;

        const float = try self.f.newName();
        try self.f.print("    {s} = sitofp.f{d} {s}\n", .{ float, shape.bits, name });
        return float;
    }

    fn build(self: *Program, shape: Shape) ![]const u8 {
        const type_name = try shape.name(self.f);
        const first = try self.scalar(shape);
        var vector = try self.f.newName();
        try self.f.print("    {s} = splat.{s} {s}\n", .{ vector, type_name, first });
        for (0..1 + self.f.rng.below(4)) |_| {
            const element = try self.scalar(shape);
            const next = try self.f.newName();
            const lane = self.f.rng.below(shape.lanes);
            try self.f.print("    {s} = insert.{d}.{s} {s}, {s}\n", .{ next, lane, type_name, vector, element });
            vector = next;
        }
        return vector;
    }

    fn binary(self: *Program, op: []const u8, lhs: []const u8, rhs: []const u8, shape: Shape) ![]const u8 {
        const name = try self.f.newName();
        try self.f.print("    {s} = {s}.{s} {s}, {s}\n", .{ name, op, try shape.name(self.f), lhs, rhs });
        return name;
    }

    fn compare(self: *Program, shape: Shape, lhs: []const u8, rhs: []const u8) ![]const u8 {
        const name = try self.f.newName();
        const predicate = if (shape.float)
            float_predicates[self.f.rng.below(float_predicates.len)]
        else
            integer_predicates[self.f.rng.below(integer_predicates.len)];
        const op = if (shape.float) "fcmp" else "icmp";
        try self.f.print("    {s} = {s}.{s}.{s} {s}, {s}\n", .{ name, op, predicate, try shape.name(self.f), lhs, rhs });
        return name;
    }

    fn comparisonShape(self: *Program) Shape {
        var candidates: [shapes.len]Shape = undefined;
        var count: usize = 0;
        for (shapes) |shape| {
            if (shape.lanes != self.shape.lanes) continue;
            candidates[count] = shape;
            count += 1;
        }
        return candidates[self.f.rng.below(count)];
    }

    fn mask(self: *Program) ![]const u8 {
        const shape = self.comparisonShape();
        const same = std.meta.eql(shape, self.shape);
        const lhs = if (same) self.pick() else try self.build(shape);
        const rhs = if (same) self.pick() else try self.build(shape);
        var result = try self.compare(shape, lhs, rhs);
        if (self.f.rng.chance(1, 4)) {
            const other = try self.compare(shape, rhs, try self.build(shape));
            const joined = try self.f.newName();
            const op = integer_ops[3 + self.f.rng.below(3)];
            try self.f.print("    {s} = {s}.{s} {s}, {s}\n", .{ joined, op, try shape.mask(self.f), result, other });
            result = joined;
        }
        return result;
    }

    fn select(self: *Program) !void {
        const condition = try self.mask();
        const name = try self.f.newName();
        try self.f.print("    {s} = select {s}, {s}, {s}\n", .{ name, condition, self.pick(), self.pick() });
        try self.pool.append(self.f.alloc, name);
    }

    fn widen(self: *Program) !void {
        if (self.shape.float) return self.select();
        const condition = try self.mask();
        const name = try self.f.newName();
        const op = if (self.f.rng.chance(1, 2)) "sext" else "zext";
        try self.f.print("    {s} = {s}.{s} {s}\n", .{ name, op, try self.shape.name(self.f), condition });
        try self.pool.append(self.f.alloc, name);
    }

    fn gather(self: *Program) !void {
        const condition = try self.mask();
        const bits = @max(self.shape.lanes, 8);
        const packed_name = try self.f.newName();
        try self.f.print("    {s} = bitcast.i{d} {s}\n", .{ packed_name, bits, condition });
        const wide = try self.f.newName();
        try self.f.print("    {s} = zext.i64 {s}\n", .{ wide, packed_name });
        try self.values.append(self.f.alloc, .{ .name = wide, .kind = .i64 });
    }

    fn shift(self: *Program) !void {
        const op = shift_ops[self.f.rng.below(shift_ops.len)];
        var amount: []const u8 = undefined;
        if (self.f.rng.chance(1, 2)) {
            amount = try self.splat(self.shape, @intCast(self.f.rng.below(self.shape.bits)));
        } else {
            const limit = try self.splat(self.shape, self.shape.bits - 1);
            amount = try self.binary("and", self.pick(), limit, self.shape);
        }
        try self.pool.append(self.f.alloc, try self.binary(op, self.pick(), amount, self.shape));
    }

    fn shuffle(self: *Program) !void {
        const name = try self.f.newName();
        try self.f.print("    {s} = shuffle.{s} {s}, {s}, [", .{
            name, try self.shape.name(self.f), self.pick(), self.pick(),
        });
        const lanes: usize = self.shape.lanes;
        const style = self.f.rng.below(4);
        const rotation = self.f.rng.below(lanes);
        for (0..lanes) |lane| {
            const source = switch (style) {
                0 => self.f.rng.below(2 * lanes),
                1 => lane + rotation,
                2 => (lane + lanes / 2) % lanes,
                else => lanes - 1 - lane,
            };
            try self.f.print("{s}{d}", .{ if (lane == 0) "" else ", ", source });
        }
        try self.f.write("]\n");
        try self.pool.append(self.f.alloc, name);
    }

    fn reinterpret(self: *Program) !void {
        if (self.shape.float) return self.shuffle();
        const total = @as(u32, self.shape.lanes) * self.shape.bits;
        var other = shapes[self.f.rng.below(shapes.len)].integers();
        if (@as(u32, other.lanes) * other.bits != total) return self.shuffle();

        const cast = try self.f.newName();
        try self.f.print("    {s} = bitcast.{s} {s}\n", .{ cast, try other.name(self.f), self.pick() });
        const op = integer_ops[self.f.rng.below(integer_ops.len)];
        const changed = try self.binary(op, cast, try self.build(other), other);
        const back = try self.f.newName();
        try self.f.print("    {s} = bitcast.{s} {s}\n", .{ back, try self.shape.name(self.f), changed });
        try self.pool.append(self.f.alloc, back);
    }

    fn memory(self: *Program) !void {
        const type_name = try self.shape.name(self.f);
        const slot = try self.f.newName();
        const alignment = @as(u32, 1) << @intCast(self.f.rng.between(3, 6));
        try self.f.print("    {s} = alloca.{s}, align {d}\n", .{ slot, type_name, alignment });
        try self.f.print("    store.{s} {s}, {s}, align {d}\n", .{ type_name, slot, self.pick(), alignment });
        const name = try self.f.newName();
        try self.f.print("    {s} = load.{s} {s}, align {d}\n", .{ name, type_name, slot, alignment });
        try self.pool.append(self.f.alloc, name);
    }

    fn operation(self: *Program) !void {
        switch (self.f.rng.below(8)) {
            0 => {
                const op = if (self.shape.float)
                    float_ops[self.f.rng.below(float_ops.len)]
                else
                    integer_ops[self.f.rng.below(integer_ops.len)];
                try self.pool.append(self.f.alloc, try self.binary(op, self.pick(), self.pick(), self.shape));
            },
            1 => if (self.shape.float) try self.shuffle() else try self.shift(),
            2 => try self.select(),
            3 => try self.widen(),
            4 => try self.gather(),
            5 => try self.shuffle(),
            6 => try self.reinterpret(),
            else => try self.memory(),
        }
    }

    fn loop(self: *Program) !void {
        const type_name = try self.shape.name(self.f);
        const zero = try self.constant(64, 0);
        const one = try self.constant(64, 1);
        const trips = try self.constant(64, @intCast(1 + self.f.rng.below(4)));
        const header = try self.f.newLabel();
        const body = try self.f.newLabel();
        const exit = try self.f.newLabel();
        try self.f.print("    br {s}({s}, {s})\n", .{ header, self.pick(), zero });

        const carried = try self.f.newName();
        const index = try self.f.newName();
        try self.f.print("  {s}({s}: {s}, {s}: i64):\n", .{ header, carried, type_name, index });
        const more = try self.f.newName();
        try self.f.print("    {s} = icmp.slt.i64 {s}, {s}\n", .{ more, index, trips });
        try self.f.print("    brif {s}, {s}, {s}\n", .{ more, body, exit });

        try self.f.print("  {s}:\n", .{body});
        const outer = self.pool.items.len;
        const values = self.values.items.len;
        try self.pool.append(self.f.alloc, carried);
        for (0..1 + self.f.rng.below(3)) |_| try self.operation();
        const next = try self.f.newName();
        try self.f.print("    {s} = add.i64 {s}, {s}\n", .{ next, index, one });
        try self.f.print("    br {s}({s}, {s})\n", .{ header, self.pick(), next });
        self.pool.shrinkRetainingCapacity(outer);
        self.values.shrinkRetainingCapacity(values);

        try self.f.print("  {s}:\n", .{exit});
        try self.pool.append(self.f.alloc, carried);
    }

    fn call(self: *Program) !void {
        const name = try self.f.newName();
        const other = try self.build(helper_shape);
        const scalar_argument = try self.f.pickVal(self.values, .i64);
        const lhs = if (std.meta.eql(self.shape, helper_shape)) self.pick() else try self.build(helper_shape);
        try self.f.print("    {s} = call.{s} @wide_helper({s}, {s}, {s})\n", .{
            name, try helper_shape.name(self.f), lhs, scalar_argument.name, other,
        });
        if (std.meta.eql(self.shape, helper_shape)) return self.pool.append(self.f.alloc, name);
        try self.observe(helper_shape, name);
    }

    fn observe(self: *Program, shape: Shape, vector: []const u8) !void {
        var bits = vector;
        if (shape.float) {
            const zeros = try self.f.newName();
            const zero = try self.f.newName();
            try self.f.print("    {s} = const.f{d} 0.0\n", .{ zero, shape.bits });
            try self.f.print("    {s} = splat.{s} {s}\n", .{ zeros, try shape.name(self.f), zero });
            const ordered = try self.f.newName();
            try self.f.print("    {s} = fcmp.ord.{s} {s}, {s}\n", .{ ordered, try shape.name(self.f), vector, vector });
            const clean = try self.f.newName();
            try self.f.print("    {s} = select {s}, {s}, {s}\n", .{ clean, ordered, vector, zeros });
            bits = try self.f.newName();
            try self.f.print("    {s} = bitcast.{s} {s}\n", .{ bits, try shape.integers().name(self.f), clean });
        }

        const prime = try self.constant(64, 1099511628211);
        var total = try self.constant(64, 0);
        for (0..shape.lanes) |lane| {
            var element = try self.f.newName();
            try self.f.print("    {s} = extract.{d} {s}\n", .{ element, lane, bits });
            if (shape.bits != 64) {
                const wide = try self.f.newName();
                try self.f.print("    {s} = zext.i64 {s}\n", .{ wide, element });
                element = wide;
            }
            const scaled = try self.f.newName();
            try self.f.print("    {s} = mul.i64 {s}, {s}\n", .{ scaled, total, prime });
            total = try self.f.newName();
            try self.f.print("    {s} = xor.i64 {s}, {s}\n", .{ total, scaled, element });
        }
        try self.values.append(self.f.alloc, .{ .name = total, .kind = .i64 });
    }
};

const helper_shape = Shape{ .lanes = 8, .bits = 32, .float = false };

// NOTE: more vector arguments than argument registers, so that some go on the stack.
pub fn writeHelper(f: *Fn) !void {
    try f.write(
        \\func @wide_spill(%a: v8xi32, %b: v4xi64, %c: v8xi32, %d: v8xi32, %e: v8xi32, %f: v8xi32, %g: v8xi32, %h: v8xi32, %k: i64, %i: v8xi32, %x: i32, %j: v4xi64) -> v4xi64 {
        \\  entry:
        \\    %s0 = add.v8xi32 %a, %c
        \\    %s1 = sub.v8xi32 %s0, %d
        \\    %s2 = xor.v8xi32 %s1, %e
        \\    %s3 = add.v8xi32 %s2, %f
        \\    %s4 = mul.v8xi32 %s3, %g
        \\    %s5 = add.v8xi32 %s4, %h
        \\    %s6 = sub.v8xi32 %s5, %i
        \\    %q = bitcast.v4xi64 %s6
        \\    %r = add.v4xi64 %q, %b
        \\    %ks = splat.v4xi64 %k
        \\    %t = add.v4xi64 %r, %ks
        \\    %wn = zext.i64 %x
        \\    %ns = splat.v4xi64 %wn
        \\    %u = add.v4xi64 %t, %ns
        \\    %v = xor.v4xi64 %u, %j
        \\    ret %v
        \\}
        \\func @wide_helper(%a: v8xi32, %n: i64, %b: v8xi32) -> v8xi32 {
        \\  entry:
        \\    %narrow = trunc.i32 %n
        \\    %s = splat.v8xi32 %narrow
        \\    %x = add.v8xi32 %a, %s
        \\    %y = xor.v8xi32 %b, %s
        \\    %z = sub.v8xi32 %a, %b
        \\    %aq = bitcast.v4xi64 %a
        \\    %bq = bitcast.v4xi64 %b
        \\    %r = call.v4xi64 @wide_spill(%a, %aq, %b, %x, %y, %z, %s, %x, %n, %y, %narrow, %bq)
        \\    %back = bitcast.v8xi32 %r
        \\    ret %back
        \\}
        \\
    );
}

pub fn emit(f: *Fn, values: *std.ArrayList(Val)) !void {
    var program = Program{ .f = f, .values = values, .shape = shapes[f.rng.below(shapes.len)] };
    for (0..2) |_| try program.pool.append(f.alloc, try program.build(program.shape));

    for (0..2 + f.rng.below(8)) |_| try program.operation();
    if (f.rng.chance(1, 3)) try program.loop();
    if (f.rng.chance(1, 3)) try program.call();
    for (0..f.rng.below(3)) |_| try program.operation();

    try program.observe(program.shape, program.pool.items[program.pool.items.len - 1]);
    try program.observe(program.shape, program.pick());
}
