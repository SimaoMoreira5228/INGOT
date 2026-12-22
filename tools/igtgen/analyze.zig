const std = @import("std");
const ast = @import("ast.zig");
const operand_types = @import("operand.zig");
const pattern = @import("pattern.zig");
const asm_template = @import("asm_template.zig");

pub const OperandKind = operand_types.OperandKind;
pub const TypeRef = operand_types.TypeRef;
pub const Operand = operand_types.Operand;
const bitsForCount = operand_types.bitsForCount;
const parseIntType = operand_types.parseIntType;
const findOperand = operand_types.findOperand;
const addrmodeFieldIndex = operand_types.addrmodeFieldIndex;

pub const AnalyzeError = error{
    DuplicateRegClass,
    DuplicateRegister,
    DuplicateEnum,
    DuplicateEnumMember,
    DuplicateAlias,
    DuplicateAddrmode,
    DuplicateField,
    DuplicateVecType,
    InvalidVecUnit,
    DuplicateInstruction,
    DuplicateOperand,
    DuplicateTiedAlias,
    UnknownRegister,
    UnknownOperandType,
    DuplicateOperandType,
    UnknownOperand,
    UnknownPatternOp,
    UnknownPatternOperand,
    UnknownPatternField,
    UnusedOperand,
    DuplicateOperandUse,
    InvalidEncoding,
    InvalidEncodingOrder,
    InvalidAddrMode,
    InvalidImmediateWidth,
    InvalidPattern,
    InvalidSemantics,
    InvalidAsm,
    MissingAsm,
    AmbiguousEncoding,
    OverlappingEncoding,
    EncodingWidthMismatch,
    InvalidField,
    OutOfMemory,
};

pub const X86RexMode = enum {
    none,
    optional_w0,
    required_w1,
};

pub const X86Modrm = enum {
    none,
    reg,
    mem,
    rip,
};

pub const X86RoleKind = enum {
    none,
    reg_modrm_reg,
    reg_modrm_rm,
    reg_opcode,
    cond_opcode,
    mem,
    imm_signed,
    imm_unsigned,
};

pub const X86Role = struct {
    kind: X86RoleKind = .none,
    imm_width: u8 = 0,
};

pub const X86Form = struct {
    prefix: ?u8 = null,
    rex_mode: X86RexMode = .none,
    opcode: [3]u8 = .{ 0, 0, 0 },
    opcode_mask: [3]u8 = .{ 0xFF, 0xFF, 0xFF },
    opcode_len: u8 = 0,
    modrm: X86Modrm = .none,
    modrm_ext: ?u8 = null,
    roles: []const X86Role,
};

pub const A64Field = struct {
    operand: u8,
    lsb: u6,
    width: u6,
    scale: u16,
};

pub const A64Form = struct {
    fixed: u32,
    mask: u32,
    fields: []const A64Field,
};

pub const RiscvField = struct {
    operand: u8,
    lsb: u6,
    width: u6,
    src_lsb: u8,
    src_width: u8,
    scale: u16,
};

pub const RiscvForm = struct {
    fixed: u32,
    mask: u32,
    fields: []const RiscvField,
    has_reg_alias: bool,
};

pub const InstInfo = struct {
    ast_inst: *const ast.Inst,
    operands: []const Operand,
    x86: ?X86Form = null,
    a64: ?A64Form = null,
    riscv: ?RiscvForm = null,
};

pub const Program = struct {
    spec: *const ast.Spec,
    insts: []const InstInfo,
    pattern_nodes: []const pattern.PatternNode,
    pattern_children: []const u16,
    patterns: []const pattern.PatternInfo,
};

const Builder = struct {
    alloc: std.mem.Allocator,
    spec: *const ast.Spec,
    regclass_ids: std.StringHashMap(u16),
    enum_ids: std.StringHashMap(u16),
    addrmode_ids: std.StringHashMap(u16),
    inst_names: std.StringHashMap(void),
    pattern_nodes: pattern.NodeList = .empty,
    pattern_children: pattern.ChildList = .empty,
    patterns: std.ArrayList(pattern.PatternInfo) = .empty,
};

fn regClassIndex(spec: *const ast.Spec, name: []const u8) ?u16 {
    for (spec.regclasses, 0..) |regclass, i| {
        if (std.mem.eql(u8, regclass.name, name)) return @intCast(i);
    }
    return null;
}

