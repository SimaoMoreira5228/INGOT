const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const config = @import("config.zig");
const loop_align = @import("loop_align.zig");

// NOTE: the registers a plain `"r"` may take, those a function need not preserve first.
const pool = [_]encode.Reg{ .rsi, .rdi, .r8, .r9, .r10, .r11, .rdx, .rcx, .rax, .r12, .r13, .r14, .r15, .rbx };
const max_operands = 16;

const register_names = [16][]const []const u8{
    &.{ "rax", "eax", "ax", "al" },
    &.{ "rcx", "ecx", "cx", "cl" },
    &.{ "rdx", "edx", "dx", "dl" },
    &.{ "rbx", "ebx", "bx", "bl" },
    &.{ "rsp", "esp", "sp", "spl" },
    &.{ "rbp", "ebp", "bp", "bpl" },
    &.{ "rsi", "esi", "si", "sil" },
    &.{ "rdi", "edi", "di", "dil" },
    &.{ "r8", "r8d", "r8w", "r8b" },
    &.{ "r9", "r9d", "r9w", "r9b" },
    &.{ "r10", "r10d", "r10w", "r10b" },
    &.{ "r11", "r11d", "r11w", "r11b" },
    &.{ "r12", "r12d", "r12w", "r12b" },
    &.{ "r13", "r13d", "r13w", "r13b" },
    &.{ "r14", "r14d", "r14w", "r14b" },
    &.{ "r15", "r15d", "r15w", "r15b" },
};

const Error = error{Unsupported};

// NOTE: the part of a statement that stopped it, kept up to date as each part is taken.
pub const Rejection = struct {
    what: []const u8 = "",
    text: []const u8 = "",
};

const Assignment = struct {
    // NOTE: the outputs and then the inputs, numbered as `%N` counts them.
    registers: [max_operands]encode.Reg = undefined,
    // NOTE: whether the operand is 64 bits wide.
    wide: [max_operands]bool = @splat(false),
    outputs: usize = 0,
    count: usize = 0,
    written: u16 = 0,
};

fn bit(register: encode.Reg) u16 {
    return @as(u16, 1) << @intCast(@backingInt(register));
}

fn namedRegister(name: []const u8) ?encode.Reg {
    for (register_names, 0..) |names, id| {
        for (names) |candidate| {
            if (std.mem.eql(u8, name, candidate)) return @fromBackingInt(@intCast(id));
        }
    }
    return null;
}

// NOTE: the one register a constraint names, or null when any will do.
fn constrainedRegister(constraint: []const u8) Error!?encode.Reg {
    const letters = std.mem.trimStart(u8, constraint, "=&%");
    for (letters) |letter| {
        switch (letter) {
            'a' => return .rax,
            'b' => return .rbx,
            'c' => return .rcx,
            'd' => return .rdx,
            'S' => return .rsi,
            'D' => return .rdi,
            else => {},
        }
    }
    if (std.mem.indexOfAny(u8, letters, "rqgQR") == null) return error.Unsupported;
    return null;
}

fn assign(info: *const ir.AsmInfo, rejection: *Rejection) Error!Assignment {
    rejection.* = .{ .what = "operand list" };
    var result = Assignment{ .outputs = info.outputs.len, .count = info.outputs.len + info.inputs.len };
    if (result.count > max_operands) return error.Unsupported;

    var taken: u16 = bit(.rsp) | bit(.rbp);
    for (info.clobbers) |clobber| {
        rejection.* = .{ .what = "clobber", .text = clobber };
        if (std.mem.eql(u8, clobber, "cc") or std.mem.eql(u8, clobber, "memory")) continue;
        const register = namedRegister(std.mem.trimStart(u8, clobber, "%")) orelse return error.Unsupported;
        if (register == .rsp or register == .rbp) return error.Unsupported;
        taken |= bit(register);
        result.written |= bit(register);
    }

    var fixed: [max_operands]?encode.Reg = @splat(null);
    for (info.outputs, 0..) |constraint, index| {
        rejection.* = .{ .what = "constraint", .text = constraint };
        fixed[index] = try constrainedRegister(constraint);
    }
    for (info.inputs, 0..) |constraint, index| {
        if (info.tiedOutput(index) != null) continue;
        rejection.* = .{ .what = "constraint", .text = constraint };
        fixed[info.outputs.len + index] = try constrainedRegister(constraint);
    }
    for (fixed[0..result.count]) |register| {
        if (register) |named| taken |= bit(named);
    }

    rejection.* = .{ .what = "operand list" };
    for (0..result.count) |index| {
        if (index >= info.outputs.len and info.tiedOutput(index - info.outputs.len) != null) continue;
        result.registers[index] = fixed[index] orelse blk: {
            for (pool) |candidate| {
                if (taken & bit(candidate) != 0) continue;
                taken |= bit(candidate);
                break :blk candidate;
            }
            return error.Unsupported;
        };
    }
    for (0..info.inputs.len) |index| {
        const output = info.tiedOutput(index) orelse continue;
        result.registers[info.outputs.len + index] = result.registers[output];
    }
    for (result.registers[0..info.outputs.len]) |register| {
        result.written |= bit(register);
    }
    return result;
}

