const std = @import("std");
const ast = @import("ast.zig");
const analyze = @import("analyze.zig");
const smt = @import("igrc_smt");

const expr_ast = smt.expr_ast;

const Kind = expr_ast.TypedKind;

const TypeInfo = struct {
    kind: Kind,
    width: u32,
};

const OperandClass = struct {
    kind: ?Kind,
    width: ?u32,
    signed: bool,
};

const Hint = struct {
    kind: ?Kind = null,
    width: ?u32 = null,
};

const Elab = struct {
    node: expr_ast.TypedNode,
    kind: Kind,
    width: u32,
};

const Binding = struct {
    operand_index: u8,
    width: u32,
    kind: Kind,
};

const BuildError = error{
    OutOfMemory,
    InvalidPattern,
    UnsupportedPattern,
    TypeMismatch,
    UnknownOperand,
    MissingResultWidth,
};

fn classifyOperand(program: *const analyze.Program, info: *const analyze.InstInfo, index: u8) BuildError!OperandClass {
    const operand = info.operands[index];
    const ty = operand.ty;
    switch (ty.kind) {
        .cond => return .{ .kind = .int, .width = 1, .signed = false },
        .imm => return .{ .kind = .int, .width = ty.bits, .signed = ty.signed },
        .mem => return error.UnsupportedPattern,
        .reg => {
            const regclass = program.spec.regclasses[ty.class_id];
            const name = regclass.name;
            if (std.mem.eql(u8, name, "gpr64") or std.mem.eql(u8, name, "gpr")) {
                return .{ .kind = .int, .width = 64, .signed = true };
            }
            if (std.mem.eql(u8, name, "gpr32")) {
                return .{ .kind = .int, .width = 32, .signed = true };
            }
            if (std.mem.eql(u8, name, "gpr16")) {
                return .{ .kind = .int, .width = 16, .signed = true };
            }
            if (std.mem.eql(u8, name, "gpr8")) {
                return .{ .kind = .int, .width = 8, .signed = true };
            }
            if (std.mem.eql(u8, name, "fpr32")) {
                return .{ .kind = .float, .width = 32, .signed = false };
            }
            if (std.mem.eql(u8, name, "fpr64")) {
                return .{ .kind = .float, .width = 64, .signed = false };
            }
            if (std.mem.eql(u8, name, "xmm") or std.mem.eql(u8, name, "fpr128")) {
                return .{ .kind = null, .width = null, .signed = true };
            }
            return error.UnsupportedPattern;
        },
    }
}

