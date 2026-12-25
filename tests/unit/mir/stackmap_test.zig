const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const mir = @import("../../../src/mir/mod.zig");
const mir_lower = @import("../../../src/mir/lower/mod.zig");
const mir_opt = @import("../../../src/mir/opt/mod.zig");
const mir_stackmap = @import("../../../src/mir/stackmap.zig");
const runtime_stackmap = @import("../../../src/runtime/stackmap.zig");
const mir_frame = @import("../../../src/mir/frame/layout.zig");
const regalloc = @import("../../../src/regalloc/mod.zig");
const mir_config = @import("../../../src/backend/x86_64/mir/config.zig");

const alloc = std.testing.allocator;

const gc_roots_source =
    \\gcstrategy "toy" {
    \\  poll: @ingot_gc_poll
    \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
    \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
    \\}
    \\func @roots(%a: ref, %b: ref, %dead: ref, %x: i64) -> ref gc "toy" {
    \\entry:
    \\  %first = call.i64 @ext_i(%x)
    \\  %made = call.ref @make_ref(%a)
    \\  call.void @sink_ref(%a, %b)
    \\  safepoint.poll
    \\  ret %made
    \\}
    \\
;

const plain_source =
    \\func @plain(%a: ref, %b: ref, %x: i64) -> ref {
    \\entry:
    \\  %first = call.i64 @ext_i(%x)
    \\  %made = call.ref @make_ref(%a)
    \\  call.void @sink_ref(%a, %b)
    \\  ret %made
    \\}
    \\
;

const CallSite = struct {
    block: u32,
    index: u32,
};

fn findOp(func: *const mir.Function, op: mir.Op) ?CallSite {
    for (func.blocks, 0..) |block, block_index| {
        for (block.insts, 0..) |inst, index| {
            if (inst.op == op) return .{ .block = @intCast(block_index), .index = @intCast(index) };
        }
    }
    return null;
}

fn findCall(func: *const mir.Function, symbol: []const u8) ?CallSite {
    for (func.blocks, 0..) |block, block_index| {
        for (block.insts, 0..) |inst, index| {
            if (inst.op != .call) continue;
            const target = switch (inst.extra) {
                .call => |value| value,
                else => continue,
            };
            const name = switch (target) {
                .symbol => |value| value,
                .indirect => continue,
            };
            if (std.mem.eql(u8, name, symbol)) {
                return .{ .block = @intCast(block_index), .index = @intCast(index) };
            }
        }
    }
    return null;
}

fn findValue(func: *const ir.Function, name: []const u8) *ir.Value {
    for (func.values.items) |value| {
        if (value.name) |value_name| {
            if (std.mem.eql(u8, value_name, name)) return value;
        }
    }
    unreachable;
}

fn sortTwo(a: i32, b: i32) [2]i32 {
    return if (a <= b) .{ a, b } else .{ b, a };
}

