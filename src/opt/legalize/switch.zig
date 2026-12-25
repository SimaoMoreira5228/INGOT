const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;
const Function = ir.Function;
const Error = std.mem.Allocator.Error;

const max_linear_cases = 3;

const Lowering = struct {
    func: *Function,
    selector: *Value,
    fallback: Edge,
    loc: ?ir.SourceLoc,
    insert_at: usize,

    fn newBlock(self: *Lowering) Error!*Block {
        const block = try self.func.createBlock(null);
        _ = self.func.blocks.pop();
        try self.func.blocks.insert(self.func.module.ctx.alloc, self.insert_at, block);
        self.insert_at += 1;
        return block;
    }

    // NOTE: passes rewrite edge arguments in place, so no two edges may share them.
    fn copy(self: *Lowering, edge: Edge) Error!Edge {
        const args = try self.func.module.ctx.alloc.dupe(?*Value, edge.args);
        return .{ .block = edge.block, .args = args };
    }

    fn emit(self: *Lowering, block: *Block, op: ir.Op, ty: *const ir.Type, operands: []const *Value, extra: ir.Extra) Error!*Value {
        const value = try self.func.newValue(op, ty, operands, .{}, extra);
        value.source_loc = self.loc;
        try self.func.appendInst(block, value);
        return value;
    }

    fn compare(self: *Lowering, block: *Block, pred: ir.CmpPred, number: u64) Error!*Value {
        const ctx = self.func.module.ctx;
        const ty = self.selector.ty;
        const bytes = try ctx.alloc.alloc(u8, std.math.divCeil(u16, ty.bits, 8) catch unreachable);
        for (bytes, 0..) |*byte, i| {
            byte.* = @truncate(number >> @intCast(i * 8));
        }
        const constant = try self.emit(block, .const_int, ty, &.{}, .{ .int_const = bytes });
        const bool_ty = ctx.typeInt(1) catch return error.OutOfMemory;
        return self.emit(block, .icmp, bool_ty, &.{ self.selector, constant }, .{ .cmp = pred });
    }

    fn branch(self: *Lowering, block: *Block, condition: *Value, then_edge: Edge, else_edge: Edge) Error!void {
        const void_ty = self.func.module.ctx.typeVoid() catch return error.OutOfMemory;
        _ = try self.emit(block, .brif, void_ty, &.{condition}, .{ .brif = .{ .then_edge = then_edge, .else_edge = else_edge } });
    }

    fn jump(self: *Lowering, block: *Block, edge: Edge) Error!void {
        const void_ty = self.func.module.ctx.typeVoid() catch return error.OutOfMemory;
        _ = try self.emit(block, .br, void_ty, &.{}, .{ .br = edge });
    }

    fn search(self: *Lowering, block: *Block, cases: []const ir.SwitchCase) Error!void {
        if (cases.len == 0) return self.jump(block, try self.copy(self.fallback));

        if (cases.len <= max_linear_cases) {
            var current = block;
            for (cases, 0..) |case, index| {
                const matches = try self.compare(current, .eq, case.value);
                if (index + 1 == cases.len) {
                    return self.branch(current, matches, case.edge, try self.copy(self.fallback));
                }
                const next = try self.newBlock();
                try self.branch(current, matches, case.edge, .{ .block = next });
                current = next;
            }
            return;
        }

        const middle = cases.len / 2;
        const below = try self.compare(block, .ult, cases[middle].value);
        const low = try self.newBlock();
        const high = try self.newBlock();
        try self.branch(block, below, .{ .block = low }, .{ .block = high });
        try self.search(low, cases[0..middle]);
        try self.search(high, cases[middle..]);
    }
};

fn lessThan(_: void, a: ir.SwitchCase, b: ir.SwitchCase) bool {
    return a.value < b.value;
}

// NOTE: runs ahead of the optimizer, so no pass there has to know about `switch`.
pub fn lowerSwitches(func: *Function) Error!bool {
    var changed = false;
    var index: usize = 0;
    while (index < func.blocks.items.len) : (index += 1) {
        const block = func.blocks.items[index];
        const terminator = block.last orelse continue;
        if (terminator.extra != .switch_) continue;

        const info = terminator.extra.switch_;
        const cases = try func.module.ctx.alloc.dupe(ir.SwitchCase, info.cases);
        std.mem.sort(ir.SwitchCase, cases, {}, lessThan);

        var lowering = Lowering{
            .func = func,
            .selector = terminator.operands[0],
            .fallback = info.default_edge,
            .loc = terminator.source_loc,
            .insert_at = index + 1,
        };
        edit.removeInstruction(block, terminator);
        edit.removeValue(func, terminator);
        try lowering.search(block, cases);
        changed = true;
    }
    if (changed) try edit.rebuildPreds(func);
    return changed;
}
