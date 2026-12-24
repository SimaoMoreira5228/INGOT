const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const mir = @import("../../../../src/mir/mod.zig");
const mir_lower = @import("../../../../src/mir/lower/mod.zig");
const mir_opt = @import("../../../../src/mir/opt/mod.zig");
const mir_regalloc = @import("../../../../src/regalloc/mod.zig");
const encode = @import("aarch64_gen");
const mir_config = @import("../../../../src/backend/aarch64/mir/config.zig");
const mir_isel = @import("../../../../src/backend/aarch64/mir/isel.zig");
const mir_codegen = @import("../../../../src/backend/aarch64/mir/codegen.zig");
const codegen = @import("../../../../src/backend/aarch64/mod.zig");

const R = encode.Regs;

fn poolHas(pool: []const u8, value: u8) bool {
    for (pool) |item| {
        if (item == value) return true;
    }
    return false;
}

test "aarch64 mir config exposes generated register pools and isel forms" {
    const target = mir_config.target_config;
    try std.testing.expectEqual(@as(u64, 16), target.stack_alignment);
    try std.testing.expectEqual(@as(u64, 8), target.word_size);
    try std.testing.expectEqual(@as(u64, 8), target.frame_alignment);
    try std.testing.expectEqual(@as(usize, 8), mir_config.lower_config.max_int_args);
    try std.testing.expectEqual(@as(usize, 8), mir_config.lower_config.max_float_args);
    try std.testing.expectEqual(@as(u32, 16), mir_config.lower_config.max_alloca_alignment);
    try std.testing.expectEqual(@as(u16, 32), mir_config.opt_config.immediate_bits);

    for ([_]u8{ R.x9, R.x10, R.x11, R.x12, R.x13, R.x14, R.x15 }) |reg| {
        try std.testing.expect(poolHas(&mir_config.gpr_pool, reg));
    }
    for ([_]u8{ R.x19, R.x20, R.x21, R.x22, R.x23, R.x24, R.x25, R.x26, R.x27, R.x28 }) |reg| {
        try std.testing.expect(poolHas(&mir_config.gpr_pool, reg));
        try std.testing.expect(poolHas(&mir_config.callee_gprs, reg));
    }
    for ([_]u8{ R.x0, R.x1, R.x16, R.x17, R.x18, R.x29, R.x30, R.sp }) |reg| {
        try std.testing.expect(!poolHas(&mir_config.gpr_pool, reg));
    }
    for (16..32) |fpr| {
        try std.testing.expect(poolHas(&mir_config.fpr_pool, @intCast(fpr)));
    }
    for (8..16) |fpr| {
        try std.testing.expect(poolHas(&mir_config.fpr_pool, @intCast(fpr)));
        try std.testing.expect(poolHas(&mir_config.callee_fprs, @intCast(fpr)));
    }
    try std.testing.expect(!poolHas(&mir_config.fpr_pool, 0));
    try std.testing.expect(!poolHas(&mir_config.fpr_pool, 1));
    try std.testing.expectEqual(@as(usize, 7), target.gpr_caller_count);
    try std.testing.expectEqual(@as(usize, 16), target.fpr_caller_count);
    try std.testing.expectError(error.InvalidRegister, mir_config.regFromId(31));
    try std.testing.expectError(error.InvalidRegister, mir_config.fprFromId(32));

    try std.testing.expectEqual(encode.InstId.ADD64rr, try mir_isel.requirePattern(.add, 64, null, &.{.ADD64rr}));
    try std.testing.expectEqual(encode.InstId.ADD32rr, try mir_isel.requirePattern(.add, 32, null, &.{.ADD32rr}));
    try std.testing.expectEqual(encode.InstId.SUB64rr, try mir_isel.requirePattern(.sub, 64, null, &.{.SUB64rr}));
    try std.testing.expectEqual(encode.InstId.AND64rr, try mir_isel.requirePattern(.and_, 64, null, &.{.AND64rr}));
    try std.testing.expectEqual(encode.InstId.ORR32rr, try mir_isel.requirePattern(.or_, 32, null, &.{.ORR32rr}));
    try std.testing.expectEqual(encode.InstId.EOR64rr, try mir_isel.requirePattern(.xor, 64, null, &.{.EOR64rr}));
    try std.testing.expectEqual(encode.InstId.MUL32rr, try mir_isel.requirePattern(.mul, 32, null, &.{.MUL32rr}));
    try std.testing.expectEqual(encode.InstId.SDIV64rr, try mir_isel.requirePattern(.sdiv, 64, null, &.{.SDIV64rr}));
    try std.testing.expectEqual(encode.InstId.UDIV32rr, try mir_isel.requirePattern(.udiv, 32, null, &.{.UDIV32rr}));
    try std.testing.expectEqual(encode.InstId.LSL64rr, try mir_isel.requirePattern(.shl, 64, null, &.{.LSL64rr}));
    try std.testing.expectEqual(encode.InstId.LSR32rr, try mir_isel.requirePattern(.lshr, 32, null, &.{.LSR32rr}));
    try std.testing.expectEqual(encode.InstId.ASR64rr, try mir_isel.requirePattern(.ashr, 64, null, &.{.ASR64rr}));
    try std.testing.expectEqual(encode.InstId.FADD32rr, try mir_isel.requirePattern(.fadd, 32, null, &.{.FADD32rr}));
    try std.testing.expectEqual(encode.InstId.FSUB64rr, try mir_isel.requirePattern(.fsub, 64, null, &.{.FSUB64rr}));
    try std.testing.expectEqual(encode.InstId.FMUL32rr, try mir_isel.requirePattern(.fmul, 32, null, &.{.FMUL32rr}));
    try std.testing.expectEqual(encode.InstId.FDIV64rr, try mir_isel.requirePattern(.fdiv, 64, null, &.{.FDIV64rr}));
    try std.testing.expectEqual(encode.InstId.FNEG32, try mir_isel.requirePattern(.fneg, 32, null, &.{.FNEG32}));
    try std.testing.expectEqual(encode.InstId.FABS64, try mir_isel.requirePattern(.fabs, 64, null, &.{.FABS64}));
    try std.testing.expectEqual(encode.InstId.CMP64rr, try mir_isel.requirePattern(.icmp, 64, .eq, &.{.CMP64rr}));
    try std.testing.expectEqual(encode.InstId.FCMP64, try mir_isel.requirePattern(.fcmp, 64, null, &.{.FCMP64}));
    try std.testing.expectEqual(encode.InstId.CSEL64rr, try mir_isel.requirePattern(.select, 64, null, &.{.CSEL64rr}));
    try std.testing.expectEqual(encode.InstId.SCVTF64, try mir_isel.requirePattern(.sitofp, 64, null, &.{.SCVTF64}));
    try std.testing.expectEqual(encode.InstId.UCVTF32, try mir_isel.requirePattern(.uitofp, 32, null, &.{.UCVTF32}));
    try std.testing.expectEqual(encode.InstId.FCVTZSD, try mir_isel.requirePattern(.fptosi, 64, null, &.{.FCVTZSD}));
    try std.testing.expectEqual(encode.InstId.FCVTZSS, try mir_isel.requirePattern(.fptosi, 32, null, &.{.FCVTZSS}));
    try std.testing.expectEqual(encode.InstId.FCVTZUD, try mir_isel.requirePattern(.fptoui, 64, null, &.{.FCVTZUD}));
    try std.testing.expectEqual(encode.InstId.FCVTS2D, try mir_isel.requirePattern(.fpext, 32, null, &.{.FCVTS2D}));
    try std.testing.expectEqual(encode.InstId.FCVTD2S, try mir_isel.requirePattern(.fptrunc, 64, null, &.{.FCVTD2S}));
    try std.testing.expectEqual(encode.InstId.LDR64rt, try mir_isel.requireOpName("load.i64", 1, &.{.LDR64rt}));
    try std.testing.expectEqual(encode.InstId.STR32rt, try mir_isel.requireOpName("store.i32", 2, &.{.STR32rt}));
    try std.testing.expectEqual(encode.InstId.B, try mir_isel.requireOpName("br", 1, &.{.B}));
    try std.testing.expectEqual(encode.InstId.BCC, try mir_isel.requireOpName("brif", 2, &.{.BCC}));
    try std.testing.expectEqual(encode.InstId.BL, try mir_isel.requireOpName("call", 1, &.{.BL}));
    try std.testing.expectEqual(encode.InstId.BLR, try mir_isel.requireOpName("call", 1, &.{.BLR}));
    try std.testing.expectEqual(encode.InstId.RET, try mir_isel.requireOpName("ret", 0, &.{.RET}));
    try std.testing.expectEqual(encode.InstId.ADRP, try mir_isel.requireOpName("global_addr", 1, &.{.ADRP}));
    try std.testing.expectEqual(encode.InstId.MSUB64rr, try mir_isel.requireInst(.MSUB64rr));
    try std.testing.expectEqualStrings("ADD64rr", encode.instDesc(.ADD64rr).name);
    try std.testing.expectError(error.Unsupported, mir_isel.requireOpName("missing.op", 0, &.{.NOP}));
    try std.testing.expectError(error.Unsupported, mir_isel.requirePattern(.add, 64, null, &.{.NOP}));
}

