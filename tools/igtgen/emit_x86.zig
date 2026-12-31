const std = @import("std");
const ast = @import("ast.zig");
const analyze = @import("analyze.zig");
const out_mod = @import("out.zig");

const Out = out_mod.Out;
const EmitError = out_mod.EmitError;

fn findRegClass(spec: *const ast.Spec, name: []const u8) ?*const ast.RegClass {
    for (spec.regclasses) |*regclass| {
        if (std.mem.eql(u8, regclass.name, name)) return regclass;
    }
    return null;
}

fn regClassIsXmm(spec: *const ast.Spec, class_id: u8) bool {
    if (class_id >= spec.regclasses.len) return false;
    const name = spec.regclasses[class_id].name;
    return std.mem.startsWith(u8, name, "xmm");
}

fn regClassIsGpr8(spec: *const ast.Spec, class_id: u8) bool {
    if (class_id >= spec.regclasses.len) return false;
    return std.mem.eql(u8, spec.regclasses[class_id].name, "gpr8");
}

fn zigImmType(bits: u16, signed: bool) []const u8 {
    if (signed) {
        if (bits <= 8) return "i8";
        if (bits <= 16) return "i16";
        if (bits <= 32) return "i32";
        return "i64";
    }
    if (bits <= 8) return "u8";
    if (bits <= 16) return "u16";
    if (bits <= 32) return "u32";
    return "u64";
}

fn operandParamType(spec: *const ast.Spec, operand: analyze.Operand) []const u8 {
    return switch (operand.ty.kind) {
        .reg => if (regClassIsXmm(spec, operand.ty.class_id)) "u8" else "Reg",
        .cond => "Condition",
        .mem => "AddrMode",
        .imm => zigImmType(operand.ty.bits, operand.ty.signed),
    };
}

fn findOperandIndex(operands: []const analyze.Operand, name: []const u8) ?u8 {
    for (operands, 0..) |operand, i| {
        if (std.mem.eql(u8, operand.name, name)) return @intCast(i);
        if (operand.tied_alias) |alias| {
            if (std.mem.eql(u8, alias, name)) return @intCast(i);
        }
    }
    return null;
}

fn roleOf(info: *const analyze.InstInfo, operand_index: u8) analyze.X86Role {
    return info.x86.?.roles[operand_index];
}

pub fn emitTypes(out: *Out, program: *const analyze.Program) EmitError!void {
    const spec = program.spec;
    const gpr = findRegClass(spec, "gpr64") orelse return error.InvalidField;
    try out.print("pub const Reg = enum(u8) {{\n", .{});
    for (gpr.members, 0..) |member, i| {
        try out.print("    {s} = {d},\n", .{ member, i });
    }
    try out.print("}};\n\n", .{});
    if (spec.enums.len == 0) return error.InvalidField;
    const cond = spec.enums[0];
    try out.print("pub const Condition = enum(u8) {{\n", .{});
    for (cond.members, 0..) |member, i| {
        try out.print("    {s} = {d},\n", .{ member, i });
    }
    try out.print("}};\n\n", .{});
    if (spec.addrmodes.len == 0) return error.InvalidField;
    const addrmode = spec.addrmodes[0];
    try out.print("pub const AddrMode = struct {{\n", .{});
    for (addrmode.fields) |field| {
        if (field.is_list) {
            try out.print("    {s}: u8 = {d},\n", .{ field.name, field.list_values[0] });
        } else if (findRegClass(spec, field.type_name) != null) {
            if (field.optional) {
                try out.print("    {s}: ?Reg = null,\n", .{field.name});
            } else {
                try out.print("    {s}: Reg,\n", .{field.name});
            }
        } else {
            if (std.mem.eql(u8, field.type_name, "i32")) {
                try out.print("    {s}: i32 = 0,\n", .{field.name});
            } else if (std.mem.eql(u8, field.type_name, "u32")) {
                try out.print("    {s}: u32 = 0,\n", .{field.name});
            } else {
                return error.InvalidField;
            }
        }
    }
    // NOTE: a `rip` operand takes `rbp` as its base, whose encoding it shares.
    try out.print("    rip: bool = false,\n", .{});
    try out.print("}};\n\n", .{});
    try out.print(
        \\fn vexPrefix(enc: *Encoder, r: bool, x: bool, b: bool, map: u8, w: bool, vvvv: u32, l: u8, pp: u8) Error!void {{
        \\    const low: u8 = @as(u8, @intCast(~vvvv & 15)) << 3 | l << 2 | pp;
        \\    if (!x and !b and !w and map == 1) {{
        \\        try enc.byte(0xC5);
        \\        try enc.byte(low | (if (r) @as(u8, 0) else 0x80));
        \\        return;
        \\    }}
        \\    try enc.byte(0xC4);
        \\    try enc.byte(map | (if (r) @as(u8, 0) else 0x80) | (if (x) @as(u8, 0) else 0x40) | (if (b) @as(u8, 0) else 0x20));
        \\    try enc.byte(low | (if (w) @as(u8, 0x80) else 0));
        \\}}
        \\
        \\pub fn patchRel32(enc: *Encoder, field: usize, displacement: i32) void {{
        \\    std.mem.writeInt(i32, enc.code.items[field..][0..4], displacement, .little);
        \\}}
        \\
        \\// NOTE: mod 00 with an rbp or r13 base means no base at all, so those keep a displacement byte.
        \\fn dispMode(disp: i32, base: u32) u8 {{
        \\    if (disp == 0 and (base & 7) != 5) return 0x00;
        \\    if (disp >= -128 and disp <= 127) return 0x40;
        \\    return 0x80;
        \\}}
        \\
        \\fn emitDisp(enc: *Encoder, mode: u8, disp: i32) Error!void {{
        \\    const bytes = std.mem.toBytes(std.mem.nativeToLittle(i32, disp));
        \\    const width: usize = switch (mode) {{
        \\        0x00 => 0,
        \\        0x40 => 1,
        \\        else => 4,
        \\    }};
        \\    try enc.code.appendSlice(enc.gpa, bytes[0..width]);
        \\}}
        \\
        \\pub fn padTo(enc: *Encoder, alignment: usize) Error!void {{
        \\    if (alignment == 0) return;
        \\    while (enc.len() % alignment != 0) {{
        \\        try encode_NOP(enc);
        \\    }}
        \\}}
        \\
        \\
        \\
    , .{});
}

