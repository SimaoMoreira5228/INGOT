const std = @import("std");
const ast = @import("ast.zig");
const operand_types = @import("operand.zig");
const pattern = @import("pattern.zig");
const asm_template = @import("asm_template.zig");
const analyze_x86_mod = @import("analyze_x86.zig");
const analyzeX86 = analyze_x86_mod.analyzeX86;
const analyzeX86Overlap = analyze_x86_mod.analyzeX86Overlap;

pub const OperandKind = operand_types.OperandKind;
pub const TypeRef = operand_types.TypeRef;
pub const Operand = operand_types.Operand;
const bitsForCount = operand_types.bitsForCount;
const parseIntType = operand_types.parseIntType;
const findOperand = operand_types.findOperand;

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
    reg_vvvv,
    cond_opcode,
    mem,
    imm_signed,
    imm_unsigned,
};

pub const X86Role = struct {
    kind: X86RoleKind = .none,
    imm_width: u8 = 0,
};

pub const X86Vex = struct {
    vvvv: ?usize = null,
    ymm: bool = false,
    l1: bool = false,
    avx: bool = false,
};

pub const X86Form = struct {
    vex: ?X86Vex = null,
    prefixes: []const u8 = &.{},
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
    // NOTE: instructions without a legacy form only get encoders, so the legacy tables stay unambiguous.
    avx_insts: []const InstInfo = &.{},
    pattern_nodes: []const pattern.PatternNode,
    pattern_children: []const u16,
    patterns: []const pattern.PatternInfo,
};

pub const Builder = struct {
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

pub fn regClassIndex(spec: *const ast.Spec, name: []const u8) ?u16 {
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

fn analyzeInsts(b: *Builder, avx: *std.ArrayList(InstInfo)) AnalyzeError![]const InstInfo {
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
        const avx_only = info.x86 != null and info.x86.?.vex != null and info.x86.?.vex.?.avx;
        if (avx_only) {
            if (inst_ast.pattern != null) return error.InvalidSemantics;
            try avx.append(b.alloc, info);
            continue;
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
    var avx_insts: std.ArrayList(InstInfo) = .empty;
    const insts = try analyzeInsts(&builder, &avx_insts);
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
        .avx_insts = try avx_insts.toOwnedSlice(alloc),
        .pattern_nodes = try builder.pattern_nodes.toOwnedSlice(alloc),
        .pattern_children = try builder.pattern_children.toOwnedSlice(alloc),
        .patterns = try builder.patterns.toOwnedSlice(alloc),
    };
}
