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

// NOTE: bytes reached by an index that is not constant, which stay together in memory.
const Region = struct {
    start: u64,
    end: u64,
    address: ?*Value = null,
};

const Indexed = struct {
    inst: *Value,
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
        const split = splitOne(temp, func, alloca, &users, &escaped) catch |err| switch (err) {
            error.Straddles => false,
            else => |e| return e,
        };
        if (split) changed = true;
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
    var regions: std.ArrayList(Region) = .empty;
    var indexed: std.ArrayList(Indexed) = .empty;
    var derived: std.ArrayList(*Value) = .empty;
    try addresses.append(temp, .{ .value = alloca, .offset = 0 });
    var read = false;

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
                    const step = constant(user.operands[1]) orelse {
                        const bytes = switch (user.extra) {
                            .inrange => |n| n,
                            else => return false,
                        };
                        if (address.offset >= size) return false;
                        const first = derived.items.len;
                        if (!try followIndexed(temp, user, users, escaped, &derived)) return false;
                        for (derived.items[first..]) |inst| read = read or inst.op == .load;
                        try regions.append(temp, .{ .start = address.offset, .end = @min(size, address.offset +| bytes) });
                        try indexed.append(temp, .{ .inst = user, .offset = address.offset });
                        continue;
                    };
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
                    try accesses.append(temp, .{ .inst = user, .offset = address.offset });
                },
                else => return false,
            }
        }
    }
    if (!read) {
        removeDerived(derived.items);
        for (indexed.items) |found| edit.removeInstruction(found.inst.block.?, found.inst);
        for (accesses.items) |access| edit.removeInstruction(access.inst.block.?, access.inst);
        removeAddresses(addresses.items);
        return true;
    }
    mergeRegions(&regions);
    // NOTE: stores of constants come last, since one can be cut to fit whatever the other accesses read.
    var fills: std.ArrayList(Access) = .empty;
    var placed: std.ArrayList(Access) = .empty;
    for (accesses.items) |access| {
        const ty = if (access.inst.op == .load) access.inst.ty else access.inst.operands[1].ty;
        const end = access.offset + ty.sizeBytes();
        if (try regionOf(regions.items, access.offset, end)) |_| {
            try placed.append(temp, access);
            continue;
        }
        if (isFill(access.inst)) {
            try fills.append(temp, access);
            continue;
        }
        try placed.append(temp, access);
        if (!mem2reg.isRegisterType(ty)) return false;
        const slot = try place(temp, &slots, access.offset, ty, size) orelse return false;
        slot.alignment = @max(slot.alignment, access.inst.extra.memory.alignment);
    }
    // NOTE: a fill that lines up with a field, or takes in only part of one, has to be a field itself.
    var cut: std.ArrayList(Access) = .empty;
    for (fills.items) |access| {
        const ty = access.inst.operands[1].ty;
        const end = access.offset + ty.sizeBytes();
        var covers = true;
        var whole = false;
        for (slots.items) |slot| {
            const slot_end = slot.offset + slot.ty.sizeBytes();
            if (slot.offset >= end or access.offset >= slot_end) continue;
            if (slot.offset < access.offset or slot_end > end or !cuttable(slot.ty)) covers = false;
            if (slot.offset == access.offset and slot_end == end) whole = true;
        }
        if (covers and !whole) {
            try cut.append(temp, access);
            continue;
        }
        try placed.append(temp, access);
        const slot = try place(temp, &slots, access.offset, ty, size) orelse return false;
        slot.alignment = @max(slot.alignment, access.inst.extra.memory.alignment);
    }
    // NOTE: a single piece that is the whole object is already what mem2reg handles, and regions alone are
    // already as small as they get.
    if (regions.items.len != 0 and slots.items.len == 0) return false;
    if (regions.items.len == 0 and addresses.items.len == 1 and slots.items.len < 2) return false;

    const entry = func.entry.?;
    for (regions.items) |*region| {
        region.address = try regionSlot(func, alloca, info, region.*);
    }
    for (indexed.items) |found| {
        const region = (try regionOf(regions.items, found.offset, found.offset + 1)).?;
        found.inst.operands[0] = try within(func, region, found.offset, found.inst);
    }
    for (placed.items) |access| {
        const ty = if (access.inst.op == .load) access.inst.ty else access.inst.operands[1].ty;
        if (try regionOf(regions.items, access.offset, access.offset + ty.sizeBytes())) |region| {
            access.inst.operands[0] = try within(func, region, access.offset, access.inst);
            continue;
        }
        const slot = find(slots.items, access.offset).?;
        access.inst.operands[0] = try slotAddress(func, entry, alloca, slot);
        try retype(func, access.inst, slot.ty);
    }
    for (cut.items) |access| {
        const filled = access.inst.operands[1];
        const end = access.offset + filled.ty.sizeBytes();
        for (slots.items) |*slot| {
            if (slot.offset < access.offset or slot.offset >= end) continue;
            try storePart(func, access, slot, try slotAddress(func, entry, alloca, slot));
        }
        edit.removeInstruction(access.inst.block.?, access.inst);
    }
    removeAddresses(addresses.items);
    return true;
}

