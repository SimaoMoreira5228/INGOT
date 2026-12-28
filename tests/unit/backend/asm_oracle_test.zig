const std = @import("std");
const x86 = @import("x86_64_gen");
const aarch64 = @import("aarch64_gen");
const riscv64 = @import("riscv64_gen");
const elf = @import("../../../src/emit/elf/mod.zig");
const object_types = @import("../../../src/emit/types.zig");
const ir = @import("../../../src/ir/mod.zig");
const ir_text = @import("../../../src/ir/text/mod.zig");
const object = @import("../../../src/emit/mod.zig");

const Target = enum {
    x86_64,
    aarch64,
    riscv64,
};

const RunResult = struct {
    stdout: []u8,
    stderr: []u8,
    success: bool,
};

fn toolAvailable(io: std.Io, argv: []const []const u8) !bool {
    const result = std.process.run(std.testing.allocator, io, .{ .argv = argv }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    return result.term.success();
}

fn runWithInput(alloc: std.mem.Allocator, argv: []const []const u8, input: []const u8) !RunResult {
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    if (child.stdin) |file| {
        try file.writeStreamingAll(io, input);
        file.close(io);
        child.stdin = null;
    }

    var out_buf: [4096]u8 = undefined;
    var out_reader = child.stdout.?.readerStreaming(io, &out_buf);
    const stdout = try out_reader.interface.allocRemaining(alloc, .limited(1 << 24));
    var err_buf: [4096]u8 = undefined;
    var err_reader = child.stderr.?.readerStreaming(io, &err_buf);
    const stderr = try err_reader.interface.allocRemaining(alloc, .limited(1 << 20));
    const term = try child.wait(io);
    return .{
        .stdout = stdout,
        .stderr = stderr,
        .success = term.success(),
    };
}

fn isHexDigit(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

fn normalizeAsm(alloc: std.mem.Allocator, text: []const u8, target: Target) ![]u8 {
    var end = text.len;
    if (target == .x86_64) {
        if (std.mem.indexOfScalar(u8, text, '#')) |index| end = index;
    } else {
        if (std.mem.indexOf(u8, text, "//")) |index| end = index;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    var last_space = false;
    while (i < end) {
        const c = text[i];
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            if (out.items.len != 0 and !last_space) {
                try out.append(alloc, ' ');
                last_space = true;
            }
            i += 1;
            continue;
        }
        if (c == '0' and i + 2 < end and (text[i + 1] == 'x' or text[i + 1] == 'X') and isHexDigit(text[i + 2])) {
            var j = i + 2;
            while (j < end and isHexDigit(text[j])) j += 1;
            const value = std.fmt.parseInt(u64, text[i + 2 .. j], 16) catch {
                try out.append(alloc, c);
                last_space = false;
                i += 1;
                continue;
            };
            try out.print(alloc, "{d}", .{value});
            last_space = false;
            i = j;
            continue;
        }
        try out.append(alloc, c);
        last_space = false;
        i += 1;
    }
    while (out.items.len != 0 and out.items[out.items.len - 1] == ' ') {
        _ = out.pop();
    }
    if (target == .x86_64) try spellPredicate(alloc, &out);
    return out.toOwnedSlice(alloc);
}

// NOTE: llvm-mc puts the sampled predicate of `cmpps` and `cmppd` in the mnemonic.
fn spellPredicate(alloc: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    const prefix: usize = if (std.mem.startsWith(u8, out.items, "v")) 1 else 0;
    for ([_][2][]const u8{ .{ "cmpltps ", "cmpps $1, " }, .{ "cmpltpd ", "cmppd $1, " } }) |alias| {
        if (!std.mem.startsWith(u8, out.items[prefix..], alias[0])) continue;
        try out.replaceRange(alloc, prefix, alias[0].len, alias[1]);
        return;
    }
}

fn verifyLlvmMc(comptime mod: type, target: Target) !void {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const triple: []const u8 = switch (target) {
        .x86_64 => "--triple=x86_64",
        .aarch64 => "--triple=aarch64",
        .riscv64 => "--triple=riscv64",
    };
    if (!try toolAvailable(io, &.{ "llvm-mc", "--version" })) return;

    var enc = mod.Encoder.init(alloc);
    defer enc.deinit();
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(alloc);
    var expected: std.ArrayList([]u8) = .empty;
    defer {
        for (expected.items) |item| alloc.free(item);
        expected.deinit(alloc);
    }
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(alloc);

    var i: usize = 0;
    while (i < mod.inst_count) : (i += 1) {
        const id: mod.InstId = @fromBackingInt(@intCast(i));
        enc.code.clearRetainingCapacity();
        try mod.encodeSample(id, &enc);
        for (enc.code.items) |byte| {
            try input.print(alloc, "0x{x:0>2} ", .{byte});
        }
        try input.append(alloc, '\n');
        const dis = (try mod.disassemble(alloc, enc.code.items)) orelse return error.TestUnexpectedResult;
        defer alloc.free(dis);
        try expected.append(alloc, try normalizeAsm(alloc, dis, target));
        try names.append(alloc, mod.instDesc(id).name);
    }

    var argv_buf: [5][]const u8 = undefined;
    var argc: usize = 0;
    argv_buf[argc] = "llvm-mc";
    argc += 1;
    argv_buf[argc] = "--disassemble";
    argc += 1;
    argv_buf[argc] = triple;
    argc += 1;
    if (target == .aarch64) {
        argv_buf[argc] = "-mattr=+bti,+pauth";
        argc += 1;
    } else if (target == .riscv64) {
        argv_buf[argc] = "-mattr=+m,+f,+d,+a";
        argc += 1;
    }
    const result = try runWithInput(alloc, argv_buf[0..argc], input.items);
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    if (!result.success) {
        std.debug.print("llvm-mc failed: {s}\n", .{result.stderr});
        return error.TestUnexpectedResult;
    }

    var actual: std.ArrayList([]u8) = .empty;
    defer {
        for (actual.items) |item| alloc.free(item);
        actual.deinit(alloc);
    }
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    var pending_lock = false;
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        const normalized = try normalizeAsm(alloc, trimmed, target);
        if (target == .x86_64 and std.mem.eql(u8, normalized, "lock")) {
            alloc.free(normalized);
            pending_lock = true;
            continue;
        }
        if (pending_lock) {
            const merged = try std.fmt.allocPrint(alloc, "lock {s}", .{normalized});
            alloc.free(normalized);
            try actual.append(alloc, merged);
            pending_lock = false;
            continue;
        }
        try actual.append(alloc, normalized);
    }
    if (actual.items.len != expected.items.len) {
        std.debug.print("llvm-mc output lines {d} != instructions {d}\n", .{ actual.items.len, expected.items.len });
        return error.TestUnexpectedResult;
    }
    for (expected.items, actual.items, names.items, 0..) |want, got, name, index| {
        if (!std.mem.eql(u8, want, got)) {
            std.debug.print("llvm-mc mismatch at {d} {s}:\n  want: {s}\n  got:  {s}\n", .{ index, name, want, got });
            return error.TestUnexpectedResult;
        }
    }
}

test "x86 generated disassembly matches llvm-mc for every spec form" {
    try verifyLlvmMc(x86, .x86_64);
}

fn llvmMcLines(alloc: std.mem.Allocator, code: []const u8) !?RunResult {
    if (!try toolAvailable(std.testing.io, &.{ "llvm-mc", "--version" })) return null;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(alloc);
    for (code) |byte| try input.print(alloc, "0x{x:0>2} ", .{byte});
    try input.append(alloc, '\n');
    return try runWithInput(alloc, &.{ "llvm-mc", "--disassemble", "--triple=x86_64" }, input.items);
}

fn expectLlvmMc(code: []const u8, want: []const []const u8) !void {
    const alloc = std.testing.allocator;
    const result = try llvmMcLines(alloc, code) orelse return;
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    var index: usize = 0;
    while (lines.next()) |line| {
        const got = try normalizeAsm(alloc, std.mem.trim(u8, line, " \t\r"), .x86_64);
        defer alloc.free(got);
        if (got.len == 0) continue;
        try std.testing.expect(index < want.len);
        try std.testing.expectEqualStrings(want[index], got);
        index += 1;
    }
    try std.testing.expectEqual(want.len, index);
}

test "x86 VEX forms name the same instruction as the legacy ones" {
    const alloc = std.testing.allocator;
    var enc = x86.Encoder.init(alloc);
    defer enc.deinit();
    var checked: usize = 0;
    var i: usize = 0;
    while (i < x86.inst_count) : (i += 1) {
        const id: x86.InstId = @fromBackingInt(@intCast(i));
        enc.code.clearRetainingCapacity();
        enc.vex = true;
        try x86.encodeSample(id, &enc);
        if (enc.code.items[0] != 0xC4 and enc.code.items[0] != 0xC5) continue;
        const result = try llvmMcLines(alloc, enc.code.items) orelse return;
        defer alloc.free(result.stdout);
        defer alloc.free(result.stderr);
        const got = try normalizeAsm(alloc, std.mem.trim(u8, result.stdout, " \t\r\n"), .x86_64);
        defer alloc.free(got);

        enc.code.clearRetainingCapacity();
        enc.vex = false;
        try x86.encodeSample(id, &enc);
        const dis = (try x86.disassemble(alloc, enc.code.items)) orelse return error.TestUnexpectedResult;
        defer alloc.free(dis);
        const legacy = try normalizeAsm(alloc, dis, .x86_64);
        defer alloc.free(legacy);

        const same = try std.fmt.allocPrint(alloc, "v{s}", .{legacy});
        defer alloc.free(same);
        const last = std.mem.lastIndexOf(u8, legacy, ", ") orelse return error.TestUnexpectedResult;
        const tied = try std.fmt.allocPrint(alloc, "v{s}{s}", .{ legacy, legacy[last..] });
        defer alloc.free(tied);
        if (!std.mem.eql(u8, got, same) and !std.mem.eql(u8, got, tied)) {
            std.debug.print("{s}: llvm-mc reads '{s}', legacy form is '{s}'\n", .{ x86.instDesc(id).name, got, legacy });
            return error.TestUnexpectedResult;
        }
        checked += 1;
    }
    try std.testing.expect(checked > 60);
}

test "x86 256-bit and AVX-only encodings match llvm-mc" {
    var enc = x86.Encoder.init(std.testing.allocator);
    defer enc.deinit();
    const memory: x86.AddrMode = .{ .base = .r10, .index = .r11, .scale = 4, .disp = 8 };
    try x86.encode_MOVDQUrm_256(&enc, 9, memory);
    try x86.encode_MOVDQUmr_256(&enc, 1, .{ .base = .rsp, .disp = 32 });
    try x86.encode_MOVDQUrr_256(&enc, 1, 10);
    try x86.encode_PADDD_256(&enc, 9, 10);
    try x86.encode_PMULLD_256(&enc, 1, 2);
    try x86.encode_PSLLQimm_256(&enc, 9, 3);
    try x86.encode_PSHUFD_256(&enc, 1, 2, 27);
    try x86.encode_PMOVMSKB_256(&enc, .r10, 9);
    try x86.encode_DIVPDrr_256(&enc, 8, 15);
    try x86.encode_VZEROUPPER(&enc);
    try x86.encode_VPBROADCASTB(&enc, 9, 1);
    try x86.encode_VPBROADCASTW_256(&enc, 1, 9);
    try x86.encode_VPBROADCASTD_256(&enc, 2, 3);
    try x86.encode_VPBROADCASTQ_256(&enc, 8, 9);
    try x86.encode_VPSLLVD_256(&enc, 9, 10, 11);
    try x86.encode_VPSLLVQ(&enc, 1, 2, 3);
    try x86.encode_VPSRLVD(&enc, 1, 10, 3);
    try x86.encode_VPSRLVQ_256(&enc, 1, 2, 11);
    try x86.encode_VPSRAVD_256(&enc, 9, 1, 2);
    try x86.encode_VEXTRACTI128_256(&enc, 9, 1, 1);
    try expectLlvmMc(enc.code.items, &.{
        "vmovdqu 8(%r10,%r11,4), %ymm9",
        "vmovdqu %ymm1, 32(%rsp)",
        "vmovdqu %ymm10, %ymm1",
        "vpaddd %ymm10, %ymm9, %ymm9",
        "vpmulld %ymm2, %ymm1, %ymm1",
        "vpsllq $3, %ymm9, %ymm9",
        "vpshufd $27, %ymm2, %ymm1",
        "vpmovmskb %ymm9, %r10d",
        "vdivpd %ymm15, %ymm8, %ymm8",
        "vzeroupper",
        "vpbroadcastb %xmm1, %xmm9",
        "vpbroadcastw %xmm9, %ymm1",
        "vpbroadcastd %xmm3, %ymm2",
        "vpbroadcastq %xmm9, %ymm8",
        "vpsllvd %ymm11, %ymm10, %ymm9",
        "vpsllvq %xmm3, %xmm2, %xmm1",
        "vpsrlvd %xmm3, %xmm10, %xmm1",
        "vpsrlvq %ymm11, %ymm2, %ymm1",
        "vpsravd %ymm2, %ymm1, %ymm9",
        "vextracti128 $1, %ymm9, %xmm1",
    });
}

test "aarch64 generated disassembly matches llvm-mc for every spec form" {
    try verifyLlvmMc(aarch64, .aarch64);
}

test "riscv64 generated disassembly matches llvm-mc for every spec form" {
    try verifyLlvmMc(riscv64, .riscv64);
}

fn verifyObjdump(comptime mod: type, target: Target, ids: []const mod.InstId) !void {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    if (!try toolAvailable(io, &.{ "llvm-objdump", "--version" })) return;

    var enc = mod.Encoder.init(alloc);
    defer enc.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    var expected: std.ArrayList([]u8) = .empty;
    defer {
        for (expected.items) |item| alloc.free(item);
        expected.deinit(alloc);
    }
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(alloc);

    for (ids) |id| {
        enc.code.clearRetainingCapacity();
        try mod.encodeSample(id, &enc);
        try text.appendSlice(alloc, enc.code.items);
        const dis = (try mod.disassemble(alloc, enc.code.items)) orelse return error.TestUnexpectedResult;
        defer alloc.free(dis);
        try expected.append(alloc, try normalizeAsm(alloc, dis, target));
        try names.append(alloc, mod.instDesc(id).name);
    }

    const functions = [_]object_types.FunctionInfo{.{
        .name = "samples",
        .offset = 0,
        .size = @intCast(text.items.len),
    }};
    const arch: object_types.Arch = if (target == .x86_64) .x86_64 else .aarch64;
    const object_bytes = try elf.emitElf64ForArch(
        alloc,
        arch,
        text.items,
        &functions,
        &.{},
        &.{},
        &.{},
        &.{},
    );
    defer alloc.free(object_bytes);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "samples.o", .data = object_bytes });
    const object_path = try tmp.dir.realPathFileAlloc(io, "samples.o", alloc);
    defer alloc.free(object_path);

    const argv = [_][]const u8{ "llvm-objdump", "-d", "--no-show-raw-insn", object_path };
    const result = std.process.run(alloc, io, .{ .argv = &argv }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    if (!result.term.success()) {
        std.debug.print("llvm-objdump failed: {s}\n", .{result.stderr});
        return error.TestUnexpectedResult;
    }

    var actual: std.ArrayList([]u8) = .empty;
    defer {
        for (actual.items) |item| alloc.free(item);
        actual.deinit(alloc);
    }
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (!isHexDigit(trimmed[0])) continue;
        const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse continue;
        const rest = std.mem.trim(u8, trimmed[colon + 1 ..], " \t\r");
        if (rest.len == 0) continue;
        try actual.append(alloc, try normalizeAsm(alloc, rest, target));
    }
    if (actual.items.len != expected.items.len) {
        std.debug.print("llvm-objdump lines {d} != instructions {d}\n", .{ actual.items.len, expected.items.len });
        std.debug.print("stdout:\n{s}\n", .{result.stdout});
        return error.TestUnexpectedResult;
    }
    for (expected.items, actual.items, names.items, 0..) |want, got, name, index| {
        if (!std.mem.eql(u8, want, got)) {
            std.debug.print("llvm-objdump mismatch at {d} {s}:\n  want: {s}\n  got:  {s}\n", .{ index, name, want, got });
            return error.TestUnexpectedResult;
        }
    }
}

