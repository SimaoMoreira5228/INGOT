const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const Builder = @import("../idiom/bit/pattern.zig").Builder;

const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const Error = std.mem.Allocator.Error;

const min_cases = 4;
const max_entries = 1024;

// NOTE: a null join means the cases return their value.
const Choice = struct {
    join: ?*Block,
    number: u64,
};

fn constantOf(value: *const Value) ?u64 {
    if (value.op != .const_int or value.secret or value.frame_state.len != 0) return null;
    return ir.intConstToU64(value.extra.int_const);
}

fn choiceOf(edge: ir.Edge) ?Choice {
    if (edge.args.len == 1) {
        const number = constantOf(edge.args[0] orelse return null) orelse return null;
        return .{ .join = edge.block, .number = number };
    }
    if (edge.args.len != 0 or edge.block.params.items.len != 0) return null;

    var current = edge.block.first;
    while (current) |value| : (current = value.next) {
        if (value.op == .const_int) continue;
        if (value.op == .ret) {
            if (value.operands.len != 1 or value.frame_state.len != 0) return null;
            const number = constantOf(value.operands[0]) orelse return null;
            return .{ .join = null, .number = number };
        }
        if (value.op != .br or value.extra.br.args.len != 1) return null;
        const number = constantOf(value.extra.br.args[0] orelse return null) orelse return null;
        return .{ .join = value.extra.br.block, .number = number };
    }
    return null;
}

fn returnedType(block: *const Block) ?*const ir.Type {
    const last = block.last orelse return null;
    if (last.op != .ret or last.operands.len != 1) return null;
    return last.operands[0].ty;
}

const Table = struct {
    join: ?*Block,
    result: *const ir.Type,
    first: u64,
    entries: []u64,
};

// NOTE: case values compare modulo the selector width, so a range may wrap through zero.
fn plan(temp: std.mem.Allocator, selector_bits: u16, info: ir.SwitchInfo) Error!?Table {
    if (info.cases.len < min_cases) return null;
    const mask: u64 = if (selector_bits >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(selector_bits)) - 1;

    var first: u64 = 0;
    var span: u64 = std.math.maxInt(u64);
    for (info.cases) |candidate| {
        var furthest: u64 = 0;
        for (info.cases) |case| furthest = @max(furthest, (case.value -% candidate.value) & mask);
        if (furthest < span) {
            span = furthest;
            first = candidate.value;
        }
    }
    if (span >= max_entries or span >= mask or span >= 2 * info.cases.len) return null;

    const head = choiceOf(info.cases[0].edge) orelse return null;
    const join = head.join;
    var result: *const ir.Type = undefined;
    if (join) |target| {
        if (target.params.items.len != 1) return null;
        result = target.params.items[0].ty;
    } else {
        result = returnedType(info.cases[0].edge.block) orelse return null;
    }
    if (!result.isInt()) return null;
    if (result.bits != 8 and result.bits != 16 and result.bits != 32 and result.bits != 64) return null;

    const entries = try temp.alloc(u64, @intCast(span + 1));
    const filled = try temp.alloc(bool, entries.len);
    @memset(filled, false);
    for (info.cases) |case| {
        const choice = choiceOf(case.edge) orelse return null;
        if (choice.join != join) return null;
        const index: usize = @intCast((case.value -% first) & mask);
        entries[index] = choice.number;
        filled[index] = true;
    }

    for (filled, entries) |present, *entry| {
        if (present) continue;
        const fallback = choiceOf(info.default_edge) orelse return null;
        if (fallback.join != join) return null;
        entry.* = fallback.number;
    }
    return .{ .join = join, .result = result, .first = first, .entries = entries };
}

