const std = @import("std");
const mir = @import("../../mir/mod.zig");
const target = @import("../../mir/target.zig");
const ssa_flow = @import("flow.zig");
const ssa_spill = @import("spill.zig");
const ssa_rewrite = @import("rewrite.zig");
const ssa_color = @import("color.zig");

pub const Location = union(enum) {
    gpr: u8,
    fpr: u8,
    slot,
    unused,
};

pub const Entry = struct {
    vreg: mir.VReg,
    start: u32,
    end: u32,
    location: Location = .slot,

    pub fn earlier(_: void, a: Entry, b: Entry) bool {
        if (a.start != b.start) return a.start < b.start;
        if (a.end != b.end) return a.end < b.end;
        return a.vreg < b.vreg;
    }
};

pub const Alloc = struct {
    locations: []Location,
    entries: []Entry,
    callee_used: []bool,
    callee_fpr_used: []bool,
    representative: []mir.VReg,
};

pub fn tryAllocate(
    arena: std.mem.Allocator,
    func: *mir.Function,
    config: *const target.Config,
    opt_level: u8,
    forced: ?[]const bool,
) !?Alloc {
    const initial = (try ssa_flow.analyze(arena, func)) orelse return null;
    const initial_spilled = try ssa_spill.reducePressure(
        arena,
        func,
        &initial,
        config,
        opt_level,
        true,
        forced,
    );

    const initial_vcount = initial.vcount;
    const removed = try arena.alloc(bool, initial_vcount);
    @memset(removed, false);
    if (opt_level >= 2) {
        try ssa_rewrite.rematerialize(arena, func, &initial, initial_spilled, removed, forced);
    }
    try ssa_rewrite.split(arena, func, &initial, initial_spilled, removed, forced);

    const final_analysis = (try ssa_flow.analyze(arena, func)) orelse return null;
    const final_spilled = try ssa_spill.reducePressure(
        arena,
        func,
        &final_analysis,
        config,
        opt_level,
        false,
        forced,
    );
    if (forced) |flags| {
        for (0..@min(final_analysis.vcount, flags.len)) |v| {
            if (flags[v]) final_spilled[v] = true;
        }
    }
    const result = try ssa_color.color(arena, func, &final_analysis, final_spilled, config);
    return result;
}
