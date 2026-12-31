const std = @import("std");
const ir = @import("mod.zig");
const edit = @import("edit.zig");

const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;

const Site = struct {
    value: u32,
    block: u32,
};

// NOTE: restores SSA form after blocks were copied, for values that now have one definition per copy.
pub const Repair = struct {
    func: *Function,
    temp: std.mem.Allocator,
    copied: std.AutoHashMapUnmanaged(*Value, void) = .empty,
    reaching: std.AutoHashMapUnmanaged(Site, *Value) = .empty,
    params: std.ArrayList(*Value) = .empty,

    pub fn define(self: *Repair, original: *Value, block: *Block, value: *Value) !void {
        try self.copied.put(self.temp, original, {});
        try self.reaching.put(self.temp, .{ .value = original.id, .block = block.id }, value);
    }

    // NOTE: the predecessor lists must be current and name no unreachable block.
    pub fn apply(self: *Repair) !void {
        for (self.func.blocks.items) |block| {
            var cur = block.first;
            while (cur) |value| : (cur = value.next) {
                try self.rewriteUses(block, value);
            }
        }
        try self.removeTrivialParams();
    }

    fn rewriteUses(self: *Repair, block: *Block, user: *Value) !void {
        var owned = false;
        for (user.operands, 0..) |operand, index| {
            const found = try self.useIn(block, operand);
            if (found == operand) continue;

            // NOTE: instructions may share an operand list.
            if (!owned) {
                user.operands = try self.func.module.ctx.alloc.dupe(*Value, user.operands);
                owned = true;
            }
            user.operands[index] = found;
        }

        var edges = user.edges();
        while (edges.next()) |edge| {
            var index: usize = 0;
            while (index < edge.args.len) : (index += 1) {
                const arg = edge.args[index] orelse continue;
                const found = try self.useIn(block, arg);
                edge.args[index] = found;
            }
        }
    }

    fn useIn(self: *Repair, block: *Block, value: *Value) !*Value {
        if (value.block == block) return value;
        if (!self.copied.contains(value)) return value;
        return self.read(value, block);
    }

    fn read(self: *Repair, original: *Value, block: *Block) std.mem.Allocator.Error!*Value {
        const site = Site{ .value = original.id, .block = block.id };
        if (self.reaching.get(site)) |found| return found;

        std.debug.assert(block.preds.items.len > 0);
        if (block.preds.items.len == 1) {
            const found = try self.read(original, block.preds.items[0].block);
            try self.reaching.put(self.temp, site, found);
            return found;
        }

        const param = try block.addParam(original.ty, null);
        param.source_loc = original.source_loc;
        try self.reaching.put(self.temp, site, param);
        try self.params.append(self.temp, param);

        for (block.preds.items) |pred| {
            const incoming = try self.read(original, pred.block);
            const edge = self.func.edgePtr(pred.block.last.?, pred.edge).?;
            try self.setArg(edge, param.param_index, incoming);
        }
        return param;
    }

    fn setArg(self: *Repair, edge: *ir.Edge, index: u32, value: *Value) !void {
        if (index >= edge.args.len) {
            const grown = try self.func.module.ctx.alloc.alloc(?*Value, index + 1);
            @memset(grown, null);
            @memcpy(grown[0..edge.args.len], edge.args);
            edge.args = grown;
        }
        edge.args[index] = value;
    }

    fn removeTrivialParams(self: *Repair) !void {
        var forwards: ir.Forwarding = .{};
        defer forwards.deinit(self.temp);
        var dead: std.AutoHashMapUnmanaged(*Value, void) = .empty;

        var changed = true;
        while (changed) {
            changed = false;
            for (self.params.items) |param| {
                if (dead.contains(param)) continue;
                const same = self.onlyArgument(&forwards, param) orelse continue;
                try forwards.put(self.temp, param, same);
                try dead.put(self.temp, param, {});
                changed = true;
            }
        }
        if (dead.count() == 0) return;

        forwards.apply(self.func);
        for (self.func.blocks.items) |block| {
            self.func.removeParams(block, &dead);
        }
        edit.compactValues(self.func);
    }

    fn onlyArgument(self: *Repair, forwards: *const ir.Forwarding, param: *Value) ?*Value {
        const block = param.block.?;
        var same: ?*Value = null;
        for (block.preds.items) |pred| {
            const edge = self.func.edgePtr(pred.block.last.?, pred.edge).?;
            const arg = forwards.resolve(edge.args[param.param_index].?);
            if (arg == param) continue;
            if (same != null and same.? != arg) return null;
            same = arg;
        }
        return same;
    }
};
