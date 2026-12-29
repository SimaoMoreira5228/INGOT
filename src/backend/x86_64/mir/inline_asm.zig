const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const config = @import("config.zig");
const loop_align = @import("loop_align.zig");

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

pub const Rejection = struct {
    what: []const u8 = "",
    text: []const u8 = "",
};

const Assignment = struct {
    registers: [max_operands]encode.Reg = undefined,
    bits: [max_operands]u8 = @splat(32),
    memory: [max_operands]bool = @splat(false),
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
    if (std.mem.indexOfAny(u8, letters, "rqgQRm") == null) return error.Unsupported;
    return null;
}

// NOTE: a constraint that also allows a register is given one, and holds the value itself.
fn isMemory(constraint: []const u8) bool {
    return std.mem.findScalar(u8, constraint, 'm') != null and std.mem.findAny(u8, constraint, "rqgQRabcdSD") == null;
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
    for (info.outputs) |constraint| {
        rejection.* = .{ .what = "constraint", .text = constraint };
        if (isMemory(constraint)) return error.Unsupported;
    }
    for (info.inputs, result.memory[info.outputs.len..result.count]) |constraint, *memory| {
        memory.* = isMemory(constraint);
    }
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

pub fn rejected(gpa: std.mem.Allocator, info: *const ir.AsmInfo, bits: []const u8) !?Rejection {
    var rejection = Rejection{};
    var assignment = assign(info, &rejection) catch return rejection;
    @memcpy(assignment.bits[0..bits.len], bits);

    var enc = encode.Encoder.init(gpa);
    defer enc.deinit();
    assemble(&enc, info, &assignment, &rejection) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return rejection,
    };
    return null;
}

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
        assignment.bits[index] = operandBits(ctx.func.vregs[input].ty);
    }
    if (inst.dst) |dst| {
        assignment.bits[0] = operandBits(ctx.func.vregs[dst].ty);
    }
    for (1..@max(assignment.outputs, 1)) |index| {
        assignment.bits[index] = assignment.bits[0];
    }
    for (inst.operands, 0..) |operand, index| {
        try ctx.loadRaw(operand, assignment.registers[assignment.outputs + index]);
    }

    try assemble(ctx.enc, info, &assignment, &rejection);

    if (inst.dst) |dst| {
        try storeOutput(ctx, dst, inst.ty, assignment.registers[0]);
    }
}

pub fn emitResult(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    var rejection = Rejection{};
    const assignment = try assign(inst.extra.asm_, &rejection);
    try storeOutput(ctx, dst, inst.ty, assignment.registers[inst.imm]);
}

// NOTE: the width of the register that `%N` names for a value of this type.
pub fn operandBits(ty: anytype) u8 {
    if (ty.isPointer() or ty.bits > 32) return 64;
    return if (ty.bits > 16) 32 else if (ty.bits > 8) 16 else 8;
}

fn storeOutput(ctx: anytype, dst: mir.VReg, ty: mir.MirType, register: encode.Reg) !void {
    try ctx.canonicalizeReg(register, ty.bits);
    try ctx.storeRaw(dst, register);
}

// NOTE: a comment runs to the end of its line, so the separators in it do not count.
const Statements = struct {
    lines: std.mem.TokenIterator(u8, .scalar),
    rest: std.mem.TokenIterator(u8, .scalar) = .{ .buffer = "", .delimiter = ';', .index = 0 },

    fn next(self: *Statements) ?[]const u8 {
        while (true) {
            if (self.rest.next()) |statement| return statement;
            const line = self.lines.next() orelse return null;
            const code = line[0 .. std.mem.findScalar(u8, line, '#') orelse line.len];
            self.rest = std.mem.tokenizeScalar(u8, code, ';');
        }
    }
};

