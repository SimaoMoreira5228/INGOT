const std = @import("std");
const ir = @import("../../ir/mod.zig");
const dominators = @import("../../analysis/dominators.zig");
const loops_mod = @import("../../analysis/loops.zig");
const edit = @import("../../ir/edit.zig");

const Value = ir.Value;
const Block = ir.Block;
const Loop = loops_mod.Loop;
const Loops = loops_mod.Loops;
const Dominators = dominators.Dominators;

pub fn hoistLoopInvariants(temp: std.mem.Allocator, func: *ir.Function) !bool {
    if (func.entry == null) return false;

    var dom = Dominators.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return false,
    };
    defer dom.deinit();

    var loops = try Loops.computeWithDominators(temp, func, &dom);
    defer loops.deinit();
    if (loops.loops.len == 0) return false;

    const block_count: usize = @intCast(func.next_block_id);
    const blocks_by_id = try temp.alloc(?*Block, block_count);
    defer temp.free(blocks_by_id);
    @memset(blocks_by_id, null);
    for (func.blocks.items) |block| {
        if (block.id < block_count) {
            blocks_by_id[block.id] = block;
        }
    }

    const order = try temp.alloc(u32, loops.loops.len);
    defer temp.free(order);
    for (order, 0..) |*slot, index| {
        slot.* = @intCast(index);
    }

    var i: usize = 1;
    while (i < order.len) : (i += 1) {
        const current = order[i];
        var j = i;
        while (j > 0 and loopsBefore(&loops, current, order[j - 1])) : (j -= 1) {
            order[j] = order[j - 1];
        }
        order[j] = current;
    }

    var changed = false;
    for (order) |loop_index| {
        const loop = &loops.loops[loop_index];
        const header_id = loop.header_id;
        if (header_id >= dom.idom.len) continue;
        const destination_id = dom.idom[header_id];
        if (destination_id == Dominators.none) continue;
        if (destination_id == header_id) continue;
        if (loops_mod.contains(loop, destination_id)) continue;

        const destination = blocks_by_id[destination_id] orelse continue;
        const terminator = destination.last orelse continue;

        var moved_any = true;
        while (moved_any) {
            moved_any = false;
            for (loop.blocks) |block_id| {
                if (block_id >= block_count) continue;
                const block = blocks_by_id[block_id] orelse continue;
                var cur = block.first;
                while (cur) |value| {
                    const next = value.next;
                    if (canHoist(value, loop)) {
                        hoistValue(destination, terminator, value, loop);
                        moved_any = true;
                        changed = true;
                    }
                    cur = next;
                }
            }
        }
    }

    return changed;
}

fn loopsBefore(loops: *const Loops, a: u32, b: u32) bool {
    const depth_a = loops.loops[a].depth;
    const depth_b = loops.loops[b].depth;
    if (depth_a != depth_b) return depth_a > depth_b;
    return a < b;
}

fn canHoist(value: *const Value, loop: *const Loop) bool {
    if (value.block == null) return false;
    if (!isHoistCandidate(value)) return false;
    for (value.operands) |operand| {
        if (operand.secret) return false;
        if (!isOperandInvariant(operand, loop)) return false;
    }
    return true;
}

fn isHoistCandidate(value: *const Value) bool {
    if (!value.op.isPure()) return false;
    if (value.op == .param or isConstOp(value.op) or value.op == .freeze) return false;
    if (value.secret or value.frame_state.len != 0) return false;

    const flags = value.flags;
    if (flags.nsw or flags.nuw or flags.exact or flags.inbounds or flags.volatile_) return false;

    return switch (value.op) {
        .udiv, .sdiv, .urem, .srem, .fptosi, .fptoui => false,
        else => true,
    };
}

fn isOperandInvariant(operand: *const Value, loop: *const Loop) bool {
    const block = operand.block orelse return true;
    if (!loops_mod.contains(loop, block.id)) return true;
    return isConstOp(operand.op);
}

fn isConstOp(op: ir.Op) bool {
    return switch (op) {
        .const_int, .const_float, .const_null => true,
        else => false,
    };
}

fn hoistValue(destination: *Block, terminator: *Value, value: *Value, loop: *const Loop) void {
    for (value.operands) |operand| {
        const block = operand.block orelse continue;
        if (!loops_mod.contains(loop, block.id)) continue;
        if (!isConstOp(operand.op)) continue;
        moveToDestination(destination, terminator, operand);
    }
    moveToDestination(destination, terminator, value);
}

fn moveToDestination(destination: *Block, terminator: *Value, value: *Value) void {
    const source = value.block orelse return;
    if (source == destination) return;
    edit.unlinkInstruction(source, value);
    edit.insertBefore(destination, terminator, value);
}
