const std = @import("std");
const ir = @import("../../ir/mod.zig");
const alias_mod = @import("../../analysis/alias.zig");

const Value = ir.Value;
const Type = ir.Type;
const Block = ir.Block;

pub const RootKind = enum {
    alloca,
    global,
    unknown,
};

pub const Root = struct {
    kind: RootKind,
    id: usize,
};

pub const PointerLocation = struct {
    root: Root,
    root_value: ?*Value,
    offset: ?i128,
};

pub const Access = struct {
    mem: ir.MemoryInfo,
    root: Root,
    root_value: ?*Value,
    offset: ?i128,
    size: ?u32,
};

pub fn storageSize(ty: *const Type) ?u32 {
    if (ty.isVoid()) return null;
    if (ty.isTuple()) return null;
    if (ty.isVector() and ty.scalable) return null;
    const size = ty.sizeBytes();
    if (size == 0) return null;
    return size;
}

pub fn isVolatile(value: *const Value) bool {
    if (value.flags.volatile_) return true;
    return switch (value.extra) {
        .memory => |info| info.volatile_,
        else => false,
    };
}

pub fn constSignedOffset(value: *const Value) ?i128 {
    if (value.op != .const_int) return null;
    if (!value.ty.isInt()) return null;
    const bytes = switch (value.extra) {
        .int_const => |data| data,
        else => return null,
    };
    const bits = value.ty.bits;
    if (bits == 0 or bits > 128) return null;

    var raw: u128 = 0;
    for (bytes, 0..) |byte, index| {
        if (index >= 16) break;
        const shift: u7 = @intCast(index * 8);
        raw |= @as(u128, byte) << shift;
    }

    if (bits == 128) return @bitCast(raw);
    const sign_bit: u128 = @as(u128, 1) << @intCast(bits - 1);
    const mask: u128 = (sign_bit - 1) | sign_bit;
    raw &= mask;
    if ((raw & sign_bit) != 0) raw |= ~mask;
    return @bitCast(raw);
}

fn rootOf(value: *Value) Root {
    return switch (value.op) {
        .alloca => .{ .kind = .alloca, .id = @intFromPtr(value) },
        .global_addr => switch (value.extra) {
            .global => |global| .{ .kind = .global, .id = @intFromPtr(global) },
            else => .{ .kind = .unknown, .id = @intFromPtr(value) },
        },
        else => .{ .kind = .unknown, .id = @intFromPtr(value) },
    };
}

pub fn resolvePointer(pointer: *Value) PointerLocation {
    var current = pointer;
    var offset: ?i128 = 0;
    var steps: usize = 0;
    while (current.op == .ptradd and steps < 4096) : (steps += 1) {
        if (current.operands.len != 2) {
            return .{ .root = rootOf(current), .root_value = null, .offset = null };
        }
        const base = current.operands[0];
        if (offset != null) {
            if (constSignedOffset(current.operands[1])) |delta| {
                offset = std.math.add(i128, offset.?, delta) catch null;
            } else {
                offset = null;
            }
        }
        current = base;
    }
    if (current.op == .ptradd) offset = null;
    const root_value: ?*Value = switch (current.op) {
        .alloca, .global_addr => current,
        else => null,
    };
    return .{ .root = rootOf(current), .root_value = root_value, .offset = offset };
}

fn memoryOf(value: *const Value) ?ir.MemoryInfo {
    return switch (value.extra) {
        .memory => |info| info,
        else => null,
    };
}

pub fn accessOfLoad(load: *Value) ?Access {
    if (load.operands.len != 1) return null;
    const mem = memoryOf(load) orelse return null;
    const pointer = load.operands[0];
    if (!pointer.ty.isPointer()) return null;
    const location = resolvePointer(pointer);
    return .{
        .mem = mem,
        .root = location.root,
        .root_value = location.root_value,
        .offset = location.offset,
        .size = storageSize(load.ty),
    };
}

