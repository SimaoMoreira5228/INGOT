const std = @import("std");
const ir = @import("../ir/ir.zig");
const remarks = @import("../diagnostics/remarks.zig");
const slp_diagnose = @import("slp_diagnose.zig");
const vec_unit = @import("vec_unit");

const Value = ir.Value;
const Block = ir.Block;
const Type = ir.Type;
const Function = ir.Function;

pub fn recordNoUnit(
    temp: std.mem.Allocator,
    func: *Function,
    recorder: *remarks.Recorder,
) std.mem.Allocator.Error!void {
    const entry = func.entry orelse return;
    const function = try std.fmt.allocPrint(temp, "@{s}", .{func.name});
    const subject = try std.fmt.allocPrint(temp, "slp.{d}", .{entry.id});
    try recorder.addMissed(
        remarks.pass_vectorize_slp,
        function,
        subject,
        "legality: no target vector unit is available",
        "select a target with SIMD support or provide a vector unit",
    );
}

pub fn blockHasScalarStoreCandidate(block: *Block) bool {
    var count: usize = 0;
    var cur = block.first;
    while (cur) |value| : (cur = value.next) {
        if (value.op != .store) continue;
        if (value.operands.len != 2) continue;
        if (value.operands[1].ty.isVector()) continue;
        count += 1;
        if (count >= 2) return true;
    }
    return false;
}

pub fn chooseDiagLanes(choices: []const u16, remaining: usize) usize {
    for (choices) |candidate| {
        const lanes: usize = candidate;
        if (lanes <= remaining) return lanes;
    }
    return remaining;
}

pub fn emitNoRun(
    temp: std.mem.Allocator,
    func: *Function,
    block: *Block,
    unit: *const vec_unit.VecUnit,
    recorder: *remarks.Recorder,
) std.mem.Allocator.Error!void {
    const diagnosis = try slp_diagnose.diagnoseNoRun(temp, func, block, unit);
    const function = try std.fmt.allocPrint(temp, "@{s}", .{func.name});
    const subject = try std.fmt.allocPrint(temp, "slp.{d}", .{block.id});
    try recorder.addMissedAt(
        remarks.pass_vectorize_slp,
        function,
        subject,
        diagnosis.message,
        diagnosis.hint,
        null,
    );
}

pub fn emitMissedGroup(
    temp: std.mem.Allocator,
    func: *Function,
    block: *Block,
    stores: []const *Value,
    unit: *const vec_unit.VecUnit,
    uses: []const u32,
    loc: ?ir.SourceLoc,
    recorder: *remarks.Recorder,
) std.mem.Allocator.Error!void {
    if (stores.len < 2) return emitNoRun(temp, func, block, unit, recorder);
    const diagnosis = try slp_diagnose.diagnoseGroup(temp, func, block, stores, unit, uses);
    const function = try std.fmt.allocPrint(temp, "@{s}", .{func.name});
    const subject = try std.fmt.allocPrint(temp, "slp.{d}", .{block.id});
    try recorder.addMissedAt(
        remarks.pass_vectorize_slp,
        function,
        subject,
        diagnosis.message,
        diagnosis.hint,
        loc,
    );
}

pub fn emitApplied(
    temp: std.mem.Allocator,
    func: *Function,
    block: *Block,
    scalar_ty: *const Type,
    picked: usize,
    offset: i128,
    loc: ?ir.SourceLoc,
    recorder: *remarks.Recorder,
) std.mem.Allocator.Error!void {
    var type_buf: [64]u8 = undefined;
    const scalar_name = scalar_ty.name(&type_buf);
    const function = try std.fmt.allocPrint(temp, "@{s}", .{func.name});
    const subject = try std.fmt.allocPrint(temp, "slp.{d}", .{block.id});
    try recorder.addAppliedFmtAt(
        remarks.pass_vectorize_slp,
        function,
        subject,
        "vectorized {d} lanes of {s} into v{d}x{s} (store offset {d})",
        .{ picked, scalar_name, picked, scalar_name, offset },
        null,
        loc,
    );
}