fn slotAddress(func: *Function, entry: *ir.Block, alloca: *Value, slot: *Slot) !*Value {
    if (slot.address) |made| return made;
    const piece = try func.newValue(.alloca, alloca.ty, &.{}, .{}, .{ .alloca = .{
        .elem_ty = slot.ty,
        .alignment = slot.alignment,
    } });
    piece.source_loc = alloca.source_loc;
    edit.insertBefore(entry, alloca, piece);
    slot.address = piece;
    return piece;
}

// NOTE: a store of an integer constant of whole bytes.
fn isFill(access: *const Value) bool {
    if (access.op != .store) return false;
    const stored = access.operands[1];
    if (stored.op != .const_int or stored.extra != .int_const or !stored.ty.isInt()) return false;
    return stored.ty.bits != 0 and stored.ty.bits % 8 == 0;
}

fn cuttable(ty: *const ir.Type) bool {
    return switch (ty.kind) {
        .int, .ptr, .float => ty.totalBits() % 8 == 0 and ty.totalBits() <= 64,
        else => false,
    };
}

// NOTE: stores into a slot the bytes of a constant fill that land in it.
fn storePart(func: *Function, fill: Access, slot: *const Slot, address: *Value) !void {
    const whole = fill.inst.operands[1].extra.int_const;
    const start: usize = @intCast(slot.offset - fill.offset);
    const length: usize = @intCast(slot.ty.sizeBytes());
    const block = fill.inst.block.?;
    const bytes = try func.module.ctx.alloc.dupe(u8, whole[start..][0..length]);
    const ty = func.module.ctx.typeInt(@intCast(length * 8)) catch return error.OutOfMemory;
    const part = try func.newValue(.const_int, ty, &.{}, .{}, .{ .int_const = bytes });
    part.source_loc = fill.inst.source_loc;
    edit.insertBefore(block, fill.inst, part);
    var extra = fill.inst.extra;
    extra.memory.alignment = slot.alignment;
    const store = try func.newValue(.store, fill.inst.ty, &.{ address, part }, fill.inst.flags, extra);
    store.source_loc = fill.inst.source_loc;
    edit.insertBefore(block, fill.inst, store);
    try retype(func, store, slot.ty);
}

// NOTE: whether an indexed address is only ever loaded from and stored to, so that nothing outside the promise
// it was made with can hold it. What uses it is collected, each after what it was derived from.
fn followIndexed(
    temp: Allocator,
    address: *Value,
    users: *const std.AutoHashMap(*Value, std.ArrayList(*Value)),
    escaped: *const std.AutoHashMap(*Value, void),
    derived: *std.ArrayList(*Value),
) !bool {
    if (escaped.contains(address)) return false;
    const list = users.get(address) orelse return true;
    for (list.items) |user| {
        if (user.secret or user.frame_state.len != 0 or user.flags.volatile_) return false;
        switch (user.op) {
            .ptradd => if (user.operands[0] != address or user.operands[1] == address) return false,
            .load, .store => {
                if (user.operands[0] != address or user.extra != .memory or user.extra.memory.volatile_) return false;
                if (user.op == .store and user.operands[1] == address) return false;
            },
            else => return false,
        }
        try derived.append(temp, user);
        if (user.op == .ptradd and !try followIndexed(temp, user, users, escaped, derived)) return false;
    }
    return true;
}

fn removeDerived(derived: []const *Value) void {
    var last = derived.len;
    while (last > 0) {
        last -= 1;
        edit.removeInstruction(derived[last].block.?, derived[last]);
    }
}