test "stackmap liveness finds live ref roots and excludes dead refs and call results" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, gc_roots_source);
    const func = module.findFunction("roots").?;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mir_func = try mir_lower.lower(arena, func, &mir_config.lower_config);
    try mir_opt.optimize(arena, mir_func, &mir_config.opt_config);

    const value_a = mir_func.value_vregs[findValue(func, "a").id];
    const value_b = mir_func.value_vregs[findValue(func, "b").id];
    const value_dead = mir_func.value_vregs[findValue(func, "dead").id];
    const value_made = mir_func.value_vregs[findValue(func, "made").id];
    const value_x = mir_func.value_vregs[findValue(func, "x").id];

    const pre = try mir_stackmap.analyzeForAlloc(arena, mir_func);
    try std.testing.expectEqual(@as(usize, 4), pre.sites.len);
    try std.testing.expect(pre.forced[value_a]);
    try std.testing.expect(pre.forced[value_b]);
    try std.testing.expect(pre.forced[value_made]);
    try std.testing.expect(!pre.forced[value_dead]);
    try std.testing.expect(!pre.forced[value_x]);

    const first_site = findCall(mir_func, "ext_i").?;
    const make_site = findCall(mir_func, "make_ref").?;
    const sink_site = findCall(mir_func, "sink_ref").?;
    const poll_site = findCall(mir_func, "ingot_gc_poll").?;

    const alloc_slots = try regalloc.allocateWithOptions(
        arena,
        mir_func,
        &mir_config.target_config,
        .{ .opt_level = 0, .force_slots = pre.forced },
    );
    var max_params: usize = 0;
    for (mir_func.blocks) |block| {
        max_params = @max(max_params, block.params.len);
    }
    const frame = try mir_frame.layoutFrame(
        arena,
        mir_func,
        &alloc_slots,
        max_params,
        &mir_config.target_config,
    );

    try std.testing.expect(alloc_slots.locations[value_a] == .slot);
    try std.testing.expect(alloc_slots.locations[value_b] == .slot);
    try std.testing.expect(alloc_slots.locations[value_made] == .slot);
    try std.testing.expect(frame.value_disp[value_a] != mir_frame.no_disp);
    try std.testing.expect(frame.value_disp[value_b] != mir_frame.no_disp);
    try std.testing.expect(frame.value_disp[value_made] != mir_frame.no_disp);

    const sites = try mir_stackmap.computeRootSites(
        arena,
        mir_func,
        frame.value_disp,
        alloc_slots.locations,
    );
    try std.testing.expectEqual(@as(usize, 4), sites.len);

    const ab_roots = sortTwo(frame.value_disp[value_a], frame.value_disp[value_b]);
    try std.testing.expectEqual(first_site.block, sites[0].block);
    try std.testing.expectEqual(first_site.index, sites[0].inst_index);
    try std.testing.expectEqualSlices(i32, &ab_roots, sites[0].roots);

    try std.testing.expectEqual(make_site.block, sites[1].block);
    try std.testing.expectEqual(make_site.index, sites[1].inst_index);
    try std.testing.expectEqualSlices(i32, &ab_roots, sites[1].roots);

    try std.testing.expectEqual(sink_site.block, sites[2].block);
    try std.testing.expectEqual(sink_site.index, sites[2].inst_index);
    try std.testing.expectEqualSlices(i32, &[_]i32{frame.value_disp[value_made]}, sites[2].roots);

    try std.testing.expectEqual(poll_site.block, sites[3].block);
    try std.testing.expectEqual(poll_site.index, sites[3].inst_index);
    try std.testing.expectEqualSlices(i32, &[_]i32{frame.value_disp[value_made]}, sites[3].roots);
}

const barrier_roots_source =
    \\gcstrategy "toy" {
    \\  poll: @ingot_gc_poll
    \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
    \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
    \\}
    \\func @barrier_roots(%base: ref, %other: ref) -> ref gc "toy" {
    \\entry:
    \\  %slot = alloca.ref, align 8
    \\  %off = const.i64 8
    \\  %derived = ref.derive %base, %off
    \\  gc.store_ref %slot, %other
    \\  %loaded = gc.load_ref %slot
    \\  call.void @sink_ref(%derived, %loaded)
    \\  ret %base
    \\}
    \\
;