test "aarch64 mir support gate rejects unsupported constructs" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const supported =
        \\global @g: i64 = 1
        \\func @callee(%x: i64) -> i64 {
        \\entry:
        \\  %r = add.i64 %x, %x
        \\  ret %r
        \\}
        \\func @ok(%a: i64, %b: i64, %p: ptr, %f: f64) -> i64 {
        \\entry:
        \\  %buf = alloca.i64 4, align 8
        \\  %q = ptradd %buf, 0
        \\  store.i64 %q, %a, align 8
        \\  %l = load.i64 %q, align 8
        \\  %s = sdiv.safe.i64 %l, %b
        \\  %c = icmp.slt.i64 %s, %a
        \\  %sel = select %c, %s, %l
        \\  %ga = global.addr @g
        \\  %gv = load.i64 %ga, align 8
        \\  %call = call.i64 @callee(%sel)
        \\  %ind = call.i64 %p(%call)
        \\  %fi = fptosi.i64 %f
        \\  %sum = add.i64 %ind, %gv
        \\  %res = add.i64 %sum, %fi
        \\  ret %res
        \\}
    ;
    const mod = try text.parseModule(std.testing.allocator, &ctx, supported);
    for (mod.functions.items) |func| {
        try std.testing.expect(mir_codegen.supports(func));
    }

    try expectSupported(sourceTail);

    try expectUnsupported(sourceCustom);
    try expectUnsupported(sourceTrap);
    try expectUnsupported(sourceChecked);
    try expectUnsupported(sourceDynamicAlloca);
    try expectUnsupported(sourceOveralignedAlloca);
    try expectUnsupported(sourceWide);
    try expectUnsupported(sourceHalf);
    try expectUnsupported(sourceBf16);
    try expectUnsupported(sourceVector);
    try expectUnsupported(sourceSecret);
    try expectUnsupported(sourceFrameState);
    try expectUnsupported(sourceCustomCall);
}

