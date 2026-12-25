const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const loops_mod = @import("../../../analysis/loops.zig");
const dominators = @import("../../../analysis/dominators.zig");
const edit = @import("../../../ir/edit.zig");
const loop_legality = @import("../../../vec/loop/legality.zig");

pub const Value = ir.Value;
pub const Block = ir.Block;
pub const Edge = ir.Edge;
pub const Type = ir.Type;
pub const Function = ir.Function;
pub const Loop = loops_mod.Loop;
pub const Loops = loops_mod.Loops;

pub const marker_prefix = "__ingot_bit_idiom";

pub fn constU64(value: *const Value) ?u64 {
    if (value.op != .const_int) return null;
    if (!value.ty.isInt() or value.ty.bits > 64) return null;
    const bytes = switch (value.extra) {
        .int_const => |b| b,
        else => return null,
    };
    return ir.intConstToU64(bytes);
}

pub fn constIsZero(value: *const Value) bool {
    if (!value.ty.isInt()) return false;
    return constU64(value) == 0;
}

pub fn constIsOne(value: *const Value) bool {
    if (!value.ty.isInt()) return false;
    return constU64(value) == 1;
}

pub fn widthMask(width: u16) u64 {
    if (width >= 64) return std.math.maxInt(u64);
    return (@as(u64, 1) << @intCast(width)) - 1;
}

pub fn intType(func: *Function, bits: u16) std.mem.Allocator.Error!*const Type {
    return func.module.ctx.typeInt(bits) catch return error.OutOfMemory;
}

pub const Builder = struct {
    func: *Function,
    block: *Block,
    before: ?*Value,

    pub fn emit(
        self: *Builder,
        op: ir.Op,
        ty: *const Type,
        operands: []const *Value,
        extra: ir.Extra,
        loc: ?ir.SourceLoc,
    ) std.mem.Allocator.Error!*Value {
        const value = try self.func.newValue(op, ty, operands, .{}, extra);
        value.source_loc = loc;
        if (self.before) |before| {
            edit.insertBefore(self.block, before, value);
        } else {
            try self.func.appendInst(self.block, value);
        }
        return value;
    }

    pub fn binary(
        self: *Builder,
        op: ir.Op,
        ty: *const Type,
        lhs: *Value,
        rhs: *Value,
        loc: ?ir.SourceLoc,
    ) std.mem.Allocator.Error!*Value {
        return self.emit(op, ty, &.{ lhs, rhs }, .none, loc);
    }

    pub fn constant(
        self: *Builder,
        ty: *const Type,
        value: u64,
        loc: ?ir.SourceLoc,
    ) std.mem.Allocator.Error!*Value {
        const alloc = self.func.module.ctx.alloc;
        const bytes = ir.intConstFromI128(alloc, ty, @intCast(@as(u128, value))) catch return error.OutOfMemory;
        return self.emit(.const_int, ty, &.{}, .{ .int_const = bytes }, loc);
    }

    pub fn branch(self: *Builder, edge: Edge, loc: ?ir.SourceLoc) std.mem.Allocator.Error!void {
        const void_ty = self.func.module.ctx.typeVoid() catch return error.OutOfMemory;
        _ = try self.emit(.br, void_ty, &.{}, .{ .br = edge }, loc);
    }
};

pub fn zeroArgs(func: *Function) std.mem.Allocator.Error![]?*Value {
    return func.module.ctx.alloc.alloc(?*Value, 0);
}

pub fn isBlockMarker(block: *Block) bool {
    const name = block.name orelse return false;
    return std.mem.startsWith(u8, name, marker_prefix);
}

pub fn allowedPureOp(value: *const Value) bool {
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
    if (ir.flagsToBits(value.flags) != 0) return false;
    return switch (value.op) {
        .const_int,
        .const_null,
        .icmp,
        .select,
        .and_,
        .or_,
        .xor,
        .add,
        .sub,
        .mul,
        .shl,
        .lshr,
        .ashr,
        .popcount,
        .byteswap,
        .zext,
        .trunc,
        => true,
        else => false,
    };
}

