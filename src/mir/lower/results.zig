const std = @import("std");
const ir = @import("../../ir/mod.zig");
const mir = @import("../mod.zig");
const lower = @import("mod.zig");
const validate = @import("validate.zig");

const Value = ir.Value;
const Error = lower.Error;
const LowerConfig = validate.LowerConfig;
const mirTypeOf = validate.mirTypeOf;
const vregOf = lower.vregOf;
const mapOperands = lower.mapOperands;

// NOTE: each result lists the earlier ones to keep their registers apart.
pub fn appendCallResults(
    arena: std.mem.Allocator,
    insts: *std.ArrayList(mir.Inst),
    v: *const Value,
    call: mir.Inst,
    extra_vregs: []const u32,
    config: *const LowerConfig,
) Error!void {
    if (!validate.resultsFit(v.ty.elems, config) or call.dst == null) return error.Unsupported;

    var earlier: std.ArrayList(mir.VReg) = .empty;
    try earlier.append(arena, call.dst.?);

    const first_floating = v.ty.elems[0].isFloat() or v.ty.elems[0].isVector();
    var int_used: u8 = @intFromBool(!first_floating);
    var float_used: u8 = @intFromBool(first_floating);
    for (v.ty.elems[1..], 0..) |elem, i| {
        const used = if (elem.isFloat() or elem.isVector()) &float_used else &int_used;
        const dst: mir.VReg = @intCast(extra_vregs[v.id] + i);
        try insts.append(arena, .{
            .op = .call_result,
            .dst = dst,
            .ty = mirTypeOf(elem, config) orelse return error.Unsupported,
            .operands = try arena.dupe(mir.VReg, earlier.items),
            .extra = .{ .result_register = used.* },
            .source_loc = v.source_loc,
        });
        try earlier.append(arena, dst);
        used.* += 1;
    }
}

// NOTE: an unread flag leaves plain arithmetic, which has more forms to choose from.
pub fn appendOverflow(
    arena: std.mem.Allocator,
    insts: *std.ArrayList(mir.Inst),
    v: *const Value,
    map: []const u32,
    flag: ?mir.VReg,
    config: *const LowerConfig,
) Error!void {
    const op: mir.Op = switch (v.op) {
        .add_ovf_s, .add_ovf_u => if (flag == null) .add else .add_ovf,
        .sub_ovf_s, .sub_ovf_u => if (flag == null) .sub else .sub_ovf,
        .mul_ovf_s => if (flag == null) .mul else .smul_ovf,
        .mul_ovf_u => if (flag == null) .mul else .umul_ovf,
        else => return error.Unsupported,
    };
    const result = try vregOf(map, v);
    try insts.append(arena, .{
        .op = op,
        .dst = result,
        .ty = mirTypeOf(v.ty.elems[0], config) orelse return error.Unsupported,
        .operands = try mapOperands(arena, v.operands, map),
        .source_loc = v.source_loc,
    });

    const dst = flag orelse return;
    const carries = v.op == .add_ovf_u or v.op == .sub_ovf_u;
    // NOTE: listing the result keeps the flag out of its register until it is stored.
    try insts.append(arena, .{
        .op = .overflow,
        .dst = dst,
        .ty = mirTypeOf(v.ty.elems[1], config) orelse return error.Unsupported,
        .operands = try arena.dupe(mir.VReg, &.{result}),
        .extra = .{ .overflow = if (carries) .carry else .overflow },
        .source_loc = v.source_loc,
    });
}

pub fn appendAsm(
    arena: std.mem.Allocator,
    insts: *std.ArrayList(mir.Inst),
    v: *const Value,
    map: []const u32,
    extra_vregs: []const u32,
    config: *const LowerConfig,
) Error!void {
    const info = v.extra.asm_;
    const operands = try mapOperands(arena, v.operands, map);
    const types: []const *const ir.Type = if (v.ty.isTuple()) v.ty.elems else &.{v.ty};

    if (info.isBlank()) {
        for (info.outputs, 0..) |_, output| {
            const dst: mir.VReg = if (output == 0) try vregOf(map, v) else @intCast(extra_vregs[v.id] + output - 1);
            const ty = mirTypeOf(types[output], config) orelse return error.Unsupported;
            var copy = mir.Inst{ .op = .const_int, .dst = dst, .ty = ty, .source_loc = v.source_loc };
            if (info.inputTiedTo(output)) |input| {
                copy.op = .mov;
                copy.operands = try arena.dupe(mir.VReg, &.{operands[input]});
            } else if (ty.isFloat() or ty.isWide()) {
                return error.Unsupported;
            }
            try insts.append(arena, copy);
        }
        return;
    }

    if (!config.inline_asm) return error.Unsupported;
    var first = mir.Inst{ .op = .asm_, .operands = operands, .extra = .{ .asm_ = info }, .source_loc = v.source_loc };
    if (info.outputs.len != 0) {
        first.dst = try vregOf(map, v);
        first.ty = mirTypeOf(types[0], config) orelse return error.Unsupported;
    }
    try insts.append(arena, first);

    for (1..@max(info.outputs.len, 1)) |output| {
        try insts.append(arena, .{
            .op = .asm_result,
            .dst = @intCast(extra_vregs[v.id] + output - 1),
            .ty = mirTypeOf(types[output], config) orelse return error.Unsupported,
            .extra = .{ .asm_ = info },
            .imm = @intCast(output),
            .source_loc = v.source_loc,
        });
    }
}
