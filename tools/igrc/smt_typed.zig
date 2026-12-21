const std = @import("std");
const ast = @import("ast.zig");
const analyze = @import("analyze.zig");
const smt = @import("smt.zig");

pub const expr_ast = ast;
pub const expr_analyze = analyze;

pub const TypedResult = union(enum) {
    ok: u32,
    failed: u32,
};

fn toAstOp(op: ast.TypedOp) ?ast.Op {
    return switch (op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .and_ => .and_,
        .or_ => .or_,
        .xor => .xor,
        .shl => .shl,
        .lshr => .lshr,
        .ashr => .ashr,
        .fadd => .fadd,
        .fsub => .fsub,
        .fmul => .fmul,
        .fdiv => .fdiv,
        .fneg => .fneg,
        .fabs => .fabs,
        .select => .select,
        .icmp_eq => .icmp_eq,
        .icmp_ne => .icmp_ne,
        .icmp_ult => .icmp_ult,
        .icmp_ule => .icmp_ule,
        .icmp_ugt => .icmp_ugt,
        .icmp_uge => .icmp_uge,
        .icmp_slt => .icmp_slt,
        .icmp_sle => .icmp_sle,
        .icmp_sgt => .icmp_sgt,
        .icmp_sge => .icmp_sge,
        else => null,
    };
}

fn findVar(vars: []const ast.TypedVar, name: []const u8) ?usize {
    for (vars, 0..) |v, i| {
        if (std.mem.eql(u8, v.name, name)) return i;
    }
    return null;
}

fn resizeBits(
    tr: *smt.Translator,
    op: ast.TypedOp,
    src: smt.Val,
    dst_width: u32,
) smt.SmtError!smt.Val {
    switch (op) {
        .zext => {
            if (dst_width < src.width) return error.TypeMismatch;
            if (dst_width == src.width) return src;
            const diff = dst_width - src.width;
            return .{
                .value = try tr.fmt("((_ zero_extend {d}) {s})", .{ diff, src.value }),
                .poison = src.poison,
                .width = dst_width,
            };
        },
        .sext => {
            if (dst_width < src.width) return error.TypeMismatch;
            if (dst_width == src.width) return src;
            const diff = dst_width - src.width;
            return .{
                .value = try tr.fmt("((_ sign_extend {d}) {s})", .{ diff, src.value }),
                .poison = src.poison,
                .width = dst_width,
            };
        },
        .trunc => {
            if (dst_width > src.width) return error.TypeMismatch;
            if (dst_width == src.width) return src;
            return .{
                .value = try tr.fmt("((_ extract {d} 0) {s})", .{ dst_width - 1, src.value }),
                .poison = src.poison,
                .width = dst_width,
            };
        },
        else => return error.UnsupportedOp,
    }
}

fn fpBits(tr: *smt.Translator, width: u32, exponent: u32, negative: bool) smt.SmtError![]const u8 {
    const format = smt.fpFormat(width) orelse return error.TypeMismatch;
    if (format.eb == 0 or format.eb > 16) return error.TypeMismatch;
    const bias: u32 = (@as(u32, 1) << @intCast(format.eb - 1)) - 1;
    const exp_field: u32 = exponent + bias;
    const max_exp: u32 = (@as(u32, 1) << @intCast(format.eb)) - 1;
    if (exp_field >= max_exp) return error.TypeMismatch;
    var bits: u128 = @as(u128, exp_field) << @intCast(format.sb - 1);
    if (negative) bits |= @as(u128, 1) << @intCast(width - 1);
    const literal = try tr.bvLiteral(@intCast(bits), width);
    return tr.fmt("((_ to_fp {d} {d}) {s})", .{ format.eb, format.sb, literal });
}

