const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const object = @import("../../../../src/emit/mod.zig");
const object_types = @import("../../../../src/emit/types.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const debug_info = @import("../../../../src/emit/dwarf/debug_info.zig");
const x86_encode = @import("x86_64_gen");
const aarch64_encode = @import("aarch64_gen");
const riscv64_encode = @import("riscv64_gen");

const frameless_source =
    \\func @leaf(%a: i64, %b: i64) -> i64 {
    \\entry:
    \\  %s = add.i64 %a, %b
    \\  ret %s
    \\}
    \\func @narrow(%a: i32) -> i32 {
    \\entry:
    \\  ret %a
    \\}
    \\func @void_fn() -> void {
    \\entry:
    \\  ret
    \\}
    \\
;

const framed_source =
    \\func @helper(%x: i64) -> i64 {
    \\entry:
    \\  %r = add.i64 %x, %x
    \\  ret %r
    \\}
    \\func @with_call(%x: i64) -> i64 {
    \\entry:
    \\  %a = call.i64 @helper(%x)
    \\  %b = add.i64 %a, %x
    \\  ret %b
    \\}
    \\func @with_alloca(%n: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i64 4, align 8
    \\  %p = ptradd %buf, 8
    \\  store.i64 %p, %n, align 8
    \\  %v = load.i64 %p, align 8
    \\  ret %v
    \\}
    \\func @spill(%a: i64) -> i64 {
    \\entry:
    \\  %c1 = const.i64 1
    \\  %c2 = const.i64 2
    \\  %c3 = const.i64 3
    \\  %c4 = const.i64 4
    \\  %c5 = const.i64 5
    \\  %c6 = const.i64 6
    \\  %c7 = const.i64 7
    \\  %c8 = const.i64 8
    \\  %c9 = const.i64 9
    \\  %c10 = const.i64 10
    \\  %c11 = const.i64 11
    \\  %c12 = const.i64 12
    \\  %v0 = add.i64 %a, %c1
    \\  %v1 = add.i64 %a, %c2
    \\  %v2 = add.i64 %a, %c3
    \\  %v3 = add.i64 %a, %c4
    \\  %v4 = add.i64 %a, %c5
    \\  %v5 = add.i64 %a, %c6
    \\  %v6 = add.i64 %a, %c7
    \\  %v7 = add.i64 %a, %c8
    \\  %v8 = add.i64 %a, %c9
    \\  %v9 = add.i64 %a, %c10
    \\  %v10 = add.i64 %a, %c11
    \\  %v11 = add.i64 %a, %c12
    \\  %r = call.i64 @helper(%a)
    \\  %s0 = add.i64 %r, %v0
    \\  %s1 = add.i64 %s0, %v1
    \\  %s2 = add.i64 %s1, %v2
    \\  %s3 = add.i64 %s2, %v3
    \\  %s4 = add.i64 %s3, %v4
    \\  %s5 = add.i64 %s4, %v5
    \\  %s6 = add.i64 %s5, %v6
    \\  %s7 = add.i64 %s6, %v7
    \\  %s8 = add.i64 %s7, %v8
    \\  %s9 = add.i64 %s8, %v9
    \\  %s10 = add.i64 %s9, %v10
    \\  %s11 = add.i64 %s10, %v11
    \\  ret %s11
    \\}
    \\
;

const shrink_source =
    \\func @slow_helper(%x: i64) -> i64 {
    \\entry:
    \\  %one = const.i64 1
    \\  %r = add.i64 %x, %one
    \\  ret %r
    \\}
    \\func @shrunk(%x: i64) -> i64 {
    \\entry:
    \\  %zero = const.i64 0
    \\  %cond = icmp.eq.i64 %x, %zero
    \\  brif %cond, fast, slow
    \\fast:
    \\  %answer = const.i64 42
    \\  ret %answer
    \\slow:
    \\  %buf = alloca.i64 4, align 8
    \\  %p = ptradd %buf, 8
    \\  store.i64 %p, %x, align 8
    \\  %v = load.i64 %p, align 8
    \\  %r = call.i64 @slow_helper(%v)
    \\  ret %r
    \\}
    \\func @shrink_loop(%n: i64) -> i64 {
    \\entry:
    \\  %zero = const.i64 0
    \\  %iszero = icmp.eq.i64 %n, %zero
    \\  brif %iszero, fast, slow
    \\fast:
    \\  %eleven = const.i64 11
    \\  ret %eleven
    \\slow:
    \\  %buf = alloca.i64 2, align 8
    \\  %p = ptradd %buf, 0
    \\  store.i64 %p, %n, align 8
    \\  %start = load.i64 %p, align 8
    \\  %one = const.i64 1
    \\  %four = const.i64 4
    \\  br loop(%start, %four)
    \\loop(%i: i64, %lim: i64):
    \\  %cond = icmp.slt.i64 %i, %lim
    \\  brif %cond, body, exit(%i, %lim)
    \\body:
    \\  %ni = add.i64 %i, %one
    \\  br loop(%ni, %lim)
    \\exit(%r: i64, %lim_e: i64):
    \\  %same = icmp.eq.i64 %r, %lim_e
    \\  brif %same, ret_a, ret_b
    \\ret_a:
    \\  %ra = call.i64 @slow_helper(%r)
    \\  ret %ra
    \\ret_b:
    \\  %rb = add.i64 %r, %one
    \\  ret %rb
    \\}
    \\
;

const all_source = frameless_source ++ framed_source ++ shrink_source;

const DecodedInsn = struct {
    offset: usize,
    name: []const u8,
    text: []const u8,
};

fn freeCompiled(alloc: std.mem.Allocator, compiled: object.CompiledModule) void {
    alloc.free(compiled.text);
    alloc.free(compiled.functions);
    alloc.free(compiled.relocs);
    alloc.free(compiled.data);
    alloc.free(compiled.globals);
    alloc.free(compiled.traps);
    if (compiled.debug_lines.len > 0) alloc.free(compiled.debug_lines);
    if (compiled.source_files.len > 0) {
        for (compiled.source_files) |path| alloc.free(path);
        alloc.free(compiled.source_files);
    }
    debug_info.freeDebug(alloc, &compiled.debug);
}

fn findFunction(compiled: *const object.CompiledModule, name: []const u8) !*const object_types.FunctionInfo {
    for (compiled.functions) |*info| {
        if (std.mem.eql(u8, info.name, name)) return info;
    }
    return error.TestUnexpectedResult;
}

fn functionBytes(compiled: *const object.CompiledModule, info: *const object_types.FunctionInfo) []const u8 {
    const start: usize = info.offset;
    const end: usize = start + info.size;
    return compiled.text[start..end];
}

fn entryCfa(arch: object_types.Arch) u32 {
    return switch (arch) {
        .x86_64 => 8,
        .aarch64 => 0,
        .riscv64 => 0,
    };
}

const RawInsn = struct {
    name: []const u8,
    length: usize,
};

fn decodeRaw(arch: object_types.Arch, bytes: []const u8) !RawInsn {
    return switch (arch) {
        .x86_64 => blk: {
            const decoded = x86_encode.decode(bytes) orelse return error.TestUnexpectedResult;
            break :blk .{ .name = decoded.name, .length = decoded.length };
        },
        .aarch64 => blk: {
            const decoded = aarch64_encode.decode(bytes) orelse return error.TestUnexpectedResult;
            break :blk .{ .name = decoded.name, .length = decoded.length };
        },
        .riscv64 => blk: {
            const decoded = riscv64_encode.decode(bytes) orelse return error.TestUnexpectedResult;
            break :blk .{ .name = decoded.name, .length = decoded.length };
        },
    };
}

// NOTE: the generated decoder does not know the multi byte forms of `nop` used to align loops.
fn paddingLength(bytes: []const u8) usize {
    var prefix: usize = 0;
    while (prefix < bytes.len and bytes[prefix] == 0x66) : (prefix += 1) {}
    if (bytes.len < prefix + 3 or bytes[prefix] != 0x0f or bytes[prefix + 1] != 0x1f) return 0;

    const modrm = bytes[prefix + 2];
    const displacement: usize = switch (modrm >> 6) {
        1 => 1,
        2 => 4,
        else => 0,
    };
    const sib: usize = if (modrm & 7 == 4) 1 else 0;
    return prefix + 3 + sib + displacement;
}

fn disassembleFunction(
    arena: std.mem.Allocator,
    arch: object_types.Arch,
    bytes: []const u8,
) ![]const DecodedInsn {
    var list: std.ArrayList(DecodedInsn) = .empty;
    var offset: usize = 0;
    while (offset < bytes.len) {
        const rest = bytes[offset..];
        const padding = if (arch == .x86_64) paddingLength(rest) else 0;
        if (padding > 0) {
            offset += padding;
            continue;
        }
        const raw = try decodeRaw(arch, rest);
        const text_opt = switch (arch) {
            .x86_64 => try x86_encode.disassemble(arena, rest),
            .aarch64 => try aarch64_encode.disassemble(arena, rest),
            .riscv64 => try riscv64_encode.disassemble(arena, rest),
        };
        const text_value = text_opt orelse return error.TestUnexpectedResult;
        try list.append(arena, .{
            .offset = offset,
            .name = raw.name,
            .text = text_value,
        });
        offset += raw.length;
    }
    return try list.toOwnedSlice(arena);
}

fn isTokenChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn containsToken(haystack: []const u8, token: []const u8) bool {
    if (token.len == 0) return false;
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, start, token)) |index| {
        const before_ok = index == 0 or !isTokenChar(haystack[index - 1]);
        const after_index = index + token.len;
        const after_ok = after_index == haystack.len or !isTokenChar(haystack[after_index]);
        if (before_ok and after_ok) return true;
        start = index + 1;
    }
    return false;
}

