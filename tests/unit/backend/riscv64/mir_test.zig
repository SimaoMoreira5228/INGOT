const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const encode = @import("riscv64_gen");
const mir_config = @import("../../../../src/backend/riscv64/mir/config.zig");
const mir_isel = @import("../../../../src/backend/riscv64/mir/isel.zig");
const mir_codegen = @import("../../../../src/backend/riscv64/mir/codegen.zig");
const codegen = @import("../../../../src/backend/riscv64/mod.zig");

const R = encode.Regs;
const F = encode.FRegs;

fn poolHas(pool: []const u8, value: u8) bool {
    for (pool) |item| {
        if (item == value) return true;
    }
    return false;
}

test "riscv64 mir config exposes generated register pools and isel forms" {
    const target = mir_config.target_config;
    try std.testing.expectEqual(@as(u64, 16), target.stack_alignment);
    try std.testing.expectEqual(@as(u64, 8), target.word_size);
    try std.testing.expectEqual(@as(u64, 8), target.frame_alignment);
    try std.testing.expectEqual(@as(u64, 16), target.entry_stack_offset);
    try std.testing.expect(mir_config.lower_config.custom_conventions);
    try std.testing.expect(mir_config.lower_config.tail_calls);
    try std.testing.expectEqual(@as(u32, 16), mir_config.lower_config.max_alloca_alignment);
    try std.testing.expectEqual(@as(u16, 12), mir_config.opt_config.immediate_bits);

    for ([_]u8{ R.t3, R.t4, R.t5, R.t6 }) |reg| {
        try std.testing.expect(poolHas(&mir_config.gpr_pool, reg));
    }
    for ([_]u8{ R.s1, R.s2, R.s3, R.s4, R.s5, R.s6, R.s7, R.s8, R.s9, R.s10, R.s11 }) |reg| {
        try std.testing.expect(poolHas(&mir_config.gpr_pool, reg));
        try std.testing.expect(poolHas(&mir_config.callee_gprs, reg));
    }
    for ([_]u8{ R.zero, R.ra, R.sp, R.gp, R.tp, R.t0, R.t1, R.t2, R.s0, R.a0, R.a7 }) |reg| {
        try std.testing.expect(!poolHas(&mir_config.gpr_pool, reg));
    }
    for ([_]u8{ F.ft2, F.ft3, F.ft4, F.ft5, F.ft6, F.ft7, F.ft8, F.ft9, F.ft10, F.ft11 }) |fpr| {
        try std.testing.expect(poolHas(&mir_config.fpr_pool, fpr));
    }
    for ([_]u8{ F.fs0, F.fs1, F.fs2, F.fs3, F.fs4, F.fs5, F.fs6, F.fs7, F.fs8, F.fs9, F.fs10, F.fs11 }) |fpr| {
        try std.testing.expect(poolHas(&mir_config.fpr_pool, fpr));
        try std.testing.expect(poolHas(&mir_config.callee_fprs, fpr));
    }
    for ([_]u8{ F.ft0, F.ft1, F.fa0, F.fa7 }) |fpr| {
        try std.testing.expect(!poolHas(&mir_config.fpr_pool, fpr));
    }
    try std.testing.expectEqual(@as(usize, 4), target.gpr_caller_count);
    try std.testing.expectEqual(@as(usize, 10), target.fpr_caller_count);
    try std.testing.expectError(error.InvalidRegister, mir_config.regFromId(32));
    try std.testing.expectError(error.InvalidRegister, mir_config.fprFromId(32));

    try std.testing.expectEqual(encode.InstId.ADD, try mir_isel.requirePattern(.add, 64, null, &.{.ADD}));
    try std.testing.expectEqual(encode.InstId.ADDW, try mir_isel.requirePattern(.add, 32, null, &.{.ADDW}));
    try std.testing.expectEqual(encode.InstId.SUB, try mir_isel.requirePattern(.sub, 64, null, &.{.SUB}));
    try std.testing.expectEqual(encode.InstId.SUBW, try mir_isel.requirePattern(.sub, 32, null, &.{.SUBW}));
    try std.testing.expectEqual(encode.InstId.AND, try mir_isel.requirePattern(.and_, 64, null, &.{.AND}));
    try std.testing.expectEqual(encode.InstId.OR, try mir_isel.requirePattern(.or_, 64, null, &.{.OR}));
    try std.testing.expectEqual(encode.InstId.XOR, try mir_isel.requirePattern(.xor, 64, null, &.{.XOR}));
    try std.testing.expectEqual(encode.InstId.MUL, try mir_isel.requirePattern(.mul, 64, null, &.{.MUL}));
    try std.testing.expectEqual(encode.InstId.MULW, try mir_isel.requirePattern(.mul, 32, null, &.{.MULW}));
    try std.testing.expectEqual(encode.InstId.DIV, try mir_isel.requirePattern(.sdiv, 64, null, &.{.DIV}));
    try std.testing.expectEqual(encode.InstId.DIVUW, try mir_isel.requirePattern(.udiv, 32, null, &.{.DIVUW}));
    try std.testing.expectEqual(encode.InstId.REM, try mir_isel.requirePattern(.srem, 64, null, &.{.REM}));
    try std.testing.expectEqual(encode.InstId.REMUW, try mir_isel.requirePattern(.urem, 32, null, &.{.REMUW}));
    try std.testing.expectEqual(encode.InstId.SLL, try mir_isel.requirePattern(.shl, 64, null, &.{.SLL}));
    try std.testing.expectEqual(encode.InstId.SRLW, try mir_isel.requirePattern(.lshr, 32, null, &.{.SRLW}));
    try std.testing.expectEqual(encode.InstId.SRA, try mir_isel.requirePattern(.ashr, 64, null, &.{.SRA}));
    try std.testing.expectEqual(encode.InstId.FADD32, try mir_isel.requirePattern(.fadd, 32, null, &.{.FADD32}));
    try std.testing.expectEqual(encode.InstId.FSUB64, try mir_isel.requirePattern(.fsub, 64, null, &.{.FSUB64}));
    try std.testing.expectEqual(encode.InstId.FMUL32, try mir_isel.requirePattern(.fmul, 32, null, &.{.FMUL32}));
    try std.testing.expectEqual(encode.InstId.FDIV64, try mir_isel.requirePattern(.fdiv, 64, null, &.{.FDIV64}));
    try std.testing.expectEqual(encode.InstId.FNEG32, try mir_isel.requirePattern(.fneg, 32, null, &.{.FNEG32}));
    try std.testing.expectEqual(encode.InstId.FABS64, try mir_isel.requirePattern(.fabs, 64, null, &.{.FABS64}));
    try std.testing.expectEqual(encode.InstId.SLT, try mir_isel.requirePattern(.icmp, 64, .slt, &.{.SLT}));
    try std.testing.expectEqual(encode.InstId.SLTU, try mir_isel.requirePattern(.icmp, 64, .ult, &.{.SLTU}));
    try std.testing.expectEqual(encode.InstId.FEQ64, try mir_isel.requirePattern(.fcmp, 64, .oeq, &.{.FEQ64}));
    try std.testing.expectEqual(encode.InstId.FLT32, try mir_isel.requirePattern(.fcmp, 32, .olt, &.{.FLT32}));
    try std.testing.expectEqual(encode.InstId.FLE64, try mir_isel.requirePattern(.fcmp, 64, .ole, &.{.FLE64}));
    try std.testing.expectEqual(encode.InstId.FCVT_D_L, try mir_isel.requirePattern(.sitofp, 64, null, &.{.FCVT_D_L}));
    try std.testing.expectEqual(encode.InstId.FCVT_S_LU, try mir_isel.requirePattern(.uitofp, 32, null, &.{.FCVT_S_LU}));
    try std.testing.expectEqual(encode.InstId.FCVT_W_S_RTZ, try mir_isel.requirePattern(.fptosi, 32, null, &.{.FCVT_W_S_RTZ}));
    try std.testing.expectEqual(encode.InstId.FCVT_LU_D_RTZ, try mir_isel.requirePattern(.fptoui, 64, null, &.{.FCVT_LU_D_RTZ}));
    try std.testing.expectEqual(encode.InstId.FCVT_D_S, try mir_isel.requirePattern(.fpext, 32, null, &.{.FCVT_D_S}));
    try std.testing.expectEqual(encode.InstId.FCVT_S_D, try mir_isel.requirePattern(.fptrunc, 64, null, &.{.FCVT_S_D}));
    try std.testing.expectEqual(encode.InstId.LBU, try mir_isel.requireOpName("load.i8", 1, &.{.LBU}));
    try std.testing.expectEqual(encode.InstId.LD, try mir_isel.requireOpName("load.i64", 1, &.{.LD}));
    try std.testing.expectEqual(encode.InstId.SW, try mir_isel.requireOpName("store.i32", 2, &.{.SW}));
    try std.testing.expectEqual(encode.InstId.FLW, try mir_isel.requireOpName("load.f32", 1, &.{.FLW}));
    try std.testing.expectEqual(encode.InstId.FSD, try mir_isel.requireOpName("store.f64", 2, &.{.FSD}));
    try std.testing.expectEqual(encode.InstId.RET, try mir_isel.requireOpName("ret", 0, &.{.RET}));
    try std.testing.expectEqual(encode.InstId.JALR, try mir_isel.requireOpName("call", 1, &.{.JALR}));
    try std.testing.expectEqual(encode.InstId.AUIPC, try mir_isel.requireOpName("global_addr", 1, &.{.AUIPC}));
    try std.testing.expectEqual(encode.InstId.EBREAK, try mir_isel.requireInst(.EBREAK));
    try std.testing.expectEqual(encode.InstId.NOP, try mir_isel.requireInst(.NOP));
    try std.testing.expectEqual(encode.InstId.FCVT_L_D_RTZ, try mir_isel.requireInst(.FCVT_L_D_RTZ));
    try std.testing.expectError(error.Unsupported, mir_isel.requireOpName("missing.op", 0, &.{.NOP}));
    try std.testing.expectError(error.Unsupported, mir_isel.requirePattern(.add, 64, null, &.{.NOP}));

    try std.testing.expectEqualStrings("ADD", encode.instDesc(.ADD).name);
    const leaf = encode.Query{ .int = 1 };
    const args = [_]encode.Query{ leaf, leaf };
    const tree = encode.Query{ .op = .{ .name = "add.i64", .args = &args } };
    var matches: [16]encode.Match = undefined;
    const count = encode.matchTree(&matches, &tree);
    try std.testing.expect(count > 0);
    try std.testing.expectEqual(encode.InstId.ADD, matches[0].inst);
}

