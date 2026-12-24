const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const types = @import("../../../../src/ir/types.zig");
const builder_mod = @import("../../../../src/ir/builder.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const encode = @import("x86_64_gen");
const mir_isel = @import("../../../../src/backend/x86_64/mir/isel.zig");

const FunctionBuilder = builder_mod.FunctionBuilder;
const Type = types.Type;
const Jit = jit_mod.Jit;

fn lookupFunction(comptime Fn: type, jit: *Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.TestUnexpectedResult;
    return @ptrCast(@alignCast(raw));
}

test "x86 mir isel selects integer binary, shift, divide, and const forms" {
    const widths = [_]u16{ 1, 8, 16, 32, 64 };
    for (widths) |bits| {
        const reg_bits: u16 = if (bits == 32) 32 else 64;
        const add_id: encode.InstId = if (bits == 32) .ADD32rr else .ADD64rr;
        const sub_id: encode.InstId = if (bits == 32) .SUB32rr else .SUB64rr;
        const mul_id: encode.InstId = if (bits == 32) .IMUL32rr else .IMUL64rr;
        const and_id: encode.InstId = if (bits == 32) .AND32rr else .AND64rr;
        const or_id: encode.InstId = if (bits == 32) .OR32rr else .OR64rr;
        const xor_id: encode.InstId = if (bits == 32) .XOR32rr else .XOR64rr;
        const shl_imm: encode.InstId = if (bits == 32) .SHL32ri8 else .SHL64ri8;
        const shl_reg: encode.InstId = if (bits == 32) .SHL32rCL else .SHL64rCL;
        const shr_imm: encode.InstId = if (bits == 32) .SHR32ri8 else .SHR64ri8;
        const shr_reg: encode.InstId = if (bits == 32) .SHR32rCL else .SHR64rCL;
        const sar_imm: encode.InstId = if (bits == 32) .SAR32ri8 else .SAR64ri8;
        const sar_reg: encode.InstId = if (bits == 32) .SAR32rCL else .SAR64rCL;
        const div_id: encode.InstId = if (bits == 32) .DIV32r else .DIV64r;
        const idiv_id: encode.InstId = if (bits == 32) .IDIV32r else .IDIV64r;
        try std.testing.expectEqual(reg_bits, try mir_isel.intPatternBits(bits));
        try std.testing.expectEqual(add_id, try mir_isel.requireIntBinary(.add, bits, &.{add_id}));
        try std.testing.expectEqual(sub_id, try mir_isel.requireIntBinary(.sub, bits, &.{sub_id}));
        try std.testing.expectEqual(mul_id, try mir_isel.requireIntBinary(.mul, bits, &.{mul_id}));
        try std.testing.expectEqual(and_id, try mir_isel.requireIntBinary(.and_, bits, &.{and_id}));
        try std.testing.expectEqual(or_id, try mir_isel.requireIntBinary(.or_, bits, &.{or_id}));
        try std.testing.expectEqual(xor_id, try mir_isel.requireIntBinary(.xor, bits, &.{xor_id}));
        try std.testing.expectEqual(shl_imm, try mir_isel.requireIntBinary(.shl, bits, &.{shl_imm}));
        try std.testing.expectEqual(shl_reg, try mir_isel.requireIntBinary(.shl, bits, &.{shl_reg}));
        try std.testing.expectEqual(shr_imm, try mir_isel.requireIntBinary(.lshr, bits, &.{shr_imm}));
        try std.testing.expectEqual(shr_reg, try mir_isel.requireIntBinary(.lshr, bits, &.{shr_reg}));
        try std.testing.expectEqual(sar_imm, try mir_isel.requireIntBinary(.ashr, bits, &.{sar_imm}));
        try std.testing.expectEqual(sar_reg, try mir_isel.requireIntBinary(.ashr, bits, &.{sar_reg}));
        try std.testing.expectEqual(div_id, try mir_isel.requireDiv(.udiv, bits, &.{div_id}));
        try std.testing.expectEqual(div_id, try mir_isel.requireDiv(.urem, bits, &.{div_id}));
        try std.testing.expectEqual(idiv_id, try mir_isel.requireDiv(.sdiv, bits, &.{idiv_id}));
        try std.testing.expectEqual(idiv_id, try mir_isel.requireDiv(.srem, bits, &.{idiv_id}));
        try std.testing.expectEqual(div_id, try mir_isel.requireDiv(.udiv_safe, bits, &.{div_id}));
        try std.testing.expectEqual(div_id, try mir_isel.requireDiv(.urem_safe, bits, &.{div_id}));
        try std.testing.expectEqual(idiv_id, try mir_isel.requireDiv(.sdiv_safe, bits, &.{idiv_id}));
        try std.testing.expectEqual(idiv_id, try mir_isel.requireDiv(.srem_safe, bits, &.{idiv_id}));
        const select_id: encode.InstId = if (bits == 32) .CMOV32rr else .CMOV64rr;
        try std.testing.expectEqual(select_id, try mir_isel.requireSelect(bits, &.{select_id}));
    }

    try std.testing.expectEqual(encode.InstId.ADD64ri32, try mir_isel.requirePattern(.add, 64, null, &.{.ADD64ri32}));
    try std.testing.expectEqual(encode.InstId.SUB32ri8, try mir_isel.requirePattern(.sub, 32, null, &.{.SUB32ri8}));
    try std.testing.expectEqual(encode.InstId.IMUL64rri, try mir_isel.requirePattern(.mul, 64, null, &.{.IMUL64rri}));
    try std.testing.expectEqual(encode.InstId.IMUL32rri, try mir_isel.requirePattern(.mul, 32, null, &.{.IMUL32rri}));
    try std.testing.expectEqual(encode.InstId.MOV64ri, try mir_isel.requirePattern(.const_int, 64, null, &.{.MOV64ri}));
    try std.testing.expectEqual(encode.InstId.MOV32ri, try mir_isel.requirePattern(.const_int, 32, null, &.{.MOV32ri}));
    try std.testing.expectEqual(encode.InstId.LEA64rm, try mir_isel.requirePattern(.ptradd, 64, null, &.{.LEA64rm}));
    try std.testing.expectEqual(encode.InstId.LEA32rm, try mir_isel.requirePattern(.ptradd, 32, null, &.{.LEA32rm}));
}

test "x86 mir isel selects float, comparison, select, and conversion forms" {
    try std.testing.expectEqual(encode.InstId.ADDSSrr, try mir_isel.requirePattern(.fadd, 32, null, &.{.ADDSSrr}));
    try std.testing.expectEqual(encode.InstId.ADDSDrr, try mir_isel.requirePattern(.fadd, 64, null, &.{.ADDSDrr}));
    try std.testing.expectEqual(encode.InstId.SUBSSrr, try mir_isel.requirePattern(.fsub, 32, null, &.{.SUBSSrr}));
    try std.testing.expectEqual(encode.InstId.SUBSDrr, try mir_isel.requirePattern(.fsub, 64, null, &.{.SUBSDrr}));
    try std.testing.expectEqual(encode.InstId.MULSSrr, try mir_isel.requirePattern(.fmul, 32, null, &.{.MULSSrr}));
    try std.testing.expectEqual(encode.InstId.MULSDrr, try mir_isel.requirePattern(.fmul, 64, null, &.{.MULSDrr}));
    try std.testing.expectEqual(encode.InstId.DIVSSrr, try mir_isel.requirePattern(.fdiv, 32, null, &.{.DIVSSrr}));
    try std.testing.expectEqual(encode.InstId.DIVSDrr, try mir_isel.requirePattern(.fdiv, 64, null, &.{.DIVSDrr}));

    try std.testing.expectEqual(encode.InstId.XOR64rr, try mir_isel.requireFloatUnary(.fneg, 32));
    try std.testing.expectEqual(encode.InstId.XOR64rr, try mir_isel.requireFloatUnary(.fneg, 64));
    try std.testing.expectEqual(encode.InstId.AND64rr, try mir_isel.requireFloatUnary(.fabs, 32));
    try std.testing.expectEqual(encode.InstId.AND64rr, try mir_isel.requireFloatUnary(.fabs, 64));

    const int_preds = [_]ir.CmpPred{ .eq, .ne, .ult, .ule, .ugt, .uge, .slt, .sle, .sgt, .sge };
    for (int_preds) |pred| {
        try std.testing.expectEqual(encode.InstId.CMP64rr, try mir_isel.requirePattern(.icmp, 64, pred, &.{.CMP64rr}));
        try std.testing.expectEqual(encode.InstId.CMP32rr, try mir_isel.requirePattern(.icmp, 32, pred, &.{.CMP32rr}));
        try std.testing.expectEqual(encode.InstId.CMP64ri32, try mir_isel.requirePattern(.icmp, 64, pred, &.{.CMP64ri32}));
    }

    const float_preds = [_]ir.CmpPred{ .eq, .ne, .oeq, .one, .olt, .ole, .ogt, .oge, .ord, .uno };
    for (float_preds) |pred| {
        try std.testing.expectEqual(encode.InstId.UCOMISSrr, try mir_isel.requireFcmp(32, pred, &.{.UCOMISSrr}));
        try std.testing.expectEqual(encode.InstId.UCOMISDrr, try mir_isel.requireFcmp(64, pred, &.{.UCOMISDrr}));
    }

    try std.testing.expectEqual(encode.InstId.SHL64ri8, try mir_isel.requireCast(.sext, 1, 64, &.{.SHL64ri8}));
    try std.testing.expectEqual(encode.InstId.MOVSX64r8, try mir_isel.requireCast(.sext, 8, 64, &.{.MOVSX64r8}));
    try std.testing.expectEqual(encode.InstId.MOVSX64r16, try mir_isel.requireCast(.sext, 16, 64, &.{.MOVSX64r16}));
    try std.testing.expectEqual(encode.InstId.MOVSXD64, try mir_isel.requireCast(.sext, 32, 64, &.{.MOVSXD64}));
    try std.testing.expectEqual(encode.InstId.AND32ri8, try mir_isel.requireCast(.zext, 1, 32, &.{.AND32ri8}));
    try std.testing.expectEqual(encode.InstId.MOVZX32r8, try mir_isel.requireCast(.zext, 8, 32, &.{.MOVZX32r8}));
    try std.testing.expectEqual(encode.InstId.MOVZX32r16, try mir_isel.requireCast(.zext, 16, 32, &.{.MOVZX32r16}));
    try std.testing.expectEqual(encode.InstId.MOV32rr, try mir_isel.requireCast(.zext, 32, 64, &.{.MOV32rr}));
    try std.testing.expectEqual(encode.InstId.AND32ri8, try mir_isel.requireCast(.trunc, 64, 1, &.{.AND32ri8}));
    try std.testing.expectEqual(encode.InstId.MOVZX32r8, try mir_isel.requireCast(.trunc, 64, 8, &.{.MOVZX32r8}));
    try std.testing.expectEqual(encode.InstId.MOVZX32r16, try mir_isel.requireCast(.trunc, 64, 16, &.{.MOVZX32r16}));
    try std.testing.expectEqual(encode.InstId.MOV32rr, try mir_isel.requireCast(.trunc, 64, 32, &.{.MOV32rr}));

    try std.testing.expectEqual(encode.InstId.MOVDXmmGpr32, try mir_isel.requireBitcast(false, 32, &.{.MOVDXmmGpr32}));
    try std.testing.expectEqual(encode.InstId.MOVQXmmGpr64, try mir_isel.requireBitcast(false, 64, &.{.MOVQXmmGpr64}));
    try std.testing.expectEqual(encode.InstId.MOVDGprXmm32, try mir_isel.requireBitcast(true, 32, &.{.MOVDGprXmm32}));
    try std.testing.expectEqual(encode.InstId.MOVQGprXmm64, try mir_isel.requireBitcast(true, 64, &.{.MOVQGprXmm64}));

    try std.testing.expectEqual(encode.InstId.CVTSI2SS64, try mir_isel.requirePattern(.sitofp, 32, null, &.{.CVTSI2SS64}));
    try std.testing.expectEqual(encode.InstId.CVTSI2SD64, try mir_isel.requirePattern(.sitofp, 64, null, &.{.CVTSI2SD64}));
    try std.testing.expectEqual(encode.InstId.CVTSI2SS64, try mir_isel.requirePattern(.uitofp, 32, null, &.{.CVTSI2SS64}));
    try std.testing.expectEqual(encode.InstId.CVTSI2SD64, try mir_isel.requirePattern(.uitofp, 64, null, &.{.CVTSI2SD64}));
    try std.testing.expectEqual(encode.InstId.CVTTSS2SI64, try mir_isel.requirePattern(.fptosi, 32, null, &.{.CVTTSS2SI64}));
    try std.testing.expectEqual(encode.InstId.CVTTSD2SI64, try mir_isel.requirePattern(.fptosi, 64, null, &.{.CVTTSD2SI64}));
    try std.testing.expectEqual(encode.InstId.CVTTSS2SI64, try mir_isel.requirePattern(.fptoui, 32, null, &.{.CVTTSS2SI64}));
    try std.testing.expectEqual(encode.InstId.CVTTSD2SI64, try mir_isel.requirePattern(.fptoui, 64, null, &.{.CVTTSD2SI64}));
    try std.testing.expectEqual(encode.InstId.CVTSS2SDrr, try mir_isel.requirePattern(.fpext, 32, null, &.{.CVTSS2SDrr}));
    try std.testing.expectEqual(encode.InstId.CVTSD2SSrr, try mir_isel.requirePattern(.fptrunc, 64, null, &.{.CVTSD2SSrr}));
}

test "x86 mir isel selects memory, control flow, metadata, and rejects unsupported forms" {
    try std.testing.expectEqual(encode.InstId.MOVZX32m8, try mir_isel.requireOpName("load.i8", 1, &.{.MOVZX32m8}));
    try std.testing.expectEqual(encode.InstId.MOVZX32m16, try mir_isel.requireOpName("load.i16", 1, &.{.MOVZX32m16}));
    try std.testing.expectEqual(encode.InstId.MOV32rm, try mir_isel.requireOpName("load.i32", 1, &.{.MOV32rm}));
    try std.testing.expectEqual(encode.InstId.MOV64rm, try mir_isel.requireOpName("load.i64", 1, &.{.MOV64rm}));
    try std.testing.expectEqual(encode.InstId.MOVSSrm, try mir_isel.requireOpName("load.f32", 1, &.{.MOVSSrm}));
    try std.testing.expectEqual(encode.InstId.MOVSDrm, try mir_isel.requireOpName("load.f64", 1, &.{.MOVSDrm}));
    try std.testing.expectEqual(encode.InstId.MOV8mr, try mir_isel.requireOpName("store.i8", 2, &.{.MOV8mr}));
    try std.testing.expectEqual(encode.InstId.MOV16mr, try mir_isel.requireOpName("store.i16", 2, &.{.MOV16mr}));
    try std.testing.expectEqual(encode.InstId.MOV32mr, try mir_isel.requireOpName("store.i32", 2, &.{.MOV32mr}));
    try std.testing.expectEqual(encode.InstId.MOV64mr, try mir_isel.requireOpName("store.i64", 2, &.{.MOV64mr}));
    try std.testing.expectEqual(encode.InstId.MOVSSmr, try mir_isel.requireOpName("store.f32", 2, &.{.MOVSSmr}));
    try std.testing.expectEqual(encode.InstId.MOVSDmr, try mir_isel.requireOpName("store.f64", 2, &.{.MOVSDmr}));

    try std.testing.expectEqual(encode.InstId.LEA64rip, try mir_isel.requireOpName("global_addr", 1, &.{.LEA64rip}));
    try std.testing.expectEqual(encode.InstId.CALLrel32, try mir_isel.requireOpName("call", 1, &.{.CALLrel32}));
    try std.testing.expectEqual(encode.InstId.CALL64r, try mir_isel.requireOpName("call", 1, &.{.CALL64r}));
    try std.testing.expectEqual(encode.InstId.JMPrel32, try mir_isel.requireOpName("br", 1, &.{.JMPrel32}));
    try std.testing.expectEqual(encode.InstId.JCCrel32, try mir_isel.requireOpName("brif", 2, &.{.JCCrel32}));
    try std.testing.expectEqual(encode.InstId.RET64, try mir_isel.requireOpName("ret", 0, &.{.RET64}));
    try std.testing.expectEqual(encode.InstId.LEA64rm, try mir_isel.requireInst(.LEA64rm));

    const add_desc = encode.instDesc(encode.InstId.ADD64rr);
    try std.testing.expectEqualStrings("ADD64rr", add_desc.name);
    try std.testing.expectEqual(@as(u8, 2), add_desc.operand_count);
    try std.testing.expect(add_desc.flags.writes.len > 0);
    try std.testing.expectEqualStrings("alu", add_desc.sched.unit);
    try std.testing.expect(add_desc.pattern_index != 65535);
    const add_dst = encode.operands[add_desc.operand_start];
    try std.testing.expectEqualStrings("dst", add_dst.name);
    try std.testing.expectEqualStrings("src1", add_dst.tied_alias.?);
    const div_desc = encode.instDesc(encode.InstId.DIV32r);
    try std.testing.expectEqual(@as(u8, 2), div_desc.operand_count);
    try std.testing.expect(encode.operands[div_desc.operand_start].optional);
    try std.testing.expectEqualStrings("divisor", encode.operands[div_desc.operand_start + 1].name);

    try std.testing.expectError(error.Unsupported, mir_isel.requirePattern(.fneg, 64, null, &.{.XOR64rr}));
    try std.testing.expectError(error.Unsupported, mir_isel.requirePattern(.add, 128, null, &.{.ADD64rr}));
    try std.testing.expectError(error.Unsupported, mir_isel.requireIntBinary(.add, 7, &.{.ADD64rr}));
    try std.testing.expectError(error.Unsupported, mir_isel.requireDiv(.udiv, 128, &.{.DIV64r}));
    try std.testing.expectError(error.Unsupported, mir_isel.requireSelect(128, &.{.CMOV64rr}));
    try std.testing.expectError(error.Unsupported, mir_isel.requireOpName("missing.op", 0, &.{.NOP}));
    try std.testing.expectError(error.Unsupported, mir_isel.requirePattern(.add, 64, null, &.{.NOP}));
    try std.testing.expectError(error.Unsupported, mir_isel.requireCast(.sext, 7, 64, &.{.MOVSX64r8}));
    try std.testing.expectError(error.Unsupported, mir_isel.requireBitcast(false, 16, &.{.MOVDXmmGpr32}));
    try std.testing.expectError(error.Unsupported, mir_isel.requireFcmp(16, null, &.{.UCOMISSrr}));
    try std.testing.expectError(error.Unsupported, mir_isel.requireFloatUnary(.fneg, 16));
    try std.testing.expectError(error.Unsupported, mir_isel.requireFloatUnary(.fadd, 32));
}

test "x86 mir jit exercises generated isel through emission" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("x86_isel_jit_mod");
    const i32_ty = try ctx.typeInt(32);
    const f64_ty = try ctx.typeFloat(64);
    const f32_ty = try ctx.typeFloat(32);

    const div_params = [_]*const Type{ i32_ty, i32_ty };
    const divmod = try mod.createFunction("divmod32", .c, &div_params, i32_ty);
    {
        var fb = try FunctionBuilder.init(divmod);
        const a = try fb.paramVar(0, "a");
        const b = try fb.paramVar(1, "b");
        const q = try fb.binary(.sdiv, try fb.use(a), try fb.use(b), .{});
        const r = try fb.binary(.srem, try fb.use(a), try fb.use(b), .{});
        const uq = try fb.binary(.udiv, try fb.use(a), try fb.use(b), .{});
        const ur = try fb.binary(.urem, try fb.use(a), try fb.use(b), .{});
        const sum = try fb.binary(.add, q, r, .{});
        const usum = try fb.binary(.add, uq, ur, .{});
        const zero = try fb.constInt(i32_ty, 0);
        const cond = try fb.icmp(.sgt, try fb.use(b), zero);
        const selected = try fb.select(cond, sum, usum);
        _ = try fb.ret(selected);
    }

    const float_params = [_]*const Type{ f64_ty, f64_ty };
    const float_ops = try mod.createFunction("float_ops", .c, &float_params, f64_ty);
    {
        var fb = try FunctionBuilder.init(float_ops);
        const x = try fb.paramVar(0, "x");
        const y = try fb.paramVar(1, "y");
        const diff = try fb.binary(.fsub, try fb.use(x), try fb.use(y), .{});
        const mag = try fb.unary(.fabs, diff, .{});
        const neg = try fb.unary(.fneg, try fb.use(y), .{});
        const cond = try fb.fcmp(.olt, try fb.use(x), try fb.use(y));
        const selected = try fb.select(cond, mag, neg);
        _ = try fb.ret(try fb.freeze(selected));
    }

    const bit_params = [_]*const Type{f32_ty};
    const bits = try mod.createFunction("float_bits", .c, &bit_params, i32_ty);
    {
        var fb = try FunctionBuilder.init(bits);
        const x = try fb.paramVar(0, "x");
        _ = try fb.ret(try fb.convert(.bitcast, try fb.use(x), i32_ty));
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const DivFn = *const fn (i32, i32) callconv(.c) i32;
    const div_fn = try lookupFunction(DivFn, &jit, "divmod32");
    try std.testing.expectEqual(@as(i32, 5), div_fn(17, 5));
    try std.testing.expectEqual(@as(i32, 16), div_fn(100, 7));

    const FloatFn = *const fn (f64, f64) callconv(.c) f64;
    const float_fn = try lookupFunction(FloatFn, &jit, "float_ops");
    try std.testing.expectEqual(@as(f64, 5.0), float_fn(2.0, 7.0));
    try std.testing.expectEqual(@as(f64, -7.0), float_fn(9.0, 7.0));

    const BitsFn = *const fn (f32) callconv(.c) i32;
    const bits_fn = try lookupFunction(BitsFn, &jit, "float_bits");
    try std.testing.expectEqual(@as(i32, 0x3F800000), bits_fn(1.0));
}