fn enumIndex(spec: *const ast.Spec, name: []const u8) ?u16 {
    for (spec.enums, 0..) |enum_decl, i| {
        if (std.mem.eql(u8, enum_decl.name, name)) return @intCast(i);
    }
    return null;
}

fn addrmodeIndex(spec: *const ast.Spec, name: []const u8) ?u16 {
    for (spec.addrmodes, 0..) |addrmode, i| {
        if (std.mem.eql(u8, addrmode.name, name)) return @intCast(i);
    }
    return null;
}

fn memberIndex(members: []const []const u8, name: []const u8) ?usize {
    for (members, 0..) |member, i| {
        if (std.mem.eql(u8, member, name)) return i;
    }
    return null;
}

fn validateTypeNames(b: *Builder) AnalyzeError!void {
    for (b.spec.regclasses, 0..) |regclass, i| {
        if (b.regclass_ids.contains(regclass.name)) return error.DuplicateRegClass;
        if (b.enum_ids.contains(regclass.name) or b.addrmode_ids.contains(regclass.name)) return error.DuplicateOperandType;
        try b.regclass_ids.put(regclass.name, @intCast(i));
        for (regclass.members, 0..) |member, mi| {
            for (regclass.members[0..mi]) |prev| {
                if (std.mem.eql(u8, prev, member)) return error.DuplicateRegister;
            }
        }
        for (regclass.caller) |name| {
            if (memberIndex(regclass.members, name) == null) return error.UnknownRegister;
        }
        for (regclass.callee) |name| {
            if (memberIndex(regclass.members, name) == null) return error.UnknownRegister;
        }
    }
    for (b.spec.enums, 0..) |enum_decl, i| {
        if (b.enum_ids.contains(enum_decl.name)) return error.DuplicateEnum;
        if (b.regclass_ids.contains(enum_decl.name) or b.addrmode_ids.contains(enum_decl.name)) return error.DuplicateOperandType;
        try b.enum_ids.put(enum_decl.name, @intCast(i));
        for (enum_decl.members, 0..) |member, mi| {
            for (enum_decl.members[0..mi]) |prev| {
                if (std.mem.eql(u8, prev, member)) return error.DuplicateEnumMember;
            }
        }
    }
    for (b.spec.addrmodes, 0..) |addrmode, i| {
        if (b.addrmode_ids.contains(addrmode.name)) return error.DuplicateAddrmode;
        if (b.regclass_ids.contains(addrmode.name) or b.enum_ids.contains(addrmode.name)) return error.DuplicateOperandType;
        try b.addrmode_ids.put(addrmode.name, @intCast(i));
        for (addrmode.fields, 0..) |field, fi| {
            for (addrmode.fields[0..fi]) |prev| {
                if (std.mem.eql(u8, prev.name, field.name)) return error.DuplicateField;
            }
            if (field.is_list) {
                if (field.list_values.len == 0) return error.InvalidField;
            } else if (field.type_name.len != 0) {
                if (b.regclass_ids.contains(field.type_name)) continue;
                if (parseIntType(field.type_name) == null) return error.UnknownOperandType;
            } else {
                return error.InvalidField;
            }
        }
    }
    for (b.spec.aliases) |alias| {
        var found = false;
        for (b.spec.regclasses) |regclass| {
            if (memberIndex(regclass.members, alias.target) != null) {
                found = true;
                break;
            }
            if (memberIndex(regclass.members, alias.name) != null) return error.DuplicateRegister;
        }
        if (!found) return error.UnknownRegister;
    }
    for (b.spec.aliases, 0..) |alias, i| {
        for (b.spec.aliases[0..i]) |prev| {
            if (std.mem.eql(u8, prev.name, alias.name)) return error.DuplicateAlias;
        }
    }
}

fn resolveType(b: *Builder, type_name: []const u8) AnalyzeError!TypeRef {
    if (b.regclass_ids.get(type_name)) |id| {
        const regclass = b.spec.regclasses[id];
        return .{
            .kind = .reg,
            .class_id = @intCast(id),
            .bits = bitsForCount(regclass.members.len),
        };
    }
    if (b.enum_ids.get(type_name)) |id| {
        const enum_decl = b.spec.enums[id];
        return .{
            .kind = .cond,
            .enum_id = @intCast(id),
            .bits = bitsForCount(enum_decl.members.len),
        };
    }
    if (b.addrmode_ids.get(type_name)) |id| {
        return .{
            .kind = .mem,
            .addrmode_id = @intCast(id),
        };
    }
    if (parseIntType(type_name)) |imm_type| return imm_type;
    return error.UnknownOperandType;
}

