const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");

const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;

const max_bytes: u64 = 64;
const max_chunks: usize = max_bytes / 8 + 3;

const Kind = enum { copy, set };

// NOTE: needs unaligned access; all loads precede the first store, so overlapping operands work.
pub fn expandMemoryCalls(temp: std.mem.Allocator, func: *Function, vectors: bool) error{OutOfMemory}!bool {
    var changed = false;
    var forwards: ir.Forwarding = .{};
    defer forwards.deinit(temp);
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |v| {
            cur = v.next;
            forwards.resolveSlots(v.operands);
            const expanded = expandCall(temp, func, &forwards, block, v, vectors) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => unreachable,
            };
            if (expanded) changed = true;
        }
    }
    forwards.apply(func);
    if (changed) edit.compactValues(func);
    return changed;
}

fn expandCall(
    temp: std.mem.Allocator,
    func: *Function,
    forwards: *ir.Forwarding,
    block: *Block,
    call: *Value,
    vectors: bool,
) !bool {
    if (call.op != .call or call.extra != .call) return false;
    const info = call.extra.call;
    if (info.tail or !info.cc.isC() or call.secret or call.frame_state.len != 0) return false;
    const name = switch (info.callee) {
        .symbol => |symbol| symbol,
        else => return false,
    };
    // NOTE: a module that defines the name means its own function by it.
    if (func.module.findFunction(name) != null) return false;
    if (call.operands.len != 3) return false;
    for (call.operands) |operand| {
        if (operand.secret) return false;
    }
    if (std.mem.eql(u8, name, "memcmp") or std.mem.eql(u8, name, "bcmp")) {
        return expandEquality(func, block, call);
    }

    const kind: Kind = if (std.mem.eql(u8, name, "memcpy") or std.mem.eql(u8, name, "memmove"))
        .copy
    else if (std.mem.eql(u8, name, "memset"))
        .set
    else
        return false;
    const destination = call.operands[0];
    const source = call.operands[1];
    if (!destination.ty.isPointer()) return false;
    if (kind == .copy and !source.ty.isPointer()) return false;
    if (kind == .set and !source.ty.isInt()) return false;
    if (!call.ty.isVoid() and !call.ty.eql(destination.ty)) return false;
    const length = constant(call.operands[2]) orelse return false;
    if (length > max_bytes) return false;

    const context = func.module.ctx;
    var emitter = Emitter{ .func = func, .block = block, .before = call };
    var values: [max_chunks]*Value = undefined;
    var sizes: [max_chunks]u32 = undefined;
    var count: usize = 0;
    var offset: u64 = 0;
    // NOTE: fields of a local are forwarded through copies of their own size, which a vector would hide.
    const wide = vectors and kind == .copy and !isLocal(destination) and !isLocal(source);
    while (offset < length) : (count += 1) {
        const rest = length - offset;
        const size: u32 = if (wide and rest >= 16) 16 else if (rest >= 8) 8 else if (rest >= 4) 4 else if (rest >= 2) 2 else 1;
        sizes[count] = size;
        const ty = if (size == 16)
            try context.typeVector(2, try context.typeInt(64), false)
        else
            try context.typeInt(size * 8);
        values[count] = switch (kind) {
            .copy => try emitter.emit(.load, ty, &.{try emitter.address(source, offset)}, .{ .memory = .{} }),
            .set => try emitter.pattern(source, ty),
        };
        offset += size;
    }
    offset = 0;
    for (values[0..count], sizes[0..count]) |value, size| {
        const address = try emitter.address(destination, offset);
        _ = try emitter.emit(.store, try context.typeVoid(), &.{ address, value }, .{ .memory = .{} });
        offset += size;
    }

    if (!call.ty.isVoid()) try forwards.put(temp, call, destination);
    edit.removeInstruction(block, call);
    return true;
}

