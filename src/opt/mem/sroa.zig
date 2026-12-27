const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const mem2reg = @import("mem2reg.zig");

const Value = ir.Value;
const Function = ir.Function;
const Allocator = std.mem.Allocator;

const max_alloca_bytes: u64 = 1024;
const max_slots: usize = 64;

const Slot = struct {
    offset: u64,
    ty: *const ir.Type,
    alignment: u32 = 1,
    address: ?*Value = null,
};

const Access = struct {
    inst: *Value,
    offset: u64,
};

const Address = struct {
    value: *Value,
    offset: u64,
};

// NOTE: scalar replacement of aggregates. An `alloca` that is only read and written at constant
// offsets, in pieces that do not partly overlap, becomes one `alloca` for each piece, which mem2reg
// can then promote. One that is only written goes away with its stores.
pub fn splitAggregates(temp: Allocator, func: *Function) !bool {
    const entry = func.entry orelse return false;
    if (func.gc_strategy != null) return false;

    var candidates: std.ArrayList(*Value) = .empty;
    var cur = entry.first;
    while (cur) |v| : (cur = v.next) {
        if (v.op == .alloca) try candidates.append(temp, v);
    }
    if (candidates.items.len == 0) return false;

    // NOTE: the instructions that read each value, so that following an address does not scan the function.
    var users = std.AutoHashMap(*Value, std.ArrayList(*Value)).init(temp);
    var escaped = std.AutoHashMap(*Value, void).init(temp);
    for (func.blocks.items) |block| {
        var inst = block.first;
        while (inst) |v| : (inst = v.next) {
            for (v.operands) |operand| {
                const found = try users.getOrPut(operand);
                if (!found.found_existing) found.value_ptr.* = .empty;
                const list = found.value_ptr;
                if (list.items.len == 0 or list.items[list.items.len - 1] != v) try list.append(temp, v);
            }
            for (v.frame_state) |operand| try escaped.put(operand, {});
            if (v.op != .br and v.op != .brif and v.op != .switch_) continue;
            var edges = v.edges();
            while (edges.next()) |edge| {
                for (edge.args) |argument| {
                    if (argument) |value| try escaped.put(value, {});
                }
            }
        }
    }

    var changed = false;
    for (candidates.items) |alloca| {
        if (try splitOne(temp, func, alloca, &users, &escaped)) changed = true;
    }
    if (changed) edit.compactValues(func);
    return changed;
}

fn splitOne(
    temp: Allocator,
    func: *Function,
    alloca: *Value,
    users: *const std.AutoHashMap(*Value, std.ArrayList(*Value)),
    escaped: *const std.AutoHashMap(*Value, void),
) !bool {
    const info = switch (alloca.extra) {
        .alloca => |a| a,
        else => return false,
    };
    if (alloca.secret or alloca.flags.volatile_ or alloca.frame_state.len != 0) return false;
    const size = allocaSize(alloca, info) orelse return false;

    var addresses: std.ArrayList(Address) = .empty;
    var accesses: std.ArrayList(Access) = .empty;
    var slots: std.ArrayList(Slot) = .empty;
    try addresses.append(temp, .{ .value = alloca, .offset = 0 });
    var read = false;
    var splittable = true;

    var index: usize = 0;
    while (index < addresses.items.len) : (index += 1) {
        const address = addresses.items[index];
        if (escaped.contains(address.value)) return false;
        const list = users.get(address.value) orelse continue;
        for (list.items) |user| {
            if (user.secret or user.frame_state.len != 0) return false;
            switch (user.op) {
                .ptradd => {
                    if (user.operands[0] != address.value or user.operands[1] == address.value) return false;
                    const step = constant(user.operands[1]) orelse return false;
                    const offset = std.math.add(u64, address.offset, step) catch return false;
                    if (offset > size) return false;
                    try addresses.append(temp, .{ .value = user, .offset = offset });
                },
                .load, .store => {
                    if (user.operands[0] != address.value) return false;
                    if (user.op == .store and user.operands[1] == address.value) return false;
                    const memory = switch (user.extra) {
                        .memory => |m| m,
                        else => return false,
                    };
                    if (memory.volatile_ or user.flags.volatile_) return false;
                    const ty = if (user.op == .load) user.ty else user.operands[1].ty;
                    if (user.op == .load) read = true;
                    // NOTE: an access outside the object is left for the program to fault on.
                    if (address.offset + ty.sizeBytes() > size) return false;
                    if (!mem2reg.isRegisterType(ty)) {
                        splittable = false;
                    } else if (try place(temp, &slots, address.offset, ty, size)) |slot| {
                        slot.alignment = @max(slot.alignment, memory.alignment);
                    } else {
                        splittable = false;
                    }
                    try accesses.append(temp, .{ .inst = user, .offset = address.offset });
                },
                else => return false,
            }
        }
    }
    if (!read) {
        for (accesses.items) |access| edit.removeInstruction(access.inst.block.?, access.inst);
        removeAddresses(addresses.items);
        return true;
    }
    if (!splittable) return false;
    // NOTE: a single piece that is the whole object is already what mem2reg handles.
    if (addresses.items.len == 1 and slots.items.len < 2) return false;

    const entry = func.entry.?;
    for (accesses.items) |access| {
        const slot = find(slots.items, access.offset).?;
        if (slot.address == null) {
            const piece = try func.newValue(.alloca, alloca.ty, &.{}, .{}, .{ .alloca = .{
                .elem_ty = slot.ty,
                .alignment = slot.alignment,
            } });
            piece.source_loc = alloca.source_loc;
            edit.insertBefore(entry, alloca, piece);
            slot.address = piece;
        }
        access.inst.operands[0] = slot.address.?;
    }
    removeAddresses(addresses.items);
    return true;
}

// NOTE: last first, so that every address goes before the one it was derived from.
fn removeAddresses(addresses: []const Address) void {
    var last = addresses.len;
    while (last > 0) {
        last -= 1;
        const dead = addresses[last].value;
        edit.removeInstruction(dead.block.?, dead);
    }
}

fn find(slots: []Slot, offset: u64) ?*Slot {
    for (slots) |*slot| {
        if (slot.offset == offset) return slot;
    }
    return null;
}

fn place(temp: Allocator, slots: *std.ArrayList(Slot), offset: u64, ty: *const ir.Type, size: u64) !?*Slot {
    const end = offset + ty.sizeBytes();
    if (end > size) return null;
    for (slots.items) |*slot| {
        const slot_end = slot.offset + slot.ty.sizeBytes();
        if (slot.offset == offset and slot.ty.eql(ty)) return slot;
        if (offset < slot_end and slot.offset < end) return null;
    }
    if (slots.items.len == max_slots) return null;
    try slots.append(temp, .{ .offset = offset, .ty = ty });
    return &slots.items[slots.items.len - 1];
}

fn allocaSize(alloca: *const Value, info: ir.AllocaInfo) ?u64 {
    var count: u64 = 1;
    if (alloca.operands.len == 1) {
        count = constant(alloca.operands[0]) orelse return null;
    } else if (alloca.operands.len != 0) {
        return null;
    }
    const total = std.math.mul(u64, info.elem_ty.sizeBytes(), count) catch return null;
    if (total == 0 or total > max_alloca_bytes) return null;
    return total;
}

fn constant(v: *const Value) ?u64 {
    if (v.op != .const_int) return null;
    return switch (v.extra) {
        .int_const => |bytes| ir.intConstToU64(bytes),
        else => null,
    };
}