const sourceCustom =
    \\callconv @vm on aarch64 {
    \\  args: x0
    \\  returns: x1
    \\}
    \\func callconv @vm @f(%x: i64) -> i64 {
    \\entry:
    \\  ret %x
    \\}
;

const sourceTail =
    \\func @tail(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 tail @callee(%x)
    \\  ret %r
    \\}
;

const sourceTrap =
    \\func @trap_fn(%p: ptr, %i: i64, %n: i64) -> void {
    \\entry:
    \\  check.null %p
    \\  check.bounds %i, %n
    \\  trap 7
    \\}
;

const sourceChecked =
    \\func @checked(%a: i64, %b: i64) -> i64 {
    \\entry:
    \\  %t = add.ovf.s.i64 %a, %b
    \\  %r = extract.0 %t
    \\  ret %r
    \\}
;

const sourceTuple =
    \\func @pair(%a: i64, %b: i64) -> (i64, i64) {
    \\entry:
    \\  ret %a, %b
    \\}
;

const sourceDynamicAlloca =
    \\func @dyn(%n: i64) -> i64 {
    \\entry:
    \\  %p = alloca.i64 %n, align 8
    \\  %one = const.i64 1
    \\  ret %one
    \\}
;

const sourceOveralignedAlloca =
    \\func @over(%n: i64) -> i64 {
    \\entry:
    \\  %p = alloca.i64 1, align 32
    \\  %one = const.i64 1
    \\  ret %one
    \\}
