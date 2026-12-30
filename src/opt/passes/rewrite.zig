const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const generated = @import("rules_generated");

const Value = ir.Value;
const Block = ir.Block;
const Type = ir.Type;

const RewriteError = error{
    OutOfMemory,
    UnsupportedRule,
};

const Builder = struct {
    func: *ir.Function,
    block: *Block,
    before: *Value,
    alloc: std.mem.Allocator,

    fn emit(
        self: *Builder,
        op: ir.Op,
        ty: *const Type,
        operands: []const *Value,
        flags: ir.Flags,
        extra: ir.Extra,
    ) !*Value {
        const value = try self.func.newValue(op, ty, operands, flags, extra);
        value.source_loc = self.before.source_loc;
        edit.insertBefore(self.block, self.before, value);
        return value;
    }
};

fn toIrFlags(flags: generated.Flags) ir.Flags {
    return .{
        .nsw = flags.nsw,
        .nuw = flags.nuw,
        .exact = flags.exact,
        .inbounds = flags.inbounds,
        .nnan = flags.nnan,
        .ninf = flags.ninf,
        .nsz = flags.nsz,
        .reassoc = flags.reassoc,
        .contract = flags.contract,
        .arcp = flags.arcp,
        .volatile_ = flags.volatile_,
    };
}

const OpMapping = struct {
    op: ir.Op,
    pred: ?ir.CmpPred = null,
};

fn mapOp(tag: generated.OpTag) OpMapping {
    return switch (tag) {
        .add => .{ .op = .add },
        .sub => .{ .op = .sub },
        .mul => .{ .op = .mul },
        .and_ => .{ .op = .and_ },
        .or_ => .{ .op = .or_ },
        .xor => .{ .op = .xor },
        .shl => .{ .op = .shl },
        .lshr => .{ .op = .lshr },
        .ashr => .{ .op = .ashr },
        .fadd => .{ .op = .fadd },
        .fsub => .{ .op = .fsub },
        .fmul => .{ .op = .fmul },
        .fdiv => .{ .op = .fdiv },
        .fneg => .{ .op = .fneg },
        .fabs => .{ .op = .fabs },
        .select => .{ .op = .select },
        .icmp_eq => .{ .op = .icmp, .pred = .eq },
        .icmp_ne => .{ .op = .icmp, .pred = .ne },
        .icmp_ult => .{ .op = .icmp, .pred = .ult },
        .icmp_ule => .{ .op = .icmp, .pred = .ule },
        .icmp_ugt => .{ .op = .icmp, .pred = .ugt },
        .icmp_uge => .{ .op = .icmp, .pred = .uge },
        .icmp_slt => .{ .op = .icmp, .pred = .slt },
        .icmp_sle => .{ .op = .icmp, .pred = .sle },
        .icmp_sgt => .{ .op = .icmp, .pred = .sgt },
        .icmp_sge => .{ .op = .icmp, .pred = .sge },
    };
}

fn boundValue(bindings: *const generated.Bindings, slot: u8) *Value {
    return @ptrCast(@alignCast(bindings.values[slot].?));
}

fn boundConst(bindings: *const generated.Bindings, slot: u8) *Value {
    return @ptrCast(@alignCast(bindings.consts[slot].?));
}