fn isReturnInsn(insn: DecodedInsn) bool {
    return std.mem.startsWith(u8, insn.text, "ret");
}

fn isFrameInsn(arch: object_types.Arch, insn: DecodedInsn) bool {
    return switch (arch) {
        .x86_64 => std.mem.startsWith(u8, insn.text, "push") or
            std.mem.startsWith(u8, insn.text, "pop") or
            containsToken(insn.text, "%rsp"),
        .aarch64 => containsToken(insn.text, "sp") or
            containsToken(insn.text, "x29") or
            containsToken(insn.text, "x30"),
        .riscv64 => containsToken(insn.text, "sp") or
            containsToken(insn.text, "ra") or
            containsToken(insn.text, "s0"),
    };
}

fn hasFrameInsn(arch: object_types.Arch, insns: []const DecodedInsn) bool {
    for (insns) |insn| {
        if (isFrameInsn(arch, insn)) return true;
    }
    return false;
}

fn firstInsnOffset(insns: []const DecodedInsn, arch: object_types.Arch, kind: enum { ret, frame }) ?usize {
    for (insns) |insn| {
        const matches = switch (kind) {
            .ret => isReturnInsn(insn),
            .frame => isFrameInsn(arch, insn),
        };
        if (matches) return insn.offset;
    }
    return null;
}