fn createTable(func: *Function, result: *const ir.Type, entries: []const u64) Error!*ir.Global {
    const module = func.module;
    const ctx = module.ctx;
    const width: usize = result.bits / 8;

    const bytes = try ctx.alloc.alloc(u8, entries.len * width);
    for (entries, 0..) |entry, index| {
        for (0..width) |byte| bytes[index * width + byte] = @truncate(entry >> @intCast(byte * 8));
    }

    var buffer: [128]u8 = undefined;
    var suffix: u32 = 0;
    const name = while (true) : (suffix += 1) {
        const candidate = std.fmt.bufPrint(&buffer, "__ingot_switch_{d}_{d}", .{ func.id, suffix }) catch unreachable;
        if (!module.global_map.contains(candidate)) break candidate;
    };
    const table_ty = ctx.typeVector(@intCast(entries.len), result, false) catch return error.OutOfMemory;
    const global = module.createGlobal(name, table_ty, false) catch return error.OutOfMemory;
    global.is_const = true;
    global.linkage = .local;
    global.alignment = @intCast(width);
    global.init = bytes;
    return global;
}

fn rewrite(func: *Function, block: *Block, terminator: *Value, table: Table) Error!void {
    const ctx = func.module.ctx;
    const selector = terminator.operands[0];
    const fallback = terminator.extra.switch_.default_edge;
    const loc = terminator.source_loc;
    const result = table.result;
    const global = try createTable(func, result, table.entries);

    const void_ty = ctx.typeVoid() catch return error.OutOfMemory;
    const bool_ty = ctx.typeInt(1) catch return error.OutOfMemory;
    const i64_ty = ctx.typeInt(64) catch return error.OutOfMemory;
    const ptr_ty = ctx.typePtr(0) catch return error.OutOfMemory;

    edit.removeInstruction(block, terminator);
    edit.removeValue(func, terminator);
    const lookup = try func.createBlock(null);

    var builder = Builder{ .func = func, .block = block, .before = null };
    const first = try builder.constant(selector.ty, table.first, loc);
    const index = try builder.binary(.sub, selector.ty, selector, first, loc);
    const count = try builder.constant(selector.ty, table.entries.len, loc);
    const inside = try builder.emit(.icmp, bool_ty, &.{ index, count }, .{ .cmp = .ult }, loc);
    _ = try builder.emit(.brif, void_ty, &.{inside}, .{ .brif = .{
        .then_edge = .{ .block = lookup },
        .else_edge = fallback,
    } }, loc);

    builder.block = lookup;
    var offset = index;
    if (selector.ty.bits < 64) offset = try builder.emit(.zext, i64_ty, &.{index}, .none, loc);
    const width = result.bits / 8;
    if (width > 1) {
        const scale = try builder.constant(i64_ty, width, loc);
        offset = try builder.binary(.mul, i64_ty, offset, scale, loc);
    }
    const base = try builder.emit(.global_addr, ptr_ty, &.{}, .{ .global = global }, loc);
    const address = try builder.emit(.ptradd, ptr_ty, &.{ base, offset }, .none, loc);
    const loaded = try builder.emit(.load, result, &.{address}, .{ .memory = .{ .alignment = width } }, loc);

    if (table.join) |join| {
        const args = try ctx.alloc.alloc(?*Value, 1);
        args[0] = loaded;
        _ = try builder.emit(.br, void_ty, &.{}, .{ .br = .{ .block = join, .args = args } }, loc);
    } else {
        _ = try builder.emit(.ret, void_ty, &.{loaded}, .none, loc);
    }
}

pub fn buildSwitchTables(temp: std.mem.Allocator, func: *Function) Error!bool {
    var changed = false;
    var index: usize = 0;
    while (index < func.blocks.items.len) : (index += 1) {
        const block = func.blocks.items[index];
        const terminator = block.last orelse continue;
        if (terminator.extra != .switch_) continue;
        const selector = terminator.operands[0];
        if (!selector.ty.isInt() or selector.ty.bits > 64) continue;

        const table = (try plan(temp, selector.ty.bits, terminator.extra.switch_)) orelse continue;
        try rewrite(func, block, terminator, table);
        changed = true;
    }
    if (changed) try edit.rebuildPreds(func);
    return changed;
}