fn mergeRegions(regions: *std.ArrayList(Region)) void {
    var i: usize = 0;
    while (i < regions.items.len) : (i += 1) {
        var j = i + 1;
        while (j < regions.items.len) {
            const a = &regions.items[i];
            const b = regions.items[j];
            if (a.start < b.end and b.start < a.end) {
                a.start = @min(a.start, b.start);
                a.end = @max(a.end, b.end);
                _ = regions.swapRemove(j);
                // NOTE: having grown, it may now reach ones already passed over.
                j = i + 1;
            } else j += 1;
        }
    }
}

// NOTE: the region that holds an access, null when no region touches it. One that only partly does so
// cannot be rewritten.
fn regionOf(regions: []const Region, start: u64, end: u64) error{Straddles}!?Region {
    for (regions) |region| {
        if (start >= region.end or region.start >= end) continue;
        if (start < region.start or end > region.end) return error.Straddles;
        return region;
    }
    return null;
}

fn constantValue(func: *Function, number: u64, before: *Value) !*Value {
    const ty = func.module.ctx.typeInt(64) catch return error.OutOfMemory;
    const bytes = try func.module.ctx.alloc.alloc(u8, 8);
    std.mem.writeInt(u64, bytes[0..8], number, .little);
    const value = try func.newValue(.const_int, ty, &.{}, .{}, .{ .int_const = bytes });
    value.source_loc = before.source_loc;
    edit.insertBefore(before.block.?, before, value);
    return value;
}

fn regionSlot(func: *Function, alloca: *Value, info: ir.AllocaInfo, region: Region) !*Value {
    const count = try constantValue(func, region.end - region.start, alloca);
    const lowest = if (region.start == 0) info.alignment else @as(u64, 1) << @intCast(@ctz(region.start));
    const piece = try func.newValue(.alloca, alloca.ty, &.{count}, .{}, .{ .alloca = .{
        .elem_ty = func.module.ctx.typeInt(8) catch return error.OutOfMemory,
        .alignment = @intCast(@min(info.alignment, lowest)),
    } });
    piece.source_loc = alloca.source_loc;
    edit.insertBefore(alloca.block.?, alloca, piece);
    return piece;
}

// NOTE: the address in a region's slot of what was at `offset` in the whole object.
fn within(func: *Function, region: Region, offset: u64, before: *Value) !*Value {
    const base = region.address.?;
    if (offset == region.start) return base;
    const step = try constantValue(func, offset - region.start, before);
    const address = try func.newValue(.ptradd, base.ty, &.{ base, step }, .{}, .none);
    address.source_loc = before.source_loc;
    edit.insertBefore(before.block.?, before, address);
    return address;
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
        if (slot.offset == offset and (slot.ty.eql(ty) or interchangeable(slot.ty, ty))) return slot;
        if (offset < slot_end and slot.offset < end) return null;
    }
    if (slots.items.len == max_slots) return null;
    try slots.append(temp, .{ .offset = offset, .ty = ty });
    return &slots.items[slots.items.len - 1];
}

// NOTE: whether a value of one type can stand for the same bytes read as the other, by a `bitcast`. A struct
// cleared with `memset` is written in integers over its pointers.
fn interchangeable(a: *const ir.Type, b: *const ir.Type) bool {
    const scalar = struct {
        fn of(ty: *const ir.Type) bool {
            return switch (ty.kind) {
                .int, .ptr, .float => true,
                else => false,
            };
        }
    };
    return scalar.of(a) and scalar.of(b) and a.totalBits() == b.totalBits();
}

// NOTE: makes a load or store agree with the type of the slot it now goes to.
fn retype(func: *Function, access: *Value, held: *const ir.Type) !void {
    const block = access.block.?;
    if (access.op == .load) {
        if (access.ty == held) return;
        const loaded = try func.newValue(.load, held, access.operands, access.flags, access.extra);
        loaded.source_loc = access.source_loc;
        edit.insertBefore(block, access, loaded);
        // NOTE: the old load turns into the cast, so that its users need no change.
        access.op = .bitcast;
        access.operands = try func.module.ctx.alloc.dupe(*Value, &.{loaded});
        access.extra = .none;
        access.flags = .{};
        return;
    }
    const stored = access.operands[1];
    if (stored.ty == held) return;
    const cast = try func.newValue(.bitcast, held, &.{stored}, .{}, .none);
    cast.source_loc = access.source_loc;
    edit.insertBefore(block, access, cast);
    access.operands[1] = cast;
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