const Elaborator = struct {
    alloc: std.mem.Allocator,
    program: *const analyze.Program,
    info: *const analyze.InstInfo,
    vars: std.ArrayList(expr_ast.TypedVar) = .empty,
    bindings: std.ArrayList(Binding) = .empty,

    fn findOperandIndex(self: *const Elaborator, name: []const u8) ?u8 {
        for (self.info.operands, 0..) |operand, i| {
            if (std.mem.eql(u8, operand.name, name)) return @intCast(i);
            if (operand.tied_alias) |alias| {
                if (std.mem.eql(u8, alias, name)) return @intCast(i);
            }
        }
        return null;
    }

    fn operandClass(self: *const Elaborator, index: u8) BuildError!OperandClass {
        return classifyOperand(self.program, self.info, index);
    }

    fn bind(self: *Elaborator, index: u8, kind: Kind, width: u32) BuildError![]const u8 {
        for (self.bindings.items, 0..) |binding, i| {
            if (binding.operand_index != index) continue;
            if (binding.kind != kind or binding.width != width) return error.TypeMismatch;
            return self.vars.items[i].name;
        }
        const name = self.info.operands[index].name;
        try self.vars.append(self.alloc, .{
            .name = name,
            .width = width,
            .kind = kind,
        });
        try self.bindings.append(self.alloc, .{
            .operand_index = index,
            .width = width,
            .kind = kind,
        });
        return name;
    }

    fn elaborate(self: *Elaborator, node: *const ast.PatNode, hint: Hint) BuildError!Elab {
        switch (node.*) {
            .int => |value| return self.elaborateLiteral(@as(i128, value), hint),
            .leaf => |name| return self.elaborateLeaf(name, hint),
            .op => |op| return self.elaborateOp(op, hint),
        }
    }

    fn elaborateLiteral(self: *Elaborator, value: i128, hint: Hint) BuildError!Elab {
        _ = self;
        if (hint.kind) |kind| {
            if (kind != .int) return error.TypeMismatch;
        } else {
            return error.MissingResultWidth;
        }
        const width = hint.width orelse return error.MissingResultWidth;
        if (width == 0 or width > 128) return error.UnsupportedPattern;
        return .{
            .node = .{ .int_lit = .{ .value = value, .width = width } },
            .kind = .int,
            .width = width,
        };
    }

    fn elaborateLeaf(self: *Elaborator, name: []const u8, hint: Hint) BuildError!Elab {
        const index = self.findOperandIndex(name) orelse return error.UnknownOperand;
        const class = try self.operandClass(index);
        var kind: Kind = undefined;
        var width: u32 = undefined;
        if (class.kind) |fixed_kind| {
            kind = fixed_kind;
            width = class.width.?;
        } else {
            kind = hint.kind orelse return error.UnsupportedPattern;
            width = hint.width orelse return error.UnsupportedPattern;
        }
        if (hint.kind) |hint_kind| {
            if (hint_kind != kind) return error.TypeMismatch;
        }

        const canonical = try self.bind(index, kind, width);
        var typed_node = expr_ast.TypedNode{ .var_ = canonical };
        var result_width = width;
        if (kind == .int) {
            if (hint.width) |hint_width| {
                if (hint_width > width) {
                    const conv: expr_ast.TypedOp = if (class.signed) .sext else .zext;
                    const operands = try self.alloc.dupe(expr_ast.TypedNode, &.{typed_node});
                    typed_node = .{ .op = .{
                        .op = conv,
                        .operands = operands,
                        .width = hint_width,
                    } };
                    result_width = hint_width;
                } else if (hint_width < width) {
                    return error.TypeMismatch;
                }
            }
        } else {
            if (hint.width) |hint_width| {
                if (hint_width != width) return error.TypeMismatch;
            }
        }
        return .{
            .node = typed_node,
            .kind = kind,
            .width = result_width,
        };
    }

    fn parseType(text: []const u8) BuildError!TypeInfo {
        if (text.len < 2) return error.InvalidPattern;
        const kind: Kind = switch (text[0]) {
            'i', 'u' => .int,
            'f' => .float,
            else => return error.InvalidPattern,
        };
        const width = std.fmt.parseInt(u32, text[1..], 10) catch return error.InvalidPattern;
        if (width == 0 or width > 128) return error.UnsupportedPattern;
        if (kind == .float and width != 16 and width != 32 and width != 64) {
            return error.UnsupportedPattern;
        }
        return .{ .kind = kind, .width = width };
    }

    fn splitDots(name: []const u8) BuildError!struct { parts: [4][]const u8, count: usize } {
        var result: [4][]const u8 = undefined;
        var count: usize = 0;
        var it = std.mem.splitScalar(u8, name, '.');
        while (it.next()) |part| {
            if (part.len == 0) return error.InvalidPattern;
            if (count >= result.len) return error.InvalidPattern;
            result[count] = part;
            count += 1;
        }
        return .{ .parts = result, .count = count };
    }

    fn intBinaryOp(name: []const u8) ?expr_ast.TypedOp {
        const ops = [_]struct { []const u8, expr_ast.TypedOp }{
            .{ "add", .add },
            .{ "sub", .sub },
            .{ "mul", .mul },
            .{ "sdiv", .sdiv },
            .{ "udiv", .udiv },
            .{ "srem", .srem },
            .{ "urem", .urem },
            .{ "and", .and_ },
            .{ "or", .or_ },
            .{ "xor", .xor },
            .{ "shl", .shl },
            .{ "lshr", .lshr },
            .{ "ashr", .ashr },
        };
        for (ops) |entry| {
            if (std.mem.eql(u8, entry[0], name)) return entry[1];
        }
        return null;
    }

    fn floatBinaryOp(name: []const u8) ?expr_ast.TypedOp {
        if (std.mem.eql(u8, name, "fadd")) return .fadd;
        if (std.mem.eql(u8, name, "fsub")) return .fsub;
        if (std.mem.eql(u8, name, "fmul")) return .fmul;
        if (std.mem.eql(u8, name, "fdiv")) return .fdiv;
        return null;
    }

    fn icmpOp(pred: []const u8) ?expr_ast.TypedOp {
        const preds = [_]struct { []const u8, expr_ast.TypedOp }{
            .{ "eq", .icmp_eq },
            .{ "ne", .icmp_ne },
            .{ "ult", .icmp_ult },
            .{ "ule", .icmp_ule },
            .{ "ugt", .icmp_ugt },
            .{ "uge", .icmp_uge },
            .{ "slt", .icmp_slt },
            .{ "sle", .icmp_sle },
            .{ "sgt", .icmp_sgt },
            .{ "sge", .icmp_sge },
        };
        for (preds) |entry| {
            if (std.mem.eql(u8, entry[0], pred)) return entry[1];
        }
        return null;
    }

    fn expectArity(args: []const ast.PatNode, count: usize) BuildError!void {
        if (args.len != count) return error.InvalidPattern;
    }

    fn elaborateOperands(
        self: *Elaborator,
        args: []const ast.PatNode,
        hints: []const Hint,
    ) BuildError![]const expr_ast.TypedNode {
        if (args.len != hints.len) return error.InvalidPattern;
        const nodes = try self.alloc.alloc(expr_ast.TypedNode, args.len);
        for (args, 0..) |*arg, i| {
            const result = try self.elaborate(arg, hints[i]);
            nodes[i] = result.node;
        }
        return nodes;
    }

    fn elaborateOp(self: *Elaborator, op: ast.PatOp, hint: Hint) BuildError!Elab {
        const name = op.name;
        if (std.mem.eql(u8, name, "const")) {
            try expectArity(op.args, 1);
            const arg = op.args[0];
            if (arg != .int) return error.InvalidPattern;
            return self.elaborateLiteral(@as(i128, arg.int), hint);
        }

        const split = try splitDots(name);
        const parts = split.parts[0..split.count];
        const base = parts[0];

        if (intBinaryOp(base)) |typed_op| {
            if (parts.len != 2) return error.InvalidPattern;
            const ty = try parseType(parts[1]);
            if (ty.kind != .int) return error.TypeMismatch;
            try expectArity(op.args, 2);
            const operand_hints = [_]Hint{
                .{ .kind = .int, .width = ty.width },
                .{ .kind = .int, .width = ty.width },
            };
            const operands = try self.elaborateOperands(op.args, &operand_hints);
            return self.makeOp(typed_op, operands, ty, hint);
        }

        if (floatBinaryOp(base)) |typed_op| {
            if (parts.len != 2) return error.InvalidPattern;
            const ty = try parseType(parts[1]);
            if (ty.kind != .float) return error.TypeMismatch;
            try expectArity(op.args, 2);
            const operand_hints = [_]Hint{
                .{ .kind = .float, .width = ty.width },
                .{ .kind = .float, .width = ty.width },
            };
            const operands = try self.elaborateOperands(op.args, &operand_hints);
            return self.makeOp(typed_op, operands, ty, hint);
        }

        if (std.mem.eql(u8, base, "fneg") or std.mem.eql(u8, base, "fabs")) {
            if (parts.len != 2) return error.InvalidPattern;
            const ty = try parseType(parts[1]);
            if (ty.kind != .float) return error.TypeMismatch;
            try expectArity(op.args, 1);
            const typed_op: expr_ast.TypedOp = if (std.mem.eql(u8, base, "fneg")) .fneg else .fabs;
            const operand_hints = [_]Hint{.{ .kind = .float, .width = ty.width }};
            const operands = try self.elaborateOperands(op.args, &operand_hints);
            return self.makeOp(typed_op, operands, ty, hint);
        }

        if (std.mem.eql(u8, base, "select")) {
            if (parts.len != 2) return error.InvalidPattern;
            const ty = try parseType(parts[1]);
            try expectArity(op.args, 3);
            const operand_hints = [_]Hint{
                .{ .kind = .int, .width = 1 },
                .{ .kind = ty.kind, .width = ty.width },
                .{ .kind = ty.kind, .width = ty.width },
            };
            const operands = try self.elaborateOperands(op.args, &operand_hints);
            return self.makeOp(.select, operands, ty, hint);
        }

        if (std.mem.eql(u8, base, "icmp")) {
            if (parts.len != 3) return error.InvalidPattern;
            const pred = icmpOp(parts[1]) orelse return error.InvalidPattern;
            const ty = try parseType(parts[2]);
            if (ty.kind != .int) return error.TypeMismatch;
            try expectArity(op.args, 2);
            const operand_hints = [_]Hint{
                .{ .kind = .int, .width = ty.width },
                .{ .kind = .int, .width = ty.width },
            };
            const operands = try self.elaborateOperands(op.args, &operand_hints);
            return self.makeOp(pred, operands, .{ .kind = .int, .width = 1 }, hint);
        }

        if (std.mem.eql(u8, base, "sext") or std.mem.eql(u8, base, "zext") or std.mem.eql(u8, base, "trunc")) {
            if (parts.len != 3) return error.InvalidPattern;
            const src = try parseType(parts[1]);
            const dst = try parseType(parts[2]);
            if (src.kind != .int or dst.kind != .int) return error.TypeMismatch;
            if (std.mem.eql(u8, base, "trunc")) {
                if (dst.width >= src.width) return error.TypeMismatch;
            } else if (dst.width <= src.width) {
                return error.TypeMismatch;
            }
            try expectArity(op.args, 1);
            const operand_hints = [_]Hint{.{ .kind = .int, .width = src.width }};
            const operands = try self.elaborateOperands(op.args, &operand_hints);
            const typed_op: expr_ast.TypedOp = if (std.mem.eql(u8, base, "sext"))
                .sext
            else if (std.mem.eql(u8, base, "zext"))
                .zext
            else
                .trunc;
            return self.makeOp(typed_op, operands, dst, hint);
        }

        if (std.mem.eql(u8, base, "bitcast")) {
            if (parts.len != 2) return error.InvalidPattern;
            const target = try parseType(parts[1]);
            const source_kind: Kind = if (target.kind == .float) .int else .float;
            try expectArity(op.args, 1);
            const operand_hints = [_]Hint{.{ .kind = source_kind, .width = target.width }};
            const operands = try self.elaborateOperands(op.args, &operand_hints);
            return self.makeOp(.bitcast, operands, target, hint);
        }

        if (std.mem.eql(u8, base, "sitofp") or std.mem.eql(u8, base, "uitofp")) {
            if (parts.len != 2) return error.InvalidPattern;
            const dst = try parseType(parts[1]);
            if (dst.kind != .float) return error.TypeMismatch;
            try expectArity(op.args, 1);
            const operand_hints = [_]Hint{.{ .kind = .int }};
            const operands = try self.elaborateOperands(op.args, &operand_hints);
            const typed_op: expr_ast.TypedOp = if (std.mem.eql(u8, base, "sitofp")) .sitofp else .uitofp;
            return self.makeOp(typed_op, operands, dst, hint);
        }

        if (std.mem.eql(u8, base, "fptosi") or std.mem.eql(u8, base, "fptoui")) {
            if (parts.len != 2) return error.InvalidPattern;
            const src = try parseType(parts[1]);
            if (src.kind != .float) return error.TypeMismatch;
            if (hint.kind) |hint_kind| {
                if (hint_kind != .int) return error.TypeMismatch;
            } else {
                return error.MissingResultWidth;
            }
            const dst_width = hint.width orelse return error.MissingResultWidth;
            try expectArity(op.args, 1);
            const operand_hints = [_]Hint{.{ .kind = .float, .width = src.width }};
            const operands = try self.elaborateOperands(op.args, &operand_hints);
            const typed_op: expr_ast.TypedOp = if (std.mem.eql(u8, base, "fptosi")) .fptosi else .fptoui;
            return self.makeOp(typed_op, operands, .{ .kind = .int, .width = dst_width }, hint);
        }

        if (std.mem.eql(u8, base, "fpext") or std.mem.eql(u8, base, "fptrunc")) {
            if (parts.len != 2) return error.InvalidPattern;
            const src = try parseType(parts[1]);
            if (src.kind != .float) return error.TypeMismatch;
            const dst_width: u32 = if (std.mem.eql(u8, base, "fpext")) blk: {
                if (src.width == 16) break :blk 32;
                if (src.width == 32) break :blk 64;
                return error.UnsupportedPattern;
            } else blk: {
                if (src.width == 64) break :blk 32;
                if (src.width == 32) break :blk 16;
                return error.UnsupportedPattern;
            };
            try expectArity(op.args, 1);
            const operand_hints = [_]Hint{.{ .kind = .float, .width = src.width }};
            const operands = try self.elaborateOperands(op.args, &operand_hints);
            const typed_op: expr_ast.TypedOp = if (std.mem.eql(u8, base, "fpext")) .fpext else .fptrunc;
            return self.makeOp(typed_op, operands, .{ .kind = .float, .width = dst_width }, hint);
        }

        return error.UnsupportedPattern;
    }

    fn makeOp(
        self: *Elaborator,
        typed_op: expr_ast.TypedOp,
        operands: []const expr_ast.TypedNode,
        result: TypeInfo,
        hint: Hint,
    ) BuildError!Elab {
        _ = self;
        if (hint.kind) |hint_kind| {
            if (hint_kind != result.kind) return error.TypeMismatch;
        }
        if (hint.width) |hint_width| {
            if (hint_width != result.width) return error.TypeMismatch;
        }
        return .{
            .node = .{ .op = .{
                .op = typed_op,
                .operands = operands,
                .width = result.width,
            } },
            .kind = result.kind,
            .width = result.width,
        };
    }
};