fn compareUnwind(a: object_types.UnwindInfo, b: object_types.UnwindInfo) !void {
    try std.testing.expectEqual(a.prologue_end, b.prologue_end);
    try std.testing.expectEqual(a.cfa_offset, b.cfa_offset);
    try std.testing.expectEqual(a.saved_count, b.saved_count);
    const a_saved = a.saved();
    const b_saved = b.saved();
    for (a_saved, b_saved) |left, right| {
        try std.testing.expectEqual(left.reg, right.reg);
        try std.testing.expectEqual(left.cfa_offset, right.cfa_offset);
    }
}

test "mir frameless leaves omit frame prologue and epilogue on all targets" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, frameless_source);

    const archs = [_]object_types.Arch{ .x86_64, .aarch64, .riscv64 };
    for (archs) |arch| {
        const compiled = try object.compileModuleForArch(alloc, module, .{}, arch);
        defer freeCompiled(alloc, compiled);

        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();

        const names = [_][]const u8{ "leaf", "narrow", "void_fn" };
        for (names) |name| {
            const info = try findFunction(&compiled, name);
            const insns = try disassembleFunction(
                arena.allocator(),
                arch,
                functionBytes(&compiled, info),
            );
            try std.testing.expect(!hasFrameInsn(arch, insns));
            try std.testing.expect(firstInsnOffset(insns, arch, .ret) != null);
            try std.testing.expectEqual(@as(usize, 0), info.unwind.saved().len);
            try std.testing.expectEqual(entryCfa(arch), info.unwind.cfa_offset);
            if (arch != .x86_64) {
                try std.testing.expectEqual(@as(u32, 0), info.unwind.prologue_end);
            }
        }
    }
}

