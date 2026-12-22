const std = @import("std");
const ast = @import("ast.zig");
const analyze = @import("analyze.zig");
const out_mod = @import("out.zig");

const Out = out_mod.Out;
const EmitError = out_mod.EmitError;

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

fn operandParamType(operand: analyze.Operand) []const u8 {
    return switch (operand.ty.kind) {
        .reg => "u5",
        .cond => "Condition",
        .imm => zigImmType(operand.ty.bits, operand.ty.signed),
        .mem => "",
    };
}

fn emitRegTable(out: *Out, spec: *const ast.Spec, class_index: usize, name: []const u8, reg_type: []const u8) EmitError!void {
    const regclass = spec.regclasses[class_index];
    try out.print("pub const {s} = struct {{\n", .{name});
    for (regclass.members, 0..) |member, i| {
        try out.print("    pub const @\"{s}\": {s} = {d};\n", .{ member, reg_type, i });
    }
    for (spec.aliases) |alias| {
        var found: ?usize = null;
        for (regclass.members, 0..) |member, i| {
            if (std.mem.eql(u8, member, alias.target)) {
                found = i;
                break;
            }
        }
        if (found) |index| {
            try out.print("    pub const @\"{s}\": {s} = {d};\n", .{ alias.name, reg_type, index });
        }
    }
    try out.print("}};\n\n", .{});
}