// NOTE: tries a statement without emitting it, to name what would stop its function from compiling. `wide`
// says which operands, outputs first, are 64 bits.
pub fn rejected(gpa: std.mem.Allocator, info: *const ir.AsmInfo, wide: []const bool) !?Rejection {
    var rejection = Rejection{};
    var assignment = assign(info, &rejection) catch return rejection;
    @memcpy(assignment.wide[0..wide.len], wide);

    var enc = encode.Encoder.init(gpa);
    defer enc.deinit();
    assemble(&enc, info, &assignment, &rejection) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return rejection,
    };
    return null;
}

// NOTE: marks the callee saved registers that some statement writes, so that the prologue saves them. Returns
// null when there are none.
pub fn savedRegisters(arena: std.mem.Allocator, func: *const mir.Function, used: []const bool) !?[]bool {
    var written: u16 = 0;
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .asm_) continue;
            var rejection = Rejection{};
            written |= (try assign(inst.extra.asm_, &rejection)).written;
        }
    }

    var result: ?[]bool = null;
    for (config.callee_gprs, 0..) |id, index| {
        if (written & (@as(u16, 1) << @intCast(id)) == 0) continue;
        if (result == null) {
            result = try arena.alloc(bool, config.callee_gprs.len);
            @memset(result.?, false);
            @memcpy(result.?[0..used.len], used);
        }
        result.?[index] = true;
    }
    return result;
}

pub fn emit(ctx: anytype, inst: mir.Inst) !void {
    const info = inst.extra.asm_;
    var rejection = Rejection{};
    var assignment = try assign(info, &rejection);
    for (inst.operands, assignment.outputs..) |input, index| {
        assignment.wide[index] = isWide(ctx.func.vregs[input].ty);
    }
    // NOTE: the `asm_result` of each further output follows, and holds its type.
    if (inst.dst) |dst| {
        assignment.wide[0] = isWide(ctx.func.vregs[dst].ty);
    }
    for (1..@max(assignment.outputs, 1)) |index| {
        assignment.wide[index] = assignment.wide[0];
    }
    for (inst.operands, 0..) |operand, index| {
        try ctx.loadRaw(operand, assignment.registers[assignment.outputs + index]);
    }

    try assemble(ctx.enc, info, &assignment, &rejection);

    if (inst.dst) |dst| {
        try storeOutput(ctx, dst, inst.ty, assignment.registers[0]);
    }
}

// NOTE: the outputs after the first, stored while their registers still hold them.
pub fn emitResult(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    var rejection = Rejection{};
    const assignment = try assign(inst.extra.asm_, &rejection);
    try storeOutput(ctx, dst, inst.ty, assignment.registers[inst.imm]);
}

fn isWide(ty: mir.MirType) bool {
    return ty.isPointer() or ty.bits == 64;
}

fn storeOutput(ctx: anytype, dst: mir.VReg, ty: mir.MirType, register: encode.Reg) !void {
    try ctx.canonicalizeReg(register, ty.bits);
    try ctx.storeRaw(dst, register);
}

fn assemble(
    enc: *encode.Encoder,
    info: *const ir.AsmInfo,
    assignment: *const Assignment,
    rejection: *Rejection,
) !void {
    var lines = std.mem.tokenizeAny(u8, info.template, "\n;");
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t\r,");
        const mnemonic = words.next() orelse continue;
        rejection.* = .{ .what = "instruction", .text = std.mem.trim(u8, line, " \t\r") };

        if (std.mem.eql(u8, mnemonic, ".p2align")) {
            const power = std.fmt.parseInt(u4, words.next() orelse return error.Unsupported, 10) catch
                return error.Unsupported;
            try loop_align.padTo(enc, @as(usize, 1) << power);
            continue;
        }

        const first = words.next();
        const second = words.next();
        if (words.next() != null) return error.Unsupported;

        if (first == null) {
            try enc.code.appendSlice(enc.gpa, bareInstruction(mnemonic) orelse return error.Unsupported);
            continue;
        }

        if (second) |name| {
            try emitTwoOperand(enc, mnemonic, first.?, name, assignment);
            continue;
        }

        const push = std.mem.eql(u8, mnemonic, "pushq") or std.mem.eql(u8, mnemonic, "push");
        const pop = std.mem.eql(u8, mnemonic, "popq") or std.mem.eql(u8, mnemonic, "pop");
        if (!push and !pop) return error.Unsupported;
        const number: u8 = @backingInt((try templateOperand(first.?, assignment)).register);
        if (number >= 8) try enc.code.append(enc.gpa, 0x41);
        try enc.code.append(enc.gpa, @as(u8, if (push) 0x50 else 0x58) + (number & 7));
    }
}

