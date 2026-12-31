const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const regalloc = @import("../../../regalloc/mod.zig");
const Kind = @import("../../../diagnostics/codegen_report.zig").Kind;

// NOTE: tells the report what the code about to be emitted does that better code would not.
// Every function here does nothing when none was asked for.

pub fn note(ctx: anytype, kind: Kind, detail: []const u8, count: usize) !void {
    const report = ctx.report orelse return;
    try report.add(ctx.enc.len() - ctx.start, kind, detail, count);
}

pub fn instruction(ctx: anytype, inst: mir.Inst) !void {
    if (ctx.report == null) return;
    if (inst.op == .call) {
        const callee = switch (inst.extra.call) {
            .symbol => |name| name,
            .indirect => "(indirect)",
        };
        try note(ctx, .call, callee, 1);
    }

    const moved_from_stack = inst.op == .mov and inst.dst != null and isSlot(ctx, inst.operands[0]) and !isSlot(ctx, inst.dst.?);
    if (moved_from_stack) return note(ctx, .reload, causeOf(ctx, inst.dst.?), 1);

    for (inst.operands) |operand| {
        if (isSlot(ctx, operand)) try note(ctx, .slot_read, causeOf(ctx, operand), 1);
    }
    const dst = inst.dst orelse return;
    if (isSlot(ctx, dst)) try note(ctx, .slot_write, causeOf(ctx, dst), 1);

    if (inst.operands.len != 1) return;
    const from = registerOf(ctx, inst.operands[0]) orelse return;
    const to = registerOf(ctx, dst) orelse return;
    if (inst.op == .mov and from != to) try note(ctx, .register_copy, "value", 1);
}

pub fn edge(ctx: anytype, taken: mir.Edge) !void {
    if (ctx.report == null) return;
    for (taken.args, ctx.func.blocks[taken.target].params) |arg, param| {
        const from = locationOf(ctx, arg);
        const to = locationOf(ctx, param);
        if (from == .unused or to == .unused) continue;
        if (from != .slot and std.meta.eql(from, to)) continue;
        if (from == .slot and to == .slot and ctx.frame.value_disp[arg] == ctx.frame.value_disp[param]) continue;

        if (from == .slot and to == .slot) {
            try note(ctx, .edge_slot_move, causeOf(ctx, arg), 1);
        } else if (from == .slot) {
            try note(ctx, .edge_reload, causeOf(ctx, arg), 1);
        } else if (to == .slot) {
            try note(ctx, .edge_store, causeOf(ctx, param), 1);
        } else {
            try note(ctx, .register_copy, "edge", 1);
        }
    }
}

fn locationOf(ctx: anytype, vreg: mir.VReg) regalloc.Location {
    return if (vreg < ctx.alloc.locations.len) ctx.alloc.locations[vreg] else .unused;
}

fn isSlot(ctx: anytype, vreg: mir.VReg) bool {
    return locationOf(ctx, vreg) == .slot;
}

fn registerOf(ctx: anytype, vreg: mir.VReg) ?u8 {
    return switch (locationOf(ctx, vreg)) {
        .gpr => |id| id,
        else => null,
    };
}

fn causeOf(ctx: anytype, vreg: mir.VReg) []const u8 {
    if (vreg >= ctx.alloc.causes.len) return "never_in_register";
    return @tagName(ctx.alloc.causes[vreg]);
}