;

const sourceWide =
    \\func @wide(%a: i128) -> i128 {
    \\entry:
    \\  ret %a
    \\}
;

const sourceHalf =
    \\func @half(%a: f16) -> f16 {
    \\entry:
    \\  ret %a
    \\}
;

const sourceBf16 =
    \\func @bf(%a: bf16) -> bf16 {
    \\entry:
    \\  ret %a
    \\}
;

const sourceVector =
    \\func @vec(%a: v4xf32) -> v4xf32 {
    \\entry:
    \\  ret %a
    \\}
;

const sourceSecret =
    \\func @secret_fn(%a: i64, %b: i64) -> i64 {
    \\entry:
    \\  %sum = secret add.i64 %a, %b
    \\  ret %sum
    \\}
;

const sourceFrameState =
    \\func @frame_fn(%a: i64, %b: i64) -> i64 {
    \\entry:
    \\  %masked = add.i64 %a, %b, frame_state(%a, %b)
    \\  ret %masked
    \\}
;

const sourceCustomCall =
    \\callconv @vm on aarch64 {
    \\  args: x0
    \\  returns: x1
    \\}
    \\func callconv @vm @vm_fn(%x: i64) -> i64 {
    \\entry:
    \\  ret %x
    \\}
    \\func @caller(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 callconv @vm @vm_fn(%x)
    \\  ret %r
    \\}
;

fn expectSupported(source: []const u8) !void {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try text.parseModule(std.testing.allocator, &ctx, source);
    try std.testing.expect(mod.functions.items.len > 0);
    for (mod.functions.items) |func| {
        try std.testing.expect(mir_codegen.supports(func));
    }
}

fn expectUnsupported(source: []const u8) !void {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try text.parseModule(std.testing.allocator, &ctx, source);
    try std.testing.expect(mod.functions.items.len > 0);
    for (mod.functions.items) |func| {
        try std.testing.expect(!mir_codegen.supports(func));
    }
}

const Lowered = struct {
    arena: std.heap.ArenaAllocator,
    mir_func: *mir.Function,
    alloc: mir_regalloc.Alloc,
};

fn lowerOptimized(func: *const ir.Function) !Lowered {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    errdefer arena.deinit();
    const allocator = arena.allocator();
    const mir_func = try mir_lower.lower(allocator, func, &mir_config.lower_config);
    try mir_opt.optimize(allocator, mir_func, &mir_config.opt_config);
    const alloc = try mir_regalloc.allocate(allocator, mir_func, &mir_config.target_config);
    return .{
        .arena = arena,
        .mir_func = mir_func,
        .alloc = alloc,
    };
}

fn locationEql(a: mir_regalloc.Location, b: mir_regalloc.Location) bool {
    return switch (a) {
        .gpr => |ar| switch (b) {
            .gpr => |br| ar == br,
            else => false,
        },
        .fpr => |ax| switch (b) {
            .fpr => |bx| ax == bx,
            else => false,
        },
        .slot => switch (b) {
            .slot => true,
            else => false,
        },
        .unused => switch (b) {
            .unused => true,
            else => false,
        },
    };
}

