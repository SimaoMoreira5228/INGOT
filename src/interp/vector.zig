const std = @import("std");
const ir = @import("../ir/mod.zig");
const value = @import("value.zig");
const memory_mod = @import("memory.zig");
const wide = @import("wide.zig");

const Result = value.Result;
const Error = value.Error;

pub const EvalLane = *const fn (std.mem.Allocator, []?Result, *ir.Value) Error!Result;

fn fixedVectorType(ty: *const ir.Type) Error!*const ir.Type {
    if (!ty.isVector()) return error.TypeMismatch;
    if (ty.scalable) return error.UnsupportedType;
    if (ty.lanes == 0) return error.InvalidOperand;
    return ty.elem orelse error.InvalidOperand;
}

pub fn splat(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    const elem_ty = try fixedVectorType(v.ty);
    const lanes: usize = @intCast(v.ty.lanes);
    const operand = try value.getResult(results, v.operands[0]);
    if (!operand.ty.eql(elem_ty)) return error.TypeMismatch;

    const out = try alloc.alloc(Result, lanes);
    for (out) |*slot| {
        slot.* = operand;
    }
    return Result.fromVector(v.ty, out);
}

pub fn bitcast(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    const elem_ty = try fixedVectorType(v.ty);
    const source = try value.getResult(results, v.operands[0]);
    if (!source.ty.isVector() or source.ty.scalable) return error.TypeMismatch;
    if (source.poison) return value.poisonResult(v.ty);
    const from_bits: u32 = source.ty.elem.?.sizeBytes() * 8;
    const to_bits: u32 = elem_ty.sizeBytes() * 8;
    const total: u32 = from_bits * source.ty.lanes;
    if (total != to_bits * v.ty.lanes or from_bits == 0 or from_bits > 128 or to_bits > 128) return error.UnsupportedType;

    const out = try alloc.alloc(Result, v.ty.lanes);
    for (out, 0..) |*lane, i| {
        const start = @as(u32, @intCast(i)) * to_bits;
        var whole: u128 = 0;
        var done: u32 = 0;
        while (done < to_bits) {
            const from = source.elements[(start + done) / from_bits];
            if (from.poison) return value.poisonResult(v.ty);
            const skip = (start + done) % from_bits;
            whole |= (value.maskToBits(from.bits, from_bits) >> @intCast(skip)) << @intCast(done);
            done += from_bits - skip;
        }
        lane.* = value.makeResult(elem_ty, whole, false);
    }
    return Result.fromVector(v.ty, out);
}

pub fn gather(results: []?Result, v: *ir.Value) Error!Result {
    const source = try value.getResult(results, v.operands[0]);
    if (!source.ty.isVector() or source.ty.scalable or source.ty.lanes > 128) return error.UnsupportedType;
    if (source.poison) return value.poisonResult(v.ty);
    var whole: u128 = 0;
    for (source.elements, 0..) |lane, i| {
        if (lane.poison) return value.poisonResult(v.ty);
        whole |= (lane.bits & 1) << @intCast(i);
    }
    return value.makeResult(v.ty, whole, false);
}

pub fn extract(results: []?Result, v: *ir.Value) Error!Result {
    const source = try value.getResult(results, v.operands[0]);
    if (!source.ty.isVector()) return error.TypeMismatch;
    if (source.ty.scalable) return error.UnsupportedType;
    const lanes: usize = @intCast(source.ty.lanes);
    if (source.elements.len != lanes) return error.TypeMismatch;

    const index = switch (v.extra) {
        .extract_index => |lane| lane,
        else => return error.InvalidOperand,
    };
    if (index >= lanes) return error.InvalidOperand;
    if (source.poison) return value.poisonResult(v.ty);

    const lane = source.elements[index];
    if (!lane.ty.eql(v.ty)) return error.TypeMismatch;
    return lane;
}

pub fn insert(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    const elem_ty = try fixedVectorType(v.ty);
    const lanes: usize = @intCast(v.ty.lanes);
    const lane_index = switch (v.extra) {
        .insert_lane => |lane| lane,
        else => return error.InvalidOperand,
    };
    if (lane_index >= lanes) return error.InvalidOperand;

    const vec = try value.getResult(results, v.operands[0]);
    if (!vec.ty.eql(v.ty)) return error.TypeMismatch;
    if (vec.elements.len != lanes) return error.TypeMismatch;

    const scalar = try value.getResult(results, v.operands[1]);
    if (!scalar.ty.eql(elem_ty)) return error.TypeMismatch;

    const out = try alloc.alloc(Result, lanes);
    @memcpy(out, vec.elements);
    out[lane_index] = scalar;
    return Result.fromVector(v.ty, out);
}