pub fn emitTypes(out: *Out, program: *const analyze.Program) EmitError!void {
    const spec = program.spec;
    try out.print("pub const Reg = u5;\npub const FReg = u5;\n\n", .{});

    if (spec.enums.len == 0) {
        try out.print("pub const Condition = enum(u8) {{\n    none = 0,\n}};\n\n", .{});
    } else {
        const cond = spec.enums[0];
        try out.print("pub const Condition = enum(u8) {{\n", .{});
        for (cond.members, 0..) |member, i| {
            try out.print("    {s} = {d},\n", .{ member, i });
        }
        try out.print("}};\n\n", .{});
    }

    try emitRegTable(out, spec, 0, "Regs", "Reg");

    var float_class: ?usize = null;
    for (spec.regclasses, 0..) |regclass, i| {
        if (i == 0) continue;
        if (std.mem.eql(u8, regclass.name, "fpr32") or std.mem.eql(u8, regclass.name, "fpr64")) {
            float_class = i;
            break;
        }
    }
    if (float_class) |index| {
        try emitRegTable(out, spec, index, "FRegs", "FReg");
    }

    try out.print(
        \\pub fn patchWord(enc: *Encoder, offset: usize, word: u32) void {{
        \\    std.mem.writeInt(u32, enc.code.items[offset..][0..4], word, .little);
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
    , .{});
}

fn collectFields(info: *const analyze.InstInfo, operand_index: u8, buffer: *[8]analyze.RiscvField) []const analyze.RiscvField {
    const form = info.riscv.?;
    var count: usize = 0;
    for (form.fields) |field| {
        if (field.operand != operand_index) continue;
        if (count >= buffer.len) break;
        buffer[count] = field;
        count += 1;
    }
    return buffer[0..count];
}

fn operandTotalBits(fields: []const analyze.RiscvField) u8 {
    var total: u8 = 0;
    for (fields) |field| {
        const end: u8 = field.src_lsb + field.src_width;
        if (end > total) total = end;
    }
    return total;
}

fn emitImmFieldExpr(out: *Out, operand: analyze.Operand, fields: []const analyze.RiscvField) EmitError!void {
    const total = operandTotalBits(fields);
    const scale = fields[0].scale;
    const name = operand.name;
    if (operand.ty.signed) {
        try out.print("const __v_{s}: i64 = @intCast({s});\n", .{ name, name });
        if (scale > 1) {
            try out.print("if (@rem(__v_{s}, {d}) != 0) return error.InvalidImmediate;\n", .{ name, scale });
            try out.print("const __q_{s}: i64 = @divTrunc(__v_{s}, {d});\n", .{ name, name, scale });
        } else {
            try out.print("const __q_{s}: i64 = __v_{s};\n", .{ name, name });
        }
        const min_value: i128 = -(@as(i128, 1) << @intCast(total - 1));
        const max_value: i128 = (@as(i128, 1) << @intCast(total - 1)) - 1;
        try out.print("if (__q_{s} < {d} or __q_{s} > {d}) return error.InvalidImmediate;\n", .{ name, min_value, name, max_value });
        try out.print("const __bits_{s}: u64 = @bitCast(__q_{s});\n", .{ name, name });
    } else {
        try out.print("const __v_{s}: u64 = @intCast({s});\n", .{ name, name });
        if (scale > 1) {
            try out.print("if (__v_{s} % {d} != 0) return error.InvalidImmediate;\n", .{ name, scale });
            try out.print("const __q_{s}: u64 = __v_{s} / {d};\n", .{ name, name, scale });
        } else {
            try out.print("const __q_{s}: u64 = __v_{s};\n", .{ name, name });
        }
        if (total < 64) {
            const max_value: u128 = (@as(u128, 1) << @intCast(total)) - 1;
            try out.print("if (__q_{s} > 0x{x}) return error.InvalidImmediate;\n", .{ name, max_value });
        }
        try out.print("const __bits_{s}: u64 = __q_{s};\n", .{ name, name });
    }
    for (fields) |field| {
        const mask: u32 = if (field.width == 32)
            0xFFFFFFFF
        else
            (@as(u32, 1) << @intCast(field.width)) - 1;
        try out.print("word |= (@as(u32, @truncate(__bits_{s} >> {d})) & 0x{x}) << {d};\n", .{
            name,
            field.src_lsb,
            mask,
            field.lsb,
        });
    }
}

fn emitFieldExpr(out: *Out, operand: analyze.Operand, fields: []const analyze.RiscvField) EmitError!void {
    switch (operand.ty.kind) {
        .reg => {
            for (fields) |field| {
                const mask: u32 = if (field.width == 32)
                    0xFFFFFFFF
                else
                    (@as(u32, 1) << @intCast(field.width)) - 1;
                try out.print("word |= (@as(u32, @intCast({s})) & 0x{x}) << {d};\n", .{
                    operand.name,
                    mask,
                    field.lsb,
                });
            }
        },
        .cond => {
            for (fields) |field| {
                const mask: u32 = if (field.width == 32)
                    0xFFFFFFFF
                else
                    (@as(u32, 1) << @intCast(field.width)) - 1;
                try out.print("word |= (@as(u32, @intCast(@intFromEnum({s}))) & 0x{x}) << {d};\n", .{
                    operand.name,
                    mask,
                    field.lsb,
                });
            }
        },
        .imm => try emitImmFieldExpr(out, operand, fields),
        .mem => return error.InvalidField,
    }
}

pub fn emitEncoders(out: *Out, program: *const analyze.Program) EmitError!void {
    for (program.insts) |*info| {
        const inst_ast = info.ast_inst;
        try out.print("pub fn encode_{s}(enc: *Encoder", .{inst_ast.name});
        for (info.operands) |operand| {
            const param_type = operandParamType(operand);
            if (param_type.len == 0) return error.InvalidField;
            try out.print(", {s}: {s}", .{ operand.name, param_type });
        }
        try out.print(") Error!void {{\n", .{});
        const form = info.riscv.?;
        if (form.fields.len == 0) {
            try out.print("const word: u32 = 0x{x:0>8};\n", .{form.fixed});
        } else {
            try out.print("var word: u32 = 0x{x:0>8};\n", .{form.fixed});
        }
        for (info.operands, 0..) |operand, i| {
            var field_buffer: [8]analyze.RiscvField = undefined;
            const fields = collectFields(info, @intCast(i), &field_buffer);
            if (fields.len == 0) continue;
            try emitFieldExpr(out, operand, fields);
        }
        try out.print(
            \\try enc.byte(@truncate(word));
            \\try enc.byte(@truncate(word >> 8));
            \\try enc.byte(@truncate(word >> 16));
            \\try enc.byte(@truncate(word >> 24));
            \\}}
            \\
            \\
        , .{});
    }
}