test "gc barrier slow paths create root sites for live references" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, barrier_roots_source);
    const func = module.findFunction("barrier_roots").?;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mir_func = try mir_lower.lower(arena, func, &mir_config.lower_config);
    try mir_opt.optimize(arena, mir_func, &mir_config.opt_config);

    const value_base = mir_func.value_vregs[findValue(func, "base").id];
    const value_derived = mir_func.value_vregs[findValue(func, "derived").id];
    const pre = try mir_stackmap.analyzeForAlloc(arena, mir_func);
    try std.testing.expect(pre.forced[value_base]);
    try std.testing.expect(pre.forced[value_derived]);

    const store_site = findOp(mir_func, .gc_store_ref).?;
    const load_site = findOp(mir_func, .gc_load_ref).?;
    const sink_site = findCall(mir_func, "sink_ref").?;
    try std.testing.expectEqual(@as(usize, 3), pre.sites.len);

    const alloc_slots = try regalloc.allocateWithOptions(
        arena,
        mir_func,
        &mir_config.target_config,
        .{ .opt_level = 0, .force_slots = pre.forced },
    );
    var max_params: usize = 0;
    for (mir_func.blocks) |block| {
        max_params = @max(max_params, block.params.len);
    }
    const frame = try mir_frame.layoutFrame(
        arena,
        mir_func,
        &alloc_slots,
        max_params,
        &mir_config.target_config,
    );
    const sites = try mir_stackmap.computeRootSites(
        arena,
        mir_func,
        frame.value_disp,
        alloc_slots.locations,
    );
    try std.testing.expectEqual(@as(usize, 3), sites.len);

    const base_disp = frame.value_disp[value_base];
    const derived_disp = frame.value_disp[value_derived];
    const pair_roots = sortTwo(base_disp, derived_disp);

    for ([_]CallSite{ store_site, load_site }) |site| {
        var matched = false;
        for (sites) |root_site| {
            if (root_site.block != site.block or root_site.inst_index != site.index) continue;
            try std.testing.expectEqualSlices(i32, &pair_roots, root_site.roots);
            try std.testing.expectEqual(@as(usize, 1), root_site.derived.len);
            try std.testing.expectEqual(derived_disp, root_site.derived[0].derived_slot);
            try std.testing.expectEqual(base_disp, root_site.derived[0].base_slot);
            matched = true;
        }
        try std.testing.expect(matched);
    }

    var sink_matched = false;
    for (sites) |root_site| {
        if (root_site.block != sink_site.block or root_site.inst_index != sink_site.index) continue;
        try std.testing.expectEqualSlices(i32, &[_]i32{base_disp}, root_site.roots);
        sink_matched = true;
    }
    try std.testing.expect(sink_matched);
}

test "non-gc functions produce no roots or forced slots" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, plain_source);
    const func = module.findFunction("plain").?;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mir_func = try mir_lower.lower(arena, func, &mir_config.lower_config);
    try mir_opt.optimize(arena, mir_func, &mir_config.opt_config);

    const pre = try mir_stackmap.analyzeForAlloc(arena, mir_func);
    try std.testing.expectEqual(@as(usize, 0), pre.sites.len);
    for (pre.forced) |forced| try std.testing.expect(!forced);

    const alloc_slots = try regalloc.allocateWithOptions(
        arena,
        mir_func,
        &mir_config.target_config,
        .{ .opt_level = 0, .force_slots = pre.forced },
    );
    var max_params: usize = 0;
    for (mir_func.blocks) |block| {
        max_params = @max(max_params, block.params.len);
    }
    const frame = try mir_frame.layoutFrame(
        arena,
        mir_func,
        &alloc_slots,
        max_params,
        &mir_config.target_config,
    );
    const sites = try mir_stackmap.computeRootSites(
        arena,
        mir_func,
        frame.value_disp,
        alloc_slots.locations,
    );
    try std.testing.expectEqual(@as(usize, 0), sites.len);
}

test "root site computation rejects roots that stayed in registers" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, gc_roots_source);
    const func = module.findFunction("roots").?;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mir_func = try mir_lower.lower(arena, func, &mir_config.lower_config);
    try mir_opt.optimize(arena, mir_func, &mir_config.opt_config);

    const pre = try mir_stackmap.analyzeForAlloc(arena, mir_func);
    const alloc_slots = try regalloc.allocateWithOptions(
        arena,
        mir_func,
        &mir_config.target_config,
        .{ .opt_level = 0 },
    );
    var max_params: usize = 0;
    for (mir_func.blocks) |block| {
        max_params = @max(max_params, block.params.len);
    }
    const frame = try mir_frame.layoutFrame(
        arena,
        mir_func,
        &alloc_slots,
        max_params,
        &mir_config.target_config,
    );
    try std.testing.expect(pre.sites.len > 0);
    try std.testing.expectError(
        error.Unsupported,
        mir_stackmap.computeRootSites(arena, mir_func, frame.value_disp, alloc_slots.locations),
    );
}

