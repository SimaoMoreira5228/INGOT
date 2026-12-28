const std = @import("std");
const ast = @import("ast.zig");
const operand_types = @import("operand.zig");
const Operand = operand_types.Operand;
const parseIntType = operand_types.parseIntType;
const findOperand = operand_types.findOperand;
const addrmodeFieldIndex = operand_types.addrmodeFieldIndex;
const analyze = @import("analyze.zig");
const AnalyzeError = analyze.AnalyzeError;
const Builder = analyze.Builder;
const InstInfo = analyze.InstInfo;
const X86Form = analyze.X86Form;
const X86Vex = analyze.X86Vex;
const X86Modrm = analyze.X86Modrm;
const X86RexMode = analyze.X86RexMode;
const X86Role = analyze.X86Role;
const X86RoleKind = analyze.X86RoleKind;
const regClassIndex = analyze.regClassIndex;

pub fn validateX86AddrMode(spec: *const ast.Spec, addrmode: *const ast.AddrModeDecl) AnalyzeError!void {
    const base_idx = addrmodeFieldIndex(addrmode, "base") orelse return error.InvalidAddrMode;
    const index_idx = addrmodeFieldIndex(addrmode, "index") orelse return error.InvalidAddrMode;
    const scale_idx = addrmodeFieldIndex(addrmode, "scale") orelse return error.InvalidAddrMode;
    const disp_idx = addrmodeFieldIndex(addrmode, "disp") orelse return error.InvalidAddrMode;
    const base = addrmode.fields[base_idx];
    const index = addrmode.fields[index_idx];
    const scale = addrmode.fields[scale_idx];
    const disp = addrmode.fields[disp_idx];
    if (base.is_list or base.optional or regClassIndex(spec, base.type_name) == null) return error.InvalidAddrMode;
    if (index.is_list or !index.optional or regClassIndex(spec, index.type_name) == null) return error.InvalidAddrMode;
    if (!scale.is_list or scale.list_values.len == 0) return error.InvalidAddrMode;
    for (scale.list_values) |value| {
        if (value != 1 and value != 2 and value != 4 and value != 8) return error.InvalidAddrMode;
    }
    if (disp.is_list) return error.InvalidAddrMode;
    const disp_type = parseIntType(disp.type_name) orelse return error.InvalidAddrMode;
    if (disp_type.bits != 32 or !disp_type.signed) return error.InvalidAddrMode;
}

pub const X86Build = struct {
    prefixes: [4]u8 = undefined,
    prefix_count: u8 = 0,
    rex_mode: X86RexMode = .none,
    rex_seen: bool = false,
    opcode: [3]u8 = .{ 0, 0, 0 },
    opcode_mask: [3]u8 = .{ 0xFF, 0xFF, 0xFF },
    opcode_len: u8 = 0,
    modrm: X86Modrm = .none,
    modrm_ext: ?u8 = null,
    imm_seen: bool = false,
    stage: u8 = 0,
    vex: ?X86Vex = null,
    ymm: bool = false,
    l1: bool = false,
    avx: bool = false,
};

pub fn checkRole(roles: []X86Role, operand_index: u8) AnalyzeError!void {
    if (roles[operand_index].kind != .none) return error.DuplicateOperandUse;
}

pub fn setRole(roles: []X86Role, operand_index: u8, kind: X86RoleKind, imm_width: u8) AnalyzeError!void {
    try checkRole(roles, operand_index);
    roles[operand_index] = .{ .kind = kind, .imm_width = imm_width };
}

