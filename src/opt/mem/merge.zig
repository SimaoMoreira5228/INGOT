const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");

const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const Allocator = std.mem.Allocator;

const max_pieces = 8;

const Address = struct {
    base: *Value,
    offset: i64,
};

// NOTE: one narrow access, and where its bits sit in the wide number.
const Piece = struct {
    access: *Value,
    address: Address,
    bytes: u32,
    shift: u32,
};

fn clean(value: *const Value) bool {
    return !value.secret and value.frame_state.len == 0 and value.trap_code == 0;
}

fn constantOf(value: *const Value) ?u64 {
    if (value.op != .const_int or !value.ty.isInt() or value.ty.bits > 64) return null;
    return ir.intConstToU64(value.extra.int_const);
}

fn addressOf(pointer: *Value) Address {
    var address = Address{ .base = pointer, .offset = 0 };
    while (address.base.op == .ptradd and clean(address.base)) {
        const index = address.base.operands[1];
        const number = constantOf(index) orelse break;
        const unused: u6 = @intCast(64 - index.ty.bits);
        const signed = @as(i64, @bitCast(number << unused)) >> unused;
        address.offset = std.math.add(i64, address.offset, signed) catch break;
        address.base = address.base.operands[0];
    }
    return address;
}

fn accessBytes(value: *const Value, ty: *const ir.Type) ?u32 {
    if (!clean(value) or value.extra != .memory or value.extra.memory.volatile_) return null;
    if (!ty.isInt() or ty.isVector()) return null;
    return switch (ty.bits) {
        8, 16, 32 => ty.bits / 8,
        else => null,
    };
}

// NOTE: anything not named here may read or write memory, and ends a run of accesses.
fn leavesMemoryAlone(op: ir.Op) bool {
    return switch (op) {
        .ptradd, .const_int, .zext, .sext, .trunc, .shl, .lshr, .ashr => true,
        .and_, .or_, .xor, .add, .sub, .mul, .icmp, .bitcast => true,
        else => false,
    };
}

fn lessByOffset(_: void, a: Piece, b: Piece) bool {
    return a.address.offset < b.address.offset;
}

const Order = enum { little, big };

// NOTE: sorts the pieces by address and says which byte order their shifts follow, if either.
fn orderOf(pieces: []Piece, total: u32) ?Order {
    std.mem.sort(Piece, pieces, {}, lessByOffset);
    const first = pieces[0].address;
    var little = true;
    var big = true;
    var next: i64 = first.offset;
    for (pieces) |piece| {
        if (piece.address.base != first.base or piece.address.offset != next) return null;
        next = std.math.add(i64, next, piece.bytes) catch return null;
        const before: u32 = @intCast(piece.address.offset - first.offset);
        little = little and piece.shift == before * 8;
        // NOTE: a byte swap only undoes the order of single bytes.
        big = big and piece.bytes == 1 and before < total and piece.shift == (total - before - 1) * 8;
    }
    if (little) return .little;
    if (big) return .big;
    return null;
}

fn isWholeWidth(bytes: u32) bool {
    return bytes == 2 or bytes == 4 or bytes == 8;
}

const Builder = struct {
    func: *Function,
    block: *Block,
    before: *Value,
    loc: ?ir.SourceLoc,

    fn emit(self: Builder, op: ir.Op, ty: *const ir.Type, operands: []const *Value, extra: ir.Extra) Allocator.Error!*Value {
        const value = try self.func.newValue(op, ty, operands, .{}, extra);
        value.source_loc = self.loc;
        edit.insertBefore(self.block, self.before, value);
        return value;
    }

    fn intType(self: Builder, bytes: u32) Allocator.Error!*const ir.Type {
        return self.func.module.ctx.typeInt(@intCast(bytes * 8)) catch return error.OutOfMemory;
    }

    fn pointer(self: Builder, address: Address) Allocator.Error!*Value {
        if (address.offset == 0) return address.base;
        const ty = try self.intType(8);
        const bytes = ir.intConstFromI128(self.func.module.ctx.alloc, ty, address.offset) catch return error.OutOfMemory;
        const offset = try self.emit(.const_int, ty, &.{}, .{ .int_const = bytes });
        return self.emit(.ptradd, address.base.ty, &.{ address.base, offset }, .none);
    }
};