fn appendExprPart(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), part: []const u8) EmitError!void {
    if (buf.items.len != 0) try buf.appendSlice(alloc, " or ");
    try buf.appendSlice(alloc, part);
}

fn buildRexExpr(alloc: std.mem.Allocator, spec: *const ast.Spec, info: *const analyze.InstInfo, kind: enum { r, x, b, force }) EmitError![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (info.operands, 0..) |operand, i| {
        const role = roleOf(info, @intCast(i));
        switch (kind) {
            .force => {
                if (operand.ty.kind != .reg) continue;
                if (!regClassIsGpr8(spec, operand.ty.class_id)) continue;
                switch (role.kind) {
                    .reg_modrm_reg, .reg_modrm_rm, .reg_opcode => {
                        const part = try std.fmt.allocPrint(alloc, "ix_{s} >= 4", .{operand.name});
                        try appendExprPart(alloc, &buf, part);
                    },
                    else => {},
                }
            },
            .r => {
                if (operand.ty.kind != .reg) continue;
                if (role.kind != .reg_modrm_reg) continue;
                const part = try std.fmt.allocPrint(alloc, "ix_{s} >= 8", .{operand.name});
                try appendExprPart(alloc, &buf, part);
            },
            .x => {
                if (operand.ty.kind != .mem) continue;
                if (role.kind != .mem) continue;
                const part = try std.fmt.allocPrint(alloc, "(if ({s}.index) |__idx| @intFromEnum(__idx) >= 8 else false)", .{operand.name});
                try appendExprPart(alloc, &buf, part);
            },
            .b => {
                if (operand.ty.kind == .reg) {
                    switch (role.kind) {
                        .reg_modrm_rm, .reg_opcode => {
                            const part = try std.fmt.allocPrint(alloc, "ix_{s} >= 8", .{operand.name});
                            try appendExprPart(alloc, &buf, part);
                        },
                        else => {},
                    }
                } else if (operand.ty.kind == .mem and role.kind == .mem) {
                    const part = try std.fmt.allocPrint(alloc, "@intFromEnum({s}.base) >= 8", .{operand.name});
                    try appendExprPart(alloc, &buf, part);
                }
            },
        }
    }
    if (buf.items.len == 0) return "false";
    return buf.toOwnedSlice(alloc);
}

fn emitSizedImm(out: *Out, width: u8, operand: []const u8, signed: bool) EmitError!void {
    if (signed) {
        try out.print("const raw_{s}: u64 = @bitCast(@as(i64, @intCast({s})));\n", .{ operand, operand });
    } else {
        try out.print("const raw_{s}: u64 = @intCast({s});\n", .{ operand, operand });
    }
    if (width == 1) {
        try out.print("try enc.byte(@truncate(raw_{s}));\n", .{operand});
        return;
    }
    var i: usize = 0;
    while (i < width) : (i += 1) {
        try out.print("try enc.byte(@truncate(raw_{s} >> {d}));\n", .{ operand, i * 8 });
    }
}

