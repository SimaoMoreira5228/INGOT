const std = @import("std");
const parser = @import("parser.zig");
const analyze = @import("analyze.zig");
const emit = @import("emit.zig");
const verify = @import("verify.zig");

test "igtgen parses analyzes and deterministically generates a spec" {
    const source =
        \\target x86_64 {
        \\  regclass gpr64 = [rax rcx rdx rbx rsp rbp rsi rdi r8..r15]
        \\  regclass xmm = [xmm0..xmm15]
        \\  enum cond = [o no b ae e ne be a s ns p np l ge le g]
        \\  addrmode base_index_scale_disp {
        \\    base: gpr64
        \\    index: gpr64?
        \\    scale: [1 2 4 8]
        \\    disp: i32
        \\  }
        \\  inst MOV64rr(dst: gpr64, src: gpr64) {
        \\    encode: REX.W 89 /r(src, dst)
        \\    asm: "movq {src}, {dst}"
        \\  }
        \\  inst MOV64rm(dst: gpr64, m: base_index_scale_disp) {
        \\    encode: REX.W 8B /r(dst, m)
        \\    pattern: (load.i64 m) unverified
        \\    asm: "movq {m}, {dst}"
        \\  }
        \\  inst ADD64rr(dst: gpr64 = src1, src2: gpr64) {
        \\    encode: REX.W 01 /r(src2, dst)
        \\    pattern: (add.i64 src1 src2)
        \\    semantics: (add.i64 src1 src2)
        \\    asm: "addq {src2}, {dst}"
        \\  }
        \\}
        \\
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const spec = try parser.parseSpec(alloc, source);
    const program = try analyze.analyze(alloc, &spec);
    const first = try emit.generate(alloc, &program);
    const second = try emit.generate(alloc, &program);
    try std.testing.expectEqualStrings(first, second);
    try std.testing.expect(std.mem.indexOf(u8, first, "pub fn encode_MOV64rr") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "pub fn decode(bytes: []const u8) ?Decoded") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "pub fn matchOp") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "fn appendAsm") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "pub const vecunit: ?VecUnit = null;") != null);
    try std.testing.expectEqualStrings("load.i64", spec.insts[1].pattern.?.op.name);
    try std.testing.expect(spec.insts[1].pattern_unverified);
    try std.testing.expect(spec.insts[2].semantics != null);
}

test "igtgen parses validates and emits a vecunit description" {
    const source =
        \\target x86_64 {
        \\  regclass gpr64 = [rax rcx]
        \\  enum cond = [o no b ae e ne be a s ns p np l ge le g]
        \\  addrmode base_index_scale_disp {
        \\    base: gpr64
        \\    index: gpr64?
        \\    scale: [1 2 4 8]
        \\    disp: i32
        \\  }
        \\  vecunit sse {
        \\    fixed true
        \\    partial false
        \\    legal v4xf32 fadd fmul load store splat
        \\    cost fmul 2
        \\  }
        \\  inst MOV64rr(dst: gpr64, src: gpr64) {
        \\    encode: REX.W 89 /r(src, dst)
        \\    asm: "movq {src}, {dst}"
        \\  }
        \\}
        \\
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const spec = try parser.parseSpec(alloc, source);
    const unit = spec.vecunit orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("sse", unit.name);
    try std.testing.expect(unit.fixed);
    try std.testing.expect(!unit.partial);
    try std.testing.expectEqual(@as(usize, 1), unit.types.len);
    try std.testing.expectEqual(@as(usize, 1), unit.costs.len);
    const program = try analyze.analyze(alloc, &spec);
    const generated = try emit.generate(alloc, &program);
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub const vecunit: ?VecUnit = .{") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, ".name = \"v4xf32\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, ".lanes = 4") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, ".elem_float = true") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, ".op = \"fmul\", .cost = 2") != null);

    const bad = try parser.parseSpec(alloc,
        \\target x86_64 {
        \\  regclass gpr64 = [rax rcx]
        \\  vecunit sse {
        \\    legal v4xf32 not_an_op
        \\  }
        \\}
        \\
    );
    try std.testing.expectError(error.InvalidVecUnit, analyze.analyze(alloc, &bad));

    const bad_shape = try parser.parseSpec(alloc,
        \\target x86_64 {
        \\  regclass gpr64 = [rax rcx]
        \\  vecunit sse {
        \\    legal v0xf32 fadd
        \\  }
        \\}
        \\
    );
    try std.testing.expectError(error.InvalidVecUnit, analyze.analyze(alloc, &bad_shape));
}

test "igtgen rejects malformed specs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    try std.testing.expectError(error.InvalidTarget, parser.parseSpec(alloc,
        \\target sparc64 {
        \\}
        \\
    ));
    try std.testing.expectError(error.UnexpectedToken, parser.parseSpec(alloc,
        \\target x86_64 {
        \\  inst BROKEN( {
        \\  }
        \\}
        \\
    ));
}