fn assemble(
    enc: *encode.Encoder,
    info: *const ir.AsmInfo,
    assignment: *const Assignment,
    rejection: *Rejection,
) !void {
    var statements = Statements{ .lines = std.mem.tokenizeScalar(u8, info.template, '\n') };
    var lock = false;
    while (statements.next()) |line| {
        var rest = std.mem.trim(u8, line, " \t\r");
        rejection.* = .{ .what = "instruction", .text = rest };
        var mnemonic = word(&rest) orelse continue;

        if (std.mem.eql(u8, mnemonic, "lock") or std.mem.eql(u8, mnemonic, "rep")) {
            if (mnemonic[0] == 'l') lock = true else try enc.code.append(enc.gpa, 0xf3);
            mnemonic = word(&rest) orelse continue;
        }

        if (std.mem.eql(u8, mnemonic, ".p2align")) {
            const power = std.fmt.parseInt(u4, rest, 10) catch return error.Unsupported;
            try loop_align.padTo(enc, @as(usize, 1) << power);
            continue;
        }

        if (std.mem.eql(u8, mnemonic, ".byte")) {
            var bytes = std.mem.tokenizeAny(u8, rest, " \t,");
            var count: usize = 0;
            while (bytes.next()) |text| : (count += 1) {
                const byte = std.fmt.parseInt(u8, text, 0) catch return error.Unsupported;
                try enc.code.append(enc.gpa, byte);
            }
            if (count == 0) return error.Unsupported;
            continue;
        }

        var args: [max_arguments]Argument = undefined;
        const count = try arguments(rest, assignment, &args);
        try encodeStatement(enc, mnemonic, args[0..count], lock);
        lock = false;
    }
    if (lock) return error.Unsupported;
}

fn word(rest: *[]const u8) ?[]const u8 {
    if (rest.len == 0) return null;
    const end = std.mem.findAny(u8, rest.*, " \t") orelse rest.len;
    const found = rest.*[0..end];
    rest.* = std.mem.trimStart(u8, rest.*[end..], " \t");
    return found;
}

const max_arguments = 4;

const Argument = struct {
    value: encode.AsmArg,
    bits: u8 = 0,
    // NOTE: a memory operand addressed by 32 bit registers, which takes a prefix.
    short_address: bool = false,
};

// NOTE: the commas inside `disp(base,index,scale)` do not part operands.
fn arguments(text: []const u8, assignment: *const Assignment, out: *[max_arguments]Argument) Error!usize {
    var count: usize = 0;
    var start: usize = 0;
    var depth: usize = 0;
    for (0..text.len + 1) |index| {
        const byte: u8 = if (index == text.len) ',' else text[index];
        if (byte == '(') depth += 1;
        if (byte == ')') depth -|= 1;
        if (byte != ',' or depth != 0 or text.len == 0) continue;
        if (count == out.len) return error.Unsupported;
        out[count] = try argument(std.mem.trim(u8, text[start..index], " \t"), assignment);
        count += 1;
        start = index + 1;
    }
    return count;
}

fn argument(text: []const u8, assignment: *const Assignment) Error!Argument {
    if (text.len < 2) return error.Unsupported;
    if (text[0] == '$') return .{ .value = .{ .imm = try integer(text[1..]) } };
    if (text[text.len - 1] == ')') return address(text, assignment);
    if (std.mem.startsWith(u8, text, "%%")) return hardRegister(text[2..]);
    if (text[0] != '%') return error.Unsupported;

    var digits = text[1..];
    var bits: ?u8 = switch (digits[0]) {
        'b' => 8,
        'w' => 16,
        'k' => 32,
        'q' => 64,
        else => null,
    };
    if (bits != null) digits = digits[1..];
    const index = std.fmt.parseInt(usize, digits, 10) catch return error.Unsupported;
    if (index >= assignment.count) return error.Unsupported;
    const register = assignment.registers[index];
    if (assignment.memory[index]) return .{ .value = .{ .mem = .{ .base = register } } };
    bits = bits orelse assignment.bits[index];
    return .{ .value = .{ .reg = register }, .bits = bits.? };
}

fn hardRegister(name: []const u8) Error!Argument {
    for (register_names, 0..) |names, id| {
        for (names, [_]u8{ 64, 32, 16, 8 }) |candidate, bits| {
            if (!std.mem.eql(u8, name, candidate)) continue;
            return .{ .value = .{ .reg = @fromBackingInt(@intCast(id)) }, .bits = bits };
        }
    }
    return error.Unsupported;
}

