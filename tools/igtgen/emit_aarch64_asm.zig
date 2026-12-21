const std = @import("std");
const analyze = @import("analyze.zig");
const asm_template = @import("asm_template.zig");
const out_mod = @import("out.zig");

const Out = out_mod.Out;
const EmitError = out_mod.EmitError;

fn findOperandIndex(info: *const analyze.InstInfo, name: []const u8) ?u8 {
    for (info.operands, 0..) |operand, i| {
        if (std.mem.eql(u8, operand.name, name)) return @intCast(i);
        if (operand.tied_alias) |alias| {
            if (std.mem.eql(u8, alias, name)) return @intCast(i);
        }
    }
    return null;
}

fn emitZigString(out: *Out, text: []const u8) EmitError!void {
    try out.print("\"", .{});
    for (text) |c| {
        switch (c) {
            '"' => try out.print("\\\"", .{}),
            '\\' => try out.print("\\\\", .{}),
            '\n' => try out.print("\\n", .{}),
            else => try out.print("{c}", .{c}),
        }
    }
    try out.print("\"", .{});
}

fn emitTemplate(out: *Out, info: *const analyze.InstInfo, template: []const u8) EmitError!void {
    const parts = asm_template.parse(out.alloc, template) catch return error.InvalidField;
    for (parts) |part| {
        switch (part) {
            .literal => |text| {
                try out.print("            try out.appendSlice(alloc, ", .{});
                try emitZigString(out, text);
                try out.print(");\n", .{});
            },
            .operand => |placeholder| {
                const index = findOperandIndex(info, placeholder.name) orelse return error.InvalidField;
                switch (placeholder.modifier) {
                    .default => {
                        try out.print("            try appendOperand(out, alloc, &operands[desc.operand_start + {d}], dec.operands[{d}]);\n", .{ index, index });
                    },
                    .zreg => {
                        try out.print("            try appendOperandZero(out, alloc, &operands[desc.operand_start + {d}], dec.operands[{d}]);\n", .{ index, index });
                    },
                    .lsl => {
                        try out.print(
                            "            {{\n" ++
                                "                const __shift = operandImm(dec.operands[{d}]);\n" ++
                                "                if (__shift != 0) try out.print(alloc, \", lsl #{{d}}\", .{{__shift}});\n" ++
                                "            }}\n",
                            .{index},
                        );
                    },
                    .invcond => {
                        try out.print(
                            "            try out.appendSlice(alloc, conditionName(operandCond(dec.operands[{d}]) ^ 1));\n",
                            .{index},
                        );
                    },
                    .branch => {
                        try out.print(
                            "            try out.print(alloc, \"#{{d}}\", .{{operandImm(dec.operands[{d}]) * 4}});\n",
                            .{index},
                        );
                    },
                    .memoff => {
                        try out.print(
                            "            {{\n" ++
                                "                const __off = operandImm(dec.operands[{d}]);\n" ++
                                "                if (__off != 0) try out.print(alloc, \", #{{d}}\", .{{__off}});\n" ++
                                "            }}\n",
                            .{index},
                        );
                    },
                    .hex => {
                        try out.print(
                            "            try out.print(alloc, \"0x{{x}}\", .{{@as(u64, @intCast(operandImm(dec.operands[{d}])))}});\n",
                            .{index},
                        );
                    },
                    .adrppage => {
                        const arg = placeholder.arg orelse return error.InvalidField;
                        const arg_index = findOperandIndex(info, arg) orelse return error.InvalidField;
                        try out.print(
                            "            try appendAdrpPage(out, alloc, dec, {d}, {d});\n",
                            .{ index, arg_index },
                        );
                    },
                    .bitmask => {
                        const arg = placeholder.arg orelse return error.InvalidField;
                        const arg_index = findOperandIndex(info, arg) orelse return error.InvalidField;
                        try out.print(
                            "            try out.print(alloc, \"0x{{x}}\", .{{decodeBitmask64(@intCast(operandImm(dec.operands[{d}])), @intCast(operandImm(dec.operands[{d}])))}});\n",
                            .{ index, arg_index },
                        );
                    },
                    else => return error.InvalidField,
                }
            },
        }
    }
}

