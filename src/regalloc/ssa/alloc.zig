const std = @import("std");
const mir = @import("../../mir/mod.zig");
const target = @import("../../mir/target.zig");
const ssa_flow = @import("flow.zig");
const ssa_spill = @import("spill.zig");
const ssa_min_spill = @import("min_spill.zig");
const ssa_color = @import("color.zig");

pub const Location = union(enum) {
    gpr: u8,
    fpr: u8,
    slot,
    unused,
};

// NOTE: why a value that lives on the stack left its registers, kept only to be reported.
pub const SpillCause = enum {
    never_in_register,
    pressure,
    call,
    names_differ,
    dropped_at_join,
    used_after_loop,
    lost_in_loop,
    loop_entry_full,
    block_parameter,
    late,
    no_color,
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
    // NOTE: values the MIN spiller left too many of in registers, so spilled for the whole function.
    late_spills: u32 = 0,
    // NOTE: empty unless asked for.
    causes: []const SpillCause = &.{},
};

pub fn tryAllocate(
    arena: std.mem.Allocator,
    func: *mir.Function,
    config: *const target.Config,
    opt_level: u8,
    forced: ?[]const bool,
    explain: bool,
) !?Alloc {
    const initial = (try ssa_flow.analyze(arena, func)) orelse return null;
    var causes: std.ArrayList(SpillCause) = .empty;
    const collected = if (explain) &causes else null;
    const on_stack = try ssa_min_spill.insertReloads(arena, func, &initial, config, opt_level, forced, collected);

    const final_analysis = (try ssa_flow.analyze(arena, func)) orelse return null;
    const final_spilled = try ssa_spill.reducePressure(
        arena,
        func,
        &final_analysis,
        config,
        on_stack,
    );
    var result = try ssa_color.color(arena, func, &final_analysis, final_spilled, config);
    for (final_spilled, 0..) |spilled, vreg| {
        const already = vreg < on_stack.len and on_stack[vreg];
        result.late_spills += @intFromBool(spilled and !already);
    }
    if (explain) result.causes = try lateCauses(arena, &causes, on_stack, final_spilled, result.locations);
    return result;
}

fn lateCauses(
    arena: std.mem.Allocator,
    causes: *std.ArrayList(SpillCause),
    on_stack: []const bool,
    final_spilled: []const bool,
    locations: []const Location,
) ![]const SpillCause {
    while (causes.items.len < locations.len) try causes.append(arena, .never_in_register);
    for (causes.items[0..locations.len], locations, 0..) |*cause, location, vreg| {
        const already = vreg < on_stack.len and on_stack[vreg];
        if (already or location != .slot) continue;
        cause.* = if (vreg < final_spilled.len and final_spilled[vreg]) .late else .no_color;
    }
    return causes.items;
}
