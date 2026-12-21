const std = @import("std");
const ast = @import("ast.zig");

pub const AnalyzeError = error{
    DuplicateRegClass,
    DuplicateRegister,
    DuplicateEnum,
    DuplicateEnumMember,
    DuplicateAlias,
    DuplicateAddrmode,
    DuplicateField,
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
    AmbiguousEncoding,
    OverlappingEncoding,
    EncodingWidthMismatch,
    InvalidField,
    OutOfMemory,
};

pub const OperandKind = enum {
    reg,
    cond,
    imm,
    mem,
};

pub const TypeRef = struct {
    kind: OperandKind,
    class_id: u8 = 255,
    enum_id: u8 = 255,
    addrmode_id: u8 = 255,
    bits: u16 = 0,
    signed: bool = false,
};

pub const Operand = struct {
    name: []const u8,
    type_name: []const u8,
    tied_alias: ?[]const u8,
    optional: bool,
    ty: TypeRef,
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

pub const InstInfo = struct {
    ast_inst: *const ast.Inst,
    operands: []const Operand,
    x86: ?X86Form = null,
    a64: ?A64Form = null,
};

pub const PatKind = enum {
    op,
    leaf,
    int,
};

pub const PatternNode = struct {
    kind: PatKind,
    text: []const u8 = "",
    child_start: u16 = 0,
    child_count: u8 = 0,
    operand_index: u8 = 255,
    int_value: i64 = 0,
};

pub const PatternInfo = struct {
    inst_index: u16,
    root_node: u16,
};

pub const Program = struct {
    spec: *const ast.Spec,
    insts: []const InstInfo,
    pattern_nodes: []const PatternNode,
    pattern_children: []const u16,
    patterns: []const PatternInfo,
};

const Builder = struct {
    alloc: std.mem.Allocator,
    spec: *const ast.Spec,
    regclass_ids: std.StringHashMap(u16),
    enum_ids: std.StringHashMap(u16),
    addrmode_ids: std.StringHashMap(u16),
    inst_names: std.StringHashMap(void),
    pattern_nodes: std.ArrayList(PatternNode) = .empty,
    pattern_children: std.ArrayList(u16) = .empty,
    patterns: std.ArrayList(PatternInfo) = .empty,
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

fn bitsForCount(count: usize) u16 {
    var bits: u16 = 1;
    var limit: usize = 2;
    while (limit < count) : (bits += 1) limit <<= 1;
    return bits;
}

fn parseIntType(name: []const u8) ?TypeRef {
    if (name.len < 2) return null;
    const signed = switch (name[0]) {
        'i' => true,
        'u' => false,
        else => return null,
    };
    const bits = std.fmt.parseInt(u16, name[1..], 10) catch return null;
    if (bits == 0 or bits > 64) return null;
    return .{
        .kind = .imm,
        .bits = bits,
        .signed = signed,
    };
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

fn findOperand(operands: []const Operand, name: []const u8) ?u8 {
    for (operands, 0..) |operand, i| {
        if (std.mem.eql(u8, operand.name, name)) return @intCast(i);
        if (operand.tied_alias) |alias| {
            if (std.mem.eql(u8, alias, name)) return @intCast(i);
        }
    }
    return null;
}

fn addrmodeFieldIndex(addrmode: *const ast.AddrModeDecl, name: []const u8) ?usize {
    for (addrmode.fields, 0..) |field, i| {
        if (std.mem.eql(u8, field.name, name)) return i;
    }
    return null;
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
    for (roles.items) |role| {
        if (role.kind == .none) return error.UnusedOperand;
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

fn isValidPatternOp(name: []const u8) bool {
    const base = if (std.mem.indexOfScalar(u8, name, '.')) |dot| name[0..dot] else name;
    const known = [_][]const u8{
        "add",         "sub",         "mul",     "udiv",        "sdiv",    "urem",      "srem",
        "and",         "and_",        "or",      "or_",         "xor",     "shl",       "lshr",
        "ashr",        "fadd",        "fsub",    "fmul",        "fdiv",    "fneg",      "fabs",
        "icmp",        "fcmp",        "sext",    "zext",        "trunc",   "bitcast",   "sitofp",
        "uitofp",      "fptosi",      "fptoui",  "fpext",       "fptrunc", "select",    "freeze",
        "ptradd",      "load",        "store",   "call",        "param",   "const_int", "const",
        "const_float", "copy",        "alloca",  "global_addr", "br",      "brif",      "ret",
        "trap",        "unreachable", "extract",
    };
    for (known) |candidate| {
        if (std.mem.eql(u8, base, candidate)) return true;
    }
    return false;
}

fn compilePatternNode(
    b: *Builder,
    node: *const ast.PatNode,
    operands: []const Operand,
) AnalyzeError!u16 {
    switch (node.*) {
        .int => |value| {
            const idx: u16 = @intCast(b.pattern_nodes.items.len);
            try b.pattern_nodes.append(b.alloc, .{
                .kind = .int,
                .int_value = value,
            });
            return idx;
        },
        .leaf => |leaf| {
            if (std.mem.indexOfScalar(u8, leaf, '.')) |dot| {
                const head = leaf[0..dot];
                const field_name = leaf[dot + 1 ..];
                const idx = findOperand(operands, head) orelse return error.UnknownPatternOperand;
                const ty = operands[idx].ty;
                if (ty.kind != .mem) return error.UnknownPatternField;
                const addrmode = &b.spec.addrmodes[ty.addrmode_id];
                if (addrmodeFieldIndex(addrmode, field_name) == null) return error.UnknownPatternField;
                const node_idx: u16 = @intCast(b.pattern_nodes.items.len);
                try b.pattern_nodes.append(b.alloc, .{
                    .kind = .leaf,
                    .text = leaf,
                    .operand_index = idx,
                });
                return node_idx;
            }
            const idx = findOperand(operands, leaf) orelse return error.UnknownPatternOperand;
            const node_idx: u16 = @intCast(b.pattern_nodes.items.len);
            try b.pattern_nodes.append(b.alloc, .{
                .kind = .leaf,
                .text = leaf,
                .operand_index = idx,
            });
            return node_idx;
        },
        .op => |op| {
            if (!isValidPatternOp(op.name)) return error.UnknownPatternOp;
            if (op.args.len > 8) return error.InvalidPattern;
            var child_indices: [8]u16 = undefined;
            for (op.args, 0..) |*arg, ai| {
                child_indices[ai] = try compilePatternNode(b, arg, operands);
            }
            const child_start: u16 = @intCast(b.pattern_children.items.len);
            for (child_indices[0..op.args.len]) |child_idx| {
                try b.pattern_children.append(b.alloc, child_idx);
            }
            const node_idx: u16 = @intCast(b.pattern_nodes.items.len);
            try b.pattern_nodes.append(b.alloc, .{
                .kind = .op,
                .text = op.name,
                .child_start = child_start,
                .child_count = @intCast(op.args.len),
            });
            return node_idx;
        },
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
        var info = InstInfo{
            .ast_inst = inst_ast,
            .operands = operands_slice,
        };
        switch (b.spec.kind) {
            .x86_64 => info.x86 = try analyzeX86(b, operands_slice, inst_ast.encode),
            .aarch64 => info.a64 = try analyzeA64(b, operands_slice, inst_ast.encode),
        }
        if (inst_ast.pattern) |*pattern| {
            const root = try compilePatternNode(b, pattern, operands_slice);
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

pub fn analyze(alloc: std.mem.Allocator, spec: *const ast.Spec) AnalyzeError!Program {
    var builder = Builder{
        .alloc = alloc,
        .spec = spec,
        .regclass_ids = std.StringHashMap(u16).init(alloc),
        .enum_ids = std.StringHashMap(u16).init(alloc),
        .addrmode_ids = std.StringHashMap(u16).init(alloc),
        .inst_names = std.StringHashMap(void).init(alloc),
    };
    try validateTypeNames(&builder);
    const insts = try analyzeInsts(&builder);
    if (spec.kind == .x86_64) {
        try analyzeX86Overlap(insts);
    } else {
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
    }
    return .{
        .spec = spec,
        .insts = insts,
        .pattern_nodes = try builder.pattern_nodes.toOwnedSlice(alloc),
        .pattern_children = try builder.pattern_children.toOwnedSlice(alloc),
        .patterns = try builder.patterns.toOwnedSlice(alloc),
    };
}