pub fn emit(out: *Out, program: *const analyze.Program) EmitError!void {
    var gpr32_class: u8 = 0;
    for (program.spec.regclasses, 0..) |regclass, i| {
        if (std.mem.eql(u8, regclass.name, "gpr32")) gpr32_class = @intCast(i);
    }

    try out.print(
        \\fn operandImm(op: DecodedOperand) i64 {{
        \\    return switch (op) {{
        \\        .imm => |v| v,
        \\        else => 0,
        \\    }};
        \\}}
        \\
        \\fn operandCond(op: DecodedOperand) u8 {{
        \\    return switch (op) {{
        \\        .cond => |v| v,
        \\        else => 0,
        \\    }};
        \\}}
        \\
        \\fn operandReg(op: DecodedOperand) u8 {{
        \\    return switch (op) {{
        \\        .reg => |v| v,
        \\        else => 0,
        \\    }};
        \\}}
        \\
        \\fn appendRegName(out: *std.ArrayList(u8), alloc: std.mem.Allocator, class_id: u8, reg: u8, zero_register: bool) std.mem.Allocator.Error!void {{
        \\    if (zero_register and reg == 31 and class_id < regclasses.len) {{
        \\        const name = regclasses[class_id].name;
        \\        if (std.mem.eql(u8, name, "gpr")) {{
        \\            try out.appendSlice(alloc, "xzr");
        \\            return;
        \\        }}
        \\        if (std.mem.eql(u8, name, "gpr32")) {{
        \\            try out.appendSlice(alloc, "wzr");
        \\            return;
        \\        }}
        \\    }}
        \\    try out.appendSlice(alloc, registerName(class_id, reg));
        \\}}
        \\
        \\fn appendOperandZero(out: *std.ArrayList(u8), alloc: std.mem.Allocator, desc: *const OperandDesc, operand: DecodedOperand) std.mem.Allocator.Error!void {{
        \\    switch (operand) {{
        \\        .reg => |r| try appendRegName(out, alloc, desc.class_id, r, true),
        \\        else => try appendOperand(out, alloc, desc, operand),
        \\    }}
        \\}}
        \\
        \\fn appendOperand(out: *std.ArrayList(u8), alloc: std.mem.Allocator, desc: *const OperandDesc, operand: DecodedOperand) std.mem.Allocator.Error!void {{
        \\    switch (operand) {{
        \\        .reg => |r| try appendRegName(out, alloc, desc.class_id, r, false),
        \\        .imm => |v| try out.print(alloc, "#{{d}}", .{{v}}),
        \\        .cond => |c| try out.appendSlice(alloc, conditionName(c)),
        \\    }}
        \\}}
        \\
        \\fn decodeBitmask64(immr: u32, imms: u32) u64 {{
        \\    const s: u32 = imms & 63;
        \\    const r: u32 = immr & 63;
        \\    const welem: u64 = if (s >= 63) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(s + 1)) - 1;
        \\    const rot: u6 = @intCast(r);
        \\    if (rot == 0) return welem;
        \\    return (welem >> rot) | (welem << @intCast(@as(u7, 64) - @as(u7, rot)));
        \\}}
        \\
        \\fn appendAdrpPage(out: *std.ArrayList(u8), alloc: std.mem.Allocator, dec: Decoded, hi_idx: u8, lo_idx: u8) std.mem.Allocator.Error!void {{
        \\    const hi: u64 = @intCast(operandImm(dec.operands[hi_idx]));
        \\    const lo: u64 = @intCast(operandImm(dec.operands[lo_idx]));
        \\    const raw: u64 = ((hi << 2) | lo) & 0x1fffff;
        \\    const signed: i64 = if ((raw & 0x100000) != 0) @as(i64, @intCast(raw)) - 0x200000 else @as(i64, @intCast(raw));
        \\    try out.print(alloc, "{{d}}", .{{signed * 4096}});
        \\}}
        \\
        \\fn appendMoveWide(out: *std.ArrayList(u8), alloc: std.mem.Allocator, desc: *const InstDesc, dec: Decoded, rd_idx: u8, imm_idx: u8, shift_idx: u8, invert: bool) std.mem.Allocator.Error!bool {{
        \\    const rd_desc = &operands[desc.operand_start + rd_idx];
        \\    const imm = operandImm(dec.operands[imm_idx]);
        \\    const shift = operandImm(dec.operands[shift_idx]);
        \\    if (imm == 0 and shift != 0) return false;
        \\    const imm_u: u64 = @intCast(imm);
        \\    const shift_u: u6 = @intCast(shift);
        \\    const shifted: u64 = imm_u << shift_u;
        \\    const value: u64 = if (invert) ~shifted else shifted;
        \\    const signed: i64 = @bitCast(value);
        \\    try out.appendSlice(alloc, "mov ");
        \\    try appendOperandZero(out, alloc, rd_desc, dec.operands[rd_idx]);
        \\    try out.print(alloc, ", #{{d}}", .{{signed}});
        \\    return true;
        \\}}
        \\
        \\fn appendBitfield(out: *std.ArrayList(u8), alloc: std.mem.Allocator, desc: *const InstDesc, dec: Decoded, rd_idx: u8, rn_idx: u8, immr_idx: u8, imms_idx: u8, bits: u32, signed: bool, gpr32_class: u8) std.mem.Allocator.Error!bool {{
        \\    const rd_desc = &operands[desc.operand_start + rd_idx];
        \\    const immr_v = operandImm(dec.operands[immr_idx]);
        \\    const imms_v = operandImm(dec.operands[imms_idx]);
        \\    if (immr_v < 0 or imms_v < 0) return false;
        \\    const immr: u32 = @intCast(immr_v);
        \\    const imms: u32 = @intCast(imms_v);
        \\    if (immr >= bits or imms >= bits) return false;
        \\    const rn_desc = &operands[desc.operand_start + rn_idx];
        \\    const rn_reg = operandReg(dec.operands[rn_idx]);
        \\    if (imms == bits - 1) {{
        \\        try out.appendSlice(alloc, if (signed) "asr " else "lsr ");
        \\        try appendOperandZero(out, alloc, rd_desc, dec.operands[rd_idx]);
        \\        try out.appendSlice(alloc, ", ");
        \\        try appendRegName(out, alloc, rn_desc.class_id, rn_reg, true);
        \\        try out.print(alloc, ", #{{d}}", .{{immr}});
        \\        return true;
        \\    }}
        \\    if (!signed and immr == imms + 1) {{
        \\        try out.appendSlice(alloc, "lsl ");
        \\        try appendOperandZero(out, alloc, rd_desc, dec.operands[rd_idx]);
        \\        try out.appendSlice(alloc, ", ");
        \\        try appendRegName(out, alloc, rn_desc.class_id, rn_reg, true);
        \\        try out.print(alloc, ", #{{d}}", .{{bits - immr}});
        \\        return true;
        \\    }}
        \\    if (immr == 0 and imms == 7) {{
        \\        try out.appendSlice(alloc, if (signed) "sxtb " else "uxtb ");
        \\        try appendOperandZero(out, alloc, rd_desc, dec.operands[rd_idx]);
        \\        try out.appendSlice(alloc, ", ");
        \\        if (signed) try out.appendSlice(alloc, registerName(gpr32_class, rn_reg)) else try appendRegName(out, alloc, rn_desc.class_id, rn_reg, true);
        \\        return true;
        \\    }}
        \\    if (immr == 0 and imms == 15) {{
        \\        try out.appendSlice(alloc, if (signed) "sxth " else "uxth ");
        \\        try appendOperandZero(out, alloc, rd_desc, dec.operands[rd_idx]);
        \\        try out.appendSlice(alloc, ", ");
        \\        if (signed) try out.appendSlice(alloc, registerName(gpr32_class, rn_reg)) else try appendRegName(out, alloc, rn_desc.class_id, rn_reg, true);
        \\        return true;
        \\    }}
        \\    if (signed and bits == 64 and immr == 0 and imms == 31) {{
        \\        try out.appendSlice(alloc, "sxtw ");
        \\        try appendOperandZero(out, alloc, rd_desc, dec.operands[rd_idx]);
        \\        try out.appendSlice(alloc, ", ");
        \\        try appendRegName(out, alloc, gpr32_class, rn_reg, true);
        \\        return true;
        \\    }}
        \\    if (imms < immr) {{
        \\        try out.appendSlice(alloc, if (signed) "sbfiz " else "ubfiz ");
        \\        try appendOperandZero(out, alloc, rd_desc, dec.operands[rd_idx]);
        \\        try out.appendSlice(alloc, ", ");
        \\        try appendRegName(out, alloc, rn_desc.class_id, rn_reg, true);
        \\        try out.print(alloc, ", #{{d}}, #{{d}}", .{{bits - immr, imms + 1}});
        \\        return true;
        \\    }}
        \\    try out.appendSlice(alloc, if (signed) "sbfx " else "ubfx ");
        \\    try appendOperandZero(out, alloc, rd_desc, dec.operands[rd_idx]);
        \\    try out.appendSlice(alloc, ", ");
        \\    try appendRegName(out, alloc, rn_desc.class_id, rn_reg, true);
        \\    try out.print(alloc, ", #{{d}}, #{{d}}", .{{immr, imms - immr + 1}});
        \\    return true;
        \\}}
        \\
        \\fn appendAsm(out: *std.ArrayList(u8), alloc: std.mem.Allocator, dec: Decoded) std.mem.Allocator.Error!void {{
        \\    const desc = &insts[@intFromEnum(dec.inst)];
        \\    switch (dec.inst) {{
        \\
    , .{});

    for (program.insts) |*info| {
        const name = info.ast_inst.name;
        if (std.mem.eql(u8, name, "MOVZ64") or std.mem.eql(u8, name, "MOVN64")) {
            const rd = findOperandIndex(info, "rd") orelse return error.InvalidField;
            const imm16 = findOperandIndex(info, "imm16") orelse return error.InvalidField;
            const shift = findOperandIndex(info, "shift") orelse return error.InvalidField;
            const invert = std.mem.eql(u8, name, "MOVN64");
            try out.print(
                "        .{s} => if (try appendMoveWide(out, alloc, desc, dec, {d}, {d}, {d}, {})) return,\n",
                .{ name, rd, imm16, shift, invert },
            );
        } else if (std.mem.eql(u8, name, "UBFM32") or std.mem.eql(u8, name, "SBFM64")) {
            const rd = findOperandIndex(info, "rd") orelse return error.InvalidField;
            const rn = findOperandIndex(info, "rn") orelse return error.InvalidField;
            const immr = findOperandIndex(info, "immr") orelse return error.InvalidField;
            const imms = findOperandIndex(info, "imms") orelse return error.InvalidField;
            const signed = std.mem.eql(u8, name, "SBFM64");
            const bits: u32 = if (signed) 64 else 32;
            try out.print(
                "        .{s} => if (try appendBitfield(out, alloc, desc, dec, {d}, {d}, {d}, {d}, {d}, {}, {d})) return,\n",
                .{ name, rd, rn, immr, imms, bits, signed, gpr32_class },
            );
        }
    }

    try out.print(
        \\        else => {{}},
        \\    }}
        \\    switch (dec.inst) {{
        \\
    , .{});

    for (program.insts) |*info| {
        const template = info.ast_inst.asm_text orelse return error.InvalidField;
        try out.print("        .{s} => {{\n", .{info.ast_inst.name});
        try emitTemplate(out, info, template);
        try out.print("        }},\n", .{});
    }

    try out.print(
        \\    }}
        \\}}
        \\
        \\
    , .{});
}