test "linear allocator forces roots to slots and skips callee saves" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, gc_roots_source);
    const func = module.findFunction("roots").?;
    const value_a = findValue(func, "a");
    const value_b = findValue(func, "b");
    const value_made = findValue(func, "made");

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mir_func = try mir_lower.lower(arena, func, &mir_config.lower_config);
    try mir_opt.optimize(arena, mir_func, &mir_config.opt_config);
    const pre = try mir_stackmap.analyzeForAlloc(arena, mir_func);

    const alloc_slots = try regalloc.allocateWithOptions(
        arena,
        mir_func,
        &mir_config.target_config,
        .{ .opt_level = 0, .force_slots = pre.forced },
    );
    const vreg_a = mir_func.value_vregs[value_a.id];
    const vreg_b = mir_func.value_vregs[value_b.id];
    const vreg_made = mir_func.value_vregs[value_made.id];
    try std.testing.expect(alloc_slots.locations[vreg_a] == .slot);
    try std.testing.expect(alloc_slots.locations[vreg_b] == .slot);
    try std.testing.expect(alloc_slots.locations[vreg_made] == .slot);

    for (alloc_slots.representative, 0..) |rep, vreg| {
        if (rep != vreg) continue;
        if (vreg != vreg_a and vreg != vreg_b and vreg != vreg_made) continue;
        var entry_slot = false;
        for (alloc_slots.entries) |entry| {
            if (entry.vreg == vreg) {
                try std.testing.expect(entry.location == .slot);
                entry_slot = true;
            }
        }
        try std.testing.expect(entry_slot);
    }
}

test "ssa allocator keeps forced roots in slots without splitting or rematerializing" {
    for ([_]u8{ 1, 2 }) |opt_level| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try text.parseModule(alloc, &ctx, gc_roots_source);
        const func = module.findFunction("roots").?;
        const value_a = findValue(func, "a");
        const value_b = findValue(func, "b");
        const value_made = findValue(func, "made");

        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const mir_func = try mir_lower.lower(arena, func, &mir_config.lower_config);
        try mir_opt.optimize(arena, mir_func, &mir_config.opt_config);
        const initial_vcount = mir_func.vregs.len;
        const pre = try mir_stackmap.analyzeForAlloc(arena, mir_func);

        const alloc_slots = try regalloc.allocateWithOptions(
            arena,
            mir_func,
            &mir_config.target_config,
            .{ .opt_level = opt_level, .force_slots = pre.forced },
        );
        const vreg_a = mir_func.value_vregs[value_a.id];
        const vreg_b = mir_func.value_vregs[value_b.id];
        const vreg_made = mir_func.value_vregs[value_made.id];
        try std.testing.expect(alloc_slots.locations[vreg_a] == .slot);
        try std.testing.expect(alloc_slots.locations[vreg_b] == .slot);
        try std.testing.expect(alloc_slots.locations[vreg_made] == .slot);
        try std.testing.expectEqual(initial_vcount, mir_func.vregs.len);

        for ([_]mir.VReg{ vreg_a, vreg_b, vreg_made }) |vreg| {
            var found = false;
            for (alloc_slots.entries) |entry| {
                if (entry.vreg == vreg) {
                    try std.testing.expect(entry.location == .slot);
                    found = true;
                }
            }
            try std.testing.expect(found);
        }

        var max_params: usize = 0;
        for (mir_func.blocks) |block| {
            max_params = @max(max_params, block.params.len);
        }
        const frame = try mir_frame.layoutFrame(
            arena,
            mir_func,
            &alloc_slots,
            max_params,
            &mir_config.target_config,
        );
        const sites = try mir_stackmap.computeRootSites(
            arena,
            mir_func,
            frame.value_disp,
            alloc_slots.locations,
        );
        try std.testing.expectEqual(@as(usize, 4), sites.len);
    }
}

