const std = @import("std");
const generator = @import("generator.zig");

const Fn = generator.Fn;
const Val = generator.Val;
const Kind = generator.Kind;

const float_kinds = [_]Kind{ .f32, .f64 };
const float_ops = [_][]const u8{ "fadd", "fsub", "fmul", "fdiv" };
const unary_ops = [_][]const u8{ "fneg", "fabs" };
const predicates = [_][]const u8{ "oeq", "one", "olt", "ole", "ogt", "oge", "ord", "uno" };
const literals = [_][]const u8{ "0.0", "-0.0", "1.0", "-1.5", "0.1", "3.0", "1000000.25", "1e30", "1e-40", "16777217.0" };
const convertible_limit = "1000000000.0";

fn randomKind(f: *Fn) Kind {
    return float_kinds[f.rng.below(float_kinds.len)];
}

fn emitLiteral(f: *Fn, kind: Kind, literal: []const u8) !Val {
    const name = try f.newName();
    try f.print("    {s} = const.{s} {s}\n", .{ name, generator.kindName(kind), literal });
    return .{ .name = name, .kind = kind };
}

fn pickFloat(f: *Fn, values: *std.ArrayList(Val), kind: Kind) !Val {
    if (generator.chooseVal(values.items, kind, f.rng)) |value| return value;
    const value = try emitLiteral(f, kind, literals[f.rng.below(literals.len)]);
    try values.append(f.alloc, value);
    return value;
}

fn append(f: *Fn, values: *std.ArrayList(Val), name: []const u8, kind: Kind) !void {
    try values.append(f.alloc, .{ .name = name, .kind = kind });
}

fn emitFromInt(f: *Fn, values: *std.ArrayList(Val)) !void {
    const kind = randomKind(f);
    const source_kind = generator.arithmetic_kinds[f.rng.below(generator.arithmetic_kinds.len)];
    const source = try f.pickVal(values, source_kind);
    const op = if (f.rng.chance(1, 2)) "sitofp" else "uitofp";
    const name = try f.newName();
    try f.print("    {s} = {s}.{s} {s}\n", .{ name, op, generator.kindName(kind), source.name });
    try append(f, values, name, kind);
}

fn emitBinary(f: *Fn, values: *std.ArrayList(Val)) !void {
    const kind = randomKind(f);
    const lhs = try pickFloat(f, values, kind);
    const rhs = try pickFloat(f, values, kind);
    const op = float_ops[f.rng.below(float_ops.len)];
    const name = try f.newName();
    try f.print("    {s} = {s}.{s} {s}, {s}\n", .{ name, op, generator.kindName(kind), lhs.name, rhs.name });
    try append(f, values, name, kind);
}

fn emitUnary(f: *Fn, values: *std.ArrayList(Val)) !void {
    const kind = randomKind(f);
    const source = try pickFloat(f, values, kind);
    const op = unary_ops[f.rng.below(unary_ops.len)];
    const name = try f.newName();
    try f.print("    {s} = {s}.{s} {s}\n", .{ name, op, generator.kindName(kind), source.name });
    try append(f, values, name, kind);
}

fn emitResize(f: *Fn, values: *std.ArrayList(Val)) !void {
    const widen = f.rng.chance(1, 2);
    const source = try pickFloat(f, values, if (widen) .f32 else .f64);
    const name = try f.newName();
    const op = if (widen) "fpext.f64" else "fptrunc.f32";
    try f.print("    {s} = {s} {s}\n", .{ name, op, source.name });
    try append(f, values, name, if (widen) .f64 else .f32);
}

fn emitCompare(f: *Fn, values: *std.ArrayList(Val)) !void {
    const kind = randomKind(f);
    const lhs = try pickFloat(f, values, kind);
    const rhs = try pickFloat(f, values, kind);
    const predicate = predicates[f.rng.below(predicates.len)];
    const name = try f.newName();
    try f.print(
        "    {s} = fcmp.{s}.{s} {s}, {s}\n",
        .{ name, predicate, generator.kindName(kind), lhs.name, rhs.name },
    );
    try append(f, values, name, .i1);
}