const allocation_source =
    \\func @sum_loop(%n: i64) -> i64 {
    \\entry:
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%zero, %one, %n)
    \\loop(%sum: i64, %index: i64, %limit: i64):
    \\  %cond = icmp.sle.i64 %index, %limit
    \\  brif %cond, body, exit(%sum)
    \\body:
    \\  %next_sum = add.i64 %sum, %index
    \\  %next_index = add.i64 %index, %one
    \\  br loop(%next_sum, %next_index, %limit)
    \\exit(%result: i64):
    \\  ret %result
    \\}
    \\func @float_loop(%n: i64) -> f64 {
    \\entry:
    \\  %zero_i = const.i64 0
    \\  %one_i = const.i64 1
    \\  %zero_f = const.f64 0.0
    \\  %step = const.f64 0.5
    \\  br loop(%zero_i, %zero_f, %n)
    \\loop(%index: i64, %acc: f64, %limit: i64):
    \\  %cond = icmp.slt.i64 %index, %limit
    \\  brif %cond, body, exit(%acc)
    \\body:
    \\  %next_acc = fadd.f64 %acc, %step
    \\  %next_index = add.i64 %index, %one_i
    \\  br loop(%next_index, %next_acc, %limit)
    \\exit(%result: f64):
    \\  ret %result
    \\}
    \\func @callee(%x: i64) -> i64 {
    \\entry:
    \\  %r = add.i64 %x, %x
    \\  ret %r
    \\}
    \\func @gpr_pressure(%a: i64, %b: i64, %c: i64, %d: i64, %e: i64, %f: i64) -> i64 {
    \\entry:
    \\  %t0 = add.i64 %a, %b
    \\  %t1 = sub.i64 %b, %c
    \\  %t2 = xor.i64 %c, %d
    \\  %t3 = add.i64 %d, %e
    \\  %t4 = mul.i64 %e, %f
    \\  %t5 = xor.i64 %f, %a
    \\  %t6 = add.i64 %a, %c
    \\  %t7 = sub.i64 %b, %d
    \\  %r = call.i64 @callee(%t0)
    \\  %s0 = add.i64 %r, %t0
    \\  %s1 = add.i64 %s0, %t1
    \\  %s2 = add.i64 %s1, %t2
    \\  %s3 = add.i64 %s2, %t3
    \\  %s4 = add.i64 %s3, %t4
    \\  %s5 = add.i64 %s4, %t5
    \\  %s6 = add.i64 %s5, %t6
    \\  %s7 = add.i64 %s6, %t7
    \\  %u0 = add.i64 %s7, %a
    \\  %u1 = add.i64 %u0, %b
    \\  %u2 = add.i64 %u1, %c
    \\  %u3 = add.i64 %u2, %d
    \\  %u4 = add.i64 %u3, %e
    \\  %u5 = add.i64 %u4, %f
    \\  ret %u5
    \\}
    \\func @fcallee(%x: f64) -> f64 {
    \\entry:
    \\  ret %x
    \\}
    \\func @fpr_pressure(%a: f64, %b: f64, %c: f64, %d: f64, %e: f64, %f: f64, %g: f64, %h: f64) -> f64 {
    \\entry:
    \\  %t0 = fadd.f64 %a, %b
    \\  %t1 = fmul.f64 %c, %d
    \\  %t2 = fsub.f64 %e, %f
    \\  %t3 = fadd.f64 %g, %h
    \\  %s0 = fadd.f64 %t0, %t1
    \\  %s1 = fadd.f64 %t2, %t3
    \\  %r = call.f64 @fcallee(%s0)
    \\  %u0 = fadd.f64 %r, %t0
    \\  %u1 = fadd.f64 %u0, %t1
    \\  %u2 = fadd.f64 %u1, %t2
    \\  %u3 = fadd.f64 %u2, %t3
    \\  %u4 = fadd.f64 %u3, %a
    \\  %u5 = fadd.f64 %u4, %b
    \\  %u6 = fadd.f64 %u5, %c
    \\  %u7 = fadd.f64 %u6, %d
    \\  %u8 = fadd.f64 %u7, %e
    \\  %u9 = fadd.f64 %u8, %f
    \\  %u10 = fadd.f64 %u9, %g
    \\  %u11 = fadd.f64 %u10, %h
    \\  ret %u11
    \\}