pub fn analyzeX86(b: *Builder, operands: []const Operand, ops: []const ast.EncOp) AnalyzeError!X86Form {
    var roles: std.ArrayList(X86Role) = .empty;
    try roles.resize(b.alloc, operands.len);
    for (roles.items) |*role| role.* = .{};
    var build: X86Build = .{};

    for (ops) |op| {
        switch (op) {
            .prefix => |byte| {
                if (build.stage > 0) return error.InvalidEncodingOrder;
                if (byte != 0x64 and byte != 0x65 and byte != 0x66 and byte != 0x67 and byte != 0xF0 and byte != 0xF2 and byte != 0xF3) return error.InvalidEncoding;
                if (build.prefix_count >= build.prefixes.len) return error.InvalidEncoding;
                build.prefixes[build.prefix_count] = byte;
                build.prefix_count += 1;
            },
            .rex => |rex| {
                if (build.stage > 1 or build.rex_seen) return error.InvalidEncodingOrder;
                build.stage = 1;
                build.rex_seen = true;
                build.rex_mode = if (rex.w) .required_w1 else .optional_w0;
            },
            .opcode => |byte| {
                if (build.stage > 2) return error.InvalidEncodingOrder;
                build.stage = 2;
                if (build.opcode_len >= build.opcode.len) return error.InvalidEncoding;
                build.opcode[build.opcode_len] = byte;
                build.opcode_mask[build.opcode_len] = 0xFF;
                build.opcode_len += 1;
            },
            .opcode_cond => |cond_op| {
                if (build.stage > 2) return error.InvalidEncodingOrder;
                build.stage = 2;
                if (build.opcode_len >= build.opcode.len) return error.InvalidEncoding;
                if ((cond_op.base & 0x0F) != 0) return error.InvalidEncoding;
                const idx = findOperand(operands, cond_op.operand) orelse return error.UnknownOperand;
                if (operands[idx].ty.kind != .cond) return error.InvalidEncoding;
                try setRole(roles.items, idx, .cond_opcode, 0);
                build.opcode[build.opcode_len] = cond_op.base;
                build.opcode_mask[build.opcode_len] = 0xF0;
                build.opcode_len += 1;
            },
            .opcode_reg => |reg_op| {
                if (build.stage > 2) return error.InvalidEncodingOrder;
                build.stage = 2;
                if (build.opcode_len >= build.opcode.len) return error.InvalidEncoding;
                if ((reg_op.base & 0x07) != 0) return error.InvalidEncoding;
                const idx = findOperand(operands, reg_op.operand) orelse return error.UnknownOperand;
                if (operands[idx].ty.kind != .reg) return error.InvalidEncoding;
                try setRole(roles.items, idx, .reg_opcode, 0);
                build.opcode[build.opcode_len] = reg_op.base;
                build.opcode_mask[build.opcode_len] = 0xF8;
                build.opcode_len += 1;
            },
            .modrm_reg => |mr| {
                if (build.stage > 3 or build.modrm != .none) return error.InvalidEncodingOrder;
                build.stage = 3;
                const reg_idx = findOperand(operands, mr.reg) orelse return error.UnknownOperand;
                const rm_idx = findOperand(operands, mr.rm) orelse return error.UnknownOperand;
                if (operands[reg_idx].ty.kind != .reg) return error.InvalidEncoding;
                try setRole(roles.items, reg_idx, .reg_modrm_reg, 0);
                switch (operands[rm_idx].ty.kind) {
                    .reg => {
                        build.modrm = .reg;
                        try setRole(roles.items, rm_idx, .reg_modrm_rm, 0);
                    },
                    .mem => {
                        build.modrm = .mem;
                        const addrmode = &b.spec.addrmodes[operands[rm_idx].ty.addrmode_id];
                        try validateX86AddrMode(b.spec, addrmode);
                        try setRole(roles.items, rm_idx, .mem, 0);
                    },
                    else => return error.InvalidEncoding,
                }
            },
            .modrm_ext => |me| {
                if (build.stage > 3 or build.modrm != .none) return error.InvalidEncodingOrder;
                if (me.ext > 7) return error.InvalidEncoding;
                build.stage = 3;
                const rm_idx = findOperand(operands, me.rm) orelse return error.UnknownOperand;
                build.modrm_ext = me.ext;
                switch (operands[rm_idx].ty.kind) {
                    .reg => {
                        build.modrm = .reg;
                        try setRole(roles.items, rm_idx, .reg_modrm_rm, 0);
                    },
                    .mem => {
                        build.modrm = .mem;
                        const addrmode = &b.spec.addrmodes[operands[rm_idx].ty.addrmode_id];
                        try validateX86AddrMode(b.spec, addrmode);
                        try setRole(roles.items, rm_idx, .mem, 0);
                    },
                    else => return error.InvalidEncoding,
                }
            },
            .rip_rel => |rip| {
                if (build.stage > 3 or build.modrm != .none) return error.InvalidEncodingOrder;
                build.stage = 3;
                const reg_idx = findOperand(operands, rip.reg) orelse return error.UnknownOperand;
                if (operands[reg_idx].ty.kind != .reg) return error.InvalidEncoding;
                try setRole(roles.items, reg_idx, .reg_modrm_reg, 0);
                build.modrm = .rip;
            },
            .imm => |imm_op| {
                if (build.stage > 4 or build.imm_seen) return error.InvalidEncodingOrder;
                build.stage = 4;
                build.imm_seen = true;
                const idx = findOperand(operands, imm_op.operand) orelse return error.UnknownOperand;
                const ty = operands[idx].ty;
                if (ty.kind != .imm) return error.InvalidEncoding;
                if (imm_op.width != 1 and imm_op.width != 2 and imm_op.width != 4 and imm_op.width != 8) {
                    return error.InvalidImmediateWidth;
                }
                const token_bits: u16 = @as(u16, imm_op.width) * 8;
                if (token_bits > ty.bits) return error.EncodingWidthMismatch;
                if (!ty.signed and token_bits < ty.bits) return error.EncodingWidthMismatch;
                try setRole(roles.items, idx, if (ty.signed) .imm_signed else .imm_unsigned, imm_op.width);
            },
            .vex => |vvvv| {
                if (build.vex != null) return error.InvalidEncoding;
                build.vex = .{};
                if (vvvv) |name| {
                    const idx = findOperand(operands, name) orelse return error.UnknownOperand;
                    if (operands[idx].ty.kind != .reg) return error.InvalidEncoding;
                    build.vex.?.vvvv = idx;
                    if (roles.items[idx].kind == .none) try setRole(roles.items, idx, .reg_vvvv, 0);
                }
            },
            .ymm => build.ymm = true,
            .l1 => build.l1 = true,
            .avx => build.avx = true,
            .word_base, .bitfield => return error.InvalidEncoding,
        }
    }
    if (build.opcode_len == 0) return error.InvalidEncoding;
    for (roles.items, 0..) |role, i| {
        if (role.kind != .none) continue;
        if (operands[i].optional and operands[i].ty.kind == .reg) continue;
        return error.UnusedOperand;
    }
    return .{
        .prefixes = try b.alloc.dupe(u8, build.prefixes[0..build.prefix_count]),
        .rex_mode = build.rex_mode,
        .opcode = build.opcode,
        .opcode_mask = build.opcode_mask,
        .opcode_len = build.opcode_len,
        .modrm = build.modrm,
        .modrm_ext = build.modrm_ext,
        .vex = if (build.vex) |vex| .{ .vvvv = vex.vvvv, .ymm = build.ymm, .l1 = build.l1, .avx = build.avx } else null,
        .roles = try roles.toOwnedSlice(b.alloc),
    };
}