pub fn emitDecoder(out: *Out, program: *const analyze.Program) EmitError!void {
    try out.print(
        \\const RiscvDecField = struct {{
        \\    operand: u8,
        \\    lsb: u6,
        \\    width: u6,
        \\    src_lsb: u8,
        \\    src_width: u8,
        \\    scale: u16,
        \\}};
        \\
        \\const RiscvDecInsn = struct {{
        \\    inst: InstId,
        \\    fixed: u32,
        \\    mask: u32,
        \\    fields: []const RiscvDecField,
        \\}};
        \\
        \\const riscv_dec_insns = [_]RiscvDecInsn{{
        \\
    , .{});
    for (program.insts) |*info| {
        const inst_ast = info.ast_inst;
        const form = info.riscv.?;
        try out.print("    .{{ .inst = .{s}, .fixed = 0x{x:0>8}, .mask = 0x{x:0>8}, .fields = &.{{", .{
            inst_ast.name,
            form.fixed,
            form.mask,
        });
        for (form.fields, 0..) |field, i| {
            if (i != 0) try out.print(",", .{});
            try out.print(" .{{ .operand = {d}, .lsb = {d}, .width = {d}, .src_lsb = {d}, .src_width = {d}, .scale = {d} }}", .{
                field.operand,
                field.lsb,
                field.width,
                field.src_lsb,
                field.src_width,
                field.scale,
            });
        }
        try out.print(" }} }},\n", .{});
    }
    try out.print(
        \\}};
        \\
        \\fn signExtendBits(raw: u64, width: u8) i64 {{
        \\    const shift: u6 = @intCast(64 - @as(u8, width));
        \\    const wide: u64 = raw << shift;
        \\    const signed: i64 = @bitCast(wide);
        \\    return signed >> shift;
        \\}}
        \\
        \\pub fn decode(bytes: []const u8) ?Decoded {{
        \\    if (bytes.len < 4) return null;
        \\    const word: u32 = @as(u32, bytes[0]) | (@as(u32, bytes[1]) << 8) | (@as(u32, bytes[2]) << 16) | (@as(u32, bytes[3]) << 24);
        \\    for (riscv_dec_insns) |insn| {{
        \\        if ((word & insn.mask) != insn.fixed) continue;
        \\        const desc = &insts[@intFromEnum(insn.inst)];
        \\        var decoded = Decoded{{
        \\            .inst = insn.inst,
        \\            .name = desc.name,
        \\            .length = 4,
        \\            .operand_count = desc.operand_count,
        \\        }};
        \\        var accumulators: [8]u64 = @splat(0);
        \\        var bit_widths: [8]u8 = @splat(0);
        \\        var scales: [8]u16 = @splat(1);
        \\        var seen: [8]bool = @splat(false);
        \\        var conflict = false;
        \\        for (insn.fields) |field| {{
        \\            const width_mask: u32 = if (field.width == 32) 0xFFFFFFFF else (@as(u32, 1) << @intCast(field.width)) - 1;
        \\            const raw: u32 = (word >> @intCast(field.lsb)) & width_mask;
        \\            const operand_desc = &operands[desc.operand_start + field.operand];
        \\            if (operand_desc.kind == .reg or operand_desc.kind == .cond) {{
        \\                if (seen[field.operand] and accumulators[field.operand] != raw) {{
        \\                    conflict = true;
        \\                    break;
        \\                }}
        \\                accumulators[field.operand] = raw;
        \\                seen[field.operand] = true;
        \\                bit_widths[field.operand] = @intCast(field.width);
        \\                scales[field.operand] = field.scale;
        \\            }} else {{
        \\                const end: u8 = field.src_lsb + field.src_width;
        \\                if (end > bit_widths[field.operand]) bit_widths[field.operand] = end;
        \\                accumulators[field.operand] |= @as(u64, raw) << @intCast(field.src_lsb);
        \\                seen[field.operand] = true;
        \\                scales[field.operand] = field.scale;
        \\            }}
        \\        }}
        \\        if (conflict) continue;
        \\        var i: usize = 0;
        \\        while (i < desc.operand_count) : (i += 1) {{
        \\            const operand_desc = &operands[desc.operand_start + i];
        \\            if (operand_desc.kind == .reg) {{
        \\                decoded.operands[i] = .{{ .reg = @intCast(accumulators[i]) }};
        \\            }} else if (operand_desc.kind == .cond) {{
        \\                decoded.operands[i] = .{{ .cond = @intCast(accumulators[i]) }};
        \\            }} else {{
        \\                const scale: i64 = @intCast(scales[i]);
        \\                if (operand_desc.signed) {{
        \\                    const signed_value = signExtendBits(accumulators[i], bit_widths[i]);
        \\                    decoded.operands[i] = .{{ .imm = signed_value * scale }};
        \\                }} else {{
        \\                    const scaled: u64 = accumulators[i] * @as(u64, @intCast(scales[i]));
        \\                    decoded.operands[i] = .{{ .imm = @bitCast(scaled) }};
        \\                }}
        \\            }}
        \\        }}
        \\        return decoded;
        \\    }}
        \\    return null;
        \\}}
        \\
        \\
    , .{});
}