fn buildNode(
    builder: *Builder,
    bindings: *const generated.Bindings,
    node: *const generated.Rhs,
    expected_ty: ?*const Type,
) RewriteError!*Value {
    switch (node.*) {
        .value => |slot| return boundValue(bindings, slot),
        .const_var => |slot| return boundConst(bindings, slot),
        .const_lit => |literal| {
            const ty = expected_ty orelse return error.UnsupportedRule;
            if (!ty.isInt()) return error.UnsupportedRule;
            const bytes = ir.intConstFromI128(builder.alloc, ty, literal) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.UnsupportedRule,
            };
            return builder.emit(.const_int, ty, &.{}, .{}, .{ .int_const = bytes });
        },
        .op => |op| {
            const mapped = mapOp(op.op);
            const flags = toIrFlags(op.flags);
            if (mapped.op.isBinaryInt() or mapped.op.isBinaryFloat()) {
                const ty = expected_ty orelse return error.UnsupportedRule;
                const lhs = try buildNode(builder, bindings, &op.args[0], ty);
                const rhs = try buildNode(builder, bindings, &op.args[1], ty);
                return builder.emit(mapped.op, ty, &.{ lhs, rhs }, flags, .none);
            }
            if (mapped.op == .fneg or mapped.op == .fabs) {
                const ty = expected_ty orelse return error.UnsupportedRule;
                const operand = try buildNode(builder, bindings, &op.args[0], ty);
                return builder.emit(mapped.op, ty, &.{operand}, flags, .none);
            }
            if (mapped.op == .select) {
                const ty = expected_ty orelse return error.UnsupportedRule;
                const cond_ty = builder.func.module.ctx.typeInt(1) catch return error.UnsupportedRule;
                const cond = try buildNode(builder, bindings, &op.args[0], cond_ty);
                const if_true = try buildNode(builder, bindings, &op.args[1], ty);
                const if_false = try buildNode(builder, bindings, &op.args[2], ty);
                return builder.emit(.select, ty, &.{ cond, if_true, if_false }, flags, .none);
            }
            if (mapped.op == .icmp) {
                const pred = mapped.pred orelse return error.UnsupportedRule;
                const arg0 = &op.args[0];
                const operand_ty = switch (arg0.*) {
                    .value => |slot| boundValue(bindings, slot).ty,
                    .const_var => |slot| boundConst(bindings, slot).ty,
                    else => return error.UnsupportedRule,
                };
                const lhs = try buildNode(builder, bindings, arg0, operand_ty);
                const rhs = try buildNode(builder, bindings, &op.args[1], operand_ty);
                const result_ty = expected_ty orelse (builder.func.module.ctx.typeInt(1) catch return error.UnsupportedRule);
                return builder.emit(.icmp, result_ty, &.{ lhs, rhs }, flags, .{ .cmp = pred });
            }
            return error.UnsupportedRule;
        },
    }
}

fn canRewrite(v: *const Value) bool {
    if (v.block == null) return false;
    if (!v.op.isPure()) return false;
    if (v.secret or v.frame_state.len != 0) return false;
    if (v.trap_code != 0) return false;
    return switch (v.op) {
        .param, .const_int, .const_float, .const_null => false,
        else => true,
    };
}

const TruthTest = struct { truth: *Value, negated: bool };

fn truthTest(v: *const Value) ?TruthTest {
    if (v.op != .icmp or v.extra != .cmp or v.operands.len != 2) return null;
    if (v.extra.cmp != .eq and v.extra.cmp != .ne) return null;
    var truth = v.operands[0];
    const zero = v.operands[1];
    if (zero.op != .const_int or zero.extra != .int_const) return null;
    for (zero.extra.int_const) |byte| {
        if (byte != 0) return null;
    }
    while (truth.op == .zext or truth.op == .sext) truth = truth.operands[0];
    if (!truth.ty.isInt() or truth.ty.bits != 1) return null;
    return .{ .truth = truth, .negated = v.extra.cmp == .eq };
}

// NOTE: a flag written as one of two constants and then compared says no more than the condition did.
fn selectedTest(v: *const Value) ?TruthTest {
    if (v.op != .icmp or v.extra != .cmp or v.operands.len != 2 or v.ty.isVector()) return null;
    if (v.extra.cmp != .eq and v.extra.cmp != .ne) return null;
    const chosen = v.operands[0];
    if (chosen.op != .select or chosen.operands.len != 3) return null;
    const constant = v.operands[1];
    const arms = chosen.operands[1..3];
    for ([_]*const Value{ arms[0], arms[1], constant }) |value| {
        if (value.op != .const_int or value.extra != .int_const) return null;
    }
    const when_true = std.mem.eql(u8, arms[0].extra.int_const, constant.extra.int_const);
    const when_false = std.mem.eql(u8, arms[1].extra.int_const, constant.extra.int_const);
    if (when_true == when_false) return null;
    return .{ .truth = chosen.operands[0], .negated = when_true != (v.extra.cmp == .eq) };
}