fn floatToInt(
    tr: *smt.Translator,
    op: ast.TypedOp,
    src: smt.Val,
    dst_width: u32,
) smt.SmtError!smt.Val {
    const format = smt.fpFormat(src.width) orelse return error.TypeMismatch;
    if (dst_width == 0 or dst_width > 64) return error.TypeMismatch;
    const src_fp = try tr.fmt("((_ to_fp {d} {d}) {s})", .{ format.eb, format.sb, src.value });
    const signed = op == .fptosi;
    const upper_bits: u32 = if (signed) dst_width - 1 else dst_width;
    const upper = try fpBits(tr, src.width, upper_bits, false);

    var checks: std.ArrayList([]const u8) = .empty;
    try checks.append(tr.alloc, try tr.fmt("(not (fp.isNaN {s}))", .{src_fp}));
    try checks.append(tr.alloc, try tr.fmt("(not (fp.isInfinite {s}))", .{src_fp}));
    if (signed) {
        const lower = try fpBits(tr, src.width, dst_width - 1, true);
        try checks.append(tr.alloc, try tr.fmt("(fp.geq {s} {s})", .{ src_fp, lower }));
    } else {
        const zero_bits = try tr.bvLiteral(0, src.width);
        const zero = try tr.fmt("((_ to_fp {d} {d}) {s})", .{ format.eb, format.sb, zero_bits });
        try checks.append(tr.alloc, try tr.fmt("(fp.geq {s} {s})", .{ src_fp, zero }));
    }
    try checks.append(tr.alloc, try tr.fmt("(fp.lt {s} {s})", .{ src_fp, upper }));
    const valid = try tr.andList(checks.items);

    const result = if (signed)
        try tr.fmt("((_ fp.to_sbv {d}) RNE {s})", .{ dst_width, src_fp })
    else
        try tr.fmt("((_ fp.to_ubv {d}) RNE {s})", .{ dst_width, src_fp });
    const not_valid = try tr.fmt("(not {s})", .{valid});
    return .{
        .value = result,
        .poison = try tr.orList(&.{ src.poison, not_valid }),
        .width = dst_width,
    };
}

fn intToFloat(
    tr: *smt.Translator,
    op: ast.TypedOp,
    src: smt.Val,
    dst_width: u32,
) smt.SmtError!smt.Val {
    const format = smt.fpFormat(dst_width) orelse return error.TypeMismatch;
    const fp = if (op == .sitofp)
        try tr.fmt("((_ to_fp {d} {d}) RNE {s})", .{ format.eb, format.sb, src.value })
    else
        try tr.fmt("((_ to_fp_unsigned {d} {d}) RNE {s})", .{ format.eb, format.sb, src.value });
    return .{
        .value = try tr.fmt("(fp.to_ieee_bv {s})", .{fp}),
        .poison = src.poison,
        .width = dst_width,
    };
}

fn floatConvert(
    tr: *smt.Translator,
    op: ast.TypedOp,
    src: smt.Val,
    dst_width: u32,
) smt.SmtError!smt.Val {
    if (op == .fpext and dst_width <= src.width) return error.TypeMismatch;
    if (op == .fptrunc and dst_width >= src.width) return error.TypeMismatch;
    const src_format = smt.fpFormat(src.width) orelse return error.TypeMismatch;
    const dst_format = smt.fpFormat(dst_width) orelse return error.TypeMismatch;
    const src_fp = try tr.fmt("((_ to_fp {d} {d}) {s})", .{ src_format.eb, src_format.sb, src.value });
    const dst_fp = try tr.fmt("((_ to_fp {d} {d}) RNE {s})", .{ dst_format.eb, dst_format.sb, src_fp });
    return .{
        .value = try tr.fmt("(fp.to_ieee_bv {s})", .{dst_fp}),
        .poison = src.poison,
        .width = dst_width,
    };
}