fn emitSelect(f: *Fn, values: *std.ArrayList(Val)) !void {
    const condition = try f.ensureCondition(values);
    const kind = randomKind(f);
    const if_true = try pickFloat(f, values, kind);
    const if_false = try pickFloat(f, values, kind);
    const name = try f.newName();
    try f.print("    {s} = select {s}, {s}, {s}\n", .{ name, condition.name, if_true.name, if_false.name });
    try append(f, values, name, kind);
}

fn emitMemory(f: *Fn, values: *std.ArrayList(Val)) !void {
    const kind = randomKind(f);
    const source = try pickFloat(f, values, kind);
    const slot = try f.newName();
    try f.print("    {s} = alloca.{s}, align 8\n", .{ slot, generator.kindName(kind) });
    try f.print("    store.{s} {s}, {s}, align 8\n", .{ generator.kindName(kind), slot, source.name });
    const name = try f.newName();
    try f.print("    {s} = load.{s} {s}, align 8\n", .{ name, generator.kindName(kind), slot });
    try append(f, values, name, kind);
}

// NOTE: NaN payloads may differ between the interpreter and hardware, so they are replaced before the bits are read.
pub fn emitObserve(f: *Fn, values: *std.ArrayList(Val)) !void {
    const source = try pickFloat(f, values, randomKind(f));
    try observe(f, values, source);
}

fn observe(f: *Fn, values: *std.ArrayList(Val), source: Val) !void {
    const kind = source.kind;
    const unordered = try f.newName();
    try f.print(
        "    {s} = fcmp.uno.{s} {s}, {s}\n",
        .{ unordered, generator.kindName(kind), source.name, source.name },
    );
    const replacement = try emitLiteral(f, kind, "0.5");
    const canonical = try f.newName();
    try f.print("    {s} = select {s}, {s}, {s}\n", .{ canonical, unordered, replacement.name, source.name });
    const bits: Kind = if (kind == .f32) .i32 else .i64;
    const name = try f.newName();
    try f.print("    {s} = bitcast.{s} {s}\n", .{ name, generator.kindName(bits), canonical });
    try append(f, values, name, bits);
}

fn emitToInt(f: *Fn, values: *std.ArrayList(Val)) !void {
    const kind = randomKind(f);
    const source = try pickFloat(f, values, kind);
    const magnitude = try f.newName();
    try f.print("    {s} = fabs.{s} {s}\n", .{ magnitude, generator.kindName(kind), source.name });
    const limit = try emitLiteral(f, kind, convertible_limit);
    const fits = try f.newName();
    try f.print(
        "    {s} = fcmp.olt.{s} {s}, {s}\n",
        .{ fits, generator.kindName(kind), magnitude, limit.name },
    );

    const signed = f.rng.chance(1, 2);
    const zero = try emitLiteral(f, kind, "0.0");
    const bounded = try f.newName();
    const chosen = if (signed) source.name else magnitude;
    try f.print("    {s} = select {s}, {s}, {s}\n", .{ bounded, fits, chosen, zero.name });

    const result_kind: Kind = if (f.rng.chance(1, 2)) .i32 else .i64;
    const op = if (signed) "fptosi" else "fptoui";
    const name = try f.newName();
    try f.print("    {s} = {s}.{s} {s}\n", .{ name, op, generator.kindName(result_kind), bounded });
    try append(f, values, name, result_kind);
}

pub fn emitOp(f: *Fn, values: *std.ArrayList(Val)) !void {
    switch (f.rng.below(10)) {
        0 => try emitFromInt(f, values),
        1, 2 => try emitBinary(f, values),
        3 => try emitUnary(f, values),
        4 => try emitResize(f, values),
        5 => try emitCompare(f, values),
        6 => try emitSelect(f, values),
        7 => try emitMemory(f, values),
        8 => try emitToInt(f, values),
        else => try emitObserve(f, values),
    }
}

