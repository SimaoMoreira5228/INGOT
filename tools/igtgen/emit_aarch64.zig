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

pub fn emitTypes(out: *Out, program: *const analyze.Program) EmitError!void {
    const spec = program.spec;
    try out.print("pub const Reg = u5;\npub const FReg = u5;\n\n", .{});
    if (spec.enums.len == 0) return error.InvalidField;
    const cond = spec.enums[0];
    try out.print("pub const Condition = enum(u8) {{\n", .{});
    for (cond.members, 0..) |member, i| {
        try out.print("    {s} = {d},\n", .{ member, i });
    }
    try out.print("}};\n\npub const Regs = struct {{\n", .{});
    const gpr = spec.regclasses[0];
    for (gpr.members, 0..) |member, i| {
        try out.print("    pub const {s}: Reg = {d};\n", .{ member, i });
    }
    for (spec.aliases) |alias| {
        var found: ?usize = null;
        for (gpr.members, 0..) |member, i| {
            if (std.mem.eql(u8, member, alias.target)) {
                found = i;
                break;
            }
        }
        if (found) |index| {
            try out.print("    pub const {s}: Reg = {d};\n", .{ alias.name, index });
        }
    }
    try out.print("}};\n\n", .{});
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
        \\pub fn invertCondition(cond: Condition) Condition {{
        \\    return @enumFromInt(@intFromEnum(cond) ^ 1);
        \\}}
        \\
        \\
        \\
    , .{});
}