const derived_source =
    \\gcstrategy "toy" {
    \\  poll: @ingot_gc_poll
    \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
    \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
    \\}
    \\func @derived(%base: ref, %x: i64) -> ref gc "toy" {
    \\entry:
    \\  %off = const.i64 8
    \\  %d1 = ref.derive %base, %off
    \\  %d2 = ref.derive %d1, %off
    \\  call.void @sink_ref(%d2)
    \\  ret %d2
    \\}
    \\
;

test "derived roots force base chain slots and emit base pairs" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, derived_source);
    const func = module.findFunction("derived").?;
    const value_base = findValue(func, "base");
    const value_d1 = findValue(func, "d1");
    const value_d2 = findValue(func, "d2");

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mir_func = try mir_lower.lower(arena, func, &mir_config.lower_config);
    try mir_opt.optimize(arena, mir_func, &mir_config.opt_config);

    const vreg_base = mir_func.value_vregs[value_base.id];
    const vreg_d1 = mir_func.value_vregs[value_d1.id];
    const vreg_d2 = mir_func.value_vregs[value_d2.id];
    const pre = try mir_stackmap.analyzeForAlloc(arena, mir_func);
    try std.testing.expectEqual(@as(usize, 1), pre.sites.len);
    try std.testing.expect(pre.forced[vreg_base]);
    try std.testing.expect(pre.forced[vreg_d1]);
    try std.testing.expect(pre.forced[vreg_d2]);
    try std.testing.expectEqual(@as(usize, 2), pre.sites[0].derived.len);

    const alloc_slots = try regalloc.allocateWithOptions(
        arena,
        mir_func,
        &mir_config.target_config,
        .{ .opt_level = 0, .force_slots = pre.forced },
    );
    try std.testing.expect(alloc_slots.locations[vreg_base] == .slot);
    try std.testing.expect(alloc_slots.locations[vreg_d1] == .slot);
    try std.testing.expect(alloc_slots.locations[vreg_d2] == .slot);

    var max_params: usize = 0;
    for (mir_func.blocks) |block| {
        max_params = @max(max_params, block.params.len);
    }
    const frame = try mir_frame.layoutFrame(
        arena,
        mir_func,
        &alloc_slots,
        max_params,
        &mir_config.target_config,
    );
    const sites = try mir_stackmap.computeRootSites(
        arena,
        mir_func,
        frame.value_disp,
        alloc_slots.locations,
    );
    try std.testing.expectEqual(@as(usize, 1), sites.len);
    try std.testing.expectEqual(@as(usize, 3), sites[0].roots.len);
    try std.testing.expectEqual(@as(usize, 2), sites[0].derived.len);

    const disp_base = frame.value_disp[vreg_base];
    const disp_d1 = frame.value_disp[vreg_d1];
    const disp_d2 = frame.value_disp[vreg_d2];
    var expected_roots = [3]i32{ disp_base, disp_d1, disp_d2 };
    std.mem.sort(i32, &expected_roots, {}, std.sort.asc(i32));
    try std.testing.expectEqualSlices(i32, &expected_roots, sites[0].roots);

    var expected_pairs = [2]runtime_stackmap.DerivedPair{
        .{ .derived_slot = disp_d1, .base_slot = disp_base },
        .{ .derived_slot = disp_d2, .base_slot = disp_d1 },
    };
    std.mem.sort(runtime_stackmap.DerivedPair, &expected_pairs, {}, struct {
        fn less(
            _: void,
            a: runtime_stackmap.DerivedPair,
            b: runtime_stackmap.DerivedPair,
        ) bool {
            if (a.derived_slot != b.derived_slot) return a.derived_slot < b.derived_slot;
            return a.base_slot < b.base_slot;
        }
    }.less);
    try std.testing.expectEqualSlices(
        runtime_stackmap.DerivedPair,
        &expected_pairs,
        sites[0].derived,
    );
}