pub fn scanLoopPure(loop: *const Loop, blocks_by_id: []?*Block) bool {
    for (loop.blocks) |block_id| {
        if (block_id >= blocks_by_id.len) return false;
        const block = blocks_by_id[block_id] orelse return false;
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.isTerminator()) continue;
            if (!allowedPureOp(value)) return false;
        }
    }
    return true;
}

pub fn isInReplaceable(value: *Value, replaceable: []const *Value) bool {
    for (replaceable) |candidate| {
        if (value == candidate) return true;
    }
    return false;
}

pub fn outsideUsesReplaceable(func: *Function, loop: *const Loop, replaceable: []const *Value) bool {
    for (func.blocks.items) |block| {
        if (loops_mod.contains(loop, block.id)) continue;
        var current = block.first;
        while (current) |value| : (current = value.next) {
            for (value.operands) |operand| {
                if (operand.block) |def_block| {
                    if (!loops_mod.contains(loop, def_block.id)) continue;
                    if (!isInReplaceable(operand, replaceable)) return false;
                }
            }
            for (value.frame_state) |operand| {
                if (operand.block) |def_block| {
                    if (!loops_mod.contains(loop, def_block.id)) continue;
                    if (!isInReplaceable(operand, replaceable)) return false;
                }
            }
            switch (value.extra) {
                .br => |edge| if (!edgeUsesReplaceable(edge, loop, replaceable)) return false,
                .brif => |info| {
                    if (!edgeUsesReplaceable(info.then_edge, loop, replaceable)) return false;
                    if (!edgeUsesReplaceable(info.else_edge, loop, replaceable)) return false;
                },
                else => {},
            }
        }
    }
    return true;
}

pub fn edgeUsesReplaceable(edge: Edge, loop: *const Loop, replaceable: []const *Value) bool {
    for (edge.args) |maybe| {
        const arg = maybe orelse continue;
        if (arg.block) |def_block| {
            if (!loops_mod.contains(loop, def_block.id)) continue;
            if (!isInReplaceable(arg, replaceable)) return false;
        }
    }
    return true;
}

pub fn replaceOutsideUses(func: *Function, loop: *const Loop, old: *Value, new: *Value) void {
    for (func.blocks.items) |block| {
        if (loops_mod.contains(loop, block.id)) continue;
        var current = block.first;
        while (current) |value| : (current = value.next) {
            for (value.operands) |*operand| {
                if (operand.* == old) operand.* = new;
            }
            const frame_state = @constCast(value.frame_state);
            for (frame_state) |*operand| {
                if (operand.* == old) operand.* = new;
            }
            switch (value.extra) {
                .br => |*edge| replaceEdgeArg(edge, old, new),
                .brif => |*info| {
                    replaceEdgeArg(&info.then_edge, old, new);
                    replaceEdgeArg(&info.else_edge, old, new);
                },
                else => {},
            }
        }
    }
}

pub fn replaceEdgeArg(edge: *Edge, old: *Value, new: *Value) void {
    for (edge.args) |*arg| {
        if (arg.*) |value| {
            if (value == old) arg.* = new;
        }
    }
}

pub const LoopShape = struct {
    loop: *const Loop,
    header: *Block,
    body: *Block,
    latch: ?*Block,
    header_term: *Value,
    outside_edge: *Edge,
    exit_edge: *Edge,
    continue_on_true: bool,
};

