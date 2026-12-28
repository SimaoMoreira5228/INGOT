const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const edit = @import("../../ir/edit.zig");
const block_order = @import("../../ir/block_order.zig");
const registers = @import("vector_width.zig");

const Type = types.Type;
const Value = ir.Value;

pub const Error = error{Unsupported} || std.mem.Allocator.Error;

// NOTE: a mask splits as the comparison that made it did, so consumers regroup it to their own width.
pub fn run(gpa: std.mem.Allocator, module: *ir.Module, width: registers.Width) Error!void {
    for (module.functions.items) |func| {
        const own: registers.Width = if (func.features.avx2) .avx2 else width;
        if (!needsSplit(func, own)) continue;

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        var pass = Pass{ .arena = arena_state.allocator(), .func = func, .width = own };
        try pass.rewrite();
    }
}

fn needsSplit(func: *const ir.Function, width: registers.Width) bool {
    for (func.values.items) |value| {
        if (width.splits(value.ty) or isWideAlloca(value, width)) return true;
    }
    return false;
}

fn isWideAlloca(value: *const Value, width: registers.Width) bool {
    return value.op == .alloca and value.extra == .alloca and width.splits(value.extra.alloca.elem_ty);
}

fn isMask(ty: *const Type) bool {
    return ty.isVector() and ty.elem.?.isInt() and ty.elem.?.bits == 1;
}

