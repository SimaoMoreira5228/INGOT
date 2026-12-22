const std = @import("std");
const ir = @import("../ir/ir.zig");
const slp_memory = @import("slp_memory.zig");
const slp_tree = @import("slp_tree.zig");
const vec_unit = @import("vec_unit");
const vec_query = @import("vec_query.zig");

const Value = ir.Value;
const Block = ir.Block;
const Type = ir.Type;

const max_lanes = slp_tree.max_lanes;
const flagsEmpty = slp_memory.flagsEmpty;
const resolvePointer = slp_memory.resolvePointer;

pub const StoreEntry = struct {
    store: *Value,
    base: *Value,
    offset: i128,
};

pub const Run = struct {
    entries: std.ArrayList(StoreEntry) = .empty,
    ty: *const Type,
    elem_size: u32,
    base: *Value,
};

pub const max_widths = 16;

pub fn collectRuns(
    temp: std.mem.Allocator,
    block: *Block,
    unit: *const vec_unit.VecUnit,
    runs: *std.ArrayList(Run),
) !void {
    var active: ?usize = null;
    var cur = block.first;
    while (cur) |value| : (cur = value.next) {
        if (isEligibleStore(value, block, unit)) |entry| {
            if (active) |index| {
                const run = &runs.items[index];
                const last = run.entries.items[run.entries.items.len - 1];
                const expected = std.math.add(i128, last.offset, @as(i128, run.elem_size)) catch null;
                const continues = entry.base == run.base and entry.store.operands[1].ty == run.ty and
                    expected != null and entry.offset == expected.?;
                if (continues) {
                    try run.entries.append(temp, entry);
                    continue;
                }
            }

            if (entry.offset == 0) {
                var run = Run{
                    .ty = entry.store.operands[1].ty,
                    .elem_size = entry.store.operands[1].ty.sizeBytes(),
                    .base = entry.base,
                };
                try run.entries.append(temp, entry);
                try runs.append(temp, run);
                active = runs.items.len - 1;
            }
            continue;
        }

        if (value.op.isPure()) continue;
        if (isPlainLoad(value) or isPlainStore(value)) continue;
        active = null;
    }
}

fn isEligibleStore(value: *Value, block: *Block, unit: *const vec_unit.VecUnit) ?StoreEntry {
    if (value.op != .store) return null;
    if (value.block != block) return null;
    if (value.operands.len != 2) return null;
    if (!value.ty.isVoid()) return null;
    if (!flagsEmpty(value)) return null;
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return null;

    const memory = switch (value.extra) {
        .memory => |info| info,
        else => return null,
    };
    if (memory.volatile_) return null;

    const stored = value.operands[1];
    const ty = stored.ty;
    if (!isSupportedScalar(ty, unit)) return null;
    const elem_size = ty.sizeBytes();
    if (memory.alignment < elem_size) return null;
    if (!std.math.isPowerOfTwo(memory.alignment)) return null;

    const resolved = resolvePointer(value.operands[0]) orelse return null;
    return .{
        .store = value,
        .base = resolved.base,
        .offset = resolved.offset,
    };
}

fn isSupportedScalar(ty: *const Type, unit: *const vec_unit.VecUnit) bool {
    const lane = vec_query.scalarLane(ty) orelse return false;
    return unit.hasLane(lane.elem_kind, lane.bits);
}

pub fn laneChoices(unit: *const vec_unit.VecUnit, ty: *const Type, out: *[max_widths]u16) []u16 {
    const lane = vec_query.scalarLane(ty) orelse return out[0..0];
    var count: usize = 0;
    for (unit.total_widths) |width| {
        if (width == 0) continue;
        if (@rem(width, lane.bits) != 0) continue;
        const lane_count = @as(u32, width) / @as(u32, lane.bits);
        if (lane_count < 2 or lane_count > max_lanes) continue;
        const lanes: u16 = @intCast(lane_count);
        var duplicate = false;
        for (out[0..count]) |existing| {
            if (existing == lanes) duplicate = true;
        }
        if (duplicate) continue;
        if (count < out.len) {
            out[count] = lanes;
            count += 1;
        }
    }
    var index: usize = 1;
    while (index < count) : (index += 1) {
        const value = out[index];
        var cursor = index;
        while (cursor > 0 and out[cursor - 1] < value) : (cursor -= 1) {
            out[cursor] = out[cursor - 1];
        }
        out[cursor] = value;
    }
    return out[0..count];
}

pub fn isPlainStore(value: *const Value) bool {
    if (value.op != .store) return false;
    if (value.operands.len != 2) return false;
    if (!flagsEmpty(value)) return false;
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
    const memory = switch (value.extra) {
        .memory => |info| info,
        else => return false,
    };
    if (memory.volatile_) return false;
    const ty = value.operands[1].ty;
    if (ty.isVoid() or ty.isTuple()) return false;
    if (ty.isVector() and ty.scalable) return false;
    return ty.sizeBytes() != 0;
}

pub fn isPlainLoad(value: *const Value) bool {
    if (value.op != .load) return false;
    if (!flagsEmpty(value)) return false;
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
    const memory = switch (value.extra) {
        .memory => |info| info,
        else => return false,
    };
    if (memory.volatile_) return false;
    if (value.ty.isVoid() or value.ty.isTuple()) return false;
    if (value.ty.isVector() and value.ty.scalable) return false;
    return value.ty.sizeBytes() != 0;
}
