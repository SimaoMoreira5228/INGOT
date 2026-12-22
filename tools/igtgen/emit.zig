const std = @import("std");
const ast = @import("ast.zig");
const analyze = @import("analyze.zig");
const out_mod = @import("out.zig");
const emit_x86 = @import("emit_x86.zig");
const emit_aarch64 = @import("emit_aarch64.zig");
const emit_riscv64 = @import("emit_riscv64.zig");
const emit_x86_asm = @import("emit_x86_asm.zig");
const emit_aarch64_asm = @import("emit_aarch64_asm.zig");
const emit_riscv64_asm = @import("emit_riscv64_asm.zig");

const Out = out_mod.Out;
const EmitError = out_mod.EmitError;

pub fn generate(alloc: std.mem.Allocator, program: *const analyze.Program) EmitError![]const u8 {
    var out = Out{ .alloc = alloc };
    try emitPreamble(&out, program);
    switch (program.spec.kind) {
        .x86_64 => try emit_x86.emitTypes(&out, program),
        .aarch64 => try emit_aarch64.emitTypes(&out, program),
        .riscv64 => try emit_riscv64.emitTypes(&out, program),
    }
    try emitRegClasses(&out, program);
    try emitEnums(&out, program);
    try emitAliases(&out, program);
    try emitAddrModes(&out, program);
    try emitVecUnits(&out, program);
    try emitInstTables(&out, program);
    try emitPatternTables(&out, program);
    try emitPatternApi(&out);
    try emitDecoderTypes(&out, program.spec.kind);
    try emitDecodedHelpers(&out);
    switch (program.spec.kind) {
        .x86_64 => {
            try emit_x86.emitEncoders(&out, program);
            try emit_x86.emitGenericEncoder(&out, program);
            try emit_x86.emitDecoder(&out, program);
            try emit_x86_asm.emit(&out, program);
        },
        .aarch64 => {
            try emit_aarch64.emitEncoders(&out, program);
            try emit_aarch64.emitGenericEncoder(&out, program);
            try emit_aarch64.emitDecoder(&out, program);
            try emit_aarch64_asm.emit(&out, program);
        },
        .riscv64 => {
            try emit_riscv64.emitEncoders(&out, program);
            try emit_riscv64.emitGenericEncoder(&out, program);
            try emit_riscv64.emitDecoder(&out, program);
            try emit_riscv64_asm.emit(&out, program);
        },
    }
    try emitDisassemble(&out, program);
    return out.finish();
}

fn emitPreamble(out: *Out, program: *const analyze.Program) EmitError!void {
    try out.print(
        \\const std = @import("std");
        \\
        \\pub const target_name = "{s}";
        \\
        \\pub const Error = error{{
        \\    InvalidRegister,
        \\    InvalidImmediate,
        \\    UnsupportedScale,
        \\    InvalidOperand,
        \\}} || std.mem.Allocator.Error;
        \\
        \\pub const Encoder = struct {{
        \\    gpa: std.mem.Allocator,
        \\    code: std.ArrayList(u8) = .empty,
        \\
        \\    pub fn init(gpa: std.mem.Allocator) Encoder {{
        \\        return .{{ .gpa = gpa }};
        \\    }}
        \\
        \\    pub fn deinit(self: *Encoder) void {{
        \\        self.code.deinit(self.gpa);
        \\    }}
        \\
        \\    pub fn len(self: *const Encoder) usize {{
        \\        return self.code.items.len;
        \\    }}
        \\
        \\    pub fn byte(self: *Encoder, value: u8) Error!void {{
        \\        try self.code.append(self.gpa, value);
        \\    }}
        \\}};
        \\
        \\
    , .{program.spec.target_name});
}

fn emitStringSlice(out: *Out, names: []const []const u8) EmitError!void {
    try out.print("&.{{", .{});
    for (names, 0..) |name, i| {
        if (i != 0) try out.print(", ", .{});
        try out.print("\"{s}\"", .{name});
    }
    try out.print("}}", .{});
}