fn emitModrmMem(out: *Out, addr: []const u8, reg_low_expr: []const u8) EmitError!void {
    try out.print("const __mem_base: u32 = @intFromEnum({s}.base);\n", .{addr});
    try out.print("const __mem_mod: u8 = dispMode({s}.disp, __mem_base);\n", .{addr});
    try out.print("const __mem_reg: u8 = @as(u8, @intCast(({s}) & 7)) << 3;\n", .{reg_low_expr});
    try out.print(
        \\if ({s}.rip) {{
        \\    try enc.byte(__mem_reg | 5);
        \\    try emitDisp(enc, 0x80, {s}.disp);
        \\}} else if ({s}.index) |__mem_index| {{
        \\
    , .{ addr, addr, addr });
    try out.print("    const __mem_idx_value: u32 = @intFromEnum(__mem_index);\n", .{});
    try out.print(
        \\    const __mem_scale_bits: u8 = switch ({s}.scale) {{
        \\        1 => 0,
        \\        2 => 1,
        \\        4 => 2,
        \\        8 => 3,
        \\        else => return error.UnsupportedScale,
        \\    }};
        \\    try enc.byte(__mem_mod | __mem_reg | 4);
        \\
    , .{addr});
    try out.print("    try enc.byte((__mem_scale_bits << 6) | (@as(u8, @intCast(__mem_idx_value & 7)) << 3) | @as(u8, @intCast(__mem_base & 7)));\n", .{});
    try out.print(
        \\    try emitDisp(enc, __mem_mod, {s}.disp);
        \\}} else {{
        \\    try enc.byte(__mem_mod | __mem_reg | @as(u8, @intCast(__mem_base & 7)));
        \\    if ((__mem_base & 7) == 4) try enc.byte(0x24);
        \\    try emitDisp(enc, __mem_mod, {s}.disp);
        \\}}
        \\
    , .{ addr, addr });
}

const EncodeForm = enum { dispatch, vex128, vex256 };

pub fn emitEncoders(out: *Out, program: *const analyze.Program) EmitError!void {
    for (program.insts) |*info| {
        const vex = info.x86.?.vex;
        try emitEncoder(out, program, info, .dispatch, false);
        if (vex != null and vex.?.ymm) try emitEncoder(out, program, info, .vex256, false);
        if (takesSource(info)) {
            try emitEncoder(out, program, info, .vex128, true);
            if (vex.?.ymm) try emitEncoder(out, program, info, .vex256, true);
        }
    }
    for (program.avx_insts) |*info| {
        const vex = info.x86.?.vex.?;
        if (vex.l1) {
            try emitEncoder(out, program, info, .vex256, false);
            continue;
        }
        try emitEncoder(out, program, info, .vex128, false);
        if (vex.ymm) try emitEncoder(out, program, info, .vex256, false);
    }
}

// NOTE: a two operand instruction whose first operand VEX can read from a register of its own.
fn takesSource(info: *const analyze.InstInfo) bool {
    const form = info.x86.?;
    const vex = form.vex orelse return false;
    const index = vex.vvvv orelse return false;
    return form.roles[index].kind == .reg_modrm_reg or form.roles[index].kind == .reg_modrm_rm;
}

fn emitEncoder(
    out: *Out,
    program: *const analyze.Program,
    info: *const analyze.InstInfo,
    kind: EncodeForm,
    from: bool,
) EmitError!void {
    const alloc = out.alloc;
    const spec = program.spec;
    const inst_ast = info.ast_inst;
    const form = info.x86.?;
    const suffix: []const u8 = if (kind == .vex256) "_256" else "";
    const infix: []const u8 = if (from) "_from" else "";
    const source: ?usize = if (from) form.vex.?.vvvv.? else null;
    try out.print("pub fn encode_{s}{s}{s}(enc: *Encoder", .{ inst_ast.name, infix, suffix });
    for (info.operands, 0..) |operand, oi| {
        try out.print(", {s}: {s}", .{ operand.name, operandParamType(spec, operand) });
        if (source == oi) try out.print(", source: {s}", .{operandParamType(spec, operand)});
    }
    try out.print(") Error!void {{\n", .{});
    // NOTE: in the `/r` form the source goes in `VEX.vvvv`, else it is the ModRM operand itself.
    var vvvv: ?[]const u8 = null;
    if (source) |index| {
        const name = info.operands[index].name;
        const count = spec.regclasses[info.operands[index].ty.class_id].members.len;
        try out.print("if (source >= {d}) return error.InvalidRegister;\n", .{count});
        if (form.roles[index].kind == .reg_modrm_reg) {
            vvvv = "source";
        } else {
            vvvv = "ix_kept";
            try out.print("const ix_kept: u32 = {s};\n", .{name});
            try out.print("if (ix_kept >= {d}) return error.InvalidRegister;\n", .{count});
        }
    }

    for (info.operands, 0..) |operand, oi| {
        if (form.roles[oi].kind == .none) {
            try out.print("_ = {s};\n", .{operand.name});
            continue;
        }
        if (operand.ty.kind != .reg) continue;
        if (regClassIsXmm(spec, operand.ty.class_id)) {
            const moved = source == oi and form.roles[oi].kind == .reg_modrm_rm;
            try out.print("const ix_{s}: u32 = {s};\n", .{ operand.name, if (moved) "source" else operand.name });
            try out.print("if (ix_{s} >= {d}) return error.InvalidRegister;\n", .{ operand.name, spec.regclasses[operand.ty.class_id].members.len });
        } else {
            try out.print("const ix_{s}: u32 = @intFromEnum({s});\n", .{ operand.name, operand.name });
        }
    }

    for (info.operands, 0..) |operand, oi| {
        const role = form.roles[oi];
        if (role.kind == .none) continue;
        if (operand.ty.kind == .mem and role.kind == .mem) {
            try out.print(
                \\if ({s}.index) |__idx| {{
                \\    _ = __idx;
                \\    if ({s}.scale != 1 and {s}.scale != 2 and {s}.scale != 4 and {s}.scale != 8) return error.UnsupportedScale;
                \\}}
                \\
            , .{ operand.name, operand.name, operand.name, operand.name, operand.name });
        }
        if (role.kind == .imm_signed) {
            const token_bits: u16 = @as(u16, role.imm_width) * 8;
            if (token_bits < operand.ty.bits) {
                const max_value: i64 = (@as(i64, 1) << @intCast(token_bits - 1)) - 1;
                const min_value: i64 = -(@as(i64, 1) << @intCast(token_bits - 1));
                try out.print("if (@as(i64, @intCast({s})) < {d} or @as(i64, @intCast({s})) > {d}) return error.InvalidImmediate;\n", .{ operand.name, min_value, operand.name, max_value });
            }
        }
    }

    const legacy = kind == .dispatch;
    const has_vex = form.vex != null;
    if (has_vex or form.rex_mode != .none) {
        try out.print("const rex_r: bool = {s};\n", .{try buildRexExpr(alloc, spec, info, .r)});
        try out.print("const rex_x: bool = {s};\n", .{try buildRexExpr(alloc, spec, info, .x)});
        try out.print("const rex_b: bool = {s};\n", .{try buildRexExpr(alloc, spec, info, .b)});
    }
    if (legacy and form.rex_mode != .none) {
        try out.print("const rex_force: bool = {s};\n", .{try buildRexExpr(alloc, spec, info, .force)});
    }
    if (has_vex) {
        if (legacy) try out.print("if (enc.vex) {{\n", .{});
        try emitVexOpcode(out, info, if (kind == .vex256) 1 else 0, vvvv);
        try emitOperandBytes(out, info);
        if (legacy) try out.print("return;\n}}\n", .{});
    }
    if (legacy) {
        try emitLegacyOpcode(out, info);
        try emitOperandBytes(out, info);
    }
    try out.print("}}\n\n", .{});
}