fn integer(text: []const u8) Error!i64 {
    if (std.fmt.parseInt(i64, text, 0)) |value| return value else |_| {}
    const value = std.fmt.parseInt(u64, text, 0) catch return error.Unsupported;
    return @bitCast(value);
}

fn address(text: []const u8, assignment: *const Assignment) Error!Argument {
    const open = std.mem.findScalar(u8, text, '(') orelse return error.Unsupported;
    var parts = std.mem.splitScalar(u8, text[open + 1 .. text.len - 1], ',');
    const base = try addressRegister(parts.first(), assignment);
    var result = encode.AddrMode{ .base = base.value.reg };
    if (open != 0) {
        result.disp = std.math.cast(i32, try integer(text[0..open])) orelse return error.Unsupported;
    }
    if (parts.next()) |written| {
        const index = try addressRegister(written, assignment);
        if (index.bits != base.bits or index.value.reg == .rsp) return error.Unsupported;
        result.index = index.value.reg;
    }
    if (parts.next()) |scale| {
        result.scale = std.fmt.parseInt(u8, std.mem.trim(u8, scale, " "), 10) catch return error.Unsupported;
        if (result.scale != 1 and result.scale != 2 and result.scale != 4 and result.scale != 8) {
            return error.Unsupported;
        }
    }
    if (parts.next() != null) return error.Unsupported;
    return .{ .value = .{ .mem = result }, .short_address = base.bits == 32 };
}

fn addressRegister(text: []const u8, assignment: *const Assignment) Error!Argument {
    const found = try argument(std.mem.trim(u8, text, " "), assignment);
    if (found.value != .reg or (found.bits != 64 and found.bits != 32)) return error.Unsupported;
    return found;
}

fn encodeStatement(enc: *encode.Encoder, mnemonic: []const u8, args: []const Argument, lock: bool) !void {
    var values: [max_arguments]encode.AsmArg = undefined;
    var widest: u8 = 0;
    var short_address = false;
    for (args, values[0..args.len]) |arg, *value| {
        value.* = arg.value;
        short_address = short_address or arg.short_address;
        widest = @max(widest, arg.bits);
    }
    const suffix: ?u8 = switch (widest) {
        8 => 'b',
        16 => 'w',
        32 => 'l',
        64 => 'q',
        else => null,
    };

    // NOTE: a mnemonic without a size takes it from its registers.
    for ([_]?u8{ null, suffix }, 0..) |added, attempt| {
        if (attempt == 1 and added == null) break;
        for ([_]bool{ lock, false }) |locked| {
            for (&encode.asm_forms) |*form| {
                if (form.lock != locked or !spelled(form.mnemonic, mnemonic, added)) continue;
                if (!fits(form.shapes, args)) continue;
                const start = enc.code.items.len;
                if (short_address) try enc.code.append(enc.gpa, 0x67);
                if (lock and !locked) try enc.code.append(enc.gpa, 0xf0);
                if (form.encode(enc, values[0..args.len])) |_| return else |err| switch (err) {
                    error.InvalidImmediate => enc.code.shrinkRetainingCapacity(start),
                    else => return err,
                }
            }
            if (!lock) break;
        }
    }
    return error.Unsupported;
}

fn spelled(form: []const u8, mnemonic: []const u8, suffix: ?u8) bool {
    const added = suffix orelse return std.mem.eql(u8, form, mnemonic);
    return form.len == mnemonic.len + 1 and form[mnemonic.len] == added and std.mem.startsWith(u8, form, mnemonic);
}

fn fits(shapes: []const encode.AsmShape, args: []const Argument) bool {
    if (shapes.len != args.len) return false;
    for (shapes, args) |shape, arg| {
        const found = switch (shape) {
            .reg => |bits| arg.value == .reg and arg.bits == bits,
            .mem => arg.value == .mem,
            .imm => arg.value == .imm,
            .cl => arg.value == .reg and arg.value.reg == .rcx and arg.bits == 8,
        };
        if (!found) return false;
    }
    return true;
}