fn resultHint(program: *const analyze.Program, info: *const analyze.InstInfo, node: *const ast.PatNode) BuildError!Hint {
    switch (node.*) {
        .op => |op| {
            const is_float_to_int = std.mem.startsWith(u8, op.name, "fptosi.") or
                std.mem.startsWith(u8, op.name, "fptoui.");
            if (!is_float_to_int) return .{};
        },
        else => return .{},
    }
    for (info.operands, 0..) |_, i| {
        const class = classifyOperand(program, info, @intCast(i)) catch continue;
        if (class.kind) |kind| {
            if (kind == .int) return .{ .kind = .int, .width = class.width };
        }
    }
    return error.MissingResultWidth;
}

const Verified = union(enum) {
    ok: u32,
    failed: u32,
    invalid: BuildError,
};

fn verifyPattern(
    alloc: std.mem.Allocator,
    io: std.Io,
    z3_path: []const u8,
    program: *const analyze.Program,
    info: *const analyze.InstInfo,
) !Verified {
    const inst_ast = info.ast_inst;
    const pattern_node = inst_ast.pattern orelse return error.InvalidPattern;
    const semantics_node = inst_ast.semantics orelse return error.InvalidPattern;
    var elab: Elaborator = .{
        .alloc = alloc,
        .program = program,
        .info = info,
    };

    const root_hint = resultHint(program, info, &pattern_node) catch |err| return .{ .invalid = err };
    const lhs = elab.elaborate(&pattern_node, root_hint) catch |err| return .{ .invalid = err };
    const rhs_hint = Hint{ .kind = lhs.kind, .width = lhs.width };
    const rhs = elab.elaborate(&semantics_node, rhs_hint) catch |err| return .{ .invalid = err };
    if (lhs.kind != rhs.kind or lhs.width != rhs.width) return .{ .invalid = error.TypeMismatch };

    const result = smt.verifyExpressions(alloc, io, z3_path, elab.vars.items, &lhs.node, &rhs.node) catch |err| {
        std.debug.print("verification error: {s}\n", .{@errorName(err)});
        return .{ .invalid = error.UnsupportedPattern };
    };
    return switch (result) {
        .ok => |width| .{ .ok = width },
        .failed => |width| .{ .failed = width },
    };
}

pub const Summary = struct {
    verified: usize = 0,
    unverified: usize = 0,
    failed: usize = 0,
};

pub fn verifySpec(
    alloc: std.mem.Allocator,
    io: std.Io,
    z3_path: []const u8,
    program: *const analyze.Program,
) !Summary {
    var summary: Summary = .{};
    for (program.insts) |*info| {
        const inst_ast = info.ast_inst;
        if (inst_ast.pattern == null) continue;
        if (inst_ast.pattern_unverified) {
            summary.unverified += 1;
            continue;
        }
        const outcome = try verifyPattern(alloc, io, z3_path, program, info);
        switch (outcome) {
            .ok => summary.verified += 1,
            .failed => |width| {
                std.debug.print("FAIL {s}: width {d} counterexample\n", .{ inst_ast.name, width });
                summary.failed += 1;
            },
            .invalid => |err| {
                std.debug.print("FAIL {s}: {s}\n", .{ inst_ast.name, @errorName(err) });
                summary.failed += 1;
            },
        }
    }
    std.debug.print(
        "igtgen: {s}: verified {d} patterns, unverified {d} patterns, failed {d}\n",
        .{ program.spec.target_name, summary.verified, summary.unverified, summary.failed },
    );
    return summary;
}