;

fn findFunction(mod: *ir.Module, name: []const u8) !*ir.Function {
    for (mod.functions.items) |func| {
        if (std.mem.eql(u8, func.name, name)) return func;
    }
    return error.TestUnexpectedResult;
}

fn checkCoalescedLoop(lowered: *const Lowered) !void {
    var found_loop = false;
    var coalesced_edge = false;
    for (lowered.mir_func.blocks, 0..) |block, block_index| {
        if (block.params.len != 3) continue;
        found_loop = true;
        for (block.params) |param| {
            const ty = lowered.mir_func.vregs[param].ty;
            const loc = lowered.alloc.locations[param];
            if (ty.isFloat()) {
                try std.testing.expect(loc == .fpr);
            } else {
                try std.testing.expect(loc == .gpr);
            }
        }
        for (lowered.mir_func.blocks) |pred| {
            if (pred.insts.len == 0) continue;
            const term = pred.insts[pred.insts.len - 1];
            const edge = switch (term.op) {
                .br => switch (term.extra) {
                    .edge => |e| e,
                    else => continue,
                },
                .brif => switch (term.extra) {
                    .brif => |b| blk: {
                        if (b.then_edge.target == block_index) break :blk b.then_edge;
                        if (b.else_edge.target == block_index) break :blk b.else_edge;
                        continue;
                    },
                    else => continue,
                },
                else => continue,
            };
            if (edge.target != block_index or edge.args.len != 3) continue;
            var all_match = true;
            for (edge.args, 0..) |arg, i| {
                const param_loc = lowered.alloc.locations[block.params[i]];
                const arg_loc = lowered.alloc.locations[arg];
                if (!locationEql(param_loc, arg_loc)) all_match = false;
            }
            if (all_match) coalesced_edge = true;
        }
    }
    try std.testing.expect(found_loop);
    try std.testing.expect(coalesced_edge);
}

test "aarch64 mir allocator coalesces loop params and keeps call-crossing values in callee registers" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try text.parseModule(std.testing.allocator, &ctx, allocation_source);

    const sum_loop = try findFunction(mod, "sum_loop");
    var lowered_sum = try lowerOptimized(sum_loop);
    defer lowered_sum.arena.deinit();
    try checkCoalescedLoop(&lowered_sum);

    const float_loop = try findFunction(mod, "float_loop");
    var lowered_float = try lowerOptimized(float_loop);
    defer lowered_float.arena.deinit();
    try checkCoalescedLoop(&lowered_float);

    const gpr_pressure = try findFunction(mod, "gpr_pressure");
    var lowered_gpr = try lowerOptimized(gpr_pressure);
    defer lowered_gpr.arena.deinit();
    var callee_gpr_used = false;
    for (lowered_gpr.alloc.callee_used) |used| {
        if (used) callee_gpr_used = true;
    }
    try std.testing.expect(callee_gpr_used);
    var gpr_slots: usize = 0;
    for (lowered_gpr.alloc.locations, 0..) |loc, vreg| {
        if (lowered_gpr.mir_func.vregs[vreg].ty.isVoid()) continue;
        if (loc == .slot) gpr_slots += 1;
    }
    try std.testing.expect(gpr_slots > 0);

    const fpr_pressure = try findFunction(mod, "fpr_pressure");
    var lowered_fpr = try lowerOptimized(fpr_pressure);
    defer lowered_fpr.arena.deinit();
    var callee_fpr_used = false;
    for (lowered_fpr.alloc.callee_fpr_used) |used| {
        if (used) callee_fpr_used = true;
    }
    try std.testing.expect(callee_fpr_used);
    var fpr_slots: usize = 0;
    for (lowered_fpr.alloc.locations, 0..) |loc, vreg| {
        if (lowered_fpr.mir_func.vregs[vreg].ty.isVoid()) continue;
        if (loc == .slot) fpr_slots += 1;
    }
    try std.testing.expect(fpr_slots > 0);
    const frame = try @import("../../../../src/mir/frame/layout.zig").layoutFrame(
        lowered_fpr.arena.allocator(),
        lowered_fpr.mir_func,
        &lowered_fpr.alloc,
        0,
        &mir_config.target_config,
    );
    try std.testing.expect(frame.frame_size > 0);
}