fn validateX86AddrMode(spec: *const ast.Spec, addrmode: *const ast.AddrModeDecl) AnalyzeError!void {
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

const X86Build = struct {
    prefix: ?u8 = null,
    rex_mode: X86RexMode = .none,
    rex_seen: bool = false,
    opcode: [3]u8 = .{ 0, 0, 0 },
    opcode_mask: [3]u8 = .{ 0xFF, 0xFF, 0xFF },
    opcode_len: u8 = 0,
    modrm: X86Modrm = .none,
    modrm_ext: ?u8 = null,
    imm_seen: bool = false,
    stage: u8 = 0,
};

fn checkRole(roles: []X86Role, operand_index: u8) AnalyzeError!void {
    if (roles[operand_index].kind != .none) return error.DuplicateOperandUse;
}

fn setRole(roles: []X86Role, operand_index: u8, kind: X86RoleKind, imm_width: u8) AnalyzeError!void {
    try checkRole(roles, operand_index);
    roles[operand_index] = .{ .kind = kind, .imm_width = imm_width };
}

fn analyzeX86(b: *Builder, operands: []const Operand, ops: []const ast.EncOp) AnalyzeError!X86Form {
    var roles: std.ArrayList(X86Role) = .empty;
    try roles.resize(b.alloc, operands.len);
    for (roles.items) |*role| role.* = .{};
    var build: X86Build = .{};

    for (ops) |op| {
        switch (op) {
            .prefix => |byte| {
                if (build.stage > 0 or build.prefix != null) return error.InvalidEncodingOrder;
                if (byte != 0x66 and byte != 0xF2 and byte != 0xF3) return error.InvalidEncoding;
                build.prefix = byte;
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
        .prefix = build.prefix,
        .rex_mode = build.rex_mode,
        .opcode = build.opcode,
        .opcode_mask = build.opcode_mask,
        .opcode_len = build.opcode_len,
        .modrm = build.modrm,
        .modrm_ext = build.modrm_ext,
        .roles = try roles.toOwnedSlice(b.alloc),
    };
}

fn x86RexCompatible(a: X86RexMode, b: X86RexMode) bool {
    const a_w1 = a == .required_w1;
    const b_w1 = b == .required_w1;
    return a_w1 == b_w1;
}

fn x86ModrmCompatible(a: X86Form, b: X86Form) bool {
    if (a.modrm == .none and b.modrm == .none) return true;
    if (a.modrm == .none or b.modrm == .none) return true;
    if (a.modrm != b.modrm) return false;
    if (a.modrm == .reg or a.modrm == .mem) {
        if (a.modrm_ext != null and b.modrm_ext != null and a.modrm_ext.? != b.modrm_ext.?) return false;
    }
    return true;
}

fn x86Overlaps(a: X86Form, b: X86Form) bool {
    if (a.prefix != b.prefix) return false;
    if (!x86RexCompatible(a.rex_mode, b.rex_mode)) return false;
    const common_len = @min(a.opcode_len, b.opcode_len);
    var i: usize = 0;
    while (i < common_len) : (i += 1) {
        const common_mask = a.opcode_mask[i] & b.opcode_mask[i];
        if ((a.opcode[i] & common_mask) != (b.opcode[i] & common_mask)) return false;
    }
    return x86ModrmCompatible(a, b);
}

fn analyzeX86Overlap(insts: []const InstInfo) AnalyzeError!void {
    var i: usize = 0;
    while (i < insts.len) : (i += 1) {
        var j = i + 1;
        while (j < insts.len) : (j += 1) {
            if (x86Overlaps(insts[i].x86.?, insts[j].x86.?)) return error.AmbiguousEncoding;
        }
    }
}

fn analyzeA64(b: *Builder, operands: []const Operand, ops: []const ast.EncOp) AnalyzeError!A64Form {
    if (ops.len == 0) return error.InvalidEncoding;
    const first = ops[0];
    const base: u32 = switch (first) {
        .word_base => |value| value,
        else => return error.InvalidEncoding,
    };
    var fields: std.ArrayList(A64Field) = .empty;
    var used: std.ArrayList(bool) = .empty;
    try used.resize(b.alloc, operands.len);
    for (used.items) |*entry| entry.* = false;
    var union_mask: u32 = 0;
    var i: usize = 1;
    while (i < ops.len) : (i += 1) {
        const op = ops[i];
        switch (op) {
            .bitfield => |field| {
                const idx = findOperand(operands, field.operand) orelse return error.UnknownOperand;
                if (used.items[idx]) return error.DuplicateOperandUse;
                used.items[idx] = true;
                const ty = operands[idx].ty;
                switch (ty.kind) {
                    .reg => if (field.width != 5) return error.EncodingWidthMismatch,
                    .cond => if (field.width < ty.bits) return error.EncodingWidthMismatch,
                    .imm => if (field.width > ty.bits) return error.EncodingWidthMismatch,
                    .mem => return error.InvalidEncoding,
                }
                if (field.scale == 0) return error.InvalidEncoding;
                const end: u32 = @as(u32, field.lsb) + @as(u32, field.width);
                if (end > 32) return error.InvalidEncoding;
                const width_mask: u32 = if (field.width == 32)
                    0xFFFFFFFF
                else
                    (@as(u32, 1) << @as(u5, @intCast(field.width))) - 1;
                const mask = width_mask << @as(u5, @intCast(field.lsb));
                if ((base & mask) != 0) return error.OverlappingEncoding;
                if ((union_mask & mask) != 0) return error.OverlappingEncoding;
                union_mask |= mask;
                try fields.append(b.alloc, .{
                    .operand = idx,
                    .lsb = field.lsb,
                    .width = field.width,
                    .scale = field.scale,
                });
            },
            else => return error.InvalidEncoding,
        }
    }
    for (used.items) |entry| {
        if (!entry) return error.UnusedOperand;
    }
    const mask: u32 = ~union_mask;
    return .{
        .fixed = base & mask,
        .mask = mask,
        .fields = try fields.toOwnedSlice(b.alloc),
    };
}

fn fieldMask(lsb: u6, width: u6) AnalyzeError!u32 {
    const end: u32 = @as(u32, lsb) + @as(u32, width);
    if (end > 32) return error.InvalidEncoding;
    const width_mask: u32 = if (width == 32)
        0xFFFFFFFF
    else
        (@as(u32, 1) << @as(u5, @intCast(width))) - 1;
    return width_mask << @as(u5, @intCast(lsb));
}

fn analyzeRiscv(b: *Builder, operands: []const Operand, ops: []const ast.EncOp) AnalyzeError!RiscvForm {
    if (ops.len == 0) return error.InvalidEncoding;
    const base: u32 = switch (ops[0]) {
        .word_base => |value| value,
        else => return error.InvalidEncoding,
    };
    var fields: std.ArrayList(RiscvField) = .empty;
    const used = try b.alloc.alloc(bool, operands.len);
    @memset(used, false);
    const source_coverage = try b.alloc.alloc(u128, operands.len);
    @memset(source_coverage, 0);
    const source_bits = try b.alloc.alloc(u8, operands.len);
    @memset(source_bits, 0);
    const scales = try b.alloc.alloc(u16, operands.len);
    @memset(scales, 0);

    var union_mask: u32 = 0;
    var has_reg_alias = false;
    var i: usize = 1;
    while (i < ops.len) : (i += 1) {
        const op = ops[i];
        switch (op) {
            .bitfield => |field| {
                const idx = findOperand(operands, field.operand) orelse return error.UnknownOperand;
                const ty = operands[idx].ty;
                if (field.scale == 0) return error.InvalidEncoding;
                if (field.src_width == 0 or field.src_width > 64) return error.InvalidEncoding;
                const src_end: u32 = @as(u32, field.src_lsb) + @as(u32, field.src_width);
                if (src_end > 64 or src_end > ty.bits) return error.InvalidEncoding;
                switch (ty.kind) {
                    .reg, .cond => {
                        if (field.width != ty.bits or field.src_lsb != 0 or field.src_width != field.width) {
                            return error.EncodingWidthMismatch;
                        }
                        const src_mask: u128 = ((@as(u128, 1) << @intCast(field.src_width)) - 1) << @intCast(field.src_lsb);
                        if ((source_coverage[idx] & src_mask) != 0) {
                            if (ty.kind != .reg or source_coverage[idx] != src_mask) return error.DuplicateOperandUse;
                            has_reg_alias = true;
                        }
                        source_coverage[idx] |= src_mask;
                    },
                    .imm => {
                        if (field.width != field.src_width) return error.EncodingWidthMismatch;
                        const src_mask: u128 = ((@as(u128, 1) << @intCast(field.src_width)) - 1) << @intCast(field.src_lsb);
                        if ((source_coverage[idx] & src_mask) != 0) return error.DuplicateOperandUse;
                        source_coverage[idx] |= src_mask;
                    },
                    .mem => return error.InvalidEncoding,
                }
                if (scales[idx] == 0) {
                    scales[idx] = field.scale;
                } else if (scales[idx] != field.scale) {
                    return error.InvalidEncoding;
                }
                const end: u32 = @as(u32, field.src_lsb) + @as(u32, field.src_width);
                if (end > source_bits[idx]) source_bits[idx] = @intCast(end);
                used[idx] = true;

                const mask = try fieldMask(field.lsb, field.width);
                if ((base & mask) != 0) return error.OverlappingEncoding;
                if ((union_mask & mask) != 0) return error.OverlappingEncoding;
                union_mask |= mask;
                try fields.append(b.alloc, .{
                    .operand = idx,
                    .lsb = field.lsb,
                    .width = field.width,
                    .src_lsb = field.src_lsb,
                    .src_width = field.src_width,
                    .scale = field.scale,
                });
            },
            else => return error.InvalidEncoding,
        }
    }
    for (operands, 0..) |operand, idx| {
        if (!used[idx]) return error.UnusedOperand;
        const total = source_bits[idx];
        if (total == 0 or total > 64) return error.InvalidEncoding;
        const expected: u128 = if (total == 64)
            (@as(u128, 1) << 64) - 1
        else
            (@as(u128, 1) << @intCast(total)) - 1;
        if (operand.ty.kind == .imm) {
            if (source_coverage[idx] != expected) return error.InvalidEncoding;
        }
    }
    const mask: u32 = ~union_mask;
    return .{
        .fixed = base & mask,
        .mask = mask,
        .fields = try fields.toOwnedSlice(b.alloc),
        .has_reg_alias = has_reg_alias,
    };
}

fn riscvMoreConstrained(a: RiscvForm, b: RiscvForm) bool {
    const a_fixed = @popCount(a.mask);
    const b_fixed = @popCount(b.mask);
    if (a_fixed > b_fixed) {
        if ((a.mask & b.mask) != b.mask) return false;
        return (a.fixed & b.mask) == b.fixed;
    }
    if (a_fixed == b_fixed) {
        if (a.fixed != b.fixed) return false;
        if (a.mask != b.mask) return false;
        return a.has_reg_alias and !b.has_reg_alias;
    }
    return false;
}

fn analyzeRiscvOverlap(insts: []const InstInfo) AnalyzeError!void {
    var i: usize = 0;
    while (i < insts.len) : (i += 1) {
        var j = i + 1;
        while (j < insts.len) : (j += 1) {
            const a = insts[i].riscv.?;
            const b = insts[j].riscv.?;
            const common: u32 = a.mask & b.mask;
            if (((a.fixed ^ b.fixed) & common) != 0) continue;
            if (riscvMoreConstrained(a, b)) continue;
            return error.AmbiguousEncoding;
        }
    }
}

fn validateAsmTemplate(alloc: std.mem.Allocator, inst_ast: *const ast.Inst, operands: []const Operand) AnalyzeError!void {
    const text = inst_ast.asm_text orelse return error.MissingAsm;
    const parts = asm_template.parse(alloc, text) catch |err| switch (err) {
        error.InvalidAsm => return error.InvalidAsm,
        error.OutOfMemory => return error.OutOfMemory,
    };
    for (parts) |part| {
        switch (part) {
            .literal => {},
            .operand => |placeholder| {
                const index = findOperand(operands, placeholder.name) orelse return error.InvalidAsm;
                const kind = operands[index].ty.kind;
                switch (placeholder.modifier) {
                    .default => {},
                    .zreg => if (kind != .reg) return error.InvalidAsm,
                    .invcond => if (kind != .cond) return error.InvalidAsm,
                    .raw,
                    .ripmem,
                    .lsl,
                    .branch,
                    .memoff,
                    .hex,
                    .adrppage,
                    .bitmask,
                    => if (kind != .imm) return error.InvalidAsm,
                }
                if (placeholder.arg) |arg| {
                    _ = findOperand(operands, arg) orelse return error.InvalidAsm;
                }
            },
        }
    }
}

fn analyzeInsts(b: *Builder) AnalyzeError![]const InstInfo {
    var insts: std.ArrayList(InstInfo) = .empty;
    for (b.spec.insts) |*inst_ast| {
        if (b.inst_names.contains(inst_ast.name)) return error.DuplicateInstruction;
        try b.inst_names.put(inst_ast.name, {});
        var operands: std.ArrayList(Operand) = .empty;
        for (inst_ast.operands, 0..) |decl, i| {
            for (inst_ast.operands[0..i]) |prev| {
                if (std.mem.eql(u8, prev.name, decl.name)) return error.DuplicateOperand;
                if (decl.tied_alias) |alias| {
                    if (std.mem.eql(u8, alias, prev.name)) return error.DuplicateTiedAlias;
                }
                if (prev.tied_alias) |prev_alias| {
                    if (std.mem.eql(u8, prev_alias, decl.name)) return error.DuplicateTiedAlias;
                    if (decl.tied_alias) |alias| {
                        if (std.mem.eql(u8, alias, prev_alias)) return error.DuplicateTiedAlias;
                    }
                }
            }
            if (decl.tied_alias) |alias| {
                if (std.mem.eql(u8, alias, decl.name)) return error.DuplicateTiedAlias;
            }
            try operands.append(b.alloc, .{
                .name = decl.name,
                .type_name = decl.type_name,
                .tied_alias = decl.tied_alias,
                .optional = decl.optional,
                .ty = try resolveType(b, decl.type_name),
            });
        }
        const operands_slice = try operands.toOwnedSlice(b.alloc);
        if (inst_ast.pattern) |_| {
            if (inst_ast.pattern_unverified) {
                if (inst_ast.semantics != null) return error.InvalidSemantics;
            } else {
                if (inst_ast.semantics) |*semantics| {
                    try pattern.validateExpr(semantics, operands_slice);
                } else {
                    return error.InvalidSemantics;
                }
            }
        } else if (inst_ast.semantics != null or inst_ast.pattern_unverified) {
            return error.InvalidSemantics;
        }
        try validateAsmTemplate(b.alloc, inst_ast, operands_slice);
        var info = InstInfo{
            .ast_inst = inst_ast,
            .operands = operands_slice,
        };
        switch (b.spec.kind) {
            .x86_64 => info.x86 = try analyzeX86(b, operands_slice, inst_ast.encode),
            .aarch64 => info.a64 = try analyzeA64(b, operands_slice, inst_ast.encode),
            .riscv64 => info.riscv = try analyzeRiscv(b, operands_slice, inst_ast.encode),
        }
        if (inst_ast.pattern) |*pattern_node| {
            const root = try pattern.compilePattern(b.alloc, b.spec, &b.pattern_nodes, &b.pattern_children, pattern_node, operands_slice);
            const inst_index: u16 = @intCast(insts.items.len);
            try b.patterns.append(b.alloc, .{
                .inst_index = inst_index,
                .root_node = root,
            });
        }
        try insts.append(b.alloc, info);
    }
    return insts.toOwnedSlice(b.alloc);
}

const vec_ops = [_][]const u8{
    "add",
    "sub",
    "mul",
    "udiv",
    "sdiv",
    "urem",
    "srem",
    "and",
    "or",
    "xor",
    "shl",
    "lshr",
    "ashr",
    "fadd",
    "fsub",
    "fmul",
    "fdiv",
    "fneg",
    "fabs",
    "icmp",
    "fcmp",
    "select",
    "load",
    "store",
    "splat",
    "extract",
    "insert",
    "shuffle",
    "freeze",
    "sitofp",
    "uitofp",
    "fptosi",
    "fptoui",
    "fpext",
    "fptrunc",
};

fn isVecOp(name: []const u8) bool {
    for (vec_ops) |op| {
        if (std.mem.eql(u8, op, name)) return true;
    }
    return false;
}

pub const VecTypeShape = struct {
    lanes: u16,
    elem: []const u8,
    elem_bits: u16,
    elem_float: bool,
};

pub fn parseVecTypeShape(name: []const u8) ?VecTypeShape {
    if (name.len < 4 or name[0] != 'v') return null;
    var i: usize = 1;
    while (i < name.len and name[i] >= '0' and name[i] <= '9') i += 1;
    if (i == 1 or i >= name.len or name[i] != 'x') return null;
    const lanes = std.fmt.parseInt(u16, name[1..i], 10) catch return null;
    if (lanes == 0) return null;
    const elem = name[i + 1 ..];
    if (std.mem.eql(u8, elem, "f16")) return .{ .lanes = lanes, .elem = elem, .elem_bits = 16, .elem_float = true };
    if (std.mem.eql(u8, elem, "bf16")) return .{ .lanes = lanes, .elem = elem, .elem_bits = 16, .elem_float = true };
    if (std.mem.eql(u8, elem, "f32")) return .{ .lanes = lanes, .elem = elem, .elem_bits = 32, .elem_float = true };
    if (std.mem.eql(u8, elem, "f64")) return .{ .lanes = lanes, .elem = elem, .elem_bits = 64, .elem_float = true };
    if (elem.len >= 2 and elem[0] == 'i') {
        const bits = std.fmt.parseInt(u16, elem[1..], 10) catch return null;
        if (bits == 0 or bits > 64) return null;
        return .{ .lanes = lanes, .elem = elem, .elem_bits = bits, .elem_float = false };
    }
    return null;
}

fn validateVecUnit(alloc: std.mem.Allocator, spec: *const ast.Spec) AnalyzeError!void {
    const unit = spec.vecunit orelse return;
    if (unit.name.len == 0) return error.InvalidVecUnit;
    var seen_types = std.StringHashMap(void).init(alloc);
    defer seen_types.deinit();
    for (unit.types) |vec_type| {
        if (parseVecTypeShape(vec_type.name) == null) return error.InvalidVecUnit;
        if (seen_types.contains(vec_type.name)) return error.DuplicateVecType;
        try seen_types.put(vec_type.name, {});
        if (vec_type.ops.len == 0) return error.InvalidVecUnit;
        for (vec_type.ops) |op| {
            if (!isVecOp(op)) return error.InvalidVecUnit;
        }
    }
    var seen_costs = std.StringHashMap(void).init(alloc);
    defer seen_costs.deinit();
    for (unit.costs) |entry| {
        if (!isVecOp(entry.op) or entry.cost == 0) return error.InvalidVecUnit;
        if (seen_costs.contains(entry.op)) return error.InvalidVecUnit;
        try seen_costs.put(entry.op, {});
    }
}

pub fn analyze(alloc: std.mem.Allocator, spec: *const ast.Spec) AnalyzeError!Program {
    var builder = Builder{
        .alloc = alloc,
        .spec = spec,
        .regclass_ids = std.StringHashMap(u16).init(alloc),
        .enum_ids = std.StringHashMap(u16).init(alloc),
        .addrmode_ids = std.StringHashMap(u16).init(alloc),
        .inst_names = std.StringHashMap(void).init(alloc),
    };
    try validateVecUnit(alloc, spec);
    try validateTypeNames(&builder);
    const insts = try analyzeInsts(&builder);
    if (spec.kind == .x86_64) {
        try analyzeX86Overlap(insts);
    } else if (spec.kind == .aarch64) {
        var i: usize = 0;
        while (i < insts.len) : (i += 1) {
            var j = i + 1;
            while (j < insts.len) : (j += 1) {
                const a = insts[i].a64.?;
                const b_form = insts[j].a64.?;
                const common: u32 = a.mask & b_form.mask;
                if (((a.fixed ^ b_form.fixed) & common) == 0) return error.AmbiguousEncoding;
            }
        }
    } else {
        try analyzeRiscvOverlap(insts);
    }
    return .{
        .spec = spec,
        .insts = insts,
        .pattern_nodes = try builder.pattern_nodes.toOwnedSlice(alloc),
        .pattern_children = try builder.pattern_children.toOwnedSlice(alloc),
        .patterns = try builder.patterns.toOwnedSlice(alloc),
    };
}