fn operandFieldScale(info: *const analyze.InstInfo, operand_index: u8) u16 {
    var field_buffer: [8]analyze.RiscvField = undefined;
    const fields = collectFields(info, operand_index, &field_buffer);
    for (fields) |field| {
        if (field.scale > 1) return field.scale;
    }
    return 1;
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
            switch (operand.ty.kind) {
                .reg => try out.print("@as(u5, @intCast(try expectRegValue(args[{d}], 32)))", .{i}),
                .cond => try out.print("try expectCondValue(args[{d}], {d})", .{ i, spec.enums[operand.ty.enum_id].members.len }),
                .imm => {
                    const param_type = operandParamType(operand);
                    if (operand.ty.signed) {
                        const bits = operand.ty.bits;
                        const min_value: i64 = if (bits >= 64) std.math.minInt(i64) else -(@as(i64, 1) << @intCast(bits - 1));
                        const max_value: i64 = if (bits >= 64) std.math.maxInt(i64) else (@as(i64, 1) << @intCast(bits - 1)) - 1;
                        try out.print("@as({s}, @intCast(try expectImmI(args[{d}], {d}, {d})))", .{ param_type, i, min_value, max_value });
                    } else {
                        const bits = operand.ty.bits;
                        const max_value: u64 = if (bits >= 64) @intCast(std.math.maxInt(i64)) else (@as(u64, 1) << @intCast(bits)) - 1;
                        try out.print("@as({s}, @intCast(try expectImmU(args[{d}], {d})))", .{ param_type, i, max_value });
                    }
                },
                .mem => return error.InvalidField,
            }
        }
        try out.print("),\n", .{});
    }
    try out.print("    }}\n}}\n\n", .{});
    try out.print("pub fn encodeSample(inst: InstId, enc: *Encoder) Error!void {{\n    switch (inst) {{\n", .{});
    for (program.insts) |*info| {
        try out.print("        .{s} => try encode_{s}(enc", .{ info.ast_inst.name, info.ast_inst.name });
        for (info.operands, 0..) |operand, i| {
            try out.print(", ", .{});
            switch (operand.ty.kind) {
                .reg => try out.print("{d}", .{3 + (i % 5)}),
                .cond => {
                    const enum_decl = spec.enums[operand.ty.enum_id];
                    const member = if (enum_decl.members.len > 1) enum_decl.members[1] else enum_decl.members[0];
                    try out.print(".{s}", .{member});
                },
                .imm => {
                    const sample_value: u32 = operandFieldScale(info, @intCast(i));
                    try out.print("{d}", .{sample_value});
                },
                .mem => return error.InvalidField,
            }
        }
        try out.print("),\n", .{});
    }
    try out.print("    }}\n}}\n\n", .{});
}
