const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");

const Value = ir.Value;
const Type = @import("../../ir/types.zig").Type;

const max_bytes: usize = 64;

// NOTE: backends run this after optimizing, so that no later pass has to see through the load.
pub fn run(gpa: std.mem.Allocator, module: *ir.Module) error{ OutOfMemory, InvalidVector }!void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    for (module.functions.items) |func| {
        _ = arena_state.reset(.retain_capacity);
        loadConstantVectors(arena_state.allocator(), func) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidVector,
        };
    }
}

fn loadConstantVectors(temp: std.mem.Allocator, func: *ir.Function) !void {
    // NOTE: an insert whose only use is the next insert is a step of a chain, not its result.
    var inner: std.AutoHashMapUnmanaged(*Value, void) = .empty;
    var inserts: std.ArrayList(*Value) = .empty;
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.op != .insert) continue;
            try inserts.append(temp, value);
            if (value.operands[0].op == .insert) try inner.put(temp, value.operands[0], {});
        }
    }

    var changed = false;
    for (inserts.items) |root| {
        if (inner.contains(root)) continue;
        if (repeatedScalar(root)) |scalar| {
            try replaceWithSplat(func, root, scalar);
            changed = true;
            continue;
        }
        var bytes: [max_bytes]u8 = undefined;
        const size = constantBytes(root, &bytes) orelse continue;
        const global = try constantGlobal(temp, func.module, root.ty, bytes[0..size]) orelse continue;
        try replaceWithLoad(func, root, global);
        changed = true;
    }
    if (changed) try removeUnusedInserts(temp, func);
}

// NOTE: the one value a chain writes into every lane, unless it is a constant, which a load gives.
fn repeatedScalar(root: *const Value) ?*Value {
    const ty = root.ty;
    if (!ty.isVector() or ty.scalable or ty.lanes > 64) return null;
    const scalar = root.operands[1];
    if (scalar.op == .const_int or scalar.op == .const_float) return null;

    var written: u64 = 0;
    var value = root;
    while (value.op == .insert and value.operands[1] == scalar) : (value = value.operands[0]) {
        written |= @as(u64, 1) << @intCast(value.extra.insert_lane % 64);
    }
    const all = @as(u64, std.math.maxInt(u64)) >> @intCast(64 - ty.lanes);
    return if (written == all) scalar else null;
}

fn replaceWithSplat(func: *ir.Function, root: *Value, scalar: *Value) !void {
    const block = root.block.?;
    const splat = try func.newValue(.splat, root.ty, &.{scalar}, .{}, .none);
    splat.source_loc = root.source_loc;
    edit.insertBefore(block, root, splat);
    func.replaceAllUses(root, splat);
    edit.removeInstruction(block, root);
    edit.removeValue(func, root);
}

fn constantBytes(root: *const Value, bytes: *[max_bytes]u8) ?usize {
    const ty = root.ty;
    if (!ty.isVector() or ty.scalable) return null;
    const elem = ty.elem.?;
    if (!(elem.isInt() or elem.isFloat()) or elem.bits % 8 != 0 or elem.bits > 64) return null;
    const size = ty.sizeBytes();
    if (size > max_bytes or !std.math.isPowerOfTwo(size)) return null;

    const lane_bytes = elem.bits / 8;
    var written: u64 = 0;
    var value = root;
    while (value.op == .insert) : (value = value.operands[0]) {
        const lane = value.extra.insert_lane;
        if (lane >= ty.lanes) return null;
        const bit = @as(u64, 1) << @intCast(lane);
        if (written & bit != 0) continue;
        if (!writeScalar(value.operands[1], bytes[lane * lane_bytes ..][0..lane_bytes])) return null;
        written |= bit;
    }
    for (0..ty.lanes) |lane| {
        if (written & (@as(u64, 1) << @intCast(lane)) != 0) continue;
        if (value.op != .splat) return null;
        if (!writeScalar(value.operands[0], bytes[lane * lane_bytes ..][0..lane_bytes])) return null;
    }
    return size;
}

fn writeScalar(scalar: *const Value, out: []u8) bool {
    switch (scalar.extra) {
        .int_const => |constant| {
            if (scalar.op != .const_int or constant.len < out.len) return false;
            @memcpy(out, constant[0..out.len]);
        },
        .float_const => |constant| {
            if (scalar.op != .const_float) return false;
            for (out, 0..) |*byte, index| byte.* = @truncate(constant >> @intCast(index * 8));
        },
        else => return false,
    }
    return true;
}

fn constantGlobal(temp: std.mem.Allocator, module: *ir.Module, ty: *const Type, bytes: []const u8) !?*ir.Global {
    const name = try std.fmt.allocPrint(temp, "__ingot_vector_{x}", .{bytes});
    if (module.global_map.get(name)) |existing| {
        const init = existing.init orelse return null;
        const usable = existing.is_const and existing.linkage == .local and existing.alignment >= bytes.len;
        return if (usable and std.mem.eql(u8, init, bytes)) existing else null;
    }
    const byte_ty = try module.ctx.typeInt(8);
    const global = try module.createGlobal(name, try module.ctx.typeVector(@intCast(ty.sizeBytes()), byte_ty, false), false);
    global.is_const = true;
    global.linkage = .local;
    global.alignment = @intCast(bytes.len);
    global.init = try module.ctx.alloc.dupe(u8, bytes);
    return global;
}

fn replaceWithLoad(func: *ir.Function, root: *Value, global: *ir.Global) !void {
    const block = root.block.?;
    const ptr_ty = try func.module.ctx.typePtr(0);
    const address = try func.newValue(.global_addr, ptr_ty, &.{}, .{}, .{ .global = global });
    const load = try func.newValue(.load, root.ty, &.{address}, .{}, .{ .memory = .{ .alignment = global.alignment } });
    address.source_loc = root.source_loc;
    load.source_loc = root.source_loc;
    edit.insertBefore(block, root, address);
    edit.insertBefore(block, root, load);
    func.replaceAllUses(root, load);
    edit.removeInstruction(block, root);
    edit.removeValue(func, root);
}

fn removeUnusedInserts(temp: std.mem.Allocator, func: *ir.Function) !void {
    const uses = try temp.alloc(u32, func.next_value_id);
    @memset(uses, 0);
    var inserts: std.ArrayList(*Value) = .empty;
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.op == .insert) try inserts.append(temp, value);
            for (value.operands) |operand| uses[operand.id] += 1;
            for (value.frame_state) |operand| uses[operand.id] += 1;
            var edges = value.edges();
            while (edges.next()) |edge| {
                for (edge.args) |argument| {
                    if (argument) |used| uses[used.id] += 1;
                }
            }
        }
    }
    // NOTE: later inserts come later in the list, so one pass backwards frees each chain.
    var index = inserts.items.len;
    while (index > 0) {
        index -= 1;
        const insert = inserts.items[index];
        if (uses[insert.id] != 0) continue;
        for (insert.operands) |operand| uses[operand.id] -= 1;
        edit.removeInstruction(insert.block.?, insert);
        edit.removeValue(func, insert);
    }
}