test "igtgen rejects duplicate registers, instructions, unknown operands, and overlapping encodings" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    {
        const spec = try parser.parseSpec(alloc,
            \\target x86_64 {
            \\  regclass gpr64 = [rax rax]
            \\}
            \\
        );
        try std.testing.expectError(error.DuplicateRegister, analyze.analyze(alloc, &spec));
    }
    {
        const spec = try parser.parseSpec(alloc,
            \\target x86_64 {
            \\  regclass gpr64 = [rax rcx]
            \\  inst A(dst: gpr64, src: gpr64) {
            \\    encode: REX.W 89 /r(src, dst)
            \\    asm: "movq {src}, {dst}"
            \\  }
            \\  inst A(dst: gpr64, src: gpr64) {
            \\    encode: REX.W 89 /r(src, dst)
            \\    asm: "movq {src}, {dst}"
            \\  }
            \\}
            \\
        );
        try std.testing.expectError(error.DuplicateInstruction, analyze.analyze(alloc, &spec));
    }
    {
        const spec = try parser.parseSpec(alloc,
            \\target x86_64 {
            \\  regclass gpr64 = [rax rcx]
            \\  inst A(dst: gpr64) {
            \\    encode: REX.W 89 /r(src, dst)
            \\    asm: "movq {dst}"
            \\  }
            \\}
            \\
        );
        try std.testing.expectError(error.UnknownOperand, analyze.analyze(alloc, &spec));
    }
    {
        const spec = try parser.parseSpec(alloc,
            \\target x86_64 {
            \\  regclass gpr64 = [rax rcx]
            \\  inst A(dst: gpr64, src: gpr64) {
            \\    encode: REX.W 89 /r(src, dst)
            \\    asm: "movq {src}, {dst}"
            \\  }
            \\  inst B(dst: gpr64, src: gpr64) {
            \\    encode: REX.W 89 /r(src, dst)
            \\    asm: "movq {src}, {dst}"
            \\  }
            \\}
            \\
        );
        try std.testing.expectError(error.AmbiguousEncoding, analyze.analyze(alloc, &spec));
    }
}

test "igtgen validates semantics and unverified markers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    {
        const spec = try parser.parseSpec(alloc,
            \\target x86_64 {
            \\  regclass gpr64 = [rax rcx]
            \\  inst A(dst: gpr64 = src1, src2: gpr64) {
            \\    encode: REX.W 01 /r(src2, dst)
            \\    pattern: (add.i64 src1 src2)
            \\    asm: "addq {src2}, {dst}"
            \\  }
            \\}
            \\
        );
        try std.testing.expectError(error.InvalidSemantics, analyze.analyze(alloc, &spec));
    }
    {
        const spec = try parser.parseSpec(alloc,
            \\target x86_64 {
            \\  regclass gpr64 = [rax rcx]
            \\  addrmode m {
            \\    base: gpr64
            \\    index: gpr64?
            \\    scale: [1 2 4 8]
            \\    disp: i32
            \\  }
            \\  inst A(dst: gpr64 = src1, src2: gpr64) {
            \\    encode: REX.W 01 /r(src2, dst)
            \\    pattern: (add.i64 src1 src2)
            \\    semantics: (add.i64 src1 src2)
            \\    asm: "addq {src2}, {dst}"
            \\  }
            \\  inst B(dst: gpr64, mem: m) {
            \\    encode: REX.W 8B /r(dst, mem)
            \\    pattern: (load.i64 mem) unverified
            \\    semantics: (add.i64 dst dst)
            \\    asm: "movq {mem}, {dst}"
            \\  }
            \\}
            \\
        );
        try std.testing.expectError(error.InvalidSemantics, analyze.analyze(alloc, &spec));
    }
    {
        const spec = try parser.parseSpec(alloc,
            \\target x86_64 {
            \\  regclass gpr64 = [rax rcx]
            \\  inst A(dst: gpr64, src: gpr64) {
            \\    encode: REX.W 89 /r(src, dst)
            \\    asm: "movq {nope}, {dst}"
            \\  }
            \\}
            \\
        );
        try std.testing.expectError(error.InvalidAsm, analyze.analyze(alloc, &spec));
    }
    {
        const spec = try parser.parseSpec(alloc,
            \\target x86_64 {
            \\  regclass gpr64 = [rax rcx]
            \\  inst A(dst: gpr64, src: gpr64) {
            \\    encode: REX.W 89 /r(src, dst)
            \\  }
            \\}
            \\
        );
        try std.testing.expectError(error.MissingAsm, analyze.analyze(alloc, &spec));
    }
}

fn z3Available() bool {
    const io = std.testing.io;
    const result = std.process.run(std.testing.allocator, io, .{
        .argv = &.{ "/usr/bin/z3", "--version" },
    }) catch return false;
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    return result.term.success();
}