const Pass = struct {
    arena: std.mem.Allocator,
    func: *ir.Function,
    width: registers.Width,
    parts: std.AutoHashMapUnmanaged(*Value, []*Value) = .empty,
    split_params: std.AutoHashMapUnmanaged(*ir.Block, []const bool) = .empty,
    forwards: ir.Forwarding = .{},
    dead: std.AutoArrayHashMapUnmanaged(*Value, void) = .empty,
    at: *Value = undefined,

    fn rewrite(self: *Pass) Error!void {
        for (self.func.blocks.items) |block| try self.splitParams(block);

        const order = try block_order.definitionsFirst(self.arena, self.func);
        for (order) |block| {
            var next = block.first;
            while (next) |value| {
                next = value.next;
                if (isWideAlloca(value, self.width)) {
                    self.at = value;
                    try self.alloca(value);
                    continue;
                }
                if (value.op.isTerminator() or !self.involved(value)) continue;
                self.at = value;
                try self.instruction(value);
            }
        }

        for (self.func.blocks.items) |block| try self.splitEdges(block);
        self.forwards.apply(self.func);
        try self.rejectStrayUses();
        for (self.dead.keys()) |value| edit.removeInstruction(value.block.?, value);
        edit.compactValues(self.func);
    }

    fn splitParams(self: *Pass, block: *ir.Block) Error!void {
        const alloc = self.func.module.ctx.alloc;
        const split = try self.arena.alloc(bool, block.params.items.len);
        var params: std.ArrayList(*Value) = .empty;
        var changed = false;
        for (block.params.items, split) |param, *is_split| {
            is_split.* = self.width.splits(param.ty) and !isMask(param.ty);
            if (!is_split.*) {
                try params.append(alloc, param);
                continue;
            }

            const per = self.width.lanesPer(param.ty);
            const pieces = try self.arena.alloc(*Value, param.ty.lanes / per);
            const piece_ty = try self.pieceType(param.ty.elem.?, per);
            for (pieces) |*piece| {
                piece.* = try self.func.newValue(.param, piece_ty, &.{}, .{}, .none);
                piece.*.block = block;
                piece.*.source_loc = param.source_loc;
                piece.*.secret = param.secret;
                try params.append(alloc, piece.*);
            }
            try self.parts.put(self.arena, param, pieces);
            param.block = null;
            changed = true;
        }
        try self.split_params.put(self.arena, block, split);
        if (!changed) return;

        block.params = params;
        for (params.items, 0..) |param, index| param.param_index = @intCast(index);
    }

    fn splitEdges(self: *Pass, block: *ir.Block) Error!void {
        const term = block.last orelse return;
        var edges = term.edges();
        while (edges.next()) |edge| {
            const split = self.split_params.get(edge.block) orelse continue;
            if (std.mem.indexOfScalar(bool, split, true) == null) continue;
            if (split.len != edge.args.len) return error.Unsupported;

            var args: std.ArrayList(?*Value) = .empty;
            for (edge.args, split) |maybe_arg, is_split| {
                if (!is_split) {
                    try args.append(self.func.module.ctx.alloc, maybe_arg);
                    continue;
                }
                const arg = maybe_arg orelse return error.Unsupported;
                for (try self.piecesOf(arg)) |piece| try args.append(self.func.module.ctx.alloc, piece);
            }
            edge.args = args.items;
        }
    }

    fn involved(self: *const Pass, value: *const Value) bool {
        if (self.width.splits(value.ty)) return true;
        for (value.operands) |operand| {
            if (self.parts.contains(operand) or self.width.splits(operand.ty)) return true;
        }
        return false;
    }

    fn instruction(self: *Pass, value: *Value) Error!void {
        switch (value.op) {
            .add,
            .sub,
            .mul,
            .udiv,
            .sdiv,
            .urem,
            .srem,
            .udiv_safe,
            .sdiv_safe,
            .urem_safe,
            .srem_safe,
            .and_,
            .or_,
            .xor,
            .shl,
            .lshr,
            .ashr,
            .fadd,
            .fsub,
            .fmul,
            .fdiv,
            .fneg,
            .fabs,
            .freeze,
            => try self.elementwise(value),
            .icmp, .fcmp => try self.compare(value),
            .select => try self.select(value),
            .sext, .zext => try self.widenMask(value),
            .splat => try self.splat(value),
            .extract => try self.extract(value),
            .insert => try self.insert(value),
            .shuffle => try self.shuffle(value),
            .load => try self.load(value),
            .store => try self.store(value),
            .bitcast => try self.bitcast(value),
            else => return error.Unsupported,
        }
    }

    fn alloca(self: *Pass, value: *Value) Error!void {
        var info = value.extra.alloca;
        const words = info.elem_ty.sizeBytes() / 8;
        const word = try self.intType(64);
        if (words * 8 != info.elem_ty.sizeBytes()) return error.Unsupported;

        var count = try self.constant(word, words);
        if (value.operands.len == 1) {
            const elements = self.forwards.resolve(value.operands[0]);
            if (elements.op == .const_int) {
                const number = ir.intConstToU64(elements.extra.int_const) orelse return error.Unsupported;
                count = try self.constant(word, std.math.mul(u64, number, words) catch return error.Unsupported);
            } else {
                if (elements.ty != word) return error.Unsupported;
                count = try self.emit(.mul, word, &.{ elements, count }, .none);
            }
        }
        info.elem_ty = word;
        value.operands = try self.func.module.ctx.alloc.dupe(*Value, &.{count});
        value.extra = .{ .alloca = info };
    }

    fn emit(self: *Pass, op: ir.Op, ty: *const Type, operands: []const *Value, extra: ir.Extra) Error!*Value {
        const made = try self.func.newValue(op, ty, operands, .{}, extra);
        made.source_loc = self.at.source_loc;
        made.secret = self.at.secret;
        edit.insertBefore(self.at.block.?, self.at, made);
        return made;
    }

    fn emitLike(self: *Pass, value: *Value, ty: *const Type, operands: []const *Value) Error!*Value {
        const made = try self.emit(value.op, ty, operands, value.extra);
        made.flags = value.flags;
        return made;
    }

    fn pieceType(self: *Pass, elem: *const Type, lanes: u32) Error!*const Type {
        if (lanes == 1) return elem;
        return self.func.module.ctx.typeVector(lanes, elem, false) catch return error.OutOfMemory;
    }

    fn intType(self: *Pass, bits: u32) Error!*const Type {
        return self.func.module.ctx.typeInt(bits) catch return error.OutOfMemory;
    }

    fn constant(self: *Pass, ty: *const Type, number: u64) Error!*Value {
        const bytes = ir.intConstFromI128(self.func.module.ctx.alloc, ty, number) catch return error.OutOfMemory;
        return self.emit(.const_int, ty, &.{}, .{ .int_const = bytes });
    }

    fn piecesOf(self: *Pass, value: *Value) Error![]*Value {
        const source = self.forwards.resolve(value);
        if (self.parts.get(source)) |pieces| {
            for (pieces) |*piece| piece.* = self.forwards.resolve(piece.*);
            return pieces;
        }
        if (self.width.splits(source.ty) and !isMask(source.ty)) return error.Unsupported;
        return self.arena.dupe(*Value, &.{source});
    }

    fn element(self: *Pass, pieces: []const *Value, total_lanes: u32, index: u32) Error!*Value {
        const per: u32 = total_lanes / @as(u32, @intCast(pieces.len));
        if (per == 1) return pieces[index];
        const piece = pieces[index / per];
        return self.emit(.extract, piece.ty.elem.?, &.{piece}, .{ .extract_index = index % per });
    }

    fn assemble(self: *Pass, lanes: []const *Value) Error!*Value {
        if (lanes.len == 1) return lanes[0];
        const ty = try self.pieceType(lanes[0].ty, @intCast(lanes.len));
        var result = try self.emit(.splat, ty, &.{lanes[0]}, .none);
        for (lanes[1..], 1..) |lane, index| {
            result = try self.emit(.insert, ty, &.{ result, lane }, .{ .insert_lane = @intCast(index) });
        }
        return result;
    }

    fn maskPieces(self: *Pass, mask: *Value, per: u32, data_bits: u16) Error![]*Value {
        const source = try self.piecesOf(mask);
        const lanes = mask.ty.lanes;
        if (lanes / @as(u32, @intCast(source.len)) == per) return source;

        const pieces = try self.arena.alloc(*Value, lanes / per);
        const lane_ty = try self.intType(data_bits);
        const bits = try self.arena.alloc(*Value, per);
        for (pieces, 0..) |*piece, group| {
            for (bits, 0..) |*bit, index| {
                bit.* = try self.element(source, lanes, @intCast(group * per + index));
            }
            if (per == 1) {
                piece.* = bits[0];
                continue;
            }
            for (bits) |*bit| bit.* = try self.emit(.zext, lane_ty, &.{bit.*}, .none);
            const widened = try self.assemble(bits);
            const zero = try self.emit(.splat, widened.ty, &.{try self.constant(lane_ty, 0)}, .none);
            const mask_ty = try self.pieceType(try self.intType(1), per);
            piece.* = try self.emit(.icmp, mask_ty, &.{ widened, zero }, .{ .cmp = .ne });
        }
        return pieces;
    }

    fn finish(self: *Pass, value: *Value, pieces: []*Value) Error!void {
        if (value.ty.isVector() and (self.width.splits(value.ty) or isMask(value.ty))) {
            try self.parts.put(self.arena, value, pieces);
        } else {
            if (pieces.len != 1) return error.Unsupported;
            try self.forwards.put(self.arena, value, pieces[0]);
        }
        try self.dead.put(self.arena, value, {});
    }

    fn one(self: *Pass, value: *Value, piece: *Value) Error!void {
        try self.finish(value, try self.arena.dupe(*Value, &.{piece}));
    }

    fn elementwise(self: *Pass, value: *Value) Error!void {
        const operands = try self.arena.alloc([]*Value, value.operands.len);
        var per: u32 = undefined;
        var elem: *const Type = undefined;
        if (isMask(value.ty)) {
            const first = try self.piecesOf(value.operands[0]);
            per = value.ty.lanes / @as(u32, @intCast(first.len));
            elem = value.ty.elem.?;
            for (value.operands, operands) |operand, *pieces| pieces.* = try self.maskPieces(operand, per, 32);
        } else {
            if (!value.ty.isVector()) return error.Unsupported;
            per = self.width.lanesPer(value.ty);
            elem = value.ty.elem.?;
            for (value.operands, operands) |operand, *pieces| pieces.* = try self.piecesOf(operand);
        }

        const results = try self.arena.alloc(*Value, value.ty.lanes / per);
        const ty = try self.pieceType(elem, per);
        const inputs = try self.arena.alloc(*Value, value.operands.len);
        for (results, 0..) |*result, index| {
            for (operands, inputs) |pieces, *input| input.* = pieces[index];
            result.* = try self.emitLike(value, ty, inputs);
        }
        try self.finish(value, results);
    }

    fn compare(self: *Pass, value: *Value) Error!void {
        if (!value.ty.isVector()) return error.Unsupported;
        const left = try self.piecesOf(value.operands[0]);
        const right = try self.piecesOf(value.operands[1]);
        const per = value.ty.lanes / @as(u32, @intCast(left.len));
        const ty = try self.pieceType(value.ty.elem.?, per);
        const results = try self.arena.alloc(*Value, left.len);
        for (results, left, right) |*result, lhs, rhs| {
            result.* = try self.emitLike(value, ty, &.{ lhs, rhs });
        }
        try self.finish(value, results);
    }

    fn select(self: *Pass, value: *Value) Error!void {
        if (!value.ty.isVector() or isMask(value.ty)) return error.Unsupported;
        const per = self.width.lanesPer(value.ty);
        const condition = value.operands[0];
        const yes = try self.piecesOf(value.operands[1]);
        const no = try self.piecesOf(value.operands[2]);
        const masks: ?[]*Value = if (condition.ty.isVector())
            try self.maskPieces(condition, per, value.ty.elem.?.bits)
        else
            null;

        const ty = try self.pieceType(value.ty.elem.?, per);
        const results = try self.arena.alloc(*Value, yes.len);
        for (results, yes, no, 0..) |*result, lhs, rhs, index| {
            const chosen = if (masks) |pieces| pieces[index] else self.forwards.resolve(condition);
            result.* = try self.emitLike(value, ty, &.{ chosen, lhs, rhs });
        }
        try self.finish(value, results);
    }

    fn widenMask(self: *Pass, value: *Value) Error!void {
        const source = value.operands[0];
        if (!value.ty.isVector() or !isMask(source.ty)) return error.Unsupported;
        const per = self.width.lanesPer(value.ty);
        const masks = try self.maskPieces(source, per, value.ty.elem.?.bits);
        const ty = try self.pieceType(value.ty.elem.?, per);
        const results = try self.arena.alloc(*Value, masks.len);
        for (results, masks) |*result, mask| result.* = try self.emitLike(value, ty, &.{mask});
        try self.finish(value, results);
    }

    fn splat(self: *Pass, value: *Value) Error!void {
        const per = self.width.lanesPer(value.ty);
        const scalar = self.forwards.resolve(value.operands[0]);
        const piece = if (per == 1)
            scalar
        else
            try self.emit(.splat, try self.pieceType(value.ty.elem.?, per), &.{scalar}, .none);
        const results = try self.arena.alloc(*Value, value.ty.lanes / per);
        @memset(results, piece);
        try self.finish(value, results);
    }

    fn extract(self: *Pass, value: *Value) Error!void {
        const source = value.operands[0];
        if (!source.ty.isVector()) return error.Unsupported;
        const pieces = try self.piecesOf(source);
        const lane = try self.element(pieces, source.ty.lanes, value.extra.extract_index);
        try self.forwards.put(self.arena, value, lane);
        try self.dead.put(self.arena, value, {});
    }

    fn insert(self: *Pass, value: *Value) Error!void {
        const results = try self.arena.dupe(*Value, try self.piecesOf(value.operands[0]));
        const per = value.ty.lanes / @as(u32, @intCast(results.len));
        const lane = value.extra.insert_lane;
        const scalar = self.forwards.resolve(value.operands[1]);
        const target = &results[lane / per];
        target.* = if (per == 1)
            scalar
        else
            try self.emit(.insert, target.*.ty, &.{ target.*, scalar }, .{ .insert_lane = lane % per });
        try self.finish(value, results);
    }

    fn shuffle(self: *Pass, value: *Value) Error!void {
        const source_lanes = value.operands[0].ty.lanes;
        const left = try self.piecesOf(value.operands[0]);
        const right = try self.piecesOf(value.operands[1]);
        const sources = try std.mem.concat(self.arena, *Value, &.{ left, right });
        const from = source_lanes / @as(u32, @intCast(left.len));
        const per = self.width.lanesPer(value.ty);
        const mask = value.extra.shuffle;

        const results = try self.arena.alloc(*Value, value.ty.lanes / per);
        const lanes = try self.arena.alloc(*Value, per);
        for (results, 0..) |*result, group| {
            const wanted = mask[group * per ..][0..per];
            if (per > 1 and per == from) {
                if (try self.shuffleTwo(sources, wanted, from)) |made| {
                    result.* = made;
                    continue;
                }
            }
            for (lanes, wanted) |*lane, index| lane.* = try self.element(sources, source_lanes * 2, index);
            result.* = try self.assemble(lanes);
        }
        try self.finish(value, results);
    }

    fn shuffleTwo(self: *Pass, sources: []const *Value, wanted: []const u32, per: u32) Error!?*Value {
        const first = wanted[0] / per;
        var second: ?u32 = null;
        var identity = true;
        const local = try self.func.module.ctx.alloc.alloc(u32, wanted.len);
        for (wanted, local, 0..) |lane, *out, position| {
            const piece = lane / per;
            if (piece == first) {
                out.* = lane % per;
                identity = identity and out.* == position;
                continue;
            }
            if (second != null and second.? != piece) return null;
            second = piece;
            identity = false;
            out.* = per + lane % per;
        }
        if (identity) return sources[first];

        const lhs = sources[first];
        const rhs = sources[second orelse first];
        return try self.emit(.shuffle, lhs.ty, &.{ lhs, rhs }, .{ .shuffle = local });
    }

    fn address(self: *Pass, base: *Value, offset: u32) Error!*Value {
        if (offset == 0) return base;
        const index = try self.constant(try self.intType(64), offset);
        return self.emit(.ptradd, base.ty, &.{ base, index }, .none);
    }

    fn partAccess(extra: ir.Extra, offset: u32) ir.Extra {
        var memory = extra.memory;
        if (offset != 0) memory.alignment = @min(memory.alignment, @as(u32, 1) << @intCast(@ctz(offset)));
        return .{ .memory = memory };
    }

    fn load(self: *Pass, value: *Value) Error!void {
        const per = self.width.lanesPer(value.ty);
        const bytes = per * value.ty.elem.?.sizeBytes();
        const ty = try self.pieceType(value.ty.elem.?, per);
        const base = self.forwards.resolve(value.operands[0]);
        const results = try self.arena.alloc(*Value, value.ty.lanes / per);
        for (results, 0..) |*result, index| {
            const offset: u32 = @intCast(index * bytes);
            const pointer = try self.address(base, offset);
            result.* = try self.emit(.load, ty, &.{pointer}, partAccess(value.extra, offset));
            result.*.flags = value.flags;
        }
        try self.finish(value, results);
    }

    fn store(self: *Pass, value: *Value) Error!void {
        const stored = value.operands[1];
        const pieces = try self.piecesOf(stored);
        const bytes = stored.ty.sizeBytes() / @as(u32, @intCast(pieces.len));
        const base = self.forwards.resolve(value.operands[0]);
        for (pieces, 0..) |piece, index| {
            const offset: u32 = @intCast(index * bytes);
            const pointer = try self.address(base, offset);
            const made = try self.emit(.store, value.ty, &.{ pointer, piece }, partAccess(value.extra, offset));
            made.flags = value.flags;
        }
        try self.dead.put(self.arena, value, {});
    }

    fn bitcast(self: *Pass, value: *Value) Error!void {
        const source = value.operands[0];
        if (isMask(source.ty)) return self.gather(value);
        if (isMask(value.ty)) return error.Unsupported;

        const pieces = try self.piecesOf(source);
        const per = if (value.ty.isVector()) self.width.lanesPer(value.ty) else 1;
        const count = if (value.ty.isVector()) value.ty.lanes / per else 1;
        const result_ty = if (value.ty.isVector()) try self.pieceType(value.ty.elem.?, per) else value.ty;
        const results = try self.arena.alloc(*Value, count);

        if (count == pieces.len) {
            for (results, pieces) |*result, piece| {
                result.* = if (piece.ty == result_ty)
                    piece
                else
                    try self.emit(.bitcast, result_ty, &.{piece}, .none);
            }
            return self.finish(value, results);
        }

        const lanes = try self.regroupBits(source.ty, pieces, value.ty);
        for (results, 0..) |*result, index| result.* = try self.assemble(lanes[index * per ..][0..per]);
        try self.finish(value, results);
    }

    fn regroupBits(self: *Pass, from: *const Type, pieces: []const *Value, to: *const Type) Error![]*Value {
        const from_lanes: u32 = if (from.isVector()) from.lanes else 1;
        const from_bits: u32 = from.scalar().bits;
        const to_lanes: u32 = if (to.isVector()) to.lanes else 1;
        const to_bits: u32 = to.scalar().bits;
        if (from_bits == 0 or to_bits == 0) return error.Unsupported;

        const narrow = try self.intType(from_bits);
        const source = try self.arena.alloc(*Value, from_lanes);
        for (source, 0..) |*lane, index| {
            lane.* = try self.element(pieces, from_lanes, @intCast(index));
            if (lane.*.ty.isFloat()) lane.* = try self.emit(.bitcast, narrow, &.{lane.*}, .none);
        }

        const wide = try self.intType(to_bits);
        const lanes = try self.arena.alloc(*Value, to_lanes);
        for (lanes, 0..) |*lane, index| {
            if (to_bits >= from_bits) {
                const joined = to_bits / from_bits;
                var whole: ?*Value = null;
                for (0..joined) |slot| {
                    var piece = source[index * joined + slot];
                    if (joined > 1) piece = try self.emit(.zext, wide, &.{piece}, .none);
                    if (slot != 0) {
                        const shift = try self.constant(wide, slot * from_bits);
                        piece = try self.emit(.shl, wide, &.{ piece, shift }, .none);
                    }
                    whole = if (whole) |sum| try self.emit(.or_, wide, &.{ sum, piece }, .none) else piece;
                }
                lane.* = whole.?;
            } else {
                const cut = from_bits / to_bits;
                var piece = source[index / cut];
                if (index % cut != 0) {
                    const shift = try self.constant(narrow, (index % cut) * to_bits);
                    piece = try self.emit(.lshr, narrow, &.{ piece, shift }, .none);
                }
                lane.* = try self.emit(.trunc, wide, &.{piece}, .none);
            }
            if (to.scalar().isFloat()) lane.* = try self.emit(.bitcast, to.scalar(), &.{lane.*}, .none);
        }
        return lanes;
    }

    fn gather(self: *Pass, value: *Value) Error!void {
        const source = value.operands[0];
        const pieces = try self.piecesOf(source);
        const per = source.ty.lanes / @as(u32, @intCast(pieces.len));
        var result: ?*Value = null;
        for (pieces, 0..) |piece, index| {
            var bits = piece;
            if (per > 1) {
                const packed_ty = try self.intType(@max(per, 8));
                bits = try self.emit(.bitcast, packed_ty, &.{piece}, .none);
            }
            if (bits.ty != value.ty) bits = try self.emit(.zext, value.ty, &.{bits}, .none);
            if (index != 0) {
                const shift = try self.constant(value.ty, index * per);
                bits = try self.emit(.shl, value.ty, &.{ bits, shift }, .none);
            }
            result = if (result) |sum| try self.emit(.or_, value.ty, &.{ sum, bits }, .none) else bits;
        }
        try self.one(value, result.?);
    }

    fn rejectStrayUses(self: *Pass) Error!void {
        for (self.func.blocks.items) |block| {
            var next = block.first;
            while (next) |value| : (next = value.next) {
                if (self.dead.contains(value)) continue;
                for (value.operands) |operand| {
                    if (self.dead.contains(operand) or operand.block == null and self.parts.contains(operand)) {
                        return error.Unsupported;
                    }
                }
                var edges = value.edges();
                while (edges.next()) |edge| {
                    for (edge.args) |maybe_arg| {
                        const arg = maybe_arg orelse continue;
                        if (self.dead.contains(arg)) return error.Unsupported;
                    }
                }
            }
        }
    }
};