test "x86 generated disassembly matches llvm-objdump on an ELF object" {
    const ids = [_]x86.InstId{
        .MOV64rr,
        .MOV32rr,
        .MOV64ri,
        .MOV32ri,
        .MOV64rm,
        .MOV32mr,
        .MOV8mr,
        .MOVZX32r8,
        .MOVSX64r8,
        .ADD64rr,
        .SUB32rr,
        .AND64rr,
        .OR32rr,
        .XOR64rr,
        .IMUL64rr,
        .CMP64rr,
        .TEST64rr,
        .CMOV64rr,
        .SETccReg,
        .SHL64ri8,
        .SHR32ri8,
        .ADD64ri32,
        .SUB32ri8,
        .PUSH64r,
        .POP64r,
        .MOVSSrm,
        .MOVSSmr,
        .ADDSSrr,
        .SUBSSrr,
        .ADDSDrr,
        .CVTSI2SD64,
        .MOVDXmmGpr32,
        .MOVQGprXmm64,
    };
    try verifyObjdump(x86, .x86_64, &ids);
}

test "aarch64 generated disassembly matches llvm-objdump on an ELF object" {
    const ids = [_]aarch64.InstId{
        .NOP,
        .RET,
        .MOVZ64,
        .MOVK64,
        .MOVN64,
        .ADD64rr,
        .ADD32rr,
        .SUB64rr,
        .ADD64ri,
        .ADD64riLsl12,
        .AND64rr,
        .ORR32rr,
        .EOR64rr,
        .MUL64rr,
        .SDIV64rr,
        .UDIV32rr,
        .LSL64rr,
        .LSR32rr,
        .ASR64rr,
        .UBFM32,
        .SBFM64,
        .AND64bitmask,
        .CMP64rr,
        .CSEL64rr,
        .CSET64,
        .LDR64rt,
        .STR32rt,
        .LDR16rt,
        .LDR8rt,
        .STP64pre,
        .LDP64post,
        .FADD64rr,
        .FNEG32,
        .FCVTZSD,
        .FCVTD2S,
        .FMOVSGpr,
        .FMOVGprS,
    };
    try verifyObjdump(aarch64, .aarch64, &ids);
}