pub fn matchLoopShape(
    func: *Function,
    loop: *const Loop,
    loops: *const Loops,
    dom: *const dominators.Dominators,
    blocks_by_id: []?*Block,
) ?LoopShape {
    if (loop.blocks.len < 2 or loop.blocks.len > 3) return null;
    for (loops.loops) |other| {
        if (other.header_id == loop.header_id) continue;
        if (loops_mod.contains(loop, other.header_id)) return null;
    }
    if (loop.header_id >= blocks_by_id.len) return null;
    const header = blocks_by_id[loop.header_id] orelse return null;
    if (header == func.entry) return null;
    for (loop.blocks) |block_id| {
        if (block_id >= blocks_by_id.len) return null;
        const block = blocks_by_id[block_id] orelse return null;
        if (!dom.dominatesId(header.id, block.id)) return null;
        if (isBlockMarker(block)) return null;
    }
    if (!scanLoopPure(loop, blocks_by_id)) return null;

    var outside_edge: ?*Edge = null;
    var backedge_edge: ?*Edge = null;
    for (header.preds.items) |pred| {
        const term = pred.block.last orelse return null;
        const edge = func.edgePtr(term, pred.edge) orelse return null;
        if (edge.block != header) return null;
        if (loops_mod.contains(loop, pred.block.id)) {
            if (backedge_edge != null) return null;
            backedge_edge = edge;
        } else {
            if (outside_edge != null) return null;
            outside_edge = edge;
        }
    }
    const outside = outside_edge orelse return null;
    const backedge = backedge_edge orelse return null;
    if (outside.args.len != header.params.items.len) return null;
    if (backedge.args.len != header.params.items.len) return null;

    const header_term = header.last orelse return null;
    if (header_term.op != .brif or header_term.operands.len != 1) return null;
    const header_info = switch (header_term.extra) {
        .brif => |*info| info,
        else => return null,
    };
    const then_in = loops_mod.contains(loop, header_info.then_edge.block.id);
    const else_in = loops_mod.contains(loop, header_info.else_edge.block.id);
    if (then_in == else_in) return null;
    const continue_on_true = then_in;
    const continuation_edge = if (then_in) &header_info.then_edge else &header_info.else_edge;
    const exit_edge = if (then_in) &header_info.else_edge else &header_info.then_edge;
    if (loops_mod.contains(loop, exit_edge.block.id)) return null;

    const body = continuation_edge.block;
    if (body == header) return null;
    if (body.params.items.len != 0 or continuation_edge.args.len != 0) return null;
    if (body.preds.items.len != 1 or body.preds.items[0].block != header) return null;
    const body_term = body.last orelse return null;
    if (body_term.op != .br) return null;
    const body_br = switch (body_term.extra) {
        .br => |edge| edge,
        else => return null,
    };

    var latch: ?*Block = null;
    if (body_br.block == header) {
        if (loop.blocks.len != 2) return null;
    } else {
        if (loop.blocks.len != 3) return null;
        const candidate = body_br.block;
        if (candidate == header or candidate == body) return null;
        if (!loops_mod.contains(loop, candidate.id)) return null;
        if (candidate.params.items.len != 0) return null;
        if (candidate.preds.items.len != 1 or candidate.preds.items[0].block != body) return null;
        const candidate_term = candidate.last orelse return null;
        if (candidate_term.op != .br) return null;
        const candidate_br = switch (candidate_term.extra) {
            .br => |edge| edge,
            else => return null,
        };
        if (candidate_br.block != header) return null;
        latch = candidate;
    }

    return .{
        .loop = loop,
        .header = header,
        .body = body,
        .latch = latch,
        .header_term = header_term,
        .outside_edge = outside,
        .exit_edge = exit_edge,
        .continue_on_true = continue_on_true,
    };
}

pub fn backedgeForHeader(func: *Function, header: *Block, loop: *const Loop) ?*Edge {
    var found: ?*Edge = null;
    for (header.preds.items) |pred| {
        if (!loops_mod.contains(loop, pred.block.id)) continue;
        const term = pred.block.last orelse return null;
        const edge = func.edgePtr(term, pred.edge) orelse return null;
        if (edge.block != header) return null;
        if (found != null) return null;
        found = edge;
    }
    return found;
}

pub fn isHeaderParam(header: *Block, value: *Value) bool {
    if (value.op != .param or value.block != header) return false;
    return loop_legality.cleanValue(value);
}

pub fn exitArgsReplaceable(
    exit_edge: *const Edge,
    loop: *const Loop,
    replaceable: []const *Value,
) bool {
    if (exit_edge.args.len != exit_edge.block.params.items.len) return false;
    for (exit_edge.args) |maybe| {
        const arg = maybe orelse return false;
        var matched = false;
        for (replaceable) |value| {
            if (arg == value) {
                matched = true;
                break;
            }
        }
        if (matched) continue;
        if (arg.block) |def_block| {
            if (loops_mod.contains(loop, def_block.id)) return false;
        }
    }
    return true;
}