fn bareInstruction(mnemonic: []const u8) ?[]const u8 {
    const table = [_]struct { []const u8, []const u8 }{
        .{ "nop", &.{0x90} },
        .{ "pause", &.{ 0xf3, 0x90 } },
        // NOTE: written apart from the `nop` it turns into `pause`.
        .{ "rep", &.{0xf3} },
        .{ "cpuid", &.{ 0x0f, 0xa2 } },
        .{ "xgetbv", &.{ 0x0f, 0x01, 0xd0 } },
        .{ "rdtsc", &.{ 0x0f, 0x31 } },
        .{ "ud2", &.{ 0x0f, 0x0b } },
        .{ "int3", &.{0xcc} },
        .{ "mfence", &.{ 0x0f, 0xae, 0xf0 } },
        .{ "lfence", &.{ 0x0f, 0xae, 0xe8 } },
        .{ "sfence", &.{ 0x0f, 0xae, 0xf8 } },
    };
    for (table) |entry| {
        if (std.mem.eql(u8, mnemonic, entry[0])) return entry[1];
    }
    return null;
}

const Operand = struct {
    register: encode.Reg,
    wide: bool,
};

// NOTE: `%%rax` names a register, and `%0`, or `%k0` with a size modifier, the one an operand was given.
fn templateOperand(text: []const u8, assignment: *const Assignment) Error!Operand {
    if (std.mem.startsWith(u8, text, "%%")) {
        const register = namedRegister(text[2..]) orelse return error.Unsupported;
        const names = register_names[@backingInt(register)];
        if (std.mem.eql(u8, text[2..], names[0])) return .{ .register = register, .wide = true };
        if (std.mem.eql(u8, text[2..], names[1])) return .{ .register = register, .wide = false };
        return error.Unsupported;
    }
    if (!std.mem.startsWith(u8, text, "%") or text.len < 2) return error.Unsupported;

    var digits = text[1..];
    var modifier: ?bool = null;
    if (digits[0] == 'k' or digits[0] == 'q') {
        modifier = digits[0] == 'q';
        digits = digits[1..];
    }
    const index = std.fmt.parseInt(usize, digits, 10) catch return error.Unsupported;
    if (index >= assignment.count) return error.Unsupported;
    return .{ .register = assignment.registers[index], .wide = modifier orelse assignment.wide[index] };
}

// NOTE: the register forms, written source first. `l` and `q` give the width, and the operands do without one.
fn emitTwoOperand(
    enc: *encode.Encoder,
    mnemonic: []const u8,
    first: []const u8,
    second: []const u8,
    assignment: *const Assignment,
) !void {
    const source = try templateOperand(first, assignment);
    const destination = try templateOperand(second, assignment);
    const forms = [_]struct { []const u8, u8 }{
        .{ "mov", 0x89 }, .{ "add", 0x01 }, .{ "sub", 0x29 }, .{ "and", 0x21 },
        .{ "or", 0x09 },  .{ "xor", 0x31 }, .{ "cmp", 0x39 }, .{ "test", 0x85 },
    };
    const moves = [_]struct { []const u8, u8 }{
        .{ "cmovb", 0x42 },  .{ "cmovae", 0x43 }, .{ "cmove", 0x44 }, .{ "cmovne", 0x45 },
        .{ "cmovbe", 0x46 }, .{ "cmova", 0x47 },  .{ "cmovl", 0x4c }, .{ "cmovge", 0x4d },
        .{ "cmovle", 0x4e }, .{ "cmovg", 0x4f },
    };
    for (moves) |entry| {
        if (!std.mem.eql(u8, mnemonic, entry[0])) continue;
        // NOTE: a conditional move puts its destination in the register field, the other way round.
        if (source.wide != destination.wide) return error.Unsupported;
        try registerPair(enc, &.{ 0x0f, entry[1] }, destination.register, source.register, destination.wide);
        return;
    }
    for (forms) |entry| {
        if (!std.mem.startsWith(u8, mnemonic, entry[0])) continue;
        const suffix = mnemonic[entry[0].len..];
        const wide = if (suffix.len == 0)
            destination.wide
        else if (std.mem.eql(u8, suffix, "q"))
            true
        else if (std.mem.eql(u8, suffix, "l"))
            false
        else
            continue;
        if (suffix.len == 0 and source.wide != destination.wide) return error.Unsupported;
        try registerPair(enc, &.{entry[1]}, source.register, destination.register, wide);
        return;
    }
    return error.Unsupported;
}

// NOTE: an instruction on two registers, the first in the `reg` field of its ModR/M byte.
fn registerPair(enc: *encode.Encoder, opcode: []const u8, reg: encode.Reg, rm: encode.Reg, wide: bool) !void {
    const high: u8 = @backingInt(reg);
    const low: u8 = @backingInt(rm);
    var prefix: u8 = if (wide) 0x48 else 0x40;
    if (high >= 8) prefix |= 0x04;
    if (low >= 8) prefix |= 0x01;
    if (prefix != 0x40) try enc.code.append(enc.gpa, prefix);
    try enc.code.appendSlice(enc.gpa, opcode);
    try enc.code.append(enc.gpa, 0xc0 | ((high & 7) << 3) | (low & 7));
}
