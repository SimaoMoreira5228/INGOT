const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const wide_return = @import("wide_return.zig");
const Value = ir.Value;
const Type = types.Type;
const legalize = @import("mod.zig");
const Legalizer = legalize.Legalizer;
const isLegalWidth = legalize.isLegalWidth;
const nextLegalWidth = legalize.nextLegalWidth;
const returnUsesHiddenBuffer = legalize.returnUsesHiddenBuffer;
const typeNeedsLegalization = legalize.typeNeedsLegalization;

pub fn rewriteTerminator(self: *Legalizer, v: *Value) !void {
    const orig_ty = v.ty;
    switch (v.op) {
        .br => {
            var edge = switch (v.extra) {
                .br => |e| e,
                else => return error.Unsupported,
            };
            edge = try self.rewriteEdge(edge);
            v.extra = .{ .br = edge };
            try self.func.appendInst(self.block, v);
            try self.setSingle(v.id, v, orig_ty);
        },
        .brif => {
            var cond = v.operands[0];
            if (!cond.ty.isTuple()) {
                const rep = try self.repOf(cond);
                if (rep.vals.len != 1) return error.Unsupported;
                cond = rep.vals[0];
            }
            var info = switch (v.extra) {
                .brif => |b| b,
                else => return error.Unsupported,
            };
            info.then_edge = try self.rewriteEdge(info.then_edge);
            info.else_edge = try self.rewriteEdge(info.else_edge);
            v.operands = try self.ctx().alloc.dupe(*Value, &.{cond});
            v.extra = .{ .brif = info };
            try self.func.appendInst(self.block, v);
            try self.setSingle(v.id, v, orig_ty);
        },
        .ret => {
            var flat: std.ArrayList(*Value) = .empty;
            defer flat.deinit(self.alloc);
            for (v.operands) |operand| {
                if (operand.ty.isTuple()) {
                    try flat.append(self.alloc, operand);
                    continue;
                }
                const rep = try self.repOf(operand);
                for (rep.vals) |value| try flat.append(self.alloc, value);
            }
            if (self.hidden_ret_buf != null) {
                try wide_return.rewriteRet(self, v, flat.items);
                return;
            }
            v.operands = try self.ctx().alloc.dupe(*Value, flat.items);
            try self.func.appendInst(self.block, v);
            try self.setSingle(v.id, v, orig_ty);
        },
        .trap, .unreachable_, .safepoint_poll => {
            try self.defaultValue(v, orig_ty, v.source_loc, v.secret);
        },
        else => return error.Unsupported,
    }
}

