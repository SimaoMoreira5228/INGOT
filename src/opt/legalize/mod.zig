const std = @import("std");
const ir = @import("../../ir/mod.zig");
const builtin_callconv = @import("builtin_callconv.zig");
const types = @import("../../ir/types.zig");
const edit = @import("../../ir/edit.zig");
const promote = @import("promote.zig");
const wide_return = @import("wide_return.zig");

const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const Type = types.Type;

pub const Config = struct {
    legal_widths: []const u16 = &.{ 1, 8, 16, 32, 64 },
};

pub const Error = error{Unsupported} || std.mem.Allocator.Error;

const Rep = struct {
    ty: *const Type,
    bits: u16,
    vals: []*Value,
};

const LeafRange = struct {
    start: usize,
    len: usize,
    bits: u16,
    ty: *const Type,
};

const TupleRep = struct {
    flat: []*Value,
    ranges: []LeafRange,
};

pub fn isLegalWidth(bits: u16, config: Config) bool {
    for (config.legal_widths) |width| {
        if (width == bits) return true;
    }
    return false;
}

fn nextLegalWidth(bits: u16, config: Config) ?u16 {
    var best: ?u16 = null;
    for (config.legal_widths) |width| {
        if (width < bits) continue;
        if (best == null or width < best.?) best = width;
    }
    return best;
}

fn maxLegalWidth(config: Config) ?u16 {
    var best: u16 = 0;
    for (config.legal_widths) |width| {
        if (width > best) best = width;
    }
    if (best == 0) return null;
    return best;
}

fn typeNeedsLegalization(ty: *const Type, config: Config) bool {
    if (ty.isInt()) return !isLegalWidth(ty.bits, config);
    if (ty.isTuple()) {
        for (ty.elems) |elem| {
            if (typeNeedsLegalization(elem, config)) return true;
        }
    }
    return false;
}

fn returnUsesHiddenBuffer(ty: *const Type, config: Config) bool {
    return wide_return.usesHiddenBuffer(ty, maxLegalWidth(config) orelse 0);
}

fn isCheckedArithmetic(op: ir.Op) bool {
    return switch (op) {
        .add_ovf_s,
        .add_ovf_u,
        .sub_ovf_s,
        .sub_ovf_u,
        .mul_ovf_s,
        .mul_ovf_u,
        .add_trap_s,
        .add_trap_u,
        .sub_trap_s,
        .sub_trap_u,
        .mul_trap_s,
        .mul_trap_u,
        => true,
        else => false,
    };
}

fn functionNeedsLegalization(func: *const Function, config: Config) bool {
    if (typeNeedsLegalization(func.ret_type, config)) return true;
    if (returnUsesHiddenBuffer(func.ret_type, config)) return true;
    for (func.params.items) |param| {
        if (typeNeedsLegalization(param.ty, config)) return true;
    }
    for (func.blocks.items) |block| {
        for (block.params.items) |param| {
            if (typeNeedsLegalization(param.ty, config)) return true;
        }
        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            if (typeNeedsLegalization(v.ty, config)) return true;
            if (isCheckedArithmetic(v.op)) return true;
            if (returnUsesHiddenBuffer(v.ty, config)) return true;
        }
    }
    return false;
}

pub fn legalizeModule(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    config: Config,
) Error!bool {
    var changed = try builtin_callconv.lowerBuiltinConventions(module);
    for (module.functions.items) |func| {
        if (try legalizeFunction(gpa, func, config)) changed = true;
    }
    return changed;
}