fn collectTerms(value: *Value, pieces: *[max_pieces]Piece, count: *usize, depth: u32) bool {
    if (depth > max_pieces or !clean(value)) return false;
    if (value.op == .or_) {
        return collectTerms(value.operands[0], pieces, count, depth + 1) and
            collectTerms(value.operands[1], pieces, count, depth + 1);
    }
    var term = value;
    var shift: u64 = 0;
    if (term.op == .shl) {
        shift = constantOf(term.operands[1]) orelse return false;
        term = term.operands[0];
    }
    if (shift >= 64 or term.op != .zext) return false;
    const load = term.operands[0];
    if (load.op != .load or count.* == max_pieces) return false;
    if (count.* != 0 and load.block != pieces[0].access.block) return false;
    const bytes = accessBytes(load, load.ty) orelse return false;
    pieces[count.*] = .{ .access = load, .address = addressOf(load.operands[0]), .bytes = bytes, .shift = @intCast(shift) };
    count.* += 1;
    return true;
}

// NOTE: one wide load stands where the last narrow one did, so nothing may write in between.
fn lastLoad(block: *Block, pieces: []const Piece) ?*Value {
    var seen: usize = 0;
    var current = block.first;
    while (current) |value| : (current = value.next) {
        const ours = for (pieces) |piece| {
            if (piece.access == value) break true;
        } else false;
        if (ours) {
            seen += 1;
            if (seen == pieces.len) return value;
        } else if (seen != 0 and !leavesMemoryAlone(value.op) and !(value.op == .load and accessBytes(value, value.ty) != null)) {
            return null;
        }
    }
    return null;
}

fn mergeLoads(func: *Function, root: *Value) Allocator.Error!?*Value {
    if (root.op != .or_ or !root.ty.isInt() or root.ty.isVector() or root.ty.bits > 64) return null;
    var pieces: [max_pieces]Piece = undefined;
    var count: usize = 0;
    if (!collectTerms(root, &pieces, &count, 0)) return null;
    var total: u32 = 0;
    for (pieces[0..count]) |piece| total += piece.bytes;
    if (!isWholeWidth(total) or total * 8 > root.ty.bits) return null;
    const order = orderOf(pieces[0..count], total) orelse return null;
    const block = pieces[0].access.block orelse return null;
    const last = lastLoad(block, pieces[0..count]) orelse return null;
    const after = last.next orelse return null;

    const at = Builder{ .func = func, .block = block, .before = after, .loc = root.source_loc };
    const lowest = pieces[0];
    const wide_ty = try at.intType(total);
    var memory = lowest.access.extra.memory;
    // NOTE: the narrow accesses' alias facts need not hold for the wide one.
    memory.alias_class = 0;
    memory.scope = 0;
    memory.scope_kind = .none;
    var result = try at.emit(.load, wide_ty, &.{try at.pointer(lowest.address)}, .{ .memory = memory });
    if (order == .big) result = try at.emit(.byteswap, wide_ty, &.{result}, .none);
    if (total * 8 != root.ty.bits) result = try at.emit(.zext, root.ty, &.{result}, .none);
    return result;
}

const Uses = std.AutoHashMapUnmanaged(*Value, u32);

fn countUses(temp: Allocator, func: *Function, uses: *Uses) Allocator.Error!void {
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            for (value.operands) |operand| try use(temp, uses, operand);
            for (value.frame_state) |operand| try use(temp, uses, operand);
            var edges = value.edges();
            while (edges.next()) |edge| {
                for (edge.args) |arg| try use(temp, uses, arg orelse continue);
            }
        }
    }
}

fn use(temp: Allocator, uses: *Uses, value: *Value) Allocator.Error!void {
    const entry = try uses.getOrPutValue(temp, value, 0);
    entry.value_ptr.* += 1;
}

// NOTE: dead code elimination keeps loads, so the replaced ones are removed here.
fn release(temp: Allocator, uses: *Uses, value: *Value, dead: *std.ArrayList(*Value)) Allocator.Error!void {
    try dead.append(temp, value);
    if (value.op == .load) return;
    for (value.operands) |operand| {
        switch (operand.op) {
            .or_, .shl, .zext, .load => {},
            else => continue,
        }
        const left = uses.getPtr(operand) orelse continue;
        left.* -= 1;
        if (left.* == 0) try release(temp, uses, operand, dead);
    }
}

// NOTE: a stored byte range of a wider number: the number, and how far down it the bytes start.
const Part = struct {
    number: *Value,
    shift: u32,
};

fn partOf(value: *Value) ?Part {
    if (value.op != .trunc or !clean(value)) return .{ .number = value, .shift = 0 };
    const source = value.operands[0];
    if (source.op != .lshr and source.op != .ashr) return .{ .number = source, .shift = 0 };
    const amount = constantOf(source.operands[1]) orelse return null;
    // NOTE: an arithmetic shift only matches while no copied sign bit is kept.
    if (amount + value.ty.bits > source.ty.bits) return null;
    return .{ .number = source.operands[0], .shift = @intCast(amount) };
}