test "igtgen parses generates and verifies riscv64 split-immediate and alias forms" {
    const source =
        \\target riscv64 {
        \\  regclass gpr64 = [r0..r31]
        \\  alias x0 = r0, x10 = r10, x11 = r11
        \\  inst ADD(rd: gpr64, rs1: gpr64, rs2: gpr64) {
        \\    encode: 0x00000033 | rd@7:5 | rs1@15:5 | rs2@20:5
        \\    sched: alu, lat 1
        \\    pattern: (add.i64 rs1 rs2)
        \\    semantics: (add.i64 rs1 rs2)
        \\    asm: "add {rd}, {rs1}, {rs2}"
        \\  }
        \\  inst SW(rs2: gpr64, rs1: gpr64, imm: i12) {
        \\    encode: 0x00002023 | imm[11:5]@25:7 | rs2@20:5 | rs1@15:5 | imm[4:0]@7:5
        \\    sched: mem, lat 1
        \\    asm: "sw {rs2}, {imm}({rs1})"
        \\  }
        \\  inst FABS(rd: gpr64, rs1: gpr64) {
        \\    encode: 0x20002053 | rd@7:5 | rs1@15:5 | rs1@20:5
        \\    sched: alu, lat 1
        \\    asm: "fabs {rd}, {rs1}"
        \\  }
        \\}
        \\
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const spec = try parser.parseSpec(alloc, source);
    try std.testing.expectEqual(@as(usize, 3), spec.aliases.len);
    const program = try analyze.analyze(alloc, &spec);
    const generated = try emit.generate(alloc, &program);
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub fn encode_SW") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub fn encode_FABS") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub fn decode(bytes: []const u8) ?Decoded") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "fn appendAsm") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub const @\"x10\": Reg = 10;") != null);
    if (z3Available()) {
        const summary = try verify.verifySpec(alloc, std.testing.io, "/usr/bin/z3", &program);
        try std.testing.expectEqual(@as(usize, 1), summary.verified);
        try std.testing.expectEqual(@as(usize, 0), summary.failed);
    }
}

test "igtgen rejects riscv64 overlapping alias forms in the wrong order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const source =
        \\target riscv64 {
        \\  regclass gpr64 = [r0..r31]
        \\  inst GENERAL(rd: gpr64, rs1: gpr64, rs2: gpr64) {
        \\    encode: 0x20002053 | rd@7:5 | rs1@15:5 | rs2@20:5
        \\    sched: alu, lat 1
        \\    asm: "general {rd}, {rs1}, {rs2}"
        \\  }
        \\  inst ALIAS(rd: gpr64, rs1: gpr64) {
        \\    encode: 0x20002053 | rd@7:5 | rs1@15:5 | rs1@20:5
        \\    sched: alu, lat 1
        \\    asm: "alias {rd}, {rs1}"
        \\  }
        \\}
        \\
    ;
    const spec = try parser.parseSpec(alloc, source);
    try std.testing.expectError(error.AmbiguousEncoding, analyze.analyze(alloc, &spec));
}

test "igtgen SMT verification accepts matching semantics and rejects swapped semantics" {
    if (!z3Available()) return;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = std.testing.io;

    {
        const spec = try parser.parseSpec(alloc,
            \\target x86_64 {
            \\  regclass gpr64 = [rax rcx]
            \\  inst ADD64rr(dst: gpr64 = src1, src2: gpr64) {
            \\    encode: REX.W 01 /r(src2, dst)
            \\    pattern: (add.i64 src1 src2)
            \\    semantics: (add.i64 src1 src2)
            \\    asm: "addq {src2}, {dst}"
            \\  }
            \\}
            \\
        );
        const program = try analyze.analyze(alloc, &spec);
        const summary = try verify.verifySpec(alloc, io, "/usr/bin/z3", &program);
        try std.testing.expectEqual(@as(usize, 1), summary.verified);
        try std.testing.expectEqual(@as(usize, 0), summary.failed);
    }
    {
        const spec = try parser.parseSpec(alloc,
            \\target x86_64 {
            \\  regclass gpr64 = [rax rcx]
            \\  inst SUB64rr(dst: gpr64 = src1, src2: gpr64) {
            \\    encode: REX.W 29 /r(src2, dst)
            \\    pattern: (sub.i64 src1 src2)
            \\    semantics: (sub.i64 src2 src1)
            \\    asm: "subq {src2}, {dst}"
            \\  }
            \\}
            \\
        );
        const program = try analyze.analyze(alloc, &spec);
        const summary = try verify.verifySpec(alloc, io, "/usr/bin/z3", &program);
        try std.testing.expectEqual(@as(usize, 0), summary.verified);
        try std.testing.expectEqual(@as(usize, 1), summary.failed);
    }
}
