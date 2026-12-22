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
                    else => return error.InvalidField,
                }
            },
        }
    }
}

pub fn emit(out: *Out, program: *const analyze.Program) EmitError!void {
    try out.print(
        \\fn operandImm(op: DecodedOperand) i64 {{
        \\    return switch (op) {{
        \\        .imm => |v| v,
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
        \\fn appendOperand(out: *std.ArrayList(u8), alloc: std.mem.Allocator, desc: *const OperandDesc, operand: DecodedOperand) std.mem.Allocator.Error!void {{
        \\    switch (operand) {{
        \\        .reg => |r| try out.appendSlice(alloc, registerName(desc.class_id, r)),
        \\        .imm => |v| try out.print(alloc, "{{d}}", .{{v}}),
        \\        .cond => |c| try out.appendSlice(alloc, conditionName(c)),
        \\    }}
        \\}}
        \\
        \\fn appendAsm(out: *std.ArrayList(u8), alloc: std.mem.Allocator, dec: Decoded) std.mem.Allocator.Error!void {{
        \\    const desc = &insts[@intFromEnum(dec.inst)];
        \\    switch (dec.inst) {{
        \\
    , .{});

    var sltiu_rd: ?u8 = null;
    var sltiu_rs1: ?u8 = null;
    var sltiu_imm: ?u8 = null;
    for (program.insts) |*info| {
        if (!std.mem.eql(u8, info.ast_inst.name, "SLTIU")) continue;
        sltiu_rd = findOperandIndex(info, "rd") orelse return error.InvalidField;
        sltiu_rs1 = findOperandIndex(info, "rs1") orelse return error.InvalidField;
        sltiu_imm = findOperandIndex(info, "imm") orelse return error.InvalidField;
    }
    if (sltiu_rd != null and sltiu_rs1 != null and sltiu_imm != null) {
        try out.print(
            "        .SLTIU => if (operandImm(dec.operands[{d}]) == 1) {{\n" ++
                "            try out.appendSlice(alloc, \"seqz \");\n" ++
                "            try appendOperand(out, alloc, &operands[desc.operand_start + {d}], dec.operands[{d}]);\n" ++
                "            try out.appendSlice(alloc, \", \");\n" ++
                "            try appendOperand(out, alloc, &operands[desc.operand_start + {d}], dec.operands[{d}]);\n" ++
                "            return;\n" ++
                "        }},\n",
            .{ sltiu_imm.?, sltiu_rd.?, sltiu_rd.?, sltiu_rs1.?, sltiu_rs1.? },
        );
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