test "mir framed functions retain frame prologues and saved registers on all targets" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, framed_source);

    const archs = [_]object_types.Arch{ .x86_64, .aarch64, .riscv64 };
    for (archs) |arch| {
        const compiled = try object.compileModuleForArch(alloc, module, .{}, arch);
        defer freeCompiled(alloc, compiled);

        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();

        const helper = try findFunction(&compiled, "helper");
        const helper_insns = try disassembleFunction(
            arena.allocator(),
            arch,
            functionBytes(&compiled, helper),
        );
        try std.testing.expect(!hasFrameInsn(arch, helper_insns));
        try std.testing.expectEqual(entryCfa(arch), helper.unwind.cfa_offset);

        const framed_names = [_][]const u8{ "with_call", "with_alloca", "spill" };
        for (framed_names) |name| {
            const info = try findFunction(&compiled, name);
            const insns = try disassembleFunction(
                arena.allocator(),
                arch,
                functionBytes(&compiled, info),
            );
            try std.testing.expect(hasFrameInsn(arch, insns));
            try std.testing.expect(info.unwind.prologue_end > 0);
            try std.testing.expect(info.unwind.cfa_offset != entryCfa(arch));
        }

        const with_call = try findFunction(&compiled, "with_call");
        try std.testing.expect(with_call.unwind.saved().len > 0);
        const spill = try findFunction(&compiled, "spill");
        try std.testing.expect(spill.unwind.saved().len > 0);
    }
}

test "mir shrink wraps fast returns and keeps slow prologue on all targets" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, shrink_source);

    const archs = [_]object_types.Arch{ .x86_64, .aarch64, .riscv64 };
    for (archs) |arch| {
        const compiled = try object.compileModuleForArch(alloc, module, .{}, arch);
        defer freeCompiled(alloc, compiled);

        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();

        const names = [_][]const u8{ "shrunk", "shrink_loop" };
        for (names) |name| {
            const info = try findFunction(&compiled, name);
            const insns = try disassembleFunction(
                arena.allocator(),
                arch,
                functionBytes(&compiled, info),
            );

            var return_count: usize = 0;
            var first_ret: ?usize = null;
            var first_frame: ?usize = null;
            for (insns) |insn| {
                if (isReturnInsn(insn)) {
                    return_count += 1;
                    if (first_ret == null) first_ret = insn.offset;
                }
                if (isFrameInsn(arch, insn)) {
                    if (first_frame == null) first_frame = insn.offset;
                }
            }

            try std.testing.expect(return_count >= 2);
            const ret_offset = first_ret orelse return error.TestUnexpectedResult;
            const frame_offset = first_frame orelse return error.TestUnexpectedResult;
            try std.testing.expect(ret_offset < frame_offset);
            try std.testing.expect(frame_offset < info.unwind.prologue_end);
            try std.testing.expect(ret_offset < info.unwind.prologue_end);
            try std.testing.expect(info.unwind.prologue_end < info.size);
            try std.testing.expect(info.unwind.cfa_offset != entryCfa(arch));
            try std.testing.expect(info.unwind.saved().len > 0);
        }
    }
}