fn emitFieldExpr(out: *Out, operand: analyze.Operand, field: analyze.A64Field) EmitError!void {
    const lsb: u32 = field.lsb;
    const width: u32 = field.width;
    const mask: u64 = if (width == 32) 0xFFFFFFFF else (@as(u64, 1) << @intCast(width)) - 1;
    switch (operand.ty.kind) {
        .reg => {
            try out.print("word |= (@as(u32, @intCast({s})) & 0x{x}) << {d};\n", .{ operand.name, mask, lsb });
        },
        .cond => {
            try out.print("word |= (@as(u32, @intCast(@intFromEnum({s}))) & 0x{x}) << {d};\n", .{ operand.name, mask, lsb });
        },
        .imm => {
            if (operand.ty.signed) {
                try out.print("const __v_{s}: i64 = @intCast({s});\n", .{ operand.name, operand.name });
                if (field.scale > 1) {
                    try out.print("if (@rem(__v_{s}, {d}) != 0) return error.InvalidImmediate;\n", .{ operand.name, field.scale });
                    try out.print("const __q_{s}: i64 = @divTrunc(__v_{s}, {d});\n", .{ operand.name, operand.name, field.scale });
                } else {
                    try out.print("const __q_{s}: i64 = __v_{s};\n", .{ operand.name, operand.name });
                }
                const max_value: i64 = (@as(i64, 1) << @intCast(field.width - 1)) - 1;
                const min_value: i64 = -(@as(i64, 1) << @intCast(field.width - 1));
                try out.print("if (__q_{s} < {d} or __q_{s} > {d}) return error.InvalidImmediate;\n", .{ operand.name, min_value, operand.name, max_value });
                try out.print("word |= ((@as(u32, @bitCast(@as(i32, @intCast(__q_{s}))))) & 0x{x}) << {d};\n", .{ operand.name, mask, lsb });
            } else {
                try out.print("const __v_{s}: u64 = @intCast({s});\n", .{ operand.name, operand.name });
                if (field.scale > 1) {
                    try out.print("if (__v_{s} % {d} != 0) return error.InvalidImmediate;\n", .{ operand.name, field.scale });
                    try out.print("const __q_{s}: u64 = __v_{s} / {d};\n", .{ operand.name, operand.name, field.scale });
                } else {
                    try out.print("const __q_{s}: u64 = __v_{s};\n", .{ operand.name, operand.name });
                }
                try out.print("if (__q_{s} > 0x{x}) return error.InvalidImmediate;\n", .{ operand.name, mask });
                try out.print("word |= (@as(u32, @truncate(__q_{s})) & 0x{x}) << {d};\n", .{ operand.name, mask, lsb });
            }
        },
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
        var base_word: u32 = 0;
        var field_count: usize = 0;
        for (inst_ast.encode) |op| {
            switch (op) {
                .word_base => |value| base_word = value,
                .bitfield => field_count += 1,
                else => return error.InvalidField,
            }
        }
        if (field_count == 0) {
            try out.print("const word: u32 = 0x{x:0>8};\n", .{base_word});
        } else {
            try out.print("var word: u32 = 0x{x:0>8};\n", .{base_word});
        }
        const form = info.a64.?;
        for (form.fields) |field| {
            const operand = info.operands[field.operand];
            try emitFieldExpr(out, operand, field);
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
        \\const A64DecField = struct {{
        \\    operand: u8,
        \\    lsb: u6,
        \\    width: u6,
        \\    scale: u16,
        \\    signed: bool,
        \\}};
        \\
        \\const A64DecInsn = struct {{
        \\    inst: InstId,
        \\    fixed: u32,
        \\    mask: u32,
        \\    fields: []const A64DecField,
        \\}};
        \\
        \\const a64_dec_insns = [_]A64DecInsn{{
        \\
    , .{});
    for (program.insts) |*info| {
        const inst_ast = info.ast_inst;
        const form = info.a64.?;
        try out.print("    .{{ .inst = .{s}, .fixed = 0x{x:0>8}, .mask = 0x{x:0>8}, .fields = &.{{", .{
            inst_ast.name,
            form.fixed,
            form.mask,
        });
        for (form.fields, 0..) |field, i| {
            if (i != 0) try out.print(",", .{});
            const operand = info.operands[field.operand];
            try out.print(" .{{ .operand = {d}, .lsb = {d}, .width = {d}, .scale = {d}, .signed = {} }}", .{
                field.operand,
                field.lsb,
                field.width,
                field.scale,
                operand.ty.signed,
            });
        }
        try out.print(" }} }},\n", .{});
    }
    try out.print(
        \\}};
        \\
        \\fn signExtend32(raw: u32, width: u6) i64 {{
        \\    const shift: u6 = @intCast(64 - @as(u7, width));
        \\    const wide: u64 = @as(u64, raw) << shift;
        \\    const signed: i64 = @bitCast(wide);
        \\    return signed >> shift;
        \\}}
        \\
        \\pub fn decode(bytes: []const u8) ?Decoded {{
        \\    if (bytes.len < 4) return null;
        \\    const word: u32 = @as(u32, bytes[0]) | (@as(u32, bytes[1]) << 8) | (@as(u32, bytes[2]) << 16) | (@as(u32, bytes[3]) << 24);
        \\    for (a64_dec_insns) |insn| {{
        \\        if ((word & insn.mask) != insn.fixed) continue;
        \\        const desc = &insts[@intFromEnum(insn.inst)];
        \\        var decoded = Decoded{{
        \\            .inst = insn.inst,
        \\            .name = desc.name,
        \\            .length = 4,
        \\            .operand_count = desc.operand_count,
        \\        }};
        \\        for (insn.fields) |field| {{
        \\            const width_mask: u32 = if (field.width == 32) 0xFFFFFFFF else (@as(u32, 1) << @intCast(field.width)) - 1;
        \\            const raw: u32 = (word >> @intCast(field.lsb)) & width_mask;
        \\            const operand_desc = &operands[desc.operand_start + field.operand];
        \\            if (operand_desc.kind == .reg) {{
        \\                decoded.operands[field.operand] = .{{ .reg = @intCast(raw) }};
        \\            }} else if (operand_desc.kind == .cond) {{
        \\                decoded.operands[field.operand] = .{{ .cond = @intCast(raw) }};
        \\            }} else {{
        \\                const signed_value: i64 = if (field.signed) signExtend32(raw, field.width) else @intCast(raw);
        \\                decoded.operands[field.operand] = .{{ .imm = signed_value * @as(i64, field.scale) }};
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

fn a64FieldForOperand(info: *const analyze.InstInfo, operand_index: u8) analyze.A64Field {
    for (info.a64.?.fields) |field| {
        if (field.operand == operand_index) return field;
    }
    return .{ .operand = operand_index, .lsb = 0, .width = 1, .scale = 1 };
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
                    const field = a64FieldForOperand(info, @intCast(i));
                    const sample_value: u32 = if (field.scale > 1) field.scale else 1;
                    try out.print("{d}", .{sample_value});
                },
                .mem => return error.InvalidField,
            }
        }
        try out.print("),\n", .{});
    }
    try out.print("    }}\n}}\n\n", .{});
}

pub fn emitOperandFormatter(out: *Out, program: *const analyze.Program) EmitError!void {
    _ = program;
    try out.print(
        \\fn appendDecodedOperand(out: *std.ArrayList(u8), alloc: std.mem.Allocator, desc: *const OperandDesc, operand: DecodedOperand) std.mem.Allocator.Error!void {{
        \\    switch (operand) {{
        \\        .reg => |r| try out.print(alloc, "{{s}}", .{{registerName(desc.class_id, r)}}),
        \\        .imm => |v| try out.print(alloc, "{{d}}", .{{v}}),
        \\        .cond => |c| try out.print(alloc, "{{s}}", .{{conditionName(c)}}),
        \\    }}
        \\}}
        \\
        \\
    , .{});
}