test "x86 AVX2 objects hold no legacy SSE instructions" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    if (!try toolAvailable(io, &.{ "llvm-objdump", "--version" })) return;

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try ir_text.parseModule(alloc, &ctx,
        \\func @sink(%v: v4xf32) -> void {
        \\entry:
        \\  ret
        \\}
        \\func @f(%a: v8xi32, %b: v8xi32, %x: f64, %p: ptr, %n: i64) -> f64 {
        \\entry:
        \\  %sum = add.v8xi32 %a, %b
        \\  %product = mul.v8xi32 %sum, %a
        \\  %shifted = shl.v8xi32 %product, %b
        \\  %less = icmp.slt.v8xi32 %shifted, %a
        \\  %chosen = select %less, %sum, %b
        \\  store.v8xi32 %p, %chosen, align 4
        \\  %half = const.f32 0.5
        \\  %small = splat.v4xf32 %half
        \\  call @sink(%small)
        \\  %y = sitofp.f64 %n
        \\  %z = fadd.f64 %x, %y
        \\  %w = fdiv.f64 %z, %x
        \\  ret %w
        \\}
        \\
    );
    const object_bytes = try object.emitObjectBytesForArch(alloc, module, .{
        .features = .{ .avx2 = true },
    }, .x86_64);
    defer alloc.free(object_bytes);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "avx.o", .data = object_bytes });
    const object_path = try tmp.dir.realPathFileAlloc(io, "avx.o", alloc);
    defer alloc.free(object_path);

    const result = try std.process.run(alloc, io, .{ .argv = &.{ "llvm-objdump", "-d", "--no-show-raw-insn", object_path } });
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    try std.testing.expect(result.term.success());
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "%xmm") == null and std.mem.indexOf(u8, line, "%ymm") == null) continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        std.testing.expect(std.mem.startsWith(u8, std.mem.trimStart(u8, line[tab..], " \t"), "v")) catch |err| {
            std.debug.print("legacy instruction: {s}\n", .{line});
            return err;
        };
    }
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "%ymm") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "vzeroupper") != null);
}