fn freeCompiled(compiled: codegen.CompiledModule) void {
    std.testing.allocator.free(compiled.text);
    std.testing.allocator.free(compiled.functions);
    std.testing.allocator.free(compiled.relocs);
    std.testing.allocator.free(compiled.data);
    std.testing.allocator.free(compiled.globals);
    std.testing.allocator.free(compiled.traps);
}

test "aarch64 mir emits prologue, calls, and records unreachable traps" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const source =
        \\global @g: i64 = 1
        \\func @leaf(%a: i64, %b: i64) -> i64 {
        \\entry:
        \\  %s = add.i64 %a, %b
        \\  ret %s
        \\}
        \\func @dead() -> void {
        \\entry:
        \\  unreachable
        \\}
        \\func @with_call(%x: i64) -> i64 {
        \\entry:
        \\  %a = call.i64 @leaf(%x, %x)
        \\  ret %a
        \\}
    ;
    const mod = try text.parseModule(std.testing.allocator, &ctx, source);
    for (mod.functions.items) |func| {
        try std.testing.expect(mir_codegen.supports(func));
    }
    const compiled = try codegen.compileModule(std.testing.allocator, mod, .{});
    defer freeCompiled(compiled);

    try std.testing.expectEqual(@as(usize, 1), compiled.relocs.len);
    try std.testing.expectEqual(codegen.RelocKind.call26, compiled.relocs[0].kind);
    try std.testing.expectEqualStrings("leaf", compiled.relocs[0].symbol);
    try std.testing.expectEqual(@as(i64, 0), compiled.relocs[0].addend);

    try std.testing.expectEqual(@as(usize, 1), compiled.traps.len);
    try std.testing.expectEqual(@as(u16, 0), compiled.traps[0].code);
    const trap_offset: usize = compiled.traps[0].offset;
    const trap_word = std.mem.readInt(u32, compiled.text[trap_offset..][0..4], .little);
    try std.testing.expectEqual(@as(u32, 0xD4200000), trap_word);

    for (compiled.functions) |info| {
        const start: usize = info.offset;
        const end: usize = start + info.size;
        try std.testing.expectEqual(@as(u32, 0), info.offset % 16);
        try std.testing.expectEqualSlices(u8, &.{ 0x5F, 0x24, 0x03, 0xD5 }, compiled.text[start..][0..4]);
        try std.testing.expectEqualSlices(u8, &.{ 0x3F, 0x23, 0x03, 0xD5 }, compiled.text[start + 4 ..][0..4]);
        if (std.mem.eql(u8, info.name, "with_call")) {
            try std.testing.expectEqualSlices(u8, &.{ 0xFD, 0x7B, 0xBF, 0xA9 }, compiled.text[start + 8 ..][0..4]);
        } else {
            try std.testing.expect(!std.mem.eql(u8, &.{ 0xFD, 0x7B, 0xBF, 0xA9 }, compiled.text[start + 8 ..][0..4]));
        }
        if (std.mem.eql(u8, info.name, "dead")) {
            try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0x20, 0xD4 }, compiled.text[end - 4 .. end]);
        } else {
            try std.testing.expectEqualSlices(u8, &.{ 0xC0, 0x03, 0x5F, 0xD6 }, compiled.text[end - 4 .. end]);
        }
    }
}
