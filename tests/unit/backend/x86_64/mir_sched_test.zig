const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const types = @import("../../../../src/ir/types.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const builder_mod = @import("../../../../src/ir/builder.zig");
const interp = @import("../../../../src/interp/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const mir_target = @import("../../../../src/mir/target.zig");
const mir_codegen = @import("../../../../src/backend/x86_64/mir/codegen.zig");
const mir_config = @import("../../../../src/backend/x86_64/mir/config.zig");
const encode = @import("x86_64_gen");
const ct = @import("../../../../src/backend/x86_64/types.zig");
const debug_info = @import("../../../../src/emit/dwarf/debug_info.zig");
const runtime_stackmap = @import("../../../../src/runtime/stackmap.zig");
const aarch64_codegen = @import("../../../../src/backend/aarch64/mod.zig");
const riscv64_codegen = @import("../../../../src/backend/riscv64/mod.zig");

const Jit = jit_mod.Jit;
const FunctionBuilder = builder_mod.FunctionBuilder;
const Type = types.Type;
const Value = ir.Value;
const Result = interp.Result;
const Gpa = std.testing.allocator;

fn lookupFunction(comptime Fn: type, jit: *Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.TestUnexpectedResult;
    return @ptrCast(@alignCast(raw));
}

fn buildSchedModule(ctx: *ir.Context, name: []const u8) !*ir.Module {
    const mod = try ctx.createModule(name);
    const i64_ty = try ctx.typeInt(64);
    const i32_ty = try ctx.typeInt(32);
    const f64_ty = try ctx.typeFloat(64);

    const two_i64 = [_]*const Type{ i64_ty, i64_ty };
    const arith = try mod.createFunction("arith", .c, &two_i64, i64_ty);
    {
        var fb = try FunctionBuilder.init(arith);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const y = try fb.use(try fb.paramVar(1, "y"));
        const c = try fb.binary(.add, x, y, .{});
        const d = try fb.binary(.xor, c, x, .{});
        const a = try fb.binary(.mul, x, y, .{});
        const b = try fb.binary(.mul, a, x, .{});
        const result = try fb.binary(.add, d, b, .{});
        _ = try fb.ret(result);
    }

    const branch = try mod.createFunction("branch", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(branch);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const zero = try fb.constInt(i64_ty, 0);
        const cond = try fb.icmp(.slt, x, zero);
        const neg = try fb.newBlock("neg");
        const pos = try fb.newBlock("pos");
        _ = try fb.brif(cond, neg, pos);
        fb.at(neg);
        _ = try fb.ret(try fb.binary(.sub, zero, x, .{}));
        fb.at(pos);
        _ = try fb.ret(x);
        try fb.seal(neg);
        try fb.seal(pos);
    }

    const inc = try mod.createFunction("inc", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(inc);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const three = try fb.constInt(i64_ty, 3);
        _ = try fb.ret(try fb.binary(.add, x, three, .{}));
    }

    const call_chain = try mod.createFunction("call_chain", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(call_chain);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const first = try fb.call(.{ .function = inc }, &.{x}, i64_ty, .c);
        const second = try fb.call(.{ .function = inc }, &.{first}, i64_ty, .c);
        const result = try fb.binary(.mul, second, x, .{});
        _ = try fb.ret(result);
    }

    const loop_sum = try mod.createFunction("loop_sum", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(loop_sum);
        const n = try fb.use(try fb.paramVar(0, "n"));
        const zero = try fb.constInt(i64_ty, 0);
        const one = try fb.constInt(i64_ty, 1);
        const loop = try fb.newBlock("loop");
        const body = try fb.newBlock("body");
        const exit = try fb.newBlock("exit");
        const pi = try loop.addParam(i64_ty, "i");
        const pacc = try loop.addParam(i64_ty, "acc");
        const plim = try loop.addParam(i64_ty, "lim");
        const result = try exit.addParam(i64_ty, "result");
        _ = try fb.brArgs(loop, &.{ zero, zero, n });
        fb.at(loop);
        const cond = try fb.icmp(.slt, pi, plim);
        _ = try fb.brifArgs(cond, body, &.{}, exit, &.{pacc});
        fb.at(body);
        const next_acc = try fb.binary(.add, pacc, pi, .{});
        const next_i = try fb.binary(.add, pi, one, .{});
        _ = try fb.brArgs(loop, &.{ next_i, next_acc, plim });
        fb.at(exit);
        _ = try fb.ret(result);
        try fb.seal(loop);
        try fb.seal(body);
        try fb.seal(exit);
    }

    const spill_heavy = try mod.createFunction("spill_heavy", .c, &two_i64, i64_ty);
    {
        var fb = try FunctionBuilder.init(spill_heavy);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const y = try fb.use(try fb.paramVar(1, "y"));
        var values: [12]*Value = undefined;
        for (0..values.len) |index| {
            const constant = try fb.constInt(i64_ty, @intCast(index + 1));
            const base = if (index % 2 == 0) x else y;
            const op: ir.Op = switch (index % 3) {
                0 => .mul,
                1 => .add,
                else => .xor,
            };
            values[index] = try fb.binary(op, base, constant, .{});
        }
        var sum = values[0];
        for (values[1..]) |value| {
            sum = try fb.binary(.add, sum, value, .{});
        }
        _ = try fb.ret(sum);
    }

    const vec_pressure = try mod.createFunction("vec_pressure", .c, &.{i32_ty}, i32_ty);
    {
        var fb = try FunctionBuilder.init(vec_pressure);
        const lane = try fb.use(try fb.paramVar(0, "x"));
        const v4 = try ctx.typeVector(4, i32_ty, false);
        const base = try fb.splat(lane, v4);
        var values: [9]*Value = undefined;
        for (0..values.len) |index| {
            const constant = try fb.constInt(i32_ty, @intCast(index + 3));
            const splat = try fb.splat(constant, v4);
            values[index] = try fb.binary(.add, base, splat, .{});
        }
        var sum = values[0];
        for (values[1..]) |value| {
            sum = try fb.binary(.add, sum, value, .{});
        }
        const extracted = try fb.extract(sum, 2);
        _ = try fb.ret(extracted);
    }

    const fcalc = try mod.createFunction("fcalc", .c, &.{f64_ty}, f64_ty);
    {
        var fb = try FunctionBuilder.init(fcalc);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const two = try fb.constFloat(f64_ty, @bitCast(@as(f64, 2.0)));
        const a = try fb.binary(.fmul, x, two, .{});
        const b = try fb.binary(.fadd, a, two, .{});
        const c = try fb.binary(.fdiv, b, two, .{});
        _ = try fb.ret(c);
    }

    return mod;
}

fn expectIntFunction(
    interp_func: *ir.Function,
    jit_fn: anytype,
    ty: *const Type,
    inputs: []const i64,
) !void {
    for (inputs) |input| {
        const args = [_]Result{Result.fromInt(ty, input)};
        const expected = try interp.evalFunction(Gpa, interp_func, &args);
        try std.testing.expectEqual(
            @as(i64, @bitCast(@as(u64, @truncate(expected.bits)))),
            jit_fn(input),
        );
    }
}

fn expectBinaryIntFunction(
    interp_func: *ir.Function,
    jit_fn: anytype,
    ty: *const Type,
    inputs: []const [2]i64,
) !void {
    for (inputs) |input| {
        const args = [_]Result{
            Result.fromInt(ty, input[0]),
            Result.fromInt(ty, input[1]),
        };
        const expected = try interp.evalFunction(Gpa, interp_func, &args);
        try std.testing.expectEqual(
            @as(i64, @bitCast(@as(u64, @truncate(expected.bits)))),
            jit_fn(input[0], input[1]),
        );
    }
}

fn expectDifferentialAt(opt_level: u8) !void {
    var interp_ctx = try ir.Context.init(Gpa);
    defer interp_ctx.deinit();
    const interp_mod = try buildSchedModule(&interp_ctx, "sched_interp");
    var jit_ctx = try ir.Context.init(Gpa);
    defer jit_ctx.deinit();
    const jit_module = try buildSchedModule(&jit_ctx, "sched_jit");

    const i64_ty = try interp_ctx.typeInt(64);
    const i32_ty = try interp_ctx.typeInt(32);
    const f64_ty = try interp_ctx.typeFloat(64);

    var jit = Jit.init(Gpa);
    defer jit.deinit();
    try jit.addModule(jit_module, .{ .opt_level = opt_level });

    const BinaryInt = *const fn (i64, i64) callconv(.c) i64;
    const UnaryInt = *const fn (i64) callconv(.c) i64;
    const UnaryByte = *const fn (i32) callconv(.c) i32;
    const UnaryFloat = *const fn (f64) callconv(.c) f64;

    const arith_fn = try lookupFunction(BinaryInt, &jit, "arith");
    try expectBinaryIntFunction(
        interp_mod.findFunction("arith").?,
        arith_fn,
        i64_ty,
        &.{ .{ 3, 5 }, .{ -2, 7 }, .{ 11, 2 } },
    );
    const branch_fn = try lookupFunction(UnaryInt, &jit, "branch");
    try expectIntFunction(
        interp_mod.findFunction("branch").?,
        branch_fn,
        i64_ty,
        &.{ -7, 0, 5 },
    );
    const call_fn = try lookupFunction(UnaryInt, &jit, "call_chain");
    try expectIntFunction(
        interp_mod.findFunction("call_chain").?,
        call_fn,
        i64_ty,
        &.{ 2, 5 },
    );
    const loop_fn = try lookupFunction(UnaryInt, &jit, "loop_sum");
    try expectIntFunction(
        interp_mod.findFunction("loop_sum").?,
        loop_fn,
        i64_ty,
        &.{ 0, 1, 10, 100 },
    );
    const spill_fn = try lookupFunction(BinaryInt, &jit, "spill_heavy");
    try expectBinaryIntFunction(
        interp_mod.findFunction("spill_heavy").?,
        spill_fn,
        i64_ty,
        &.{ .{ 3, 5 }, .{ 11, 2 }, .{ 0, 7 } },
    );
    const vec_fn = try lookupFunction(UnaryByte, &jit, "vec_pressure");
    for ([_]i32{ 0, 7, -13, 1000 }) |input| {
        const args = [_]Result{Result.fromInt(i32_ty, input)};
        const expected = try interp.evalFunction(Gpa, interp_mod.findFunction("vec_pressure").?, &args);
        const expected_i32: i32 = @bitCast(@as(u32, @truncate(expected.bits)));
        try std.testing.expectEqual(expected_i32, vec_fn(input));
    }
    const float_fn = try lookupFunction(UnaryFloat, &jit, "fcalc");
    for ([_]f64{ 1.5, -3.0, 4.0 }) |input| {
        const args = [_]Result{Result.fromFloat(f64_ty, @bitCast(input))};
        const expected = try interp.evalFunction(Gpa, interp_mod.findFunction("fcalc").?, &args);
        const expected_float: f64 = @bitCast(@as(u64, @truncate(expected.bits)));
        try std.testing.expectApproxEqAbs(expected_float, float_fn(input), 1e-12);
    }
}

test "x86 scheduler differential matches interpreter at O0 O1 O2" {
    for ([_]u8{ 0, 1, 2 }) |opt_level| {
        try expectDifferentialAt(opt_level);
    }
}

fn compileText(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    func: *ir.Function,
    opt_level: u8,
    target_config: *const mir_target.Config,
) ![]u8 {
    var enc = encode.Encoder.init(gpa);
    defer enc.deinit();
    var relocs: std.ArrayList(ct.Reloc) = .empty;
    defer relocs.deinit(gpa);
    var traps: std.ArrayList(ct.TrapInfo) = .empty;
    defer traps.deinit(gpa);
    var stackmap_sites: std.ArrayList(runtime_stackmap.Site) = .empty;
    defer stackmap_sites.deinit(gpa);
    const recorder = debug_info.Recorder{ .gpa = gpa };
    _ = try mir_codegen.compileFunction(
        gpa,
        arena,
        func,
        &enc,
        &relocs,
        &traps,
        &stackmap_sites,
        recorder,
        null,
        opt_level,
        false,
        target_config,
        .{},
        false,
    );
    return try gpa.dupe(u8, enc.code.items);
}

test "x86 scheduling gate leaves O0 unchanged and schedules at O1" {
    var ctx = try ir.Context.init(Gpa);
    defer ctx.deinit();
    const mod = try buildSchedModule(&ctx, "sched_gate");
    const arith = mod.findFunction("arith") orelse return error.TestUnexpectedResult;

    var arena_state = std.heap.ArenaAllocator.init(Gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var unscheduled = mir_config.target_config;
    unscheduled.sched_model = null;

    const o0_default = try compileText(Gpa, arena, arith, 0, &mir_config.target_config);
    defer Gpa.free(o0_default);
    const o0_unscheduled = try compileText(Gpa, arena, arith, 0, &unscheduled);
    defer Gpa.free(o0_unscheduled);
    try std.testing.expectEqualSlices(u8, o0_default, o0_unscheduled);

    const o1_default = try compileText(Gpa, arena, arith, 1, &mir_config.target_config);
    defer Gpa.free(o1_default);
    const o1_unscheduled = try compileText(Gpa, arena, arith, 1, &unscheduled);
    defer Gpa.free(o1_unscheduled);
    try std.testing.expect(!std.mem.eql(u8, o1_default, o1_unscheduled));
}

fn freeCompiled(compiled: anytype) void {
    Gpa.free(compiled.text);
    Gpa.free(compiled.functions);
    Gpa.free(compiled.relocs);
    Gpa.free(compiled.data);
    Gpa.free(compiled.globals);
    Gpa.free(compiled.traps);
    if (compiled.debug_lines.len > 0) Gpa.free(compiled.debug_lines);
    if (compiled.source_files.len > 0) {
        for (compiled.source_files) |path| Gpa.free(path);
        Gpa.free(compiled.source_files);
    }
    debug_info.freeDebug(Gpa, &compiled.debug);
}

const scheduled_sanity_source =
    \\func @calc(%x: i64) -> i64 {
    \\entry:
    \\  %a = mul.i64 %x, 3
    \\  %b = add.i64 %a, 7
    \\  %c = xor.i64 %b, %a
    \\  %d = mul.i64 %c, %x
    \\  ret %d
    \\}
    \\func @caller(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @calc(%x)
    \\  %s = add.i64 %r, 1
    \\  ret %s
    \\}
    \\
;

test "aarch64 and riscv64 scheduled codegen sanity at O1 and O2" {
    for ([_]u8{ 1, 2 }) |opt_level| {
        var aarch64_ctx = try ir.Context.init(Gpa);
        defer aarch64_ctx.deinit();
        const aarch64_mod = try text.parseModule(Gpa, &aarch64_ctx, scheduled_sanity_source);
        var aarch64_compiled = try aarch64_codegen.compileModule(Gpa, aarch64_mod, .{ .opt_level = opt_level });
        defer freeCompiled(&aarch64_compiled);
        try std.testing.expect(aarch64_compiled.functions.len >= 2);
        try std.testing.expect(aarch64_compiled.text.len > 0);

        var riscv_ctx = try ir.Context.init(Gpa);
        defer riscv_ctx.deinit();
        const riscv_mod = try text.parseModule(Gpa, &riscv_ctx, scheduled_sanity_source);
        var riscv_compiled = try riscv64_codegen.compileModule(Gpa, riscv_mod, .{ .opt_level = opt_level });
        defer freeCompiled(&riscv_compiled);
        try std.testing.expect(riscv_compiled.functions.len >= 2);
        try std.testing.expect(riscv_compiled.text.len > 0);
    }
}