const Run = struct {
    pieces: [max_pieces]Piece = undefined,
    count: usize = 0,
    number: *Value = undefined,

    fn flush(self: *Run, func: *Function, block: *Block) Allocator.Error!bool {
        defer self.count = 0;
        if (self.count < 2) return false;
        var total: u32 = 0;
        for (self.pieces[0..self.count]) |piece| total += piece.bytes;
        if (!isWholeWidth(total) or !self.number.ty.isInt() or total * 8 > self.number.ty.bits) return false;
        const last = self.pieces[self.count - 1].access;
        var sorted = self.pieces;
        const order = orderOf(sorted[0..self.count], total) orelse return false;

        const at = Builder{ .func = func, .block = block, .before = last, .loc = last.source_loc };
        const wide_ty = try at.intType(total);
        var number = self.number;
        if (total * 8 != number.ty.bits) number = try at.emit(.trunc, wide_ty, &.{number}, .none);
        if (order == .big) number = try at.emit(.byteswap, wide_ty, &.{number}, .none);
        var memory = sorted[0].access.extra.memory;
        memory.alias_class = 0;
        memory.scope = 0;
        memory.scope_kind = .none;
        const pointer = try at.pointer(sorted[0].address);
        _ = try at.emit(.store, last.ty, &.{ pointer, number }, .{ .memory = memory });
        for (self.pieces[0..self.count]) |piece| edit.removeInstruction(block, piece.access);
        return true;
    }

    // NOTE: joins stores of one number's parts to neighbouring addresses.
    fn take(self: *Run, func: *Function, block: *Block, store: *Value) Allocator.Error!bool {
        const stored = store.operands[1];
        const bytes = accessBytes(store, stored.ty) orelse return self.flush(func, block);
        const part = partOf(stored) orelse return self.flush(func, block);
        const piece = Piece{ .access = store, .address = addressOf(store.operands[0]), .bytes = bytes, .shift = part.shift };

        var changed = false;
        if (self.count != 0) {
            // NOTE: an overlapping or unrelated store must keep its place.
            var fits = self.count < max_pieces and part.number == self.number and
                piece.address.base == self.pieces[0].address.base;
            for (self.pieces[0..self.count]) |other| {
                const apart = piece.address.offset +| piece.bytes <= other.address.offset or
                    other.address.offset +| other.bytes <= piece.address.offset;
                fits = fits and apart;
            }
            if (!fits) changed = try self.flush(func, block);
        }
        self.number = part.number;
        self.pieces[self.count] = piece;
        self.count += 1;
        return changed;
    }
};

// NOTE: needs unaligned access, since the narrow accesses promise no wider alignment.
pub fn mergeAccesses(temp: Allocator, func: *Function) Allocator.Error!bool {
    var changed = false;
    var forwards: ir.Forwarding = .{};
    defer forwards.deinit(temp);
    var uses: Uses = .empty;
    defer uses.deinit(temp);
    var dead: std.ArrayList(*Value) = .empty;
    defer dead.deinit(temp);
    // NOTE: only the top of a tree of ORs is merged, so that no part is taken twice.
    var inner: std.AutoHashMapUnmanaged(*Value, void) = .empty;
    defer inner.deinit(temp);
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.op != .or_) continue;
            for (value.operands) |operand| try inner.put(temp, operand, {});
        }
    }
    var roots: std.ArrayList(*Value) = .empty;
    defer roots.deinit(temp);
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.op == .or_ and !inner.contains(value)) try roots.append(temp, value);
        }
    }
    for (roots.items) |root| {
        const merged = try mergeLoads(func, root) orelse continue;
        // NOTE: counted once, before anything has been removed.
        if (uses.count() == 0) try countUses(temp, func, &uses);
        try release(temp, &uses, root, &dead);
        try forwards.put(temp, root, merged);
        changed = true;
    }
    for (dead.items) |value| edit.removeInstruction(value.block.?, value);
    for (func.blocks.items) |block| {
        var run: Run = .{};
        var current = block.first;
        while (current) |value| {
            current = value.next;
            if (value.op == .store) {
                if (try run.take(func, block, value)) changed = true;
            } else if (!leavesMemoryAlone(value.op)) {
                if (try run.flush(func, block)) changed = true;
            }
        }
        if (try run.flush(func, block)) changed = true;
    }
    if (changed) {
        forwards.apply(func);
        edit.compactValues(func);
    }
    return changed;
}