// NOTE: only whether the bytes differ is computed, so every use must be a test against zero.
fn expandEquality(func: *Function, block: *Block, call: *Value) !bool {
    const lhs = call.operands[0];
    const rhs = call.operands[1];
    if (!lhs.ty.isPointer() or !rhs.ty.isPointer() or !call.ty.isInt()) return false;
    const length = constant(call.operands[2]) orelse return false;
    if (length != 1 and length != 2 and length != 4 and length != 8 and length != 16) return false;
    if (!onlyTestedAgainstZero(func, call)) return false;

    const context = func.module.ctx;
    var emitter = Emitter{ .func = func, .block = block, .before = call };
    const size: u64 = @min(length, 8);
    const ty = try context.typeInt(@intCast(size * 8));
    var left = try emitter.emit(.load, ty, &.{lhs}, .{ .memory = .{} });
    var right = try emitter.emit(.load, ty, &.{rhs}, .{ .memory = .{} });
    if (length > size) {
        const left_high = try emitter.emit(.load, ty, &.{try emitter.address(lhs, size)}, .{ .memory = .{} });
        const right_high = try emitter.emit(.load, ty, &.{try emitter.address(rhs, size)}, .{ .memory = .{} });
        const low = try emitter.emit(.xor, ty, &.{ left, right }, .none);
        const high = try emitter.emit(.xor, ty, &.{ left_high, right_high }, .none);
        left = try emitter.emit(.or_, ty, &.{ low, high }, .none);
        right = try emitter.number(ty, 0);
    }

    for (func.blocks.items) |user_block| {
        var current = user_block.first;
        while (current) |user| : (current = user.next) {
            if (std.mem.indexOfScalar(*Value, user.operands, call) == null) continue;
            user.operands = try context.alloc.dupe(*Value, &.{ left, right });
        }
    }
    edit.removeInstruction(block, call);
    return true;
}

fn onlyTestedAgainstZero(func: *const Function, call: *const Value) bool {
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |user| : (current = user.next) {
            if (std.mem.indexOfScalar(*Value, user.frame_state, @constCast(call)) != null) return false;
            var edges = user.edges();
            while (edges.next()) |edge| {
                if (std.mem.indexOfScalar(?*Value, edge.args, @constCast(call)) != null) return false;
            }

            if (std.mem.indexOfScalar(*Value, user.operands, @constCast(call)) == null) continue;
            if (user.op != .icmp or user.extra != .cmp) return false;
            if (user.extra.cmp != .eq and user.extra.cmp != .ne) return false;
            if (user.operands[0] != call or constant(user.operands[1]) != 0) return false;
        }
    }
    return true;
}

const Emitter = struct {
    func: *Function,
    block: *Block,
    before: *Value,

    fn emit(self: *Emitter, op: ir.Op, ty: *const ir.Type, operands: []const *Value, extra: ir.Extra) !*Value {
        const v = try self.func.newValue(op, ty, operands, .{}, extra);
        v.source_loc = self.before.source_loc;
        edit.insertBefore(self.block, self.before, v);
        return v;
    }

    fn number(self: *Emitter, ty: *const ir.Type, value: u64) !*Value {
        const bytes = try ir.intConstFromI128(self.func.module.ctx.alloc, ty, value);
        return self.emit(.const_int, ty, &.{}, .{ .int_const = bytes });
    }

    fn address(self: *Emitter, base: *Value, offset: u64) !*Value {
        if (offset == 0) return base;
        const step = try self.number(try self.func.module.ctx.typeInt(64), offset);
        return self.emit(.ptradd, base.ty, &.{ base, step }, .none);
    }

    fn pattern(self: *Emitter, fill: *Value, ty: *const ir.Type) !*Value {
        if (constant(fill)) |known| {
            return self.number(ty, (known & 0xff) *% 0x0101010101010101);
        }
        const byte_type = try self.func.module.ctx.typeInt(8);
        const byte = if (fill.ty.bits == 8) fill else try self.emit(.trunc, byte_type, &.{fill}, .none);
        if (ty.bits == 8) return byte;
        const wide = try self.emit(.zext, ty, &.{byte}, .none);
        return self.emit(.mul, ty, &.{ wide, try self.number(ty, 0x0101010101010101) }, .none);
    }
};

fn isLocal(pointer: *const Value) bool {
    var base = pointer;
    while (base.op == .ptradd) base = base.operands[0];
    return base.op == .alloca;
}

fn constant(v: *const Value) ?u64 {
    if (v.op != .const_int) return null;
    return switch (v.extra) {
        .int_const => |bytes| ir.intConstToU64(bytes),
        else => null,
    };
}