fn emitVexOpcode(out: *Out, info: *const analyze.InstInfo, l: u8, source: ?[]const u8) EmitError!void {
    const form = info.x86.?;
    var pp: u8 = 0;
    for (form.prefixes) |prefix| {
        if (pp != 0) return error.InvalidField;
        pp = switch (prefix) {
            0x66 => 1,
            0xF3 => 2,
            0xF2 => 3,
            else => return error.InvalidField,
        };
    }
    if (form.opcode_len < 2 or form.opcode[0] != 0x0F) return error.InvalidField;
    const map: u8 = if (form.opcode_len == 2) 1 else switch (form.opcode[1]) {
        0x38 => 2,
        0x3A => 3,
        else => return error.InvalidField,
    };
    try out.print("try vexPrefix(enc, rex_r, rex_x, rex_b, {d}, {}, ", .{ map, form.rex_mode == .required_w1 });
    if (source) |name| {
        try out.print("{s}", .{name});
    } else if (form.vex.?.vvvv) |index| {
        try out.print("ix_{s}", .{info.operands[index].name});
    } else {
        try out.print("0", .{});
    }
    try out.print(", {d}, {d});\n", .{ l, pp });
    try out.print("try enc.byte(0x{x:0>2});\n", .{form.opcode[form.opcode_len - 1]});
}

fn emitLegacyOpcode(out: *Out, info: *const analyze.InstInfo) EmitError!void {
    for (info.ast_inst.encode) |op| {
        switch (op) {
            .prefix => |byte| try out.print("try enc.byte(0x{x:0>2});\n", .{byte}),
            .rex => |rex| {
                const w_part: []const u8 = if (rex.w) "8" else "0";
                try out.print(
                    \\const __rex_value: u8 = 0x40 | {s} | (if (rex_r) @as(u8, 4) else 0) | (if (rex_x) @as(u8, 2) else 0) | (if (rex_b) @as(u8, 1) else 0);
                    \\
                , .{w_part});
                if (rex.w) {
                    try out.print("_ = rex_force;\ntry enc.byte(__rex_value);\n", .{});
                } else {
                    try out.print("if (rex_r or rex_x or rex_b or rex_force) try enc.byte(__rex_value);\n", .{});
                }
            },
            .opcode => |byte| try out.print("try enc.byte(0x{x:0>2});\n", .{byte}),
            .opcode_cond => |cond_op| {
                const idx = findOperandIndex(info.operands, cond_op.operand).?;
                const name = info.operands[idx].name;
                try out.print("try enc.byte(0x{x:0>2} | @as(u8, @intCast(@intFromEnum({s}) & 0x0F)));\n", .{ cond_op.base, name });
            },
            .opcode_reg => |reg_op| {
                const idx = findOperandIndex(info.operands, reg_op.operand).?;
                const name = info.operands[idx].name;
                try out.print("try enc.byte(0x{x:0>2} | @as(u8, @intCast(ix_{s} & 7)));\n", .{ reg_op.base, name });
            },
            else => {},
        }
    }
}