fn narrowCompare(func: *ir.Function, block: *ir.Block, v: *Value) !bool {
    if (v.op != .icmp or v.extra != .cmp or v.operands.len != 2 or v.ty.isVector()) return false;
    const extended = v.operands[0];
    if (extended.op != .sext and extended.op != .zext) return false;
    const narrow = extended.operands[0].ty;
    if (!narrow.isInt() or (narrow.bits != 8 and narrow.bits != 16 and narrow.bits != 32)) return false;
    const constant = v.operands[1];
    if (constant.op != .const_int or constant.extra != .int_const) return false;
    const bytes = constant.extra.int_const;
    const kept = narrow.bits / 8;
    if (bytes.len < kept) return false;
    const fill: u8 = if (extended.op == .sext and bytes[kept - 1] & 0x80 != 0) 0xff else 0;
    for (bytes[kept..]) |byte| {
        if (byte != fill) return false;
    }

    const copy = try func.module.ctx.alloc.dupe(u8, bytes[0..kept]);
    const small = try func.newValue(.const_int, narrow, &.{}, .{}, .{ .int_const = copy });
    small.source_loc = v.source_loc;
    edit.insertBefore(block, v, small);
    if (extended.op == .zext) v.extra = .{ .cmp = switch (v.extra.cmp) {
        .slt => .ult,
        .sle => .ule,
        .sgt => .ugt,
        .sge => .uge,
        else => |same| same,
    } };
    v.operands[0] = extended.operands[0];
    v.operands[1] = small;
    return true;
}

fn inverse(predicate: ir.CmpPred) ir.CmpPred {
    return switch (predicate) {
        .eq => .ne,
        .ne => .eq,
        .slt => .sge,
        .sle => .sgt,
        .sgt => .sle,
        .sge => .slt,
        .ult => .uge,
        .ule => .ugt,
        .ugt => .ule,
        .uge => .ult,
        else => unreachable,
    };
}

pub fn rewriteFunction(temp: std.mem.Allocator, func: *ir.Function) !bool {
    var forwards: ir.Forwarding = .{};
    defer forwards.deinit(temp);
    const alloc = func.module.ctx.alloc;
    var changed = false;
    var bindings: generated.Bindings = .{};

    for (func.blocks.items) |block| {
        var cursor = block.first;
        while (cursor) |v| {
            const next = v.next;
            for (v.operands) |*operand| {
                operand.* = forwards.resolve(operand.*);
            }
            if (canRewrite(v)) {
                var replacement: ?*Value = null;
                if (try narrowCompare(func, block, v)) changed = true;
                if (truthTest(v) orelse selectedTest(v)) |found| {
                    if (!found.negated) {
                        replacement = found.truth;
                    } else if (found.truth.op == .icmp) {
                        v.operands[0] = found.truth.operands[0];
                        v.operands[1] = found.truth.operands[1];
                        v.extra = .{ .cmp = inverse(found.truth.extra.cmp) };
                        changed = true;
                    }
                }
                if (replacement == null) for (0..generated.rules.len) |rule_index| {
                    bindings = .{};
                    if (!generated.match(rule_index, v, &bindings)) continue;
                    var builder: Builder = .{
                        .func = func,
                        .block = block,
                        .before = v,
                        .alloc = alloc,
                    };
                    const built = buildNode(&builder, &bindings, &generated.rules[rule_index].rhs, v.ty) catch |err| switch (err) {
                        error.UnsupportedRule => continue,
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                    if (built != v) {
                        replacement = built;
                        break;
                    }
                };
                if (replacement) |new_value| {
                    const target = forwards.resolve(new_value);
                    if (target != v) {
                        try forwards.put(temp, v, target);
                        changed = true;
                    }
                }
            }
            cursor = next;
        }
    }
    forwards.apply(func);
    return changed;
}