pub fn shuffle(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    const result_elem = try fixedVectorType(v.ty);
    const mask = switch (v.extra) {
        .shuffle => |indices| indices,
        else => return error.InvalidOperand,
    };
    if (mask.len != v.ty.lanes) return error.InvalidOperand;

    const lhs = try value.getResult(results, v.operands[0]);
    const rhs = try value.getResult(results, v.operands[1]);
    if (!lhs.ty.isVector() or lhs.ty.scalable) return error.UnsupportedType;
    if (!rhs.ty.eql(lhs.ty)) return error.TypeMismatch;
    const elem_ty = lhs.ty.elem orelse return error.InvalidOperand;
    if (!result_elem.eql(elem_ty)) return error.TypeMismatch;

    const lanes: usize = @intCast(lhs.ty.lanes);
    if (lhs.elements.len != lanes or rhs.elements.len != lanes) return error.TypeMismatch;
    const source_lanes = @as(u64, lanes) * 2;

    const out = try alloc.alloc(Result, mask.len);
    for (mask, 0..) |lane, i| {
        if (lane >= source_lanes) return error.InvalidOperand;
        if (lane < lanes) {
            out[i] = lhs.elements[lane];
        } else {
            out[i] = rhs.elements[lane - lanes];
        }
    }
    return Result.fromVector(v.ty, out);
}

pub fn elementwise(
    alloc: std.mem.Allocator,
    lane_eval: EvalLane,
    results: []?Result,
    v: *ir.Value,
) Error!Result {
    const elem_ty = try fixedVectorType(v.ty);
    const lanes: usize = @intCast(v.ty.lanes);
    const operand_count = v.operands.len;
    if (operand_count == 0 or operand_count > 2) return error.InvalidOperand;

    var operands: [2]Result = undefined;
    var operand_elem_types: [2]*const ir.Type = undefined;
    for (0..operand_count) |j| {
        const operand = try value.getResult(results, v.operands[j]);
        if (!operand.ty.isVector() or operand.ty.scalable) return error.TypeMismatch;
        if (operand.ty.lanes != v.ty.lanes) return error.TypeMismatch;
        if (operand.elements.len != lanes) return error.TypeMismatch;
        operands[j] = operand;
        operand_elem_types[j] = operand.ty.elem orelse return error.InvalidOperand;
    }

    const out = try alloc.alloc(Result, lanes);
    errdefer alloc.free(out);

    var scratch: [2]?Result = .{ null, null };
    var fake_operands: [2]ir.Value = undefined;
    var operand_ptrs: [2]*ir.Value = undefined;

    for (0..lanes) |i| {
        for (0..operand_count) |j| {
            scratch[j] = operands[j].elements[i];
            fake_operands[j] = .{
                .id = @intCast(j),
                .ty = operand_elem_types[j],
                .op = .param,
            };
            operand_ptrs[j] = &fake_operands[j];
        }
        var lane_value = ir.Value{
            .id = 0,
            .ty = elem_ty,
            .op = v.op,
            .flags = v.flags,
            .operands = operand_ptrs[0..operand_count],
            .extra = v.extra,
        };
        const lane = try lane_eval(alloc, scratch[0..operand_count], &lane_value);
        if (!lane.ty.eql(elem_ty)) return error.TypeMismatch;
        out[i] = lane;
    }

    return Result.fromVector(v.ty, out);
}

pub fn select(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    const elem_ty = try fixedVectorType(v.ty);
    const lanes: usize = @intCast(v.ty.lanes);

    const cond = try value.getResult(results, v.operands[0]);
    const if_true = try value.getResult(results, v.operands[1]);
    const if_false = try value.getResult(results, v.operands[2]);
    if (!if_true.ty.eql(v.ty) or !if_false.ty.eql(v.ty)) return error.TypeMismatch;
    if (if_true.elements.len != lanes or if_false.elements.len != lanes) return error.TypeMismatch;

    const out = try alloc.alloc(Result, lanes);
    if (cond.ty.isVector()) {
        if (cond.ty.scalable) return error.UnsupportedType;
        if (cond.ty.lanes != v.ty.lanes) return error.TypeMismatch;
        if (cond.elements.len != lanes) return error.TypeMismatch;
        for (0..lanes) |i| {
            const lane_cond = cond.elements[i];
            if (lane_cond.poison) {
                out[i] = value.poisonResult(elem_ty);
                continue;
            }
            out[i] = if ((lane_cond.bits & 1) != 0) if_true.elements[i] else if_false.elements[i];
        }
    } else {
        if (!cond.ty.isInt() or cond.ty.bits != 1) return error.TypeMismatch;
        if (cond.poison) {
            for (out) |*slot| {
                slot.* = value.poisonResult(elem_ty);
            }
        } else if ((cond.bits & 1) != 0) {
            @memcpy(out, if_true.elements);
        } else {
            @memcpy(out, if_false.elements);
        }
    }
    return Result.fromVector(v.ty, out);
}