fn emitOperandBytes(out: *Out, info: *const analyze.InstInfo) EmitError!void {
    const alloc = out.alloc;
    for (info.ast_inst.encode) |op| {
        switch (op) {
            .modrm_reg => |mr| {
                const reg_idx = findOperandIndex(info.operands, mr.reg).?;
                const rm_idx = findOperandIndex(info.operands, mr.rm).?;
                const reg_name = info.operands[reg_idx].name;
                const rm_name = info.operands[rm_idx].name;
                if (info.operands[rm_idx].ty.kind == .mem) {
                    const reg_expr = try std.fmt.allocPrint(alloc, "ix_{s}", .{reg_name});
                    try emitModrmMem(out, rm_name, reg_expr);
                } else {
                    try out.print("try enc.byte(0xC0 | (@as(u8, @intCast(ix_{s} & 7)) << 3) | @as(u8, @intCast(ix_{s} & 7)));\n", .{ reg_name, rm_name });
                }
            },
            .modrm_ext => |me| {
                const rm_idx = findOperandIndex(info.operands, me.rm).?;
                const rm_name = info.operands[rm_idx].name;
                if (info.operands[rm_idx].ty.kind == .mem) {
                    const ext_expr = try std.fmt.allocPrint(alloc, "{d}", .{me.ext});
                    try emitModrmMem(out, rm_name, ext_expr);
                } else {
                    try out.print("try enc.byte(0xC0 | ({d} << 3) | @as(u8, @intCast(ix_{s} & 7)));\n", .{ me.ext, rm_name });
                }
            },
            .rip_rel => |rip| {
                const idx = findOperandIndex(info.operands, rip.reg).?;
                const name = info.operands[idx].name;
                try out.print("try enc.byte(0x05 | (@as(u8, @intCast(ix_{s} & 7)) << 3));\n", .{name});
            },
            .imm => |imm_op| {
                const idx = findOperandIndex(info.operands, imm_op.operand).?;
                const operand = info.operands[idx];
                try emitSizedImm(out, imm_op.width, operand.name, operand.ty.signed);
            },
            .word_base, .bitfield => return error.InvalidField,
            else => {},
        }
    }
}

fn emitDecRoleName(out: *Out, role: analyze.X86RoleKind) EmitError!void {
    switch (role) {
        .none => try out.print("none", .{}),
        .reg_modrm_reg => try out.print("reg_modrm_reg", .{}),
        .reg_modrm_rm => try out.print("reg_modrm_rm", .{}),
        .reg_opcode => try out.print("reg_opcode", .{}),
        .reg_vvvv => return error.InvalidField,
        .cond_opcode => try out.print("cond_opcode", .{}),
        .mem => try out.print("mem", .{}),
        .imm_signed => try out.print("imm_signed", .{}),
        .imm_unsigned => try out.print("imm_unsigned", .{}),
    }
}

fn modrmKindValue(modrm: analyze.X86Modrm) u8 {
    return switch (modrm) {
        .none => 0,
        .reg => 1,
        .mem => 2,
        .rip => 3,
    };
}

fn rexModeValue(mode: analyze.X86RexMode) u8 {
    return switch (mode) {
        .none => 0,
        .optional_w0 => 1,
        .required_w1 => 2,
    };
}

fn emitDecInsns(out: *Out, program: *const analyze.Program, rip: bool) EmitError!void {
    for (program.insts) |*info| {
        const inst_ast = info.ast_inst;
        const form = info.x86.?;
        if ((form.modrm == .rip) != rip) continue;

        try out.print("    .{{ .inst = .{s}, .prefixes = ", .{inst_ast.name});
        if (form.prefixes.len == 0) {
            try out.print("&.{{}}", .{});
        } else {
            try out.print("&.{{", .{});
            for (form.prefixes, 0..) |prefix, i| {
                if (i > 0) try out.print(", ", .{});
                try out.print("0x{x:0>2}", .{prefix});
            }
            try out.print("}}", .{});
        }
        try out.print(", .rex_mode = {d}, .opcode_len = {d}, .opcode = .{{ 0x{x:0>2}, 0x{x:0>2}, 0x{x:0>2} }}, .opcode_mask = .{{ 0x{x:0>2}, 0x{x:0>2}, 0x{x:0>2} }}, .modrm_kind = {d}, .modrm_ext = ", .{
            rexModeValue(form.rex_mode),
            form.opcode_len,
            form.opcode[0],
            form.opcode[1],
            form.opcode[2],
            form.opcode_mask[0],
            form.opcode_mask[1],
            form.opcode_mask[2],
            modrmKindValue(form.modrm),
        });
        if (form.modrm_ext) |ext| {
            try out.print("{d}", .{ext});
        } else {
            try out.print("-1", .{});
        }
        try out.print(", .operands = &.{{\n", .{});
        for (form.roles, 0..) |role, i| {
            try out.print("        .{{ .kind = .", .{});
            try emitDecRoleName(out, role.kind);
            try out.print(", .width = {d} }},\n", .{role.imm_width});
            _ = i;
        }
        try out.print("    }} }},\n", .{});
    }
}