fn emitRegClasses(out: *Out, program: *const analyze.Program) EmitError!void {
    try out.print(
        \\pub const RegClassInfo = struct {{
        \\    name: []const u8,
        \\    members: []const []const u8,
        \\    caller: []const []const u8,
        \\    callee: []const []const u8,
        \\}};
        \\
        \\pub const regclasses = [_]RegClassInfo{{
        \\
    , .{});
    for (program.spec.regclasses) |regclass| {
        try out.print("    .{{ .name = \"{s}\", .members = ", .{regclass.name});
        try emitStringSlice(out, regclass.members);
        try out.print(", .caller = ", .{});
        try emitStringSlice(out, regclass.caller);
        try out.print(", .callee = ", .{});
        try emitStringSlice(out, regclass.callee);
        try out.print(" }},\n", .{});
    }
    try out.print("}};\n\n", .{});
}

fn emitEnums(out: *Out, program: *const analyze.Program) EmitError!void {
    try out.print(
        \\pub const EnumInfo = struct {{
        \\    name: []const u8,
        \\    members: []const []const u8,
        \\}};
        \\
        \\pub const enums = [_]EnumInfo{{
        \\
    , .{});
    for (program.spec.enums) |enum_decl| {
        try out.print("    .{{ .name = \"{s}\", .members = ", .{enum_decl.name});
        try emitStringSlice(out, enum_decl.members);
        try out.print(" }},\n", .{});
    }
    try out.print("}};\n\n", .{});
}

fn emitAliases(out: *Out, program: *const analyze.Program) EmitError!void {
    try out.print(
        \\pub const AliasInfo = struct {{
        \\    name: []const u8,
        \\    target: []const u8,
        \\}};
        \\
        \\pub const aliases = [_]AliasInfo{{
        \\
    , .{});
    for (program.spec.aliases) |alias| {
        try out.print("    .{{ .name = \"{s}\", .target = \"{s}\" }},\n", .{ alias.name, alias.target });
    }
    try out.print("}};\n\n", .{});
}

fn emitAddrModes(out: *Out, program: *const analyze.Program) EmitError!void {
    try out.print(
        \\pub const AddrFieldInfo = struct {{
        \\    name: []const u8,
        \\    type_name: []const u8,
        \\    is_list: bool,
        \\    values: []const i64,
        \\    optional: bool,
        \\}};
        \\
        \\pub const AddrModeInfo = struct {{
        \\    name: []const u8,
        \\    fields: []const AddrFieldInfo,
        \\}};
        \\
        \\pub const addrmodes = [_]AddrModeInfo{{
        \\
    , .{});
    for (program.spec.addrmodes) |addrmode| {
        try out.print("    .{{ .name = \"{s}\", .fields = &.{{", .{addrmode.name});
        for (addrmode.fields, 0..) |field, i| {
            if (i != 0) try out.print(",", .{});
            try out.print(" .{{ .name = \"{s}\", .type_name = \"{s}\", .is_list = {}, .values = &.{{", .{
                field.name,
                field.type_name,
                field.is_list,
            });
            if (field.is_list) {
                for (field.list_values, 0..) |value, vi| {
                    if (vi != 0) try out.print(", ", .{});
                    try out.print("{d}", .{value});
                }
            }
            try out.print(" }}, .optional = {} }}", .{field.optional});
        }
        try out.print(" }} }},\n", .{});
    }
    try out.print("}};\n\n", .{});
}

fn emitVecLanes(out: *Out, lanes: []const ast.VecLane) EmitError!void {
    try out.print("&.{{", .{});
    for (lanes, 0..) |lane, i| {
        if (i != 0) try out.print(", ", .{});
        const kind = if (lane.kind == .int) "int" else "float";
        try out.print(".{{ .elem_kind = .{s}, .bits = {d} }}", .{ kind, lane.bits });
    }
    try out.print("}}", .{});
}

fn emitVecUnits(out: *Out, program: *const analyze.Program) EmitError!void {
    try out.print(
        \\pub const VecElemKind = enum {{ int, float }};
        \\
        \\pub const VecLaneDesc = struct {{
        \\    elem_kind: VecElemKind,
        \\    bits: u16,
        \\}};
        \\
        \\pub const VecOpDesc = struct {{
        \\    name: []const u8,
        \\    lanes: []const VecLaneDesc,
        \\    cost: u16,
        \\}};
        \\
        \\pub const VecUnitDesc = struct {{
        \\    name: []const u8,
        \\    lanes: []const VecLaneDesc,
        \\    total_widths: []const u16,
        \\    partial: bool,
        \\    ops: []const VecOpDesc,
        \\}};
        \\
        \\pub const vecunits = [_]VecUnitDesc{{
        \\
    , .{});
    for (program.spec.vecunits) |unit| {
        try out.print("    .{{ .name = \"{s}\", .lanes = ", .{unit.name});
        try emitVecLanes(out, unit.lanes);
        try out.print(", .total_widths = &.{{", .{});
        for (unit.widths, 0..) |width, i| {
            if (i != 0) try out.print(", ", .{});
            try out.print("{d}", .{width});
        }
        try out.print(" }}, .partial = {}, .ops = &.{{", .{unit.partial});
        for (unit.ops, 0..) |op, i| {
            if (i != 0) try out.print(",", .{});
            try out.print(" .{{ .name = \"{s}\", .lanes = ", .{op.name});
            try emitVecLanes(out, op.lanes);
            try out.print(", .cost = {d} }}", .{op.cost});
        }
        try out.print(" }} }},\n", .{});
    }
    try out.print(
        \\}};
        \\
        \\pub fn findVecUnit(name: []const u8) ?*const VecUnitDesc {{
        \\    for (&vecunits) |*unit| {{
        \\        if (std.mem.eql(u8, unit.name, name)) return unit;
        \\    }}
        \\    return null;
        \\}}
        \\
        \\fn vecLaneListHas(lanes: []const VecLaneDesc, elem_kind: VecElemKind, bits: u16) bool {{
        \\    for (lanes) |lane| {{
        \\        if (lane.elem_kind == elem_kind and lane.bits == bits) return true;
        \\    }}
        \\    return false;
        \\}}
        \\
        \\pub fn vecUnitHasLane(unit: *const VecUnitDesc, elem_kind: VecElemKind, bits: u16) bool {{
        \\    return vecLaneListHas(unit.lanes, elem_kind, bits);
        \\}}
        \\
        \\pub fn vecUnitHasTotalWidth(unit: *const VecUnitDesc, bits: u16) bool {{
        \\    for (unit.total_widths) |width| {{
        \\        if (width == bits) return true;
        \\    }}
        \\    return false;
        \\}}
        \\
        \\pub fn vecUnitSupports(unit: *const VecUnitDesc, op_name: []const u8, elem_kind: VecElemKind, bits: u16) bool {{
        \\    for (unit.ops) |op| {{
        \\        if (!std.mem.eql(u8, op.name, op_name)) continue;
        \\        return vecLaneListHas(op.lanes, elem_kind, bits);
        \\    }}
        \\    return false;
        \\}}
        \\
        \\pub fn vecUnitCost(unit: *const VecUnitDesc, op_name: []const u8, elem_kind: VecElemKind, bits: u16) ?u16 {{
        \\    for (unit.ops) |op| {{
        \\        if (!std.mem.eql(u8, op.name, op_name)) continue;
        \\        if (!vecLaneListHas(op.lanes, elem_kind, bits)) return null;
        \\        return op.cost;
        \\    }}
        \\    return null;
        \\}}
        \\
        \\
    , .{});
}

fn addrmodeBaseClassId(program: *const analyze.Program, addrmode_id: u8) u8 {
    const addrmode = program.spec.addrmodes[addrmode_id];
    for (addrmode.fields) |field| {
        if (!std.mem.eql(u8, field.name, "base")) continue;
        for (program.spec.regclasses, 0..) |regclass, i| {
            if (std.mem.eql(u8, regclass.name, field.type_name)) return @intCast(i);
        }
    }
    return 255;
}

fn emitInstTables(out: *Out, program: *const analyze.Program) EmitError!void {
    try out.print(
        \\pub const OperandKind = enum {{ reg, cond, imm, mem }};
        \\
        \\pub const OperandDesc = struct {{
        \\    name: []const u8,
        \\    type_name: []const u8,
        \\    kind: OperandKind,
        \\    class_id: u8,
        \\    enum_id: u8,
        \\    addrmode_id: u8,
        \\    bits: u16,
        \\    signed: bool,
        \\    tied_alias: ?[]const u8,
        \\    optional: bool,
        \\}};
        \\
        \\pub const FlagsDesc = struct {{
        \\    writes: []const []const u8 = &.{{}},
        \\    reads: []const []const u8 = &.{{}},
        \\    clobbers: []const []const u8 = &.{{}},
        \\}};
        \\
        \\pub const SchedDesc = struct {{
        \\    unit: []const u8 = "",
        \\    latency: u16 = 0,
        \\}};
        \\
        \\pub const InstDesc = struct {{
        \\    id: InstId,
        \\    name: []const u8,
        \\    operand_start: u16,
        \\    operand_count: u8,
        \\    flags: FlagsDesc,
        \\    sched: SchedDesc,
        \\    pattern_index: u16,
        \\}};
        \\
        \\pub const InstId = enum(u16) {{
        \\
    , .{});
    for (program.insts, 0..) |info, i| {
        try out.print("    {s} = {d},\n", .{ info.ast_inst.name, i });
    }
    try out.print(
        \\}};
        \\
        \\pub const inst_index = struct {{
        \\
    , .{});
    for (program.insts, 0..) |info, i| {
        try out.print("    pub const {s}: u16 = {d};\n", .{ info.ast_inst.name, i });
    }
    try out.print("}};\n\npub const operands = [_]OperandDesc{{\n", .{});
    var operand_start: usize = 0;
    for (program.insts) |info| {
        for (info.operands) |operand| {
            const kind_name = switch (operand.ty.kind) {
                .reg => "reg",
                .cond => "cond",
                .imm => "imm",
                .mem => "mem",
            };
            var class_id: u8 = 255;
            if (operand.ty.kind == .reg) class_id = operand.ty.class_id;
            if (operand.ty.kind == .mem) class_id = addrmodeBaseClassId(program, operand.ty.addrmode_id);
            try out.print(
                "    .{{ .name = \"{s}\", .type_name = \"{s}\", .kind = .{s}, .class_id = {d}, .enum_id = {d}, .addrmode_id = {d}, .bits = {d}, .signed = {}, .tied_alias = ",
                .{
                    operand.name,
                    operand.type_name,
                    kind_name,
                    class_id,
                    operand.ty.enum_id,
                    operand.ty.addrmode_id,
                    operand.ty.bits,
                    operand.ty.signed,
                },
            );
            if (operand.tied_alias) |alias| {
                try out.print("\"{s}\"", .{alias});
            } else {
                try out.print("null", .{});
            }
            try out.print(", .optional = {} }},\n", .{operand.optional});
        }
        operand_start += info.operands.len;
    }
    try out.print("}};\n\npub const insts = [_]InstDesc{{\n", .{});
    operand_start = 0;
    var pattern_index: u16 = 0;
    for (program.insts) |info| {
        const inst_ast = info.ast_inst;
        try out.print("    .{{ .id = .{s}, .name = \"{s}\", .operand_start = {d}, .operand_count = {d}, .flags = .{{", .{
            inst_ast.name,
            inst_ast.name,
            operand_start,
            info.operands.len,
        });
        if (inst_ast.flags) |flags| {
            try out.print(" .writes = ", .{});
            try emitStringSlice(out, flags.writes);
            try out.print(", .reads = ", .{});
            try emitStringSlice(out, flags.reads);
            try out.print(", .clobbers = ", .{});
            try emitStringSlice(out, flags.clobbers);
        }
        try out.print(" }}, .sched = ", .{});
        if (inst_ast.sched) |sched| {
            try out.print(".{{ .unit = \"{s}\", .latency = {d} }}", .{ sched.unit, sched.latency });
        } else {
            try out.print(".{{}}", .{});
        }
        if (inst_ast.pattern != null) {
            try out.print(", .pattern_index = {d} }},\n", .{pattern_index});
            pattern_index += 1;
        } else {
            try out.print(", .pattern_index = 65535 }},\n", .{});
        }
        operand_start += info.operands.len;
    }
    try out.print("}};\n\npub const inst_count: usize = {d};\n\npub fn instDesc(id: InstId) *const InstDesc {{\n    return &insts[@intFromEnum(id)];\n}}\n\npub fn findInst(name: []const u8) ?InstId {{\n    for (insts) |desc| {{\n        if (std.mem.eql(u8, desc.name, name)) return desc.id;\n    }}\n    return null;\n}}\n\n", .{program.insts.len});
}

fn emitPatternTables(out: *Out, program: *const analyze.Program) EmitError!void {
    try out.print(
        \\pub const PatKind = enum {{ op, leaf, int }};
        \\
        \\pub const PatNode = struct {{
        \\    kind: PatKind,
        \\    op: []const u8 = "",
        \\    child_start: u16 = 0,
        \\    child_count: u8 = 0,
        \\    operand_index: u8 = 255,
        \\    value: i64 = 0,
        \\}};
        \\
        \\pub const pattern_nodes = [_]PatNode{{
        \\
    , .{});
    for (program.pattern_nodes) |node| {
        switch (node.kind) {
            .op => try out.print("    .{{ .kind = .op, .op = \"{s}\", .child_start = {d}, .child_count = {d} }},\n", .{
                node.text,
                node.child_start,
                node.child_count,
            }),
            .leaf => try out.print("    .{{ .kind = .leaf, .op = \"{s}\", .operand_index = {d} }},\n", .{
                node.text,
                node.operand_index,
            }),
            .int => try out.print("    .{{ .kind = .int, .value = {d} }},\n", .{node.int_value}),
        }
    }
    try out.print("}};\n\npub const pattern_children = [_]u16{{", .{});
    for (program.pattern_children, 0..) |child, i| {
        if (i != 0) try out.print(", ", .{});
        try out.print("{d}", .{child});
    }
    try out.print(" }};\n\npub const PatternDesc = struct {{\n    inst: InstId,\n    root: u16,\n    cost: u16,\n}};\n\npub const patterns = [_]PatternDesc{{\n", .{});
    var pattern_cursor: usize = 0;
    for (program.insts, 0..) |info, inst_i| {
        if (info.ast_inst.pattern == null) continue;
        const pat = program.patterns[pattern_cursor];
        const cost: u16 = if (info.ast_inst.sched) |sched| sched.latency else 1;
        try out.print("    .{{ .inst = .{s}, .root = {d}, .cost = {d} }},\n", .{
            info.ast_inst.name,
            pat.root_node,
            cost,
        });
        pattern_cursor += 1;
        _ = inst_i;
    }
    try out.print("}};\n\n", .{});
}

fn emitPatternApi(out: *Out) EmitError!void {
    try out.print(
        \\pub const Query = union(enum) {{
        \\    op: OpQuery,
        \\    int: i64,
        \\}};
        \\
        \\pub const OpQuery = struct {{
        \\    name: []const u8,
        \\    args: []const Query,
        \\}};
        \\
        \\pub const Match = struct {{
        \\    inst: InstId,
        \\    pattern_index: u16,
        \\    cost: u16,
        \\}};
        \\
        \\fn matchNode(node_index: u16, tree: *const Query) bool {{
        \\    const node = pattern_nodes[node_index];
        \\    switch (node.kind) {{
        \\        .leaf => return true,
        \\        .int => {{
        \\            const value = switch (tree.*) {{
        \\                .int => |v| v,
        \\                else => return false,
        \\            }};
        \\            return value == node.value;
        \\        }},
        \\        .op => {{
        \\            const query = switch (tree.*) {{
        \\                .op => |q| q,
        \\                else => return false,
        \\            }};
        \\            if (!std.mem.eql(u8, query.name, node.op)) return false;
        \\            if (query.args.len != node.child_count) return false;
        \\            var i: usize = 0;
        \\            while (i < node.child_count) : (i += 1) {{
        \\                if (!matchNode(pattern_children[node.child_start + i], &query.args[i])) return false;
        \\            }}
        \\            return true;
        \\        }},
        \\    }}
        \\}}
        \\
        \\pub fn matchTree(out: []Match, tree: *const Query) usize {{
        \\    var count: usize = 0;
        \\    for (patterns, 0..) |pat, i| {{
        \\        if (count >= out.len) break;
        \\        if (matchNode(pat.root, tree)) {{
        \\            out[count] = .{{ .inst = pat.inst, .pattern_index = @intCast(i), .cost = pat.cost }};
        \\            count += 1;
        \\        }}
        \\    }}
        \\    return count;
        \\}}
        \\
        \\pub fn matchOp(out: []Match, op_name: []const u8, arity: usize) usize {{
        \\    var count: usize = 0;
        \\    for (patterns, 0..) |pat, i| {{
        \\        if (count >= out.len) break;
        \\        const node = pattern_nodes[pat.root];
        \\        if (node.kind != .op) continue;
        \\        if (!std.mem.eql(u8, node.op, op_name)) continue;
        \\        if (node.child_count != arity) continue;
        \\        out[count] = .{{ .inst = pat.inst, .pattern_index = @intCast(i), .cost = pat.cost }};
        \\        count += 1;
        \\    }}
        \\    return count;
        \\}}
        \\
        \\pub fn findPatternForInst(id: InstId) ?usize {{
        \\    const desc = instDesc(id);
        \\    if (desc.pattern_index == 65535) return null;
        \\    return desc.pattern_index;
        \\}}
        \\
        \\
    , .{});
}

fn emitDecoderTypes(out: *Out, kind: ast.TargetKind) EmitError!void {
    try out.print("pub const DecodedOperand = union(enum) {{\n    reg: u8,\n    imm: i64,\n    cond: u8,\n", .{});
    if (kind == .x86_64) try out.print("    mem: AddrMode,\n", .{});
    try out.print(
        \\}};
        \\
        \\pub const Decoded = struct {{
        \\    inst: InstId,
        \\    name: []const u8,
        \\    length: usize,
        \\    operands: [8]DecodedOperand = undefined,
        \\    operand_count: u8,
        \\}};
        \\
        \\
    , .{});
}

fn emitDecodedHelpers(out: *Out) EmitError!void {
    try out.print(
        \\fn expectRegValue(op: DecodedOperand, limit: u8) Error!u8 {{
        \\    const value = switch (op) {{
        \\        .reg => |r| r,
        \\        else => return error.InvalidOperand,
        \\    }};
        \\    if (value >= limit) return error.InvalidRegister;
        \\    return value;
        \\}}
        \\
        \\fn expectCondValue(op: DecodedOperand, limit: u8) Error!Condition {{
        \\    const value = switch (op) {{
        \\        .cond => |c| c,
        \\        else => return error.InvalidOperand,
        \\    }};
        \\    if (value >= limit) return error.InvalidOperand;
        \\    return @enumFromInt(value);
        \\}}
        \\
        \\fn expectImmI(op: DecodedOperand, min: i64, max: i64) Error!i64 {{
        \\    const value = switch (op) {{
        \\        .imm => |v| v,
        \\        else => return error.InvalidOperand,
        \\    }};
        \\    if (value < min or value > max) return error.InvalidImmediate;
        \\    return value;
        \\}}
        \\
        \\fn expectImmU(op: DecodedOperand, max: u64) Error!u64 {{
        \\    const value = switch (op) {{
        \\        .imm => |v| v,
        \\        else => return error.InvalidOperand,
        \\    }};
        \\    if (value < 0) return error.InvalidImmediate;
        \\    const unsigned: u64 = @intCast(value);
        \\    if (unsigned > max) return error.InvalidImmediate;
        \\    return unsigned;
        \\}}
        \\
        \\
    , .{});
}

fn emitDisassemble(out: *Out, program: *const analyze.Program) EmitError!void {
    try out.print(
        \\fn registerName(class_id: u8, index: u8) []const u8 {{
        \\    if (class_id >= regclasses.len) return "?";
        \\    const members = regclasses[class_id].members;
        \\    if (index >= members.len) return "?";
        \\    return members[index];
        \\}}
        \\
        \\fn conditionName(value: u8) []const u8 {{
        \\    return switch (value) {{
        \\
    , .{});
    if (program.spec.enums.len > 0) {
        const cond_enum = program.spec.enums[0];
        for (cond_enum.members, 0..) |member, i| {
            try out.print("        {d} => \"{s}\",\n", .{ i, member });
        }
    }
    try out.print(
        \\        else => "?",
        \\    }};
        \\}}
        \\
        \\pub fn disassemble(alloc: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error!?[]u8 {{
        \\    const dec = decode(bytes) orelse return null;
        \\    var out: std.ArrayList(u8) = .empty;
        \\    errdefer out.deinit(alloc);
        \\    try appendAsm(&out, alloc, dec);
        \\    return try out.toOwnedSlice(alloc);
        \\}}
        \\
        \\
    , .{});
}
