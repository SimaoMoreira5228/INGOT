const std = @import("std");
const parser = @import("parser.zig");
const analyze = @import("analyze.zig");
const emit = @import("emit.zig");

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
        \\  }
        \\  inst MOV64rm(dst: gpr64, m: base_index_scale_disp) {
        \\    encode: REX.W 8B /r(dst, m)
        \\    pattern: (load.i64 m)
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
            \\  }
            \\  inst A(dst: gpr64, src: gpr64) {
            \\    encode: REX.W 89 /r(src, dst)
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
            \\  }
            \\  inst B(dst: gpr64, src: gpr64) {
            \\    encode: REX.W 89 /r(src, dst)
            \\  }
            \\}
            \\
        );
        try std.testing.expectError(error.AmbiguousEncoding, analyze.analyze(alloc, &spec));
    }
}