pub fn emitDecoder(out: *Out, program: *const analyze.Program) EmitError!void {
    try out.print(
        \\const X86DecRole = enum(u8) {{
        \\    none,
        \\    reg_modrm_reg,
        \\    reg_modrm_rm,
        \\    reg_opcode,
        \\    cond_opcode,
        \\    mem,
        \\    imm_signed,
        \\    imm_unsigned,
        \\}};
        \\
        \\const X86DecOperand = struct {{
        \\    kind: X86DecRole,
        \\    width: u8 = 0,
        \\}};
        \\
        \\const X86DecInsn = struct {{
        \\    inst: InstId,
        \\    prefixes: []const u8,
        \\    rex_mode: u8,
        \\    opcode_len: u8,
        \\    opcode: [3]u8,
        \\    opcode_mask: [3]u8,
        \\    modrm_kind: u8,
        \\    modrm_ext: i8,
        \\    operands: []const X86DecOperand,
        \\}};
        \\
        \\const x86_dec_insns = [_]X86DecInsn{{
        \\
    , .{});
    // NOTE: the decoder takes the first match, and the fixed `rip` forms overlap the general memory ones.
    try emitDecInsns(out, program, true);
    try emitDecInsns(out, program, false);
    try out.print(
        \\}};
        \\
        \\fn readLE(bytes: []const u8, pos: usize, width: u8) ?u64 {{
        \\    if (width == 0 or width > 8) return null;
        \\    if (pos > bytes.len) return null;
        \\    if (width > bytes.len - pos) return null;
        \\    var value: u64 = 0;
        \\    var i: usize = 0;
        \\    while (i < width) : (i += 1) {{
        \\        value |= @as(u64, bytes[pos + i]) << @intCast(i * 8);
        \\    }}
        \\    return value;
        \\}}
        \\
        \\fn signExtend(raw: u64, width_bits: u8) i64 {{
        \\    const shift: u6 = @intCast(64 - @as(u8, width_bits));
        \\    const signed: i64 = @bitCast(raw << shift);
        \\    return signed >> shift;
        \\}}
        \\
        \\pub fn decode(bytes: []const u8) ?Decoded {{
        \\    var pos: usize = 0;
        \\    var prefixes: [4]u8 = undefined;
        \\    var prefix_count: usize = 0;
        \\    while (pos < bytes.len) {{
        \\        const b = bytes[pos];
        \\        if (b == 0x64 or b == 0x65 or b == 0x66 or b == 0x67 or b == 0xF0 or b == 0xF2 or b == 0xF3) {{
        \\            if (prefix_count >= prefixes.len) return null;
        \\            prefixes[prefix_count] = b;
        \\            prefix_count += 1;
        \\            pos += 1;
        \\            continue;
        \\        }}
        \\        break;
        \\    }}
        \\    var has_rex = false;
        \\    var rex: u8 = 0;
        \\    if (pos < bytes.len and (bytes[pos] & 0xF0) == 0x40) {{
        \\        has_rex = true;
        \\        rex = bytes[pos];
        \\        pos += 1;
        \\    }}
        \\    const rex_w = has_rex and (rex & 0x08) != 0;
        \\    const rex_r = has_rex and (rex & 0x04) != 0;
        \\    const rex_x = has_rex and (rex & 0x02) != 0;
        \\    const rex_b = has_rex and (rex & 0x01) != 0;
        \\    for (x86_dec_insns) |insn| {{
        \\        if (insn.prefixes.len != prefix_count) continue;
        \\        var prefix_ok = true;
        \\        for (insn.prefixes, 0..) |prefix, i| {{
        \\            if (prefixes[i] != prefix) {{
        \\                prefix_ok = false;
        \\                break;
        \\            }}
        \\        }}
        \\        if (!prefix_ok) continue;
        \\        switch (insn.rex_mode) {{
        \\            0 => if (has_rex) continue,
        \\            1 => if (has_rex and rex_w) continue,
        \\            2 => if (!has_rex or !rex_w) continue,
        \\            else => continue,
        \\        }}
        \\        if (insn.opcode_len == 0 or pos + insn.opcode_len > bytes.len) continue;
        \\        var opcode_ok = true;
        \\        var oi: usize = 0;
        \\        while (oi < insn.opcode_len) : (oi += 1) {{
        \\            const mask = insn.opcode_mask[oi];
        \\            if ((bytes[pos + oi] & mask) != (insn.opcode[oi] & mask)) {{
        \\                opcode_ok = false;
        \\                break;
        \\            }}
        \\        }}
        \\        if (!opcode_ok) continue;
        \\        if (decodeX86Match(insn, bytes, pos, rex_w, rex_r, rex_x, rex_b)) |decoded| return decoded;
        \\    }}
        \\    return null;
        \\}}
        \\
        \\fn decodeX86Match(insn: X86DecInsn, bytes: []const u8, opcode_pos: usize, rex_w: bool, rex_r: bool, rex_x: bool, rex_b: bool) ?Decoded {{
        \\    _ = rex_w;
        \\    var cursor: usize = opcode_pos + insn.opcode_len;
        \\    const last_opcode = bytes[opcode_pos + insn.opcode_len - 1];
        \\    var modrm: u8 = 0;
        \\    var mem_operand: AddrMode = undefined;
        \\    var has_mem = false;
        \\    switch (insn.modrm_kind) {{
        \\        0 => {{}},
        \\        1, 2, 3 => {{
        \\            if (cursor >= bytes.len) return null;
        \\            modrm = bytes[cursor];
        \\            cursor += 1;
        \\            const mod_bits = modrm >> 6;
        \\            const rm_bits = modrm & 7;
        \\            switch (insn.modrm_kind) {{
        \\                1 => if (mod_bits != 3) return null,
        \\                2 => if (mod_bits == 3) return null,
        \\                3 => if (mod_bits != 0 or rm_bits != 5) return null,
        \\                else => {{}},
        \\            }}
        \\            if (insn.modrm_ext >= 0 and @as(i8, @intCast((modrm >> 3) & 7)) != insn.modrm_ext) return null;
        \\            if (insn.modrm_kind == 2 and mod_bits == 0 and rm_bits == 5) {{
        \\                const disp_raw = readLE(bytes, cursor, 4) orelse return null;
        \\                cursor += 4;
        \\                mem_operand = .{{
        \\                    .base = .rbp,
        \\                    .rip = true,
        \\                    .disp = @bitCast(@as(u32, @truncate(disp_raw))),
        \\                }};
        \\                has_mem = true;
        \\            }} else if (insn.modrm_kind == 2) {{
        \\                var base_bits: u32 = modrm & 7;
        \\                var index_reg: ?u8 = null;
        \\                var scale: u8 = 1;
        \\                if (base_bits == 4) {{
        \\                    if (cursor >= bytes.len) return null;
        \\                    const sib = bytes[cursor];
        \\                    cursor += 1;
        \\                    const scale_bits = sib >> 6;
        \\                    scale = @as(u8, 1) << @intCast(scale_bits);
        \\                    const index_bits = (sib >> 3) & 7;
        \\                    const sib_base = sib & 7;
        \\                    if (index_bits != 4 or rex_x) {{
        \\                        index_reg = @intCast(@as(u32, index_bits) | (if (rex_x) @as(u32, 8) else 0));
        \\                    }}
        \\                    base_bits = @as(u32, sib_base) | (if (rex_b) @as(u32, 8) else 0);
        \\                }} else if (rex_b) {{
        \\                    base_bits |= 8;
        \\                }}
        \\                if (mod_bits == 0 and (base_bits & 7) == 5) return null;
        \\                const disp_width: u8 = switch (mod_bits) {{
        \\                    0 => 0,
        \\                    1 => 1,
        \\                    else => 4,
        \\                }};
        \\                var disp: i32 = 0;
        \\                if (disp_width != 0) {{
        \\                    const disp_raw = readLE(bytes, cursor, disp_width) orelse return null;
        \\                    cursor += disp_width;
        \\                    disp = if (disp_width == 1)
        \\                        @as(i8, @bitCast(@as(u8, @truncate(disp_raw))))
        \\                    else
        \\                        @bitCast(@as(u32, @truncate(disp_raw)));
        \\                }}
        \\                mem_operand = .{{
        \\                    .base = @enumFromInt(@as(u8, @intCast(base_bits))),
        \\                    .index = if (index_reg) |ir| @enumFromInt(ir) else null,
        \\                    .scale = scale,
        \\                    .disp = disp,
        \\                }};
        \\                has_mem = true;
        \\            }}
        \\        }},
        \\        else => return null,
        \\    }}
        \\    var decoded = Decoded{{
        \\        .inst = insn.inst,
        \\        .name = insts[@intFromEnum(insn.inst)].name,
        \\        .length = 0,
        \\        .operand_count = @intCast(insn.operands.len),
        \\    }};
        \\    for (insn.operands, 0..) |op, i| {{
        \\        switch (op.kind) {{
        \\            .reg_modrm_reg => decoded.operands[i] = .{{ .reg = (@as(u8, (modrm >> 3) & 7)) | (if (rex_r) @as(u8, 8) else 0) }},
        \\            .reg_modrm_rm => decoded.operands[i] = .{{ .reg = (@as(u8, modrm & 7)) | (if (rex_b) @as(u8, 8) else 0) }},
        \\            .reg_opcode => decoded.operands[i] = .{{ .reg = (@as(u8, last_opcode & 7)) | (if (rex_b) @as(u8, 8) else 0) }},
        \\            .cond_opcode => decoded.operands[i] = .{{ .cond = last_opcode & 0x0F }},
        \\            .none => decoded.operands[i] = .{{ .reg = 0 }},
        \\            .mem => {{
        \\                if (!has_mem) return null;
        \\                decoded.operands[i] = .{{ .mem = mem_operand }};
        \\            }},
        \\            .imm_signed, .imm_unsigned => {{
        \\                const raw = readLE(bytes, cursor, op.width) orelse return null;
        \\                cursor += op.width;
        \\                const width_bits: u8 = @as(u8, op.width) * 8;
        \\                const value: i64 = if (op.kind == .imm_signed) signExtend(raw, width_bits) else @bitCast(raw);
        \\                decoded.operands[i] = .{{ .imm = value }};
        \\            }},
        \\        }}
        \\    }}
        \\    decoded.length = cursor;
        \\    return decoded;
        \\}}
        \\
        \\
    , .{});
}