fn translateTyped(
    tr: *smt.Translator,
    node: *const ast.TypedNode,
    vars: []const ast.TypedVar,
) smt.SmtError!smt.Val {
    switch (node.*) {
        .var_ => |name| {
            const slot = findVar(vars, name) orelse return error.TypeMismatch;
            return .{
                .value = try tr.fmt("x{d}", .{slot}),
                .poison = try tr.fmt("p{d}", .{slot}),
                .width = vars[slot].width,
            };
        },
        .int_lit => |lit| {
            if (lit.width == 0 or lit.width > 128) return error.TypeMismatch;
            return .{
                .value = try tr.bvLiteral(lit.value, lit.width),
                .poison = "false",
                .width = lit.width,
            };
        },
        .op => |op_node| {
            if (op_node.operands.len > 3) return error.TypeMismatch;
            var vals: [3]smt.Val = undefined;
            for (op_node.operands, 0..) |*child, i| {
                vals[i] = try translateTyped(tr, child, vars);
            }
            const width = op_node.width;
            switch (op_node.op) {
                .add,
                .sub,
                .mul,
                .and_,
                .or_,
                .xor,
                .shl,
                .lshr,
                .ashr,
                => {
                    if (op_node.operands.len != 2) return error.TypeMismatch;
                    if (vals[0].width != width or vals[1].width != width) return error.TypeMismatch;
                    const mapped = toAstOp(op_node.op) orelse return error.UnsupportedOp;
                    return tr.intBinaryVals(mapped, op_node.flags, width, vals[0], vals[1]);
                },
                .sdiv, .udiv, .srem, .urem => {
                    if (op_node.operands.len != 2) return error.TypeMismatch;
                    if (vals[0].width != width or vals[1].width != width) return error.TypeMismatch;
                    return tr.divVals(op_node.op, width, vals[0], vals[1]);
                },
                .fadd, .fsub, .fmul, .fdiv => {
                    if (op_node.operands.len != 2) return error.TypeMismatch;
                    if (vals[0].width != width or vals[1].width != width) return error.TypeMismatch;
                    const mapped = toAstOp(op_node.op) orelse return error.UnsupportedOp;
                    return tr.floatBinaryVals(mapped, width, vals[0], vals[1]);
                },
                .fneg, .fabs => {
                    if (op_node.operands.len != 1) return error.TypeMismatch;
                    if (vals[0].width != width) return error.TypeMismatch;
                    const mapped = toAstOp(op_node.op) orelse return error.UnsupportedOp;
                    return tr.floatUnaryVals(mapped, width, vals[0]);
                },
                .icmp_eq,
                .icmp_ne,
                .icmp_ult,
                .icmp_ule,
                .icmp_ugt,
                .icmp_uge,
                .icmp_slt,
                .icmp_sle,
                .icmp_sgt,
                .icmp_sge,
                => {
                    if (op_node.operands.len != 2) return error.TypeMismatch;
                    if (width != 1 or vals[0].width != vals[1].width) return error.TypeMismatch;
                    const mapped = toAstOp(op_node.op) orelse return error.UnsupportedOp;
                    return tr.icmpVals(mapped, vals[0].width, vals[0], vals[1]);
                },
                .select => {
                    if (op_node.operands.len != 3) return error.TypeMismatch;
                    if (vals[0].width != 1 or vals[1].width != width or vals[2].width != width) return error.TypeMismatch;
                    return tr.selectVals(vals[0], vals[1], vals[2], width);
                },
                .sext, .zext, .trunc => {
                    if (op_node.operands.len != 1) return error.TypeMismatch;
                    return resizeBits(tr, op_node.op, vals[0], width);
                },
                .bitcast => {
                    if (op_node.operands.len != 1) return error.TypeMismatch;
                    if (vals[0].width != width) return error.TypeMismatch;
                    return .{
                        .value = vals[0].value,
                        .poison = vals[0].poison,
                        .width = width,
                    };
                },
                .sitofp, .uitofp => {
                    if (op_node.operands.len != 1) return error.TypeMismatch;
                    return intToFloat(tr, op_node.op, vals[0], width);
                },
                .fptosi, .fptoui => {
                    if (op_node.operands.len != 1) return error.TypeMismatch;
                    return floatToInt(tr, op_node.op, vals[0], width);
                },
                .fpext, .fptrunc => {
                    if (op_node.operands.len != 1) return error.TypeMismatch;
                    return floatConvert(tr, op_node.op, vals[0], width);
                },
            }
        },
    }
}

pub fn verifyExpressions(
    alloc: std.mem.Allocator,
    io: std.Io,
    z3_path: []const u8,
    vars: []const ast.TypedVar,
    lhs: *const ast.TypedNode,
    rhs: *const ast.TypedNode,
) smt.SmtError!TypedResult {
    var dummy: analyze.Analysis = .{
        .value_vars = &.{},
        .const_vars = &.{},
        .domain = .int,
        .root_role = .data,
    };
    var tr: smt.Translator = .{
        .alloc = alloc,
        .analysis = &dummy,
        .domain = .int,
        .data_width = 64,
    };
    const lhs_val = try translateTyped(&tr, lhs, vars);
    const rhs_val = try translateTyped(&tr, rhs, vars);
    if (lhs_val.width != rhs_val.width) return error.TypeMismatch;

    var script: std.ArrayList(u8) = .empty;
    for (vars, 0..) |v, index| {
        try script.print(alloc, "(declare-const x{d} (_ BitVec {d}))\n", .{ index, v.width });
        try script.print(alloc, "(declare-const p{d} Bool)\n", .{index});
    }
    try script.print(alloc, "(assert (and (or (and (not {s}) (not {s}) (not (= {s} {s}))) (and {s} (not {s})))))\n", .{
        rhs_val.poison,
        lhs_val.poison,
        lhs_val.value,
        rhs_val.value,
        rhs_val.poison,
        lhs_val.poison,
    });
    try script.appendSlice(alloc, "(check-sat)\n");

    const results = try smt.runZ3(alloc, io, z3_path, script.items);
    if (results.len != 1) {
        std.debug.print("z3: expected 1 result, got {d}\n", .{results.len});
        return error.Z3BadOutput;
    }
    if (std.mem.eql(u8, results[0], "unsat")) {
        return .{ .ok = lhs_val.width };
    }
    if (std.mem.eql(u8, results[0], "sat") or std.mem.eql(u8, results[0], "unknown")) {
        return .{ .failed = lhs_val.width };
    }
    std.debug.print("z3: unexpected output '{s}'\n", .{results[0]});
    return error.Z3BadOutput;
}
