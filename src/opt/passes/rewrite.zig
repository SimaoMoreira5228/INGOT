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

pub fn rewriteFunction(func: *ir.Function) !bool {
    const alloc = func.module.ctx.alloc;
    var changed = false;
    var bindings: generated.Bindings = .{};

    for (func.blocks.items) |block| {
        var cursor = block.first;
        while (cursor) |v| {
            const next = v.next;
            if (canRewrite(v)) {
                var replacement: ?*Value = null;
                for (0..generated.rules.len) |rule_index| {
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
                }
                if (replacement) |new_value| {
                    func.replaceAllUses(v, new_value);
                    changed = true;
                }
            }
            cursor = next;
        }
    }
    return changed;
}