fn emitArgForDecoded(out: *Out, spec: *const ast.Spec, operand: analyze.Operand, index: usize) EmitError!void {
    switch (operand.ty.kind) {
        .reg => {
            if (regClassIsXmm(spec, operand.ty.class_id)) {
                try out.print("try expectRegValue(args[{d}], {d})", .{ index, spec.regclasses[operand.ty.class_id].members.len });
            } else {
                try out.print("@enumFromInt(try expectRegValue(args[{d}], {d}))", .{ index, spec.regclasses[operand.ty.class_id].members.len });
            }
        },
        .cond => {
            const enum_decl = spec.enums[operand.ty.enum_id];
            try out.print("try expectCondValue(args[{d}], {d})", .{ index, enum_decl.members.len });
        },
        .mem => {
            try out.print("(switch (args[{d}]) {{ .mem => |v| v, else => return error.InvalidOperand }})", .{index});
        },
        .imm => {
            const param_type = operandParamType(spec, operand);
            if (operand.ty.signed) {
                const bits = operand.ty.bits;
                const min_value: i64 = if (bits >= 64) std.math.minInt(i64) else -(@as(i64, 1) << @intCast(bits - 1));
                const max_value: i64 = if (bits >= 64) std.math.maxInt(i64) else (@as(i64, 1) << @intCast(bits - 1)) - 1;
                try out.print("@as({s}, @intCast(try expectImmI(args[{d}], {d}, {d})))", .{ param_type, index, min_value, max_value });
            } else {
                const bits = operand.ty.bits;
                const max_value: u64 = if (bits >= 64) @intCast(std.math.maxInt(i64)) else (@as(u64, 1) << @intCast(bits)) - 1;
                try out.print("@as({s}, @intCast(try expectImmU(args[{d}], {d})))", .{ param_type, index, max_value });
            }
        },
    }
}