pub fn accessOfStore(store_inst: *Value) ?Access {
    if (store_inst.operands.len != 2) return null;
    const mem = memoryOf(store_inst) orelse return null;
    const pointer = store_inst.operands[0];
    if (!pointer.ty.isPointer()) return null;
    const location = resolvePointer(pointer);
    return .{
        .mem = mem,
        .root = location.root,
        .root_value = location.root_value,
        .offset = location.offset,
        .size = storageSize(store_inst.operands[1].ty),
    };
}

fn sameRoot(a: Root, b: Root) bool {
    return a.kind == b.kind and a.id == b.id;
}

fn isKnownRoot(root: Root) bool {
    return root.kind != .unknown;
}

fn rangeEnd(offset: i128, size: u32) ?i128 {
    return std.math.add(i128, offset, @as(i128, size)) catch null;
}

fn rangesOverlap(a_offset: i128, a_size: u32, b_offset: i128, b_size: u32) bool {
    const a_end = rangeEnd(a_offset, a_size) orelse return true;
    const b_end = rangeEnd(b_offset, b_size) orelse return true;
    return a_offset < b_end and b_offset < a_end;
}

pub fn accessMayAlias(module: *const ir.Module, a: Access, b: Access) bool {
    if (alias_mod.memoryDisjoint(module, a.mem, b.mem)) return false;
    if (sameRoot(a.root, b.root)) {
        const a_offset = a.offset orelse return true;
        const b_offset = b.offset orelse return true;
        const a_size = a.size orelse return true;
        const b_size = b.size orelse return true;
        return rangesOverlap(a_offset, a_size, b_offset, b_size);
    }
    if (isKnownRoot(a.root) and isKnownRoot(b.root)) return false;
    return true;
}

fn constantCount(value: *const Value) ?u64 {
    if (value.op != .const_int) return null;
    const bytes = switch (value.extra) {
        .int_const => |data| data,
        else => return null,
    };
    if (bytes.len == 0) return null;
    return ir.intConstToU64(bytes);
}

fn allocaBytes(alloca_value: *const Value) ?u64 {
    const info = switch (alloca_value.extra) {
        .alloca => |a| a,
        else => return null,
    };
    const elem_size: u64 = info.elem_ty.sizeBytes();
    if (elem_size == 0) return null;
    var count: u64 = 1;
    if (alloca_value.operands.len == 1) {
        count = constantCount(alloca_value.operands[0]) orelse return null;
    } else if (alloca_value.operands.len != 0) {
        return null;
    }
    if (count == 0 or count > (1 << 30)) return null;
    const total = std.math.mul(u64, elem_size, count) catch return null;
    if (total == 0 or total > (1 << 30)) return null;
    return total;
}

pub fn safeAccessBounds(access: Access) bool {
    const root_value = access.root_value orelse return false;
    const offset = access.offset orelse return false;
    const size = access.size orelse return false;
    if (offset < 0 or size == 0) return false;
    const end: u128 = @as(u128, @intCast(offset)) + @as(u128, size);
    switch (access.root.kind) {
        .alloca => {
            const bytes = allocaBytes(root_value) orelse return false;
            return end <= bytes;
        },
        .global => {
            const global = switch (root_value.extra) {
                .global => |g| g,
                else => return false,
            };
            if (global.is_extern) return false;
            const bytes: u64 = global.ty.sizeBytes();
            if (bytes == 0) return false;
            return end <= bytes;
        },
        .unknown => return false,
    }
}

pub fn instructionClobbers(func: *const ir.Function, instruction: *const Value, access: Access) bool {
    return switch (instruction.op) {
        .load => isVolatile(instruction),
        .store => blk: {
            if (isVolatile(instruction)) break :blk true;
            const other = accessOfStore(@constCast(instruction)) orelse break :blk true;
            break :blk accessMayAlias(func.module, access, other);
        },
        .call, .gc_load_ref, .gc_store_ref, .safepoint_poll => true,
        .alloca, .param, .global_addr, .ptradd, .br, .brif, .ret, .unreachable_, .trap, .check_bounds, .check_null => false,
        else => !instruction.op.isPure(),
    };
}