pub fn x86RexCompatible(a: X86RexMode, b: X86RexMode) bool {
    const a_w1 = a == .required_w1;
    const b_w1 = b == .required_w1;
    return a_w1 == b_w1;
}

pub fn x86ModrmCompatible(a: X86Form, b: X86Form) bool {
    if (a.modrm == .none and b.modrm == .none) return true;
    if (a.modrm == .none or b.modrm == .none) return true;
    if (a.modrm != b.modrm) return false;
    if (a.modrm == .reg or a.modrm == .mem) {
        if (a.modrm_ext != null and b.modrm_ext != null and a.modrm_ext.? != b.modrm_ext.?) return false;
    }
    return true;
}

// NOTE: a memory ModR/M byte has `mod` below 11, so a fixed byte from C0 up cannot be one.
fn x86FixedByteIsNotMemory(fixed: X86Form, memory: X86Form) bool {
    if (fixed.modrm != .none or memory.modrm != .mem) return false;
    if (fixed.opcode_len <= memory.opcode_len) return false;
    const at = memory.opcode_len;
    return fixed.opcode_mask[at] & 0xc0 == 0xc0 and fixed.opcode[at] & 0xc0 == 0xc0;
}

pub fn x86Overlaps(a: X86Form, b: X86Form) bool {
    if (x86FixedByteIsNotMemory(a, b) or x86FixedByteIsNotMemory(b, a)) return false;
    if (!std.mem.eql(u8, a.prefixes, b.prefixes)) return false;
    if (!x86RexCompatible(a.rex_mode, b.rex_mode)) return false;
    const common_len = @min(a.opcode_len, b.opcode_len);
    var i: usize = 0;
    while (i < common_len) : (i += 1) {
        const common_mask = a.opcode_mask[i] & b.opcode_mask[i];
        if ((a.opcode[i] & common_mask) != (b.opcode[i] & common_mask)) return false;
    }
    return x86ModrmCompatible(a, b);
}

pub fn analyzeX86Overlap(insts: []const InstInfo) AnalyzeError!void {
    var i: usize = 0;
    while (i < insts.len) : (i += 1) {
        var j = i + 1;
        while (j < insts.len) : (j += 1) {
            if (x86Overlaps(insts[i].x86.?, insts[j].x86.?)) return error.AmbiguousEncoding;
        }
    }
}
