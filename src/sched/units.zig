const std = @import("std");
const mir = @import("../mir/mod.zig");
const sched_model = @import("model.zig");
const sched_flow = @import("../mir/flow.zig");

pub const UseEntry = struct {
    vreg: mir.VReg,
    count: u32,
};

const UseListSink = struct {
    list: *std.ArrayList(UseEntry),
    arena: std.mem.Allocator,
    vcount: usize,

    pub fn use(self: *UseListSink, vreg: mir.VReg) !void {
        if (vreg >= self.vcount) {
            return;
        }
        for (self.list.items) |*entry| {
            if (entry.vreg == vreg) {
                entry.count += 1;
                return;
            }
        }
        try self.list.append(self.arena, .{ .vreg = vreg, .count = 1 });
    }
};

pub const Unit = struct {
    start: u32,
    count: u8,
    effectful: bool,
    terminator: bool,
    forced_last: bool,
    latency: u32,
    uses: []const UseEntry,
    dst: ?mir.VReg,
};

fn isEffectful(op: mir.Op) bool {
    return switch (op) {
        .load,
        .store,
        .gc_load_ref,
        .gc_store_ref,
        .atomic_load,
        .atomic_store,
        .atomic_rmw,
        .atomic_cmpxchg,
        .fence,
        .call,
        .call_result,
        .check_bounds,
        .alloca,
        .alloca_dynamic,
        .stack_save,
        .stack_restore,
        .frame_address,
        .prefetch,
        .asm_,
        .asm_result,
        .udiv,
        .sdiv,
        .urem,
        .srem,
        .br,
        .brif,
        .ret,
        .unreachable_,
        => true,
        else => false,
    };
}

fn containsVreg(values: []const mir.VReg, vreg: mir.VReg) bool {
    for (values) |value| {
        if (value == vreg) {
            return true;
        }
    }
    return false;
}

fn isFusedCallProducer(producer: mir.Inst, next: mir.Inst, use_counts: []const u32) bool {
    if (producer.op.isTerminator()) {
        return false;
    }
    if (next.op != .call) {
        return false;
    }
    const dst = producer.dst orelse return false;
    if (dst >= use_counts.len or use_counts[dst] != 1) {
        return false;
    }
    return containsVreg(next.operands, dst);
}

pub fn buildUnits(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    block: *const mir.Block,
    model: *const sched_model.Model,
    use_counts: []const u32,
    forced_icmp: ?usize,
) ![]Unit {
    var list: std.ArrayList(Unit) = .empty;
    var index: usize = 0;
    while (index < block.insts.len) {
        const inst = block.insts[index];
        var count: u8 = 1;
        var effectful = isEffectful(inst.op);
        var dst = inst.dst;
        if (index + 1 < block.insts.len and isFusedCallProducer(inst, block.insts[index + 1], use_counts)) {
            count = 2;
            effectful = true;
            dst = block.insts[index + 1].dst;
        }
        // NOTE: nothing may come between a further result and the instruction that leaves it behind.
        const results: ?mir.Op = switch (block.insts[index + count - 1].op) {
            .call => .call_result,
            .asm_ => .asm_result,
            .add_ovf, .sub_ovf, .smul_ovf, .umul_ovf => .overflow,
            else => null,
        };
        if (results) |result| {
            while (index + count < block.insts.len and block.insts[index + count].op == result) {
                effectful = effectful or result != .overflow;
                count += 1;
            }
        }

        var uses_list: std.ArrayList(UseEntry) = .empty;
        var latency: u32 = 0;
        var offset: usize = 0;
        while (offset < count) : (offset += 1) {
            const part = block.insts[index + offset];
            var sink = UseListSink{
                .list = &uses_list,
                .arena = arena,
                .vcount = func.vregs.len,
            };
            try sched_flow.visitUses(part, .{ .alloca_uses = true }, &sink);
            const sched = model.schedule(&part);
            latency += @max(@as(u32, sched.latency), 1);
        }
        const terminator = inst.op.isTerminator();
        try list.append(arena, .{
            .start = @intCast(index),
            .count = count,
            .effectful = effectful or terminator,
            .terminator = terminator,
            .forced_last = forced_icmp != null and forced_icmp.? == index,
            .latency = latency,
            .uses = try arena.dupe(UseEntry, uses_list.items),
            .dst = dst,
        });
        index += count;
    }
    return try arena.dupe(Unit, list.items);
}