fn scanRange(start: ?*Value, stop: ?*Value, func: *const ir.Function, access: Access) ?*Value {
    var current = start;
    while (current) |instruction| : (current = instruction.next) {
        if (stop != null and instruction == stop.?) return null;
        if (instruction.isTerminator()) return null;
        if (instructionClobbers(func, instruction, access)) return instruction;
    }
    return null;
}

fn scanBlock(block: *Block, stop: ?*Value, func: *const ir.Function, access: Access) ?*Value {
    return scanRange(block.first, stop, func, access);
}

fn appendSuccessors(block: *const Block, list: *std.ArrayList(*Block), temp: std.mem.Allocator) !void {
    const term = block.last orelse return;
    switch (term.extra) {
        .br => |edge| try list.append(temp, edge.block),
        .brif => |info| {
            try list.append(temp, info.then_edge.block);
            try list.append(temp, info.else_edge.block);
        },
        else => {},
    }
}

fn blockCanReachSelf(temp: std.mem.Allocator, func: *const ir.Function, block: *Block) !bool {
    const count: usize = @intCast(func.next_block_id);
    if (block.id >= count) return false;
    const visited = try temp.alloc(bool, count);
    defer temp.free(visited);
    @memset(visited, false);
    var queue: std.ArrayList(*Block) = .empty;
    defer queue.deinit(temp);
    visited[block.id] = true;
    try appendSuccessors(block, &queue, temp);
    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const current = queue.items[head];
        if (current == block) return true;
        if (current.id >= count or visited[current.id]) continue;
        visited[current.id] = true;
        try appendSuccessors(current, &queue, temp);
    }
    return false;
}

pub fn pathHasClobber(
    temp: std.mem.Allocator,
    func: *const ir.Function,
    start_block: *Block,
    start_after: ?*Value,
    target_block: *Block,
    target_before: *Value,
    access: Access,
) !bool {
    if (start_block == target_block) {
        const start = if (start_after) |value| value.next else start_block.first;
        if (scanRange(start, target_before, func, access) != null) return true;
        return false;
    }

    const count: usize = @intCast(func.next_block_id);
    const can_reach_target = try temp.alloc(bool, count);
    defer temp.free(can_reach_target);
    @memset(can_reach_target, false);
    if (target_block.id < count) can_reach_target[target_block.id] = true;
    var reverse_queue: std.ArrayList(*Block) = .empty;
    defer reverse_queue.deinit(temp);
    try reverse_queue.append(temp, target_block);
    var reverse_head: usize = 0;
    while (reverse_head < reverse_queue.items.len) : (reverse_head += 1) {
        const block = reverse_queue.items[reverse_head];
        for (block.preds.items) |pred| {
            const pred_block = pred.block;
            if (pred_block.id >= count or can_reach_target[pred_block.id]) continue;
            can_reach_target[pred_block.id] = true;
            try reverse_queue.append(temp, pred_block);
        }
    }

    if (start_after) |after| {
        if (try blockCanReachSelf(temp, func, start_block)) {
            if (scanBlock(start_block, null, func, access) != null) return true;
        } else {
            if (scanRange(after.next, null, func, access) != null) return true;
        }
    }

    const visited = try temp.alloc(bool, count);
    defer temp.free(visited);
    @memset(visited, false);
    if (start_block.id < count) visited[start_block.id] = true;

    var queue: std.ArrayList(*Block) = .empty;
    defer queue.deinit(temp);
    try appendSuccessors(start_block, &queue, temp);
    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const block = queue.items[head];
        if (block.id >= count or visited[block.id]) continue;
        if (!can_reach_target[block.id]) continue;
        visited[block.id] = true;

        if (block == target_block) {
            if (try blockCanReachSelf(temp, func, target_block)) {
                if (scanBlock(block, null, func, access) != null) return true;
            } else if (scanBlock(block, target_before, func, access) != null) {
                return true;
            }
        } else if (scanBlock(block, null, func, access) != null) {
            return true;
        }
        try appendSuccessors(block, &queue, temp);
    }
    return false;
}