fn frozenZero(alloc: std.mem.Allocator, elem_ty: *const ir.Type) Error!Result {
    if (wide.isWideInt(elem_ty)) {
        const limbs = try alloc.alloc(u64, wide.limbCount(elem_ty.bits));
        @memset(limbs, 0);
        return wide.makeWideResult(elem_ty, limbs);
    }
    return value.makeResult(elem_ty, 0, false);
}

pub fn freeze(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    const elem_ty = try fixedVectorType(v.ty);
    const lanes: usize = @intCast(v.ty.lanes);
    const x = try value.getResult(results, v.operands[0]);
    if (!x.ty.eql(v.ty)) return error.TypeMismatch;
    if (!x.poison and x.elements.len != lanes) return error.TypeMismatch;

    const out = try alloc.alloc(Result, lanes);
    if (x.poison) {
        for (out) |*slot| {
            slot.* = try frozenZero(alloc, elem_ty);
        }
        return Result.fromVector(v.ty, out);
    }
    for (out, 0..) |*slot, i| {
        const lane = x.elements[i];
        if (!lane.ty.eql(elem_ty)) return error.TypeMismatch;
        if (lane.poison) {
            slot.* = try frozenZero(alloc, elem_ty);
        } else {
            slot.* = lane;
        }
    }
    return Result.fromVector(v.ty, out);
}

fn laneAddress(base: usize, index: usize, lane_size: usize) Error!usize {
    const offset = std.math.mul(usize, index, lane_size) catch return error.InvalidMemoryAccess;
    return std.math.add(usize, base, offset) catch return error.InvalidMemoryAccess;
}

pub fn load(
    alloc: std.mem.Allocator,
    mem: *memory_mod.Memory,
    results: []?Result,
    v: *ir.Value,
) Error!Result {
    const elem_ty = try fixedVectorType(v.ty);
    const lanes: usize = @intCast(v.ty.lanes);
    const ptr = try value.getResult(results, v.operands[0]);
    if (ptr.poison) return error.UndefinedBehavior;

    const addr = try memory_mod.pointerAddress(ptr.bits);
    const lane_size = try memory_mod.typeByteSize(elem_ty);
    if (lane_size == 0) return error.UnsupportedType;
    const total_size = std.math.mul(usize, lanes, lane_size) catch return error.InvalidMemoryAccess;
    try mem.checkBounds(addr, total_size);

    const out = try alloc.alloc(Result, lanes);
    for (0..lanes) |i| {
        const lane_addr = try laneAddress(addr, i, lane_size);
        if (wide.isWideInt(elem_ty)) {
            out[i] = try wide.loadWide(alloc, elem_ty, lane_addr);
        } else {
            const raw = memory_mod.loadLittleEndian(lane_addr, lane_size);
            out[i] = value.makeResult(elem_ty, raw, false);
        }
    }
    return Result.fromVector(v.ty, out);
}

pub fn store(
    alloc: std.mem.Allocator,
    mem: *memory_mod.Memory,
    results: []?Result,
    v: *ir.Value,
) Error!Result {
    const ptr = try value.getResult(results, v.operands[0]);
    if (ptr.poison) return error.UndefinedBehavior;
    const stored = try value.getResult(results, v.operands[1]);
    const value_ty = v.operands[1].ty;
    const elem_ty = try fixedVectorType(value_ty);
    if (!stored.ty.eql(value_ty)) return error.TypeMismatch;

    const lanes: usize = @intCast(value_ty.lanes);
    if (!stored.poison and stored.elements.len != lanes) return error.TypeMismatch;

    const addr = try memory_mod.pointerAddress(ptr.bits);
    const lane_size = try memory_mod.typeByteSize(elem_ty);
    if (lane_size == 0) return error.UnsupportedType;
    const total_size = std.math.mul(usize, lanes, lane_size) catch return error.InvalidMemoryAccess;
    try mem.checkBounds(addr, total_size);

    for (0..lanes) |i| {
        const lane_addr = try laneAddress(addr, i, lane_size);
        if (stored.poison) {
            if (wide.isWideInt(elem_ty)) {
                try wide.storeWide(alloc, elem_ty, lane_addr, value.poisonResult(elem_ty));
            } else {
                memory_mod.storeLittleEndian(lane_addr, lane_size, 0);
            }
            continue;
        }
        const lane = stored.elements[i];
        if (wide.isWideInt(elem_ty)) {
            try wide.storeWide(alloc, elem_ty, lane_addr, lane);
        } else {
            const lane_bits: u128 = if (lane.poison) 0 else value.maskForType(elem_ty, lane.bits);
            memory_mod.storeLittleEndian(lane_addr, lane_size, lane_bits);
        }
    }
    return value.makeResult(v.ty, 0, false);
}
