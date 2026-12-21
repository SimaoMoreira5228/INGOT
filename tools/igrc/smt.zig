const std = @import("std");
pub const ast = @import("ast.zig");
pub const analyze = @import("analyze.zig");

pub const SmtError = error{
    OutOfMemory,
    UnsupportedOp,
    TypeMismatch,
    Z3SpawnFailed,
    Z3Failed,
    Z3BadOutput,
};

pub const VerifyResult = union(enum) {
    ok: usize,
    failed: u32,
};

const Domain = enum {
    int,
    float,
};

pub const Val = struct {
    value: []const u8,
    poison: []const u8,
    width: u32,
};

pub const Translator = struct {
    alloc: std.mem.Allocator,
    analysis: *const analyze.Analysis,
    domain: Domain,
    data_width: u32,

    pub fn fmt(self: *Translator, comptime format: []const u8, args: anytype) SmtError![]const u8 {
        return std.fmt.allocPrint(self.alloc, format, args);
    }

    fn widthOf(self: *Translator, info: *const analyze.VarInfo) u32 {
        return if (info.shape.role == .one) 1 else self.data_width;
    }

    fn translateNode(self: *Translator, node: *const ast.Node, expected_width: u32) SmtError!Val {
        switch (node.*) {
            .var_ => |name| {
                const info = self.analysis.findValue(name) orelse return error.TypeMismatch;
                const width = self.widthOf(info);
                if (width != expected_width) return error.TypeMismatch;
                return .{
                    .value = try self.fmt("x{d}", .{info.slot}),
                    .poison = try self.fmt("p{d}", .{info.slot}),
                    .width = width,
                };
            },
            .const_var => |name| {
                const info = self.analysis.findConst(name) orelse return error.TypeMismatch;
                const width = self.widthOf(info);
                if (width != expected_width) return error.TypeMismatch;
                return .{
                    .value = try self.fmt("c{d}", .{info.slot}),
                    .poison = "false",
                    .width = width,
                };
            },
            .const_lit => |lit| {
                return .{
                    .value = try self.bvLiteral(lit, expected_width),
                    .poison = "false",
                    .width = expected_width,
                };
            },
            .operation => |op| return self.translateOp(op, expected_width),
        }
    }

    fn translateOp(self: *Translator, op: ast.Operation, expected_width: u32) SmtError!Val {
        if (op.op.isIntBinary()) {
            return self.translateIntBinary(op, expected_width);
        }
        if (op.op.isIcmp()) {
            return self.translateIcmp(op, expected_width);
        }
        if (op.op.isFloatUnary()) {
            return self.translateFloatUnary(op, expected_width);
        }
        if (op.op.isFloatBinary()) {
            return self.translateFloatBinary(op, expected_width);
        }
        if (op.op.isSelect()) {
            return self.translateSelect(op, expected_width);
        }
        return error.UnsupportedOp;
    }

    fn translateIntBinary(self: *Translator, op: ast.Operation, expected_width: u32) SmtError!Val {
        const width = self.data_width;
        if (expected_width != width) return error.TypeMismatch;
        const lhs = try self.translateNode(&op.operands[0], width);
        const rhs = try self.translateNode(&op.operands[1], width);
        return self.intBinaryVals(op.op, op.flags, width, lhs, rhs);
    }

    pub fn intBinaryVals(
        self: *Translator,
        op: ast.Op,
        flags_in: ast.Flags,
        width: u32,
        lhs: Val,
        rhs: Val,
    ) SmtError!Val {
        if (lhs.width != width or rhs.width != width) return error.TypeMismatch;
        const flags: ast.Flags = if (flags_in.any) .{} else flags_in;

        var poison_parts: std.ArrayList([]const u8) = .empty;
        try poison_parts.append(self.alloc, lhs.poison);
        try poison_parts.append(self.alloc, rhs.poison);

        if (op == .shl or op == .lshr or op == .ashr) {
            const result = switch (op) {
                .shl => try self.fmt("(bvshl {s} {s})", .{ lhs.value, rhs.value }),
                .lshr => try self.fmt("(bvlshr {s} {s})", .{ lhs.value, rhs.value }),
                .ashr => try self.fmt("(bvashr {s} {s})", .{ lhs.value, rhs.value }),
                else => unreachable,
            };
            const width_bv = try self.bvSmall(width, width);
            try poison_parts.append(self.alloc, try self.fmt("(bvuge {s} {s})", .{ rhs.value, width_bv }));

            if (op == .shl and flags.nuw) {
                try poison_parts.append(self.alloc, try self.fmt("(not (= (bvlshr {s} {s}) {s}))", .{ result, rhs.value, lhs.value }));
            }
            if (op == .shl and flags.nsw) {
                try poison_parts.append(self.alloc, try self.fmt("(not (= (bvashr {s} {s}) {s}))", .{ result, rhs.value, lhs.value }));
            }
            if ((op == .lshr or op == .ashr) and flags.exact) {
                const one = try self.bvSmall(1, width);
                const mask = try self.fmt("(bvsub (bvshl {s} {s}) {s})", .{ one, rhs.value, one });
                try poison_parts.append(self.alloc, try self.fmt("(not (= (bvand {s} {s}) {s}))", .{
                    lhs.value,
                    mask,
                    try self.bvSmall(0, width),
                }));
            }
            return .{
                .value = result,
                .poison = try self.orList(try poison_parts.toOwnedSlice(self.alloc)),
                .width = width,
            };
        }

        const result = switch (op) {
            .add => try self.fmt("(bvadd {s} {s})", .{ lhs.value, rhs.value }),
            .sub => try self.fmt("(bvsub {s} {s})", .{ lhs.value, rhs.value }),
            .mul => try self.fmt("(bvmul {s} {s})", .{ lhs.value, rhs.value }),
            .and_ => try self.fmt("(bvand {s} {s})", .{ lhs.value, rhs.value }),
            .or_ => try self.fmt("(bvor {s} {s})", .{ lhs.value, rhs.value }),
            .xor => try self.fmt("(bvxor {s} {s})", .{ lhs.value, rhs.value }),
            else => return error.UnsupportedOp,
        };

        if (op == .add) {
            if (flags.nuw) {
                try poison_parts.append(self.alloc, try self.fmt("(bvult {s} {s})", .{ result, lhs.value }));
            }
            if (flags.nsw) {
                const sa = try self.signBit(lhs.value, width);
                const sb = try self.signBit(rhs.value, width);
                const sr = try self.signBit(result, width);
                try poison_parts.append(self.alloc, try self.fmt("(and (= {s} {s}) (not (= {s} {s})))", .{ sa, sb, sr, sa }));
            }
        } else if (op == .sub) {
            if (flags.nuw) {
                try poison_parts.append(self.alloc, try self.fmt("(bvult {s} {s})", .{ lhs.value, rhs.value }));
            }
            if (flags.nsw) {
                const sa = try self.signBit(lhs.value, width);
                const sb = try self.signBit(rhs.value, width);
                const sr = try self.signBit(result, width);
                try poison_parts.append(self.alloc, try self.fmt("(and (not (= {s} {s})) (not (= {s} {s})))", .{ sa, sb, sr, sa }));
            }
        } else if (op == .mul) {
            if (flags.nuw) {
                const zl = try self.fmt("((_ zero_extend {d}) {s})", .{ width, lhs.value });
                const zr = try self.fmt("((_ zero_extend {d}) {s})", .{ width, rhs.value });
                const zres = try self.fmt("((_ zero_extend {d}) {s})", .{ width, result });
                try poison_parts.append(self.alloc, try self.fmt("(not (= (bvmul {s} {s}) {s}))", .{ zl, zr, zres }));
            }
            if (flags.nsw) {
                const sl = try self.fmt("((_ sign_extend {d}) {s})", .{ width, lhs.value });
                const sr = try self.fmt("((_ sign_extend {d}) {s})", .{ width, rhs.value });
                const sres = try self.fmt("((_ sign_extend {d}) {s})", .{ width, result });
                try poison_parts.append(self.alloc, try self.fmt("(not (= (bvmul {s} {s}) {s}))", .{ sl, sr, sres }));
            }
        }

        return .{
            .value = result,
            .poison = try self.orList(try poison_parts.toOwnedSlice(self.alloc)),
            .width = width,
        };
    }

    pub fn divVals(
        self: *Translator,
        op: ast.TypedOp,
        width: u32,
        lhs: Val,
        rhs: Val,
    ) SmtError!Val {
        if (lhs.width != width or rhs.width != width) return error.TypeMismatch;
        const result = switch (op) {
            .sdiv => try self.fmt("(bvsdiv {s} {s})", .{ lhs.value, rhs.value }),
            .udiv => try self.fmt("(bvudiv {s} {s})", .{ lhs.value, rhs.value }),
            .srem => try self.fmt("(bvsrem {s} {s})", .{ lhs.value, rhs.value }),
            .urem => try self.fmt("(bvurem {s} {s})", .{ lhs.value, rhs.value }),
            else => return error.UnsupportedOp,
        };

        var poison_parts: std.ArrayList([]const u8) = .empty;
        try poison_parts.append(self.alloc, lhs.poison);
        try poison_parts.append(self.alloc, rhs.poison);
        const zero = try self.bvSmall(0, width);
        try poison_parts.append(self.alloc, try self.fmt("(= {s} {s})", .{ rhs.value, zero }));

        if (op == .sdiv or op == .srem) {
            const min_signed: i128 = -@as(i128, 1) << @intCast(width - 1);
            const min_lit = try self.bvLiteral(min_signed, width);
            const all_ones: i128 = -1;
            const ones_lit = try self.bvLiteral(all_ones, width);
            try poison_parts.append(self.alloc, try self.fmt("(and (= {s} {s}) (= {s} {s}))", .{
                lhs.value,
                min_lit,
                rhs.value,
                ones_lit,
            }));
        }

        return .{
            .value = result,
            .poison = try self.orList(try poison_parts.toOwnedSlice(self.alloc)),
            .width = width,
        };
    }

    fn translateIcmp(self: *Translator, op: ast.Operation, expected_width: u32) SmtError!Val {
        if (expected_width != 1) return error.TypeMismatch;
        const width = self.data_width;
        const lhs = try self.translateNode(&op.operands[0], width);
        const rhs = try self.translateNode(&op.operands[1], width);
        return self.icmpVals(op.op, width, lhs, rhs);
    }

    pub fn icmpVals(
        self: *Translator,
        op: ast.Op,
        width: u32,
        lhs: Val,
        rhs: Val,
    ) SmtError!Val {
        if (lhs.width != width or rhs.width != width) return error.TypeMismatch;
        const cond = switch (op) {
            .icmp_eq => try self.fmt("(= {s} {s})", .{ lhs.value, rhs.value }),
            .icmp_ne => try self.fmt("(not (= {s} {s}))", .{ lhs.value, rhs.value }),
            .icmp_ult => try self.fmt("(bvult {s} {s})", .{ lhs.value, rhs.value }),
            .icmp_ule => try self.fmt("(bvule {s} {s})", .{ lhs.value, rhs.value }),
            .icmp_ugt => try self.fmt("(bvugt {s} {s})", .{ lhs.value, rhs.value }),
            .icmp_uge => try self.fmt("(bvuge {s} {s})", .{ lhs.value, rhs.value }),
            .icmp_slt => try self.fmt("(bvslt {s} {s})", .{ lhs.value, rhs.value }),
            .icmp_sle => try self.fmt("(bvsle {s} {s})", .{ lhs.value, rhs.value }),
            .icmp_sgt => try self.fmt("(bvsgt {s} {s})", .{ lhs.value, rhs.value }),
            .icmp_sge => try self.fmt("(bvsge {s} {s})", .{ lhs.value, rhs.value }),
            else => return error.UnsupportedOp,
        };
        return .{
            .value = try self.fmt("(ite {s} (_ bv1 1) (_ bv0 1))", .{cond}),
            .poison = try self.orList(&.{ lhs.poison, rhs.poison }),
            .width = 1,
        };
    }

    fn translateFloatUnary(self: *Translator, op: ast.Operation, expected_width: u32) SmtError!Val {
        const width = self.data_width;
        if (expected_width != width) return error.TypeMismatch;
        const operand = try self.translateNode(&op.operands[0], width);
        return self.floatUnaryVals(op.op, width, operand);
    }

    pub fn floatUnaryVals(
        self: *Translator,
        op: ast.Op,
        width: u32,
        operand: Val,
    ) SmtError!Val {
        if (operand.width != width) return error.TypeMismatch;
        if (width != 16 and width != 32 and width != 64) return error.TypeMismatch;
        const sign_mask: u64 = @as(u64, 1) << @intCast(width - 1);
        const all_ones: u64 = if (width == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1;
        const mask_text = try self.fmt("(_ bv{d} {d})", .{ sign_mask, width });
        const value = switch (op) {
            .fneg => try self.fmt("(bvxor {s} {s})", .{ operand.value, mask_text }),
            .fabs => blk: {
                const keep = all_ones ^ sign_mask;
                const keep_text = try self.fmt("(_ bv{d} {d})", .{ keep, width });
                break :blk try self.fmt("(bvand {s} {s})", .{ operand.value, keep_text });
            },
            else => return error.UnsupportedOp,
        };
        return .{
            .value = value,
            .poison = operand.poison,
            .width = width,
        };
    }

    fn translateFloatBinary(self: *Translator, op: ast.Operation, expected_width: u32) SmtError!Val {
        const width = self.data_width;
        if (expected_width != width) return error.TypeMismatch;
        const lhs = try self.translateNode(&op.operands[0], width);
        const rhs = try self.translateNode(&op.operands[1], width);
        return self.floatBinaryVals(op.op, width, lhs, rhs);
    }

    pub fn floatBinaryVals(
        self: *Translator,
        op: ast.Op,
        width: u32,
        lhs: Val,
        rhs: Val,
    ) SmtError!Val {
        if (lhs.width != width or rhs.width != width) return error.TypeMismatch;
        const format = fpFormat(width) orelse return error.TypeMismatch;
        const lf = try self.fmt("((_ to_fp {d} {d}) {s})", .{ format.eb, format.sb, lhs.value });
        const rf = try self.fmt("((_ to_fp {d} {d}) {s})", .{ format.eb, format.sb, rhs.value });
        const result_fp = switch (op) {
            .fadd => try self.fmt("(fp.add RNE {s} {s})", .{ lf, rf }),
            .fsub => try self.fmt("(fp.sub RNE {s} {s})", .{ lf, rf }),
            .fmul => try self.fmt("(fp.mul RNE {s} {s})", .{ lf, rf }),
            .fdiv => try self.fmt("(fp.div RNE {s} {s})", .{ lf, rf }),
            else => return error.UnsupportedOp,
        };
        return .{
            .value = try self.fmt("(fp.to_ieee_bv {s})", .{result_fp}),
            .poison = try self.orList(&.{ lhs.poison, rhs.poison }),
            .width = width,
        };
    }

    fn translateSelect(self: *Translator, op: ast.Operation, expected_width: u32) SmtError!Val {
        const cond = try self.translateNode(&op.operands[0], 1);
        const if_true = try self.translateNode(&op.operands[1], expected_width);
        const if_false = try self.translateNode(&op.operands[2], expected_width);
        return self.selectVals(cond, if_true, if_false, expected_width);
    }

    pub fn selectVals(
        self: *Translator,
        cond: Val,
        if_true: Val,
        if_false: Val,
        width: u32,
    ) SmtError!Val {
        if (cond.width != 1 or if_true.width != width or if_false.width != width) return error.TypeMismatch;
        const value = try self.fmt("(ite (= {s} (_ bv1 1)) {s} {s})", .{ cond.value, if_true.value, if_false.value });
        const chosen_poison = try self.fmt("(ite (= {s} (_ bv1 1)) {s} {s})", .{ cond.value, if_true.poison, if_false.poison });
        const poison = try self.orList(&.{ cond.poison, chosen_poison });
        return .{
            .value = value,
            .poison = poison,
            .width = width,
        };
    }

    pub fn signBit(self: *Translator, value: []const u8, width: u32) SmtError![]const u8 {
        return self.fmt("((_ extract {d} {d}) {s})", .{ width - 1, width - 1, value });
    }

    pub fn bvSmall(self: *Translator, value: u64, width: u32) SmtError![]const u8 {
        return self.fmt("(_ bv{d} {d})", .{ value, width });
    }

    pub fn bvLiteral(self: *Translator, literal: i128, width: u32) SmtError![]const u8 {
        const masked = if (width >= 128) std.math.maxInt(u128) else (@as(u128, 1) << @intCast(width)) - 1;
        if (literal >= 0) {
            const value: u128 = @as(u128, @intCast(literal)) & masked;
            return self.fmt("(_ bv{d} {d})", .{ value, width });
        }
        const magnitude: u128 = @as(u128, @intCast(-(literal + 1))) + 1;
        const complement: u128 = (magnitude - 1) & masked;
        const inner = try self.fmt("(_ bv{d} {d})", .{ complement, width });
        return self.fmt("(bvnot {s})", .{inner});
    }

    pub fn orList(self: *Translator, items: []const []const u8) SmtError![]const u8 {
        var kept: std.ArrayList([]const u8) = .empty;
        for (items) |item| {
            if (std.mem.eql(u8, item, "false")) continue;
            if (std.mem.eql(u8, item, "true")) return "true";
            try kept.append(self.alloc, item);
        }
        if (kept.items.len == 0) return "false";
        if (kept.items.len == 1) return kept.items[0];
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(self.alloc, "(or");
        for (kept.items) |item| {
            try out.print(self.alloc, " {s}", .{item});
        }
        try out.appendSlice(self.alloc, ")");
        return out.toOwnedSlice(self.alloc);
    }

    pub fn andList(self: *Translator, items: []const []const u8) SmtError![]const u8 {
        var kept: std.ArrayList([]const u8) = .empty;
        for (items) |item| {
            if (std.mem.eql(u8, item, "true")) continue;
            if (std.mem.eql(u8, item, "false")) return "false";
            try kept.append(self.alloc, item);
        }
        if (kept.items.len == 0) return "true";
        if (kept.items.len == 1) return kept.items[0];
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(self.alloc, "(and");
        for (kept.items) |item| {
            try out.print(self.alloc, " {s}", .{item});
        }
        try out.appendSlice(self.alloc, ")");
        return out.toOwnedSlice(self.alloc);
    }

    fn guardExpr(self: *Translator, guard: ast.Guard) SmtError![]const u8 {
        switch (guard) {
            .is_int => return "true",
            .is_float => return "true",
            .same_type => |st| {
                const a = self.analysis.findValue(st.a) orelse return error.TypeMismatch;
                const b = self.analysis.findValue(st.b) orelse return error.TypeMismatch;
                if (a.shape.role == b.shape.role) return "true";
                if (self.domain == .int and self.data_width == 1) return "true";
                return "false";
            },
            .width => |w| {
                const info = self.analysis.findValue(w.name) orelse return error.TypeMismatch;
                const actual = if (info.shape.role == .one) 1 else self.data_width;
                return if (actual == w.bits) "true" else "false";
            },
            .pow2 => |name| {
                const info = self.analysis.findConst(name) orelse return error.TypeMismatch;
                const width = if (info.shape.role == .one) 1 else self.data_width;
                const c = try self.fmt("c{d}", .{info.slot});
                const zero = try self.bvSmall(0, width);
                const one = try self.bvSmall(1, width);
                return self.fmt("(and (not (= {s} {s})) (= (bvand {s} (bvsub {s} {s})) {s}))", .{ c, zero, c, c, one, zero });
            },
            .nonzero => |name| {
                const info = self.analysis.findConst(name) orelse return error.TypeMismatch;
                const width = if (info.shape.role == .one) 1 else self.data_width;
                const c = try self.fmt("c{d}", .{info.slot});
                const zero = try self.bvSmall(0, width);
                return self.fmt("(not (= {s} {s}))", .{ c, zero });
            },
            .one => |name| {
                const info = self.analysis.findConst(name) orelse return error.TypeMismatch;
                const width = if (info.shape.role == .one) 1 else self.data_width;
                const c = try self.fmt("c{d}", .{info.slot});
                const one = try self.bvSmall(1, width);
                return self.fmt("(= {s} {s})", .{ c, one });
            },
        }
    }
};

pub const FloatFormat = struct {
    eb: u32,
    sb: u32,
};

pub fn fpFormat(width: u32) ?FloatFormat {
    return switch (width) {
        16 => .{ .eb = 5, .sb = 11 },
        32 => .{ .eb = 8, .sb = 24 },
        64 => .{ .eb = 11, .sb = 53 },
        else => null,
    };
}

const Script = struct {
    script: []const u8,
    widths: []u32,
};

fn modelDomain(analysis: *const analyze.Analysis) Domain {
    return switch (analysis.domain) {
        .int, .poly => .int,
        .float => .float,
    };
}

fn candidateWidths(alloc: std.mem.Allocator, rule: *const ast.Rule, analysis: *const analyze.Analysis) SmtError![]u32 {
    var widths: std.ArrayList(u32) = .empty;
    if (analysis.domain == .float) {
        try widths.append(alloc, 16);
        try widths.append(alloc, 32);
        try widths.append(alloc, 64);
        return widths.toOwnedSlice(alloc);
    }
    var width: u32 = 1;
    while (width <= 64) : (width += 1) {
        try widths.append(alloc, width);
    }
    const representatives = [_]u32{ 65, 128, 256, 1024 };
    for (representatives) |extra| try widths.append(alloc, extra);
    for (rule.guards) |guard| {
        switch (guard) {
            .width => |w| {
                var found = false;
                for (widths.items) |existing| {
                    if (existing == w.bits) found = true;
                }
                if (!found) try widths.append(alloc, w.bits);
            },
            else => {},
        }
    }
    std.mem.sort(u32, widths.items, {}, std.sort.asc(u32));
    return widths.toOwnedSlice(alloc);
}

fn buildRuleScript(alloc: std.mem.Allocator, rule: *const ast.Rule, analysis: *const analyze.Analysis) SmtError!Script {
    const widths = try candidateWidths(alloc, rule, analysis);
    const domain = modelDomain(analysis);
    var out: std.ArrayList(u8) = .empty;
    var active: std.ArrayList(u32) = .empty;
    var first = true;

    for (widths) |width| {
        var trans: Translator = .{
            .alloc = alloc,
            .analysis = analysis,
            .domain = domain,
            .data_width = width,
        };

        var guard_parts: std.ArrayList([]const u8) = .empty;
        for (rule.guards) |guard| {
            try guard_parts.append(alloc, try trans.guardExpr(guard));
        }
        const guard_expr = try trans.andList(guard_parts.items);
        if (std.mem.eql(u8, guard_expr, "false")) continue;

        const root_width: u32 = if (analysis.root_role == .one) 1 else width;
        const lhs = try trans.translateNode(&rule.lhs, root_width);
        const rhs = try trans.translateNode(&rule.rhs, root_width);

        if (!first) try out.appendSlice(alloc, "(reset)\n");
        first = false;
        for (analysis.value_vars) |info| {
            const var_width: u32 = if (info.shape.role == .one) 1 else width;
            try out.print(alloc, "(declare-const x{d} (_ BitVec {d}))\n", .{ info.slot, var_width });
            try out.print(alloc, "(declare-const p{d} Bool)\n", .{info.slot});
        }
        for (analysis.const_vars) |info| {
            const var_width: u32 = if (info.shape.role == .one) 1 else width;
            try out.print(alloc, "(declare-const c{d} (_ BitVec {d}))\n", .{ info.slot, var_width });
        }
        try out.print(alloc, "(assert (and {s} (or (and (not {s}) (not {s}) (not (= {s} {s}))) (and {s} (not {s})))))\n", .{
            guard_expr,
            rhs.poison,
            lhs.poison,
            lhs.value,
            rhs.value,
            rhs.poison,
            lhs.poison,
        });
        try out.appendSlice(alloc, "(check-sat)\n");
        try active.append(alloc, width);
    }

    return .{
        .script = try out.toOwnedSlice(alloc),
        .widths = try active.toOwnedSlice(alloc),
    };
}

pub fn runZ3(
    alloc: std.mem.Allocator,
    io: std.Io,
    z3_path: []const u8,
    script: []const u8,
) SmtError![]const []const u8 {
    var child = std.process.spawn(io, .{
        .argv = &.{ z3_path, "-in" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch return error.Z3SpawnFailed;
    defer child.kill(io);

    if (child.stdin) |file| {
        file.writeStreamingAll(io, script) catch return error.Z3SpawnFailed;
        file.close(io);
        child.stdin = null;
    }

    var out_buf: [4096]u8 = undefined;
    var out_reader = child.stdout.?.readerStreaming(io, &out_buf);
    const stdout = out_reader.interface.allocRemaining(alloc, .limited(1 << 24)) catch return error.Z3Failed;
    var err_buf: [4096]u8 = undefined;
    var err_reader = child.stderr.?.readerStreaming(io, &err_buf);
    const stderr = err_reader.interface.allocRemaining(alloc, .limited(1 << 20)) catch return error.Z3Failed;
    const term = child.wait(io) catch return error.Z3Failed;

    if (!term.success()) {
        if (stderr.len != 0) std.debug.print("z3: {s}\n", .{stderr});
        return error.Z3Failed;
    }

    var results: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0) continue;
        try results.append(alloc, line);
    }
    return results.toOwnedSlice(alloc);
}

pub fn verifyRule(
    alloc: std.mem.Allocator,
    io: std.Io,
    z3_path: []const u8,
    rule: *const ast.Rule,
    analysis: *const analyze.Analysis,
) SmtError!VerifyResult {
    const built = try buildRuleScript(alloc, rule, analysis);
    if (built.widths.len == 0) return .{ .ok = 0 };

    const results = try runZ3(alloc, io, z3_path, built.script);
    if (results.len != built.widths.len) {
        std.debug.print("z3: expected {d} results, got {d}\n", .{ built.widths.len, results.len });
        return error.Z3BadOutput;
    }

    for (results, built.widths) |result, width| {
        if (std.mem.eql(u8, result, "unsat")) continue;
        if (std.mem.eql(u8, result, "sat")) return .{ .failed = width };
        if (std.mem.eql(u8, result, "unknown")) return .{ .failed = width };
        std.debug.print("z3: unexpected output '{s}'\n", .{result});
        return error.Z3BadOutput;
    }
    return .{ .ok = built.widths.len };
}