fn emitSplat(f: *Fn, values: *std.ArrayList(Val), kind: Kind, vector: []const u8) ![]const u8 {
    const scalar = try pickFloat(f, values, kind);
    const name = try f.newName();
    try f.print("    {s} = splat.{s} {s}\n", .{ name, vector, scalar.name });
    return name;
}

// NOTE: every lane is observed, with NaNs replaced since their payloads are unspecified.
pub fn emitVector(f: *Fn, values: *std.ArrayList(Val)) !void {
    const kind = randomKind(f);
    const lanes: usize = if (kind == .f32) 4 else 2;
    const vector: []const u8 = if (kind == .f32) "v4xf32" else "v2xf64";

    var current = try emitSplat(f, values, kind, vector);
    const other = try emitSplat(f, values, kind, vector);
    const inserted = try pickFloat(f, values, kind);
    const mixed = try f.newName();
    const insert_lane = f.rng.below(lanes);
    try f.print("    {s} = insert.{d}.{s} {s}, {s}\n", .{ mixed, insert_lane, vector, current, inserted.name });
    current = mixed;

    for (0..1 + f.rng.below(4)) |_| {
        const op = float_ops[f.rng.below(float_ops.len)];
        const next = try f.newName();
        const swapped = f.rng.chance(1, 2);
        try f.print("    {s} = {s}.{s} {s}, {s}\n", .{
            next, op, vector, if (swapped) other else current, if (swapped) current else other,
        });
        current = next;
    }

    const shuffled = try f.newName();
    try f.print("    {s} = shuffle.{s} {s}, {s}, [", .{ shuffled, vector, current, other });
    for (0..lanes) |lane| {
        try f.print("{s}{d}", .{ if (lane == 0) "" else ", ", f.rng.below(2 * lanes) });
    }
    try f.write("]\n");

    const slot = try f.newName();
    try f.print("    {s} = alloca.{s}, align 16\n", .{ slot, vector });
    try f.print("    store.{s} {s}, {s}, align 16\n", .{ vector, slot, shuffled });
    const loaded = try f.newName();
    try f.print("    {s} = load.{s} {s}, align 16\n", .{ loaded, vector, slot });

    for (0..lanes) |lane| {
        const element = try f.newName();
        try f.print("    {s} = extract.{d} {s}\n", .{ element, lane, loaded });
        var observed = std.ArrayList(Val).empty;
        try observed.append(f.alloc, .{ .name = element, .kind = kind });
        try observe(f, &observed, .{ .name = element, .kind = kind });
        try values.append(f.alloc, observed.items[observed.items.len - 1]);
    }
}

pub fn writeHelper(f: *Fn, clause: []const u8) !void {
    try f.print("func {s}", .{clause});
    try f.write(
        \\@float_helper(%a: i64, %x: f64, %b: i64, %y: f32, %c: i64, %z: f64) -> f64 {
        \\  entry:
        \\    %fa = sitofp.f64 %a
        \\    %fb = sitofp.f64 %b
        \\    %fc = sitofp.f64 %c
        \\    %wy = fpext.f64 %y
        \\    %m0 = fmul.f64 %x, %fa
        \\    %m1 = fsub.f64 %wy, %fb
        \\    %m2 = fdiv.f64 %z, %fc
        \\    %s0 = fadd.f64 %m0, %m1
        \\    %s1 = fadd.f64 %s0, %m2
        \\    ret %s1
        \\}
        \\
    );
}

pub fn emitHelperCall(f: *Fn, values: *std.ArrayList(Val), clause: []const u8) !void {
    const a = try f.pickVal(values, .i64);
    const x = try pickFloat(f, values, .f64);
    const b = try f.pickVal(values, .i64);
    const y = try pickFloat(f, values, .f32);
    const c = try f.pickVal(values, .i64);
    const z = try pickFloat(f, values, .f64);
    const name = try f.newName();
    try f.print(
        "    {s} = call.f64 {s}@float_helper({s}, {s}, {s}, {s}, {s}, {s})\n",
        .{ name, clause, a.name, x.name, b.name, y.name, c.name, z.name },
    );
    try append(f, values, name, .f64);
}