fn toolAvailable(io: std.Io, argv: []const []const u8) !bool {
    const result = std.process.run(std.testing.allocator, io, .{ .argv = argv }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    return result.term.success();
}

fn runTool(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8) ![]u8 {
    const result = try std.process.run(alloc, io, .{ .argv = argv });
    defer alloc.free(result.stderr);
    if (!result.term.success()) {
        alloc.free(result.stdout);
        return error.TestUnexpectedResult;
    }
    return result.stdout;
}

test "mir shrink wrapping keeps debug text identical and verifies eh-frame" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, all_source);

    const archs = [_]object_types.Arch{ .x86_64, .aarch64, .riscv64 };
    for (archs) |arch| {
        const plain = try object.compileModuleForArch(alloc, module, .{}, arch);
        defer freeCompiled(alloc, plain);
        const debug = try object.compileModuleForArch(
            alloc,
            module,
            .{ .debug_info = true },
            arch,
        );
        defer freeCompiled(alloc, debug);

        try std.testing.expectEqualSlices(u8, plain.text, debug.text);
        try std.testing.expectEqual(plain.functions.len, debug.functions.len);
        for (plain.functions, debug.functions) |left, right| {
            try std.testing.expectEqualStrings(left.name, right.name);
            try std.testing.expectEqual(left.offset, right.offset);
            try std.testing.expectEqual(left.size, right.size);
            try compareUnwind(left.unwind, right.unwind);
        }

        const obj_bytes = try object.emitObjectBytesForArchFormat(
            alloc,
            module,
            .{ .debug_info = true },
            arch,
            .elf,
        );
        defer alloc.free(obj_bytes);

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const filename = switch (arch) {
            .x86_64 => "shrink_x86.o",
            .aarch64 => "shrink_arm.o",
            .riscv64 => "shrink_rv.o",
        };
        try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = obj_bytes });
        const object_path = try tmp.dir.realPathFileAlloc(io, filename, alloc);
        defer alloc.free(object_path);

        if (try toolAvailable(io, &.{ "llvm-dwarfdump", "--version" })) {
            const verify = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--verify", object_path });
            defer alloc.free(verify);
            try std.testing.expect(std.mem.indexOf(u8, verify, "No errors.") != null);

            const frames = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--eh-frame", object_path });
            defer alloc.free(frames);
            try std.testing.expect(std.mem.indexOf(u8, frames, "FDE") != null);
            try std.testing.expect(std.mem.indexOf(u8, frames, "DW_CFA_advance_loc") != null);
            try std.testing.expect(std.mem.indexOf(u8, frames, "DW_CFA_def_cfa_offset") != null);
        }
    }
}

test "mir frameless and shrink-wrapped paths execute correctly in x86 jit" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, all_source);

    const opt_levels = [_]u8{ 0, 1 };
    for (opt_levels) |opt_level| {
        var jit = jit_mod.Jit.init(alloc);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = opt_level });

        const BinaryFn = *const fn (u64, u64) callconv(.c) u64;
        const UnaryFn = *const fn (u64) callconv(.c) u64;

        const leaf_raw = jit.lookup("leaf") orelse return error.TestUnexpectedResult;
        const leaf_fn: BinaryFn = @ptrCast(@alignCast(leaf_raw));
        try std.testing.expectEqual(@as(u64, 42), leaf_fn(19, 23));

        const with_call_raw = jit.lookup("with_call") orelse return error.TestUnexpectedResult;
        const with_call_fn: UnaryFn = @ptrCast(@alignCast(with_call_raw));
        try std.testing.expectEqual(@as(u64, 15), with_call_fn(5));

        const with_alloca_raw = jit.lookup("with_alloca") orelse return error.TestUnexpectedResult;
        const with_alloca_fn: UnaryFn = @ptrCast(@alignCast(with_alloca_raw));
        try std.testing.expectEqual(@as(u64, 17), with_alloca_fn(17));

        const shrunk_raw = jit.lookup("shrunk") orelse return error.TestUnexpectedResult;
        const shrunk_fn: UnaryFn = @ptrCast(@alignCast(shrunk_raw));
        try std.testing.expectEqual(@as(u64, 42), shrunk_fn(0));
        try std.testing.expectEqual(@as(u64, 10), shrunk_fn(9));

        const loop_raw = jit.lookup("shrink_loop") orelse return error.TestUnexpectedResult;
        const loop_fn: UnaryFn = @ptrCast(@alignCast(loop_raw));
        try std.testing.expectEqual(@as(u64, 11), loop_fn(0));
        try std.testing.expectEqual(@as(u64, 5), loop_fn(2));
        try std.testing.expectEqual(@as(u64, 8), loop_fn(7));
    }
}
