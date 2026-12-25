const std = @import("std");
const ir = @import("mod.zig");
const edit = @import("edit.zig");
const FunctionBuilder = @import("builder.zig").FunctionBuilder;

const Value = ir.Value;

// NOTE: call once nothing more will be built. It deletes the block parameters found to be trivial, which
// values handed out earlier may still name until then. Removing one can make another trivial.
pub fn finish(self: *FunctionBuilder) !void {
    var dead: std.AutoHashMapUnmanaged(*Value, void) = .empty;
    defer dead.deinit(self.alloc);
    var changed = true;
    while (changed) {
        changed = false;
        for (self.phis.items) |phi| {
            if (dead.contains(phi)) continue;
            const same = self.forwards.get(phi) orelse onlyArgument(self, phi) orelse continue;
            try self.forwards.put(self.alloc, phi, same);
            try dead.put(self.alloc, phi, {});
            changed = true;
        }
    }
    self.flush();
    self.phis.clearRetainingCapacity();
    for (self.func.blocks.items) |block| {
        self.func.removeParams(block, &dead);
    }
    // NOTE: a deleted parameter still listed among the values would be legalized, and rejected, as if used.
    edit.compactValues(self.func);
}

fn onlyArgument(self: *FunctionBuilder, phi: *Value) ?*Value {
    const block = phi.block orelse return null;
    var same: ?*Value = null;
    for (block.preds.items) |pred| {
        const term = pred.block.last orelse return null;
        const edge = self.func.edgePtr(term, pred.edge) orelse return null;
        if (phi.param_index >= edge.args.len) return null;
        const arg = ir.resolve(&self.forwards, edge.args[phi.param_index] orelse return null);
        if (arg == phi) continue;
        if (same != null and same.? != arg) return null;
        same = arg;
    }
    return same;
}