fn emitSampleArg(out: *Out, program: *const analyze.Program, operand: analyze.Operand, index: usize) EmitError!void {
    const spec = program.spec;
    switch (operand.ty.kind) {
        .reg => {
            if (regClassIsXmm(spec, operand.ty.class_id)) {
                try out.print("{d}", .{9 + (index % 6)});
            } else {
                const gpr = findRegClass(spec, "gpr64") orelse return error.InvalidField;
                const member = gpr.members[(9 + index) % gpr.members.len];
                try out.print(".{s}", .{member});
            }
        },
        .cond => {
            const enum_decl = spec.enums[operand.ty.enum_id];
            const member = if (enum_decl.members.len > 1) enum_decl.members[1] else enum_decl.members[0];
            try out.print(".{s}", .{member});
        },
        .mem => {
            try out.print(".{{ .base = .r10, .index = .r11, .scale = 4, .disp = 8 }}", .{});
        },
        .imm => try out.print("1", .{}),
    }
}

pub fn emitGenericEncoder(out: *Out, program: *const analyze.Program) EmitError!void {
    const spec = program.spec;
    try out.print("pub fn encodeDecoded(inst: InstId, enc: *Encoder, args: []const DecodedOperand) Error!void {{\n", .{});
    try out.print("    if (args.len != insts[@intFromEnum(inst)].operand_count) return error.InvalidOperand;\n", .{});
    try out.print("    switch (inst) {{\n", .{});
    for (program.insts) |*info| {
        try out.print("        .{s} => try encode_{s}(enc", .{ info.ast_inst.name, info.ast_inst.name });
        for (info.operands, 0..) |operand, i| {
            try out.print(", ", .{});
            try emitArgForDecoded(out, spec, operand, i);
        }
        try out.print("),\n", .{});
    }
    try out.print("    }}\n}}\n\n", .{});
    try out.print("pub fn encodeSample(inst: InstId, enc: *Encoder) Error!void {{\n    switch (inst) {{\n", .{});
    for (program.insts) |*info| {
        try out.print("        .{s} => try encode_{s}(enc", .{ info.ast_inst.name, info.ast_inst.name });
        for (info.operands, 0..) |operand, i| {
            try out.print(", ", .{});
            try emitSampleArg(out, program, operand, i);
        }
        try out.print("),\n", .{});
    }
    try out.print("    }}\n}}\n\n", .{});
}