const Legalizer = struct {
    gpa: std.mem.Allocator,
    alloc: std.mem.Allocator,
    func: *Function,
    config: Config,
    reps: []?Rep,
    tuple_reps: []?TupleRep,
    orig_types: []*const Type,
    orig_ret_type: *const Type,
    orig_block_params: [][]*Value,
    entry_consts: std.ArrayList(*Value),
    limb_consts: std.AutoHashMapUnmanaged(u64, *Value) = .empty,
    hidden_ret_buf: ?*Value = null,
    block: *Block = undefined,

    pub fn ctx(self: *Legalizer) *ir.Context {
        return self.func.module.ctx;
    }

    pub fn intType(self: *Legalizer, bits: u16) Error!*const Type {
        return self.ctx().typeInt(bits) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unsupported,
        };
    }

    pub fn voidType(self: *Legalizer) Error!*const Type {
        return self.ctx().typeVoid() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unsupported,
        };
    }

    pub fn tupleType(self: *Legalizer, elems: []const *const Type) Error!*const Type {
        return self.ctx().typeTuple(elems) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unsupported,
        };
    }

    pub fn ptrType(self: *Legalizer) Error!*const Type {
        return self.ctx().typePtr(0) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unsupported,
        };
    }

    pub fn floatType(self: *Legalizer, bits: u16) Error!*const Type {
        return self.ctx().typeFloat(bits) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unsupported,
        };
    }

    pub fn setOverflowTuple(
        self: *Legalizer,
        id: u32,
        result_vals: []*Value,
        result_ty: *const Type,
        overflow: *Value,
    ) Error!void {
        const flat = try self.alloc.alloc(*Value, result_vals.len + 1);
        @memcpy(flat[0..result_vals.len], result_vals);
        flat[result_vals.len] = overflow;
        const ranges = try self.alloc.alloc(LeafRange, 2);
        ranges[0] = .{
            .start = 0,
            .len = result_vals.len,
            .bits = result_ty.bits,
            .ty = result_ty,
        };
        const flag_ty = try self.intType(1);
        ranges[1] = .{
            .start = result_vals.len,
            .len = 1,
            .bits = 1,
            .ty = flag_ty,
        };
        self.tuple_reps[id] = .{ .flat = flat, .ranges = ranges };
    }

    pub fn limbBits(self: *const Legalizer) u16 {
        return maxLegalWidth(self.config) orelse 0;
    }

    pub fn limbType(self: *Legalizer) Error!*const Type {
        return self.intType(self.limbBits());
    }

    pub fn limbCount(self: *const Legalizer, bits: u16) usize {
        const limb = self.limbBits();
        if (limb == 0) return 0;
        return (@as(usize, bits) + limb - 1) / limb;
    }

    pub fn isWideBits(self: *const Legalizer, bits: u16) bool {
        return bits > self.limbBits();
    }

    pub fn leafCountForType(self: *const Legalizer, ty: *const Type) usize {
        if (ty.isInt() and self.isWideBits(ty.bits)) return self.limbCount(ty.bits);
        return 1;
    }

    pub fn leafTypeForElement(self: *Legalizer, ty: *const Type) Error!*const Type {
        if (!ty.isInt()) return ty;
        if (self.isWideBits(ty.bits)) return self.limbType();
        if (!isLegalWidth(ty.bits, self.config)) {
            const w = nextLegalWidth(ty.bits, self.config) orelse return error.Unsupported;
            if (w > self.limbBits()) return self.limbType();
            return self.intType(w);
        }
        return ty;
    }

    const FlattenedTuple = struct {
        ty: *const Type,
        ranges: []LeafRange,
    };

    pub fn flattenTupleType(self: *Legalizer, original: *const Type) Error!FlattenedTuple {
        var elem_types: std.ArrayList(*const Type) = .empty;
        defer elem_types.deinit(self.alloc);
        const ranges = try self.alloc.alloc(LeafRange, original.elems.len);
        for (original.elems, 0..) |elem, i| {
            const start = elem_types.items.len;
            const count = self.leafCountForType(elem);
            const leaf_ty = try self.leafTypeForElement(elem);
            for (0..count) |_| try elem_types.append(self.alloc, leaf_ty);
            ranges[i] = .{
                .start = start,
                .len = count,
                .bits = if (elem.isInt()) elem.bits else 0,
                .ty = elem,
            };
        }
        const ty = try self.tupleType(elem_types.items);
        return .{ .ty = ty, .ranges = ranges };
    }

    pub fn wideSlotCount(self: *const Legalizer, bits: u16) usize {
        return self.limbCount(bits);
    }

    pub fn limbConst(self: *Legalizer, value: u64, loc: ?ir.SourceLoc) Error!*Value {
        if (self.limb_consts.get(value)) |existing| return existing;
        const limb_ty = try self.limbType();
        const bytes = ir.intConstFromI128(self.ctx().alloc, limb_ty, @intCast(@as(u128, value))) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unsupported,
        };
        const constant = try self.func.newValue(.const_int, limb_ty, &.{}, .{}, .{ .int_const = bytes });
        constant.source_loc = loc;
        try self.entry_consts.append(self.alloc, constant);
        try self.limb_consts.put(self.alloc, value, constant);
        return constant;
    }

    pub fn allocSlice(self: *Legalizer, count: usize) ![]*Value {
        return self.alloc.alloc(*Value, count);
    }

    pub fn single(self: *Legalizer, v: *Value) !Rep {
        const vals = try self.allocSlice(1);
        vals[0] = v;
        return .{ .ty = v.ty, .bits = if (v.ty.isInt()) v.ty.bits else 0, .vals = vals };
    }

    pub fn origType(self: *Legalizer, id: u32) *const Type {
        return self.orig_types[id];
    }

    pub fn setSingle(self: *Legalizer, id: u32, v: *Value, orig_ty: *const Type) !void {
        _ = orig_ty;
        const original = self.orig_types[id];
        const vals = try self.allocSlice(1);
        vals[0] = v;
        self.reps[id] = .{
            .ty = original,
            .bits = if (original.isInt()) original.bits else 0,
            .vals = vals,
        };
    }

    pub fn repOf(self: *Legalizer, v: *const Value) !Rep {
        if (v.id >= self.reps.len) return error.Unsupported;
        return self.reps[v.id] orelse error.Unsupported;
    }

    pub fn emit(
        self: *Legalizer,
        op: ir.Op,
        ty: *const Type,
        operands: []const *Value,
        flags: ir.Flags,
        extra: ir.Extra,
        loc: ?ir.SourceLoc,
        secret: bool,
    ) !*Value {
        const v = try self.func.newValue(op, ty, operands, flags, extra);
        v.source_loc = loc;
        v.secret = secret;
        try self.func.appendInst(self.block, v);
        return v;
    }

    pub fn emitConstInt(self: *Legalizer, ty: *const Type, value: i128, loc: ?ir.SourceLoc) Error!*Value {
        const bytes = ir.intConstFromI128(self.ctx().alloc, ty, value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unsupported,
        };
        return self.emit(.const_int, ty, &.{}, .{}, .{ .int_const = bytes }, loc, false);
    }

    pub fn emitIntConst(self: *Legalizer, ty: *const Type, bytes: []const u8, loc: ?ir.SourceLoc) Error!*Value {
        const owned = ir.canonicalIntConst(self.ctx().alloc, ty, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unsupported,
        };
        return self.emit(.const_int, ty, &.{}, .{}, .{ .int_const = owned }, loc, false);
    }

    pub fn rewriteEdge(self: *Legalizer, edge_in: ir.Edge) !ir.Edge {
        var edge = edge_in;
        var flat: std.ArrayList(*Value) = .empty;
        defer flat.deinit(self.alloc);
        for (edge.args) |maybe_arg| {
            const arg = maybe_arg orelse return error.Unsupported;
            if (arg.ty.isTuple()) {
                try flat.append(self.alloc, arg);
                continue;
            }
            const rep = try self.repOf(arg);
            for (rep.vals) |value| try flat.append(self.alloc, value);
        }
        const args = try self.ctx().alloc.alloc(?*Value, flat.items.len);
        for (flat.items, 0..) |value, i| args[i] = value;
        edge.args = args;
        return edge;
    }

    pub fn defaultValue(self: *Legalizer, v: *Value, orig_ty: *const Type, loc: ?ir.SourceLoc, secret: bool) !void {
        _ = secret;
        const operands = try self.ctx().alloc.alloc(*Value, v.operands.len);
        for (v.operands, 0..) |operand, i| {
            if (operand.ty.isTuple()) {
                operands[i] = operand;
                continue;
            }
            const rep = try self.repOf(operand);
            if (rep.vals.len != 1) return error.Unsupported;
            operands[i] = rep.vals[0];
        }
        v.operands = operands;
        if (v.op == .alloca) {
            const info = switch (v.extra) {
                .alloca => |a| a,
                else => return error.Unsupported,
            };
            if (typeNeedsLegalization(info.elem_ty, self.config)) {
                if (!info.elem_ty.isInt()) return error.Unsupported;
                const w = nextLegalWidth(info.elem_ty.bits, self.config) orelse return error.Unsupported;
                if (w > (maxLegalWidth(self.config) orelse 0)) return error.Unsupported;
                var copy = info;
                copy.elem_ty = try self.intType(w);
                v.extra = .{ .alloca = copy };
            }
        }
        try self.func.appendInst(self.block, v);
        try self.setSingle(v.id, v, orig_ty);
        _ = loc;
    }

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

    pub fn emitExtract(self: *Legalizer, tuple_value: *Value, ty: *const Type, index: u32, loc: ?ir.SourceLoc, secret: bool) Error!*Value {
        return self.emit(.extract, ty, &.{tuple_value}, .{}, .{ .extract_index = index }, loc, secret);
    }

    pub fn rewriteCall(self: *Legalizer, v: *Value) !void {
        const orig_ty = v.ty;
        const loc = v.source_loc;
        const secret = v.secret;
        const info = switch (v.extra) {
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

    pub fn newParam(self: *Legalizer, original: *Value, ty: *const Type, block: ?*Block) Error!*Value {
        const param = try self.func.newValue(.param, ty, &.{}, .{}, .none);
        param.source_loc = original.source_loc;
        param.block = block;
        return param;
    }

    pub fn processFunction(self: *Legalizer) !void {
        const func = self.func;
        const block_count = @max(func.next_block_id, @as(u32, @intCast(func.blocks.items.len)));
        const orig_block_params = try self.alloc.alloc([]*Value, block_count);
        for (orig_block_params) |*slot| slot.* = &.{};
        for (func.blocks.items) |block| {
            if (block.id >= block_count) continue;
            const original = try self.alloc.alloc(*Value, block.params.items.len);
            @memcpy(original, block.params.items);
            orig_block_params[block.id] = original;
        }
        self.orig_block_params = orig_block_params;
        self.orig_ret_type = func.ret_type;

        const orig_ret = self.orig_ret_type;
        const hidden_ret = returnUsesHiddenBuffer(orig_ret, self.config);

        var new_func_params: std.ArrayList(*Value) = .empty;
        defer new_func_params.deinit(self.alloc);
        if (hidden_ret) {
            const buf = try wide_return.createHiddenParam(self);
            try new_func_params.append(self.alloc, buf);
        }
        const limb_ty = try self.limbType();
        for (func.params.items) |param| {
            const orig_ty = param.ty;
            if (orig_ty.isInt() and self.isWideBits(orig_ty.bits)) {
                const count = self.wideSlotCount(orig_ty.bits);
                const limbs = try self.alloc.alloc(*Value, count);
                for (0..count) |i| {
                    limbs[i] = try self.newParam(param, limb_ty, null);
                    try new_func_params.append(self.alloc, limbs[i]);
                }
                self.reps[param.id] = .{
                    .ty = orig_ty,
                    .bits = orig_ty.bits,
                    .vals = limbs,
                };
                continue;
            }
            if (orig_ty.isInt() and !isLegalWidth(orig_ty.bits, self.config)) {
                const w = nextLegalWidth(orig_ty.bits, self.config) orelse return error.Unsupported;
                if (w > self.limbBits()) return error.Unsupported;
                param.ty = try self.intType(w);
            }
            try self.setSingle(param.id, param, orig_ty);
            try new_func_params.append(self.alloc, param);
        }
        func.params.clearRetainingCapacity();
        try func.params.appendSlice(self.ctx().alloc, new_func_params.items);
        for (func.params.items, 0..) |param, i| param.param_index = @intCast(i);

        if (hidden_ret) {
            func.ret_type = try self.voidType();
        } else if (orig_ret.isInt() and !isLegalWidth(orig_ret.bits, self.config)) {
            if (self.isWideBits(orig_ret.bits)) {
                const count = self.wideSlotCount(orig_ret.bits);
                const elems = try self.alloc.alloc(*const Type, count);
                for (elems) |*slot| slot.* = limb_ty;
                func.ret_type = try self.tupleType(elems);
            } else {
                const w = nextLegalWidth(orig_ret.bits, self.config) orelse return error.Unsupported;
                if (w > self.limbBits()) return error.Unsupported;
                func.ret_type = try self.intType(w);
            }
        } else if (orig_ret.isTuple() and typeNeedsLegalization(orig_ret, self.config)) {
            const flattened = try self.flattenTupleType(orig_ret);
            func.ret_type = flattened.ty;
        }

        for (func.blocks.items) |block| {
            const original = if (block.id < block_count) orig_block_params[block.id] else &.{};
            var new_params: std.ArrayList(*Value) = .empty;
            defer new_params.deinit(self.alloc);
            for (original) |param| {
                const orig_ty = param.ty;
                if (orig_ty.isInt() and self.isWideBits(orig_ty.bits)) {
                    const count = self.wideSlotCount(orig_ty.bits);
                    const limbs = try self.alloc.alloc(*Value, count);
                    for (0..count) |i| {
                        limbs[i] = try self.newParam(param, limb_ty, block);
                        try new_params.append(self.alloc, limbs[i]);
                    }
                    self.reps[param.id] = .{
                        .ty = orig_ty,
                        .bits = orig_ty.bits,
                        .vals = limbs,
                    };
                    param.block = null;
                    continue;
                }
                if (orig_ty.isInt() and !isLegalWidth(orig_ty.bits, self.config)) {
                    const w = nextLegalWidth(orig_ty.bits, self.config) orelse return error.Unsupported;
                    if (w > self.limbBits()) return error.Unsupported;
                    param.ty = try self.intType(w);
                }
                try self.setSingle(param.id, param, orig_ty);
                try new_params.append(self.alloc, param);
            }
            block.params.clearRetainingCapacity();
            try block.params.appendSlice(self.ctx().alloc, new_params.items);
            for (block.params.items, 0..) |param, i| param.param_index = @intCast(i);
        }

        const order = try buildBlockOrder(self.alloc, func);
        const PendingTerm = struct { block: *Block, value: *Value };
        var pending = std.ArrayList(PendingTerm).empty;
        defer pending.deinit(self.alloc);

        for (order) |block| {
            self.block = block;
            var old: std.ArrayList(*Value) = .empty;
            defer old.deinit(self.alloc);
            var cur = block.first;
            while (cur) |v| : (cur = v.next) {
                try old.append(self.alloc, v);
            }
            block.first = null;
            block.last = null;
            for (old.items) |v| {
                v.prev = null;
                v.next = null;
                v.block = null;
            }
            for (old.items) |v| {
                if (v.op.isTerminator()) {
                    try pending.append(self.alloc, .{ .block = block, .value = v });
                    continue;
                }
                if (v.op == .call) {
                    try self.rewriteCall(v);
                } else {
                    try promote.rewriteValue(self, v);
                }
            }
        }

        for (pending.items) |entry| {
            self.block = entry.block;
            try self.rewriteTerminator(entry.value);
        }

        if (self.entry_consts.items.len > 0) {
            const entry = func.entry orelse return error.Unsupported;
            const old_first = entry.first;
            var previous: ?*Value = null;
            for (self.entry_consts.items) |constant| {
                constant.block = entry;
                constant.prev = previous;
                if (previous) |prev| prev.next = constant else entry.first = constant;
                previous = constant;
            }
            if (previous) |last| {
                last.next = old_first;
                if (old_first) |first| first.prev = last else entry.last = last;
            }
        }
    }
};

fn buildBlockOrder(alloc: std.mem.Allocator, func: *const Function) ![]*Block {
    const visited = try alloc.alloc(bool, func.next_block_id);
    @memset(visited, false);
    var order: std.ArrayList(*Block) = .empty;
    defer order.deinit(alloc);
    var stack: std.ArrayList(*Block) = .empty;
    defer stack.deinit(alloc);
    if (func.entry) |entry| {
        if (entry.id < visited.len) {
            visited[entry.id] = true;
            try stack.append(alloc, entry);
        }
    }
    while (stack.pop()) |block| {
        try order.append(alloc, block);
        const term = block.last orelse continue;
        switch (term.extra) {
            .br => |edge| {
                if (edge.block.id < visited.len and !visited[edge.block.id]) {
                    visited[edge.block.id] = true;
                    try stack.append(alloc, edge.block);
                }
            },
            .brif => |info| {
                if (info.else_edge.block.id < visited.len and !visited[info.else_edge.block.id]) {
                    visited[info.else_edge.block.id] = true;
                    try stack.append(alloc, info.else_edge.block);
                }
                if (info.then_edge.block.id < visited.len and !visited[info.then_edge.block.id]) {
                    visited[info.then_edge.block.id] = true;
                    try stack.append(alloc, info.then_edge.block);
                }
            },
            else => {},
        }
    }
    for (func.blocks.items) |block| {
        if (block.id >= visited.len or !visited[block.id]) {
            try order.append(alloc, block);
            if (block.id < visited.len) visited[block.id] = true;
        }
    }
    return order.toOwnedSlice(alloc);
}

fn legalizeFunction(
    gpa: std.mem.Allocator,
    func: *Function,
    config: Config,
) Error!bool {
    if (!functionNeedsLegalization(func, config)) return false;

    const orig_next_id = func.next_value_id;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const reps = try alloc.alloc(?Rep, orig_next_id);
    @memset(reps, null);
    const tuple_reps = try alloc.alloc(?TupleRep, orig_next_id);
    @memset(tuple_reps, null);
    const orig_types = try alloc.alloc(*const Type, orig_next_id);
    for (func.values.items) |value| {
        if (value.id < orig_next_id) orig_types[value.id] = value.ty;
    }
    for (func.params.items) |param| {
        if (param.id < orig_next_id) orig_types[param.id] = param.ty;
    }
    for (func.blocks.items) |block| {
        for (block.params.items) |param| {
            if (param.id < orig_next_id) orig_types[param.id] = param.ty;
        }
        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            if (v.id < orig_next_id) orig_types[v.id] = v.ty;
        }
    }

    var legalizer = Legalizer{
        .gpa = gpa,
        .alloc = alloc,
        .func = func,
        .config = config,
        .reps = reps,
        .tuple_reps = tuple_reps,
        .orig_types = orig_types,
        .orig_ret_type = func.ret_type,
        .orig_block_params = &.{},
        .entry_consts = .empty,
    };
    try legalizer.processFunction();
    edit.compactValues(func);
    return true;
}