pub fn rewriteCall(self: *Legalizer, v: *Value) !void {
    const orig_ty = v.ty;
    const loc = v.source_loc;
    const secret = v.secret;
    var info = switch (v.extra) {
        .call => |c| c,
        else => return error.Unsupported,
    };

    var needs_rewrite = typeNeedsLegalization(orig_ty, self.config);
    if (returnUsesHiddenBuffer(orig_ty, self.config)) needs_rewrite = true;
    for (v.operands) |operand| {
        if (typeNeedsLegalization(self.origType(operand.id), self.config)) needs_rewrite = true;
    }
    if (!needs_rewrite) {
        try self.defaultValue(v, orig_ty, loc, secret);
        return;
    }
    // NOTE: a split argument shifts the marks and the count of named arguments behind it.
    var flat: std.ArrayList(*Value) = .empty;
    defer flat.deinit(self.alloc);
    var marks: std.ArrayList(ir.ArgAbi) = .empty;
    defer marks.deinit(self.alloc);
    const first_arg: usize = if (info.callee == .indirect) 1 else 0;
    var named: ?u32 = info.named_args;
    for (v.operands, 0..) |operand, index| {
        const before = flat.items.len;
        if (operand.ty.isTuple()) {
            try flat.append(self.alloc, operand);
        } else {
            const rep = try self.repOf(operand);
            for (rep.vals) |value| try flat.append(self.alloc, value);
        }
        if (index < first_arg) continue;
        const argument = index - first_arg;
        const parts = flat.items.len - before;
        if (info.named_args) |count| {
            if (argument < count) named = named.? + @as(u32, @intCast(parts)) - 1;
        }
        if (info.args_abi.len == 0) continue;
        const mark = info.args_abi[argument];
        if (parts != 1 and (mark.layout != null or mark.place != .assigned)) return error.Unsupported;
        try marks.appendNTimes(self.alloc, mark, parts);
    }
    info.named_args = named;
    if (info.args_abi.len != 0) info.args_abi = try self.ctx().alloc.dupe(ir.ArgAbi, marks.items);
    const flat_ops = try self.ctx().alloc.dupe(*Value, flat.items);

    if (returnUsesHiddenBuffer(orig_ty, self.config)) {
        try wide_return.rewriteCall(self, v, orig_ty, info, flat_ops, loc, secret);
        return;
    }

    if (orig_ty.isVoid()) {
        v.operands = flat_ops;
        v.flags = .{};
        v.extra = .{ .call = info };
        try self.func.appendInst(self.block, v);
        try self.setSingle(v.id, v, orig_ty);
        return;
    }

    if (orig_ty.isInt()) {
        if (self.isWideBits(orig_ty.bits)) {
            const limb_ty = try self.limbType();
            const count = self.wideSlotCount(orig_ty.bits);
            const elems = try self.alloc.alloc(*const Type, count);
            for (elems) |*slot| slot.* = limb_ty;
            const tuple_ty = try self.tupleType(elems);
            if (info.tail) return error.Unsupported;
            const call_value = try self.emit(.call, tuple_ty, flat_ops, .{}, .{ .call = info }, loc, secret);
            const leaves = try self.alloc.alloc(*Value, count);
            for (0..count) |i| {
                leaves[i] = try self.emitExtract(call_value, limb_ty, @intCast(i), loc, secret);
            }
            self.reps[v.id] = .{
                .ty = self.origType(v.id),
                .bits = orig_ty.bits,
                .vals = leaves,
            };
            return;
        }
        if (!isLegalWidth(orig_ty.bits, self.config)) {
            const w = nextLegalWidth(orig_ty.bits, self.config) orelse return error.Unsupported;
            if (w > self.limbBits()) return error.Unsupported;
            const new_ty = try self.intType(w);
            v.op = .call;
            v.ty = new_ty;
            v.operands = flat_ops;
            v.flags = .{};
            v.extra = .{ .call = info };
            try self.func.appendInst(self.block, v);
            try self.setSingle(v.id, v, orig_ty);
            return;
        }
        v.op = .call;
        v.ty = orig_ty;
        v.operands = flat_ops;
        v.flags = .{};
        v.extra = .{ .call = info };
        try self.func.appendInst(self.block, v);
        try self.setSingle(v.id, v, orig_ty);
        return;
    }

    if (orig_ty.isTuple()) {
        var needs_tuple = false;
        for (orig_ty.elems) |elem| {
            if (typeNeedsLegalization(elem, self.config)) needs_tuple = true;
        }
        if (!needs_tuple) {
            v.op = .call;
            v.ty = orig_ty;
            v.operands = flat_ops;
            v.flags = .{};
            v.extra = .{ .call = info };
            try self.func.appendInst(self.block, v);
            return;
        }
        if (info.tail) return error.Unsupported;
        const flattened = try self.flattenTupleType(orig_ty);
        const call_value = try self.emit(.call, flattened.ty, flat_ops, .{}, .{ .call = info }, loc, secret);
        const leaf_count = flattened.ty.elems.len;
        const leaves = try self.alloc.alloc(*Value, leaf_count);
        for (0..leaf_count) |i| {
            leaves[i] = try self.emitExtract(call_value, flattened.ty.elems[i], @intCast(i), loc, secret);
        }
        self.tuple_reps[v.id] = .{
            .flat = leaves,
            .ranges = flattened.ranges,
        };
        return;
    }

    v.op = .call;
    v.ty = orig_ty;
    v.operands = flat_ops;
    v.flags = .{};
    v.extra = .{ .call = info };
    try self.func.appendInst(self.block, v);
    try self.setSingle(v.id, v, orig_ty);
}