test "riscv64 mir support gate rejects unsupported constructs" {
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

    try expectUnsupported(sourceChecked);
    try expectUnsupported(sourceDynamicAlloca);
    try expectUnsupported(sourceWide);
    try expectUnsupported(sourceHalf);
    try expectUnsupported(sourceBf16);
    try expectUnsupported(sourceVector);
}

test "riscv64 mir support gate accepts custom conventions and tail calls" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const sources = [_][]const u8{ sourceCustom, sourceTail, sourceCustomCall };
    for (sources) |source| {
        const mod = try text.parseModule(std.testing.allocator, &ctx, source);
        for (mod.functions.items) |func| {
            try std.testing.expect(mir_codegen.supports(func));
            const compiled = try codegen.compileModule(std.testing.allocator, mod, .{});
            freeCompiled(compiled);
        }
    }
}

const sourceCustom =
    \\callconv @vm on riscv64 {
    \\  args: a0
    \\  returns: a0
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

const sourceCustomCall =
    \\callconv @vm on riscv64 {
    \\  args: a0
    \\  returns: a0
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

fn expectUnsupported(source: []const u8) !void {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try text.parseModule(std.testing.allocator, &ctx, source);
    try std.testing.expect(mod.functions.items.len > 0);
    for (mod.functions.items) |func| {
        try std.testing.expect(!mir_codegen.supports(func));
    }
}

fn freeCompiled(compiled: codegen.CompiledModule) void {
    std.testing.allocator.free(compiled.text);
    std.testing.allocator.free(compiled.functions);
    std.testing.allocator.free(compiled.relocs);
    std.testing.allocator.free(compiled.data);
    std.testing.allocator.free(compiled.globals);
    std.testing.allocator.free(compiled.traps);
}

test "riscv64 mir emits prologue, relocations, and records unreachable traps" {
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
        \\func @with_global() -> i64 {
        \\entry:
        \\  %p = global.addr @g
        \\  %v = load.i64 %p, align 8
        \\  ret %v
        \\}
    ;
    const mod = try text.parseModule(std.testing.allocator, &ctx, source);
    for (mod.functions.items) |func| {
        try std.testing.expect(mir_codegen.supports(func));
    }
    const compiled = try codegen.compileModule(std.testing.allocator, mod, .{});
    defer freeCompiled(compiled);

    try std.testing.expectEqual(@as(usize, 3), compiled.relocs.len);
    const call_reloc = compiled.relocs[0];
    try std.testing.expectEqual(codegen.RelocKind.riscv_call_plt, call_reloc.kind);
    try std.testing.expectEqualStrings("leaf", call_reloc.symbol);
    try std.testing.expectEqual(@as(i64, 0), call_reloc.addend);
    try std.testing.expectEqual(@as(?u32, null), call_reloc.anchor);
    const call_word = std.mem.readInt(u32, compiled.text[call_reloc.offset..][0..4], .little);
    try std.testing.expectEqual(@as(u32, 0x17), call_word & 0x7F);
    const jalr_word = std.mem.readInt(u32, compiled.text[call_reloc.offset + 4 ..][0..4], .little);
    try std.testing.expectEqual(@as(u32, 0x67), jalr_word & 0x7F);

    const hi_reloc = compiled.relocs[1];
    const lo_reloc = compiled.relocs[2];
    try std.testing.expectEqual(codegen.RelocKind.riscv_pcrel_hi20, hi_reloc.kind);
    try std.testing.expectEqual(codegen.RelocKind.riscv_pcrel_lo12_i, lo_reloc.kind);
    try std.testing.expectEqualStrings("g", hi_reloc.symbol);
    try std.testing.expectEqualStrings("g", lo_reloc.symbol);
    try std.testing.expectEqual(@as(i64, 0), hi_reloc.addend);
    try std.testing.expectEqual(@as(i64, 0), lo_reloc.addend);
    try std.testing.expectEqual(@as(?u32, hi_reloc.offset), lo_reloc.anchor);
    try std.testing.expectEqual(@as(u32, 4), lo_reloc.offset - hi_reloc.offset);
    const hi_word = std.mem.readInt(u32, compiled.text[hi_reloc.offset..][0..4], .little);
    const lo_word = std.mem.readInt(u32, compiled.text[lo_reloc.offset..][0..4], .little);
    try std.testing.expectEqual(@as(u32, 0x17), hi_word & 0x7F);
    try std.testing.expectEqual(@as(u32, 0x13), lo_word & 0x7F);

    try std.testing.expectEqual(@as(usize, 1), compiled.traps.len);
    try std.testing.expectEqual(@as(u16, 0), compiled.traps[0].code);
    const trap_offset: usize = compiled.traps[0].offset;
    const trap_word = std.mem.readInt(u32, compiled.text[trap_offset..][0..4], .little);
    try std.testing.expectEqual(@as(u32, 0x00100073), trap_word);

    for (compiled.functions) |info| {
        const start: usize = info.offset;
        const end: usize = start + info.size;
        try std.testing.expectEqual(@as(u32, 0), info.offset % 16);
        const first = std.mem.readInt(u32, compiled.text[start..][0..4], .little);
        const first_opcode = first & 0x7F;
        const first_rd: u32 = (first >> 7) & 31;
        const first_rs1: u32 = (first >> 15) & 31;
        const adjusts_sp = first_opcode == 0x13 and first_rd == R.sp and first_rs1 == R.sp;
        if (std.mem.eql(u8, info.name, "with_call")) {
            try std.testing.expect(adjusts_sp);
        } else {
            try std.testing.expect(!adjusts_sp);
        }
        const last = std.mem.readInt(u32, compiled.text[end - 4 .. end][0..4], .little);
        if (std.mem.eql(u8, info.name, "dead")) {
            try std.testing.expectEqual(@as(u32, 0x00100073), last);
        } else {
            try std.testing.expectEqual(@as(u32, 0x00008067), last);
        }
    }
}

test "riscv64 codegen rejects unsupported functions instead of falling back" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try text.parseModule(std.testing.allocator, &ctx, sourceDynamicAlloca);
    try std.testing.expectError(
        error.Unsupported,
        codegen.compileModule(std.testing.allocator, mod, .{}),
    );
}

test "riscv64 codegen reaches far conditional branch targets" {
    const alloc = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(alloc);
    try source.appendSlice(alloc,
        \\func @big(%x: i64) -> i64 {
        \\entry:
        \\  %c0 = const.i64 0
        \\  %cond = icmp.ne.i64 %x, %c0
        \\  brif %cond, huge(%x), done(%x)
        \\huge(%v0: i64):
        \\
    );
    var line_buf: [64]u8 = undefined;
    var index: usize = 1;
    while (index <= 1400) : (index += 1) {
        const line = try std.fmt.bufPrint(&line_buf, "  %v{d} = add.i64 %v{d}, %x\n", .{ index, index - 1 });
        try source.appendSlice(alloc, line);
    }
    try source.appendSlice(alloc,
        \\  br done(%v1400)
        \\done(%r: i64):
        \\  ret %r
        \\}
        \\
    );
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const mod = try text.parseModule(alloc, &ctx, source.items);
    const compiled = try codegen.compileModule(alloc, mod, .{});
    defer freeCompiled(compiled);

    // NOTE: the long form is a conditional branch over the next instruction, a jump.
    var skipped_jumps: usize = 0;
    var offset: usize = 0;
    while (offset + 8 <= compiled.text.len) : (offset += 4) {
        const first = std.mem.readInt(u32, compiled.text[offset..][0..4], .little);
        const second = std.mem.readInt(u32, compiled.text[offset + 4 ..][0..4], .little);
        if (first & 0x7f == 0x63 and first & 0xf00 == 0x400 and second & 0x7f == 0x6f) skipped_jumps += 1;
    }
    try std.testing.expect(skipped_jumps > 0);
}

test "riscv64 selects a secret value without branching" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const source =
        \\func @pick(%a: i64, %b: i64) -> i64 {
        \\entry:
        \\  %c = icmp.slt.i64 %a, %b
        \\  %r = secret select %c, %a, %b
        \\  ret %r
        \\}
    ;
    const mod = try text.parseModule(std.testing.allocator, &ctx, source);
    for (mod.functions.items) |func| {
        try std.testing.expect(mir_codegen.supports(func));
    }
    const compiled = try codegen.compileModule(std.testing.allocator, mod, .{});
    defer freeCompiled(compiled);

    const branch_opcode = 0x63;
    const jal_opcode = 0x6F;
    var offset: usize = 0;
    while (offset < compiled.text.len) : (offset += 4) {
        const opcode = std.mem.readInt(u32, compiled.text[offset..][0..4], .little) & 0x7F;
        try std.testing.expect(opcode != branch_opcode and opcode != jal_opcode);
    }
}

test "riscv64 realigns the frame of an over-aligned convention, up to a page" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const source =
        \\callconv @wide on riscv64 {{
        \\  args: a0
        \\  returns: a0
        \\  preserved: none
        \\  stack: align {d}, no red zone
        \\}}
        \\func callconv @wide @f(%a: i64) -> i64 {{
        \\entry:
        \\  ret %a
        \\}}
    ;
    for ([_]u32{ 64, 8192 }) |alignment| {
        const sized = try std.fmt.allocPrint(std.testing.allocator, source, .{alignment});
        defer std.testing.allocator.free(sized);
        const mod = try text.parseModule(std.testing.allocator, &ctx, sized);
        if (alignment > 4096) {
            try std.testing.expectError(error.Unsupported, codegen.compileModule(std.testing.allocator, mod, .{}));
            continue;
        }
        const compiled = try codegen.compileModule(std.testing.allocator, mod, .{});
        defer freeCompiled(compiled);
        try std.testing.expect(compiled.functions[0].unwind.anchor_slot != null);
    }
}
