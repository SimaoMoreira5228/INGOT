const std = @import("std");
const ir = @import("mod.zig");
const edit = @import("edit.zig");

const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const Allocator = std.mem.Allocator;

pub fn cloneInto(dest: *Function, source: *const Function) !void {
    const alloc = dest.module.ctx.alloc;
    dest.inlining = source.inlining;
    dest.features = source.features;
    dest.used = source.used;
    if (source.section) |section| {
        dest.section = try alloc.dupe(u8, section);
    }
    if (source.gc_strategy) |strategy| {
        dest.gc_strategy = try alloc.dupe(u8, strategy);
    }

    var value_map = std.AutoHashMap(*Value, *Value).init(alloc);
    defer value_map.deinit();
    var block_map = std.AutoHashMap(*Block, *Block).init(alloc);
    defer block_map.deinit();

    for (source.params.items) |old_param| {
        const new_param = try dest.newValue(.param, old_param.ty, &.{}, old_param.flags, .none);
        new_param.name = old_param.name;
        new_param.source_loc = old_param.source_loc;
        new_param.secret = old_param.secret;
        new_param.param_index = @intCast(dest.params.items.len);
        try dest.params.append(alloc, new_param);
        try value_map.put(old_param, new_param);
    }

    for (source.blocks.items) |old_block| {
        const new_block = try dest.createBlock(old_block.name);
        new_block.sealed = old_block.sealed;
        try block_map.put(old_block, new_block);
    }
    if (source.entry) |entry| {
        dest.entry = block_map.get(entry);
    }

    for (source.blocks.items) |old_block| {
        const new_block = block_map.get(old_block).?;
        for (old_block.params.items, 0..) |old_param, index| {
            const new_param = try dest.newValue(.param, old_param.ty, &.{}, old_param.flags, .none);
            new_param.block = new_block;
            new_param.param_index = @intCast(index);
            new_param.name = old_param.name;
            new_param.source_loc = old_param.source_loc;
            new_param.secret = old_param.secret;
            try new_block.params.append(alloc, new_param);
            try value_map.put(old_param, new_param);
        }
        var cur = old_block.first;
        while (cur) |old_value| : (cur = old_value.next) {
            const new_value = try dest.newValue(old_value.op, old_value.ty, &.{}, old_value.flags, .none);
            new_value.name = old_value.name;
            new_value.source_loc = old_value.source_loc;
            new_value.trap_code = old_value.trap_code;
            new_value.secret = old_value.secret;
            try value_map.put(old_value, new_value);
        }
    }

    for (source.blocks.items) |old_block| {
        const new_block = block_map.get(old_block).?;
        var cur = old_block.first;
        while (cur) |old_value| : (cur = old_value.next) {
            const new_value = value_map.get(old_value).?;
            if (old_value.operands.len > 0) {
                const operands = try alloc.alloc(*Value, old_value.operands.len);
                for (old_value.operands, 0..) |operand, index| {
                    operands[index] = value_map.get(operand) orelse return error.InvalidOperand;
                }
                new_value.operands = operands;
            }
            new_value.extra = try remapExtra(alloc, old_value.extra, &value_map, &block_map);
            if (old_value.frame_state.len > 0) {
                const frame_state = try alloc.alloc(*Value, old_value.frame_state.len);
                for (old_value.frame_state, 0..) |operand, index| {
                    frame_state[index] = value_map.get(operand) orelse return error.InvalidOperand;
                }
                new_value.frame_state = frame_state;
            }
            try dest.appendInst(new_block, new_value);
        }
    }
    try edit.rebuildPreds(dest);
    try cloneDebug(dest, source, &value_map);
}

fn cloneDebug(dest: *Function, source: *const Function, value_map: *std.AutoHashMap(*Value, *Value)) !void {
    const described = source.debug orelse return;
    const alloc = dest.module.ctx.alloc;
    const copy = try dest.describe(described.loc, described.result);
    copy.variadic = described.variadic;
    copy.prototyped = described.prototyped;
    try copy.scopes.appendSlice(alloc, described.scopes.items);
    try copy.variables.appendSlice(alloc, described.variables.items);
    for (copy.variables.items) |*variable| {
        if (variable.storage != .address) continue;
        variable.storage = if (value_map.get(variable.storage.address)) |value| .{ .address = value } else .none;
    }
}

pub fn remapExtra(
    alloc: Allocator,
    extra: ir.Extra,
    value_map: *std.AutoHashMap(*Value, *Value),
    block_map: *std.AutoHashMap(*Block, *Block),
) !ir.Extra {
    return switch (extra) {
        .none => .none,
        .int_const => |bytes| .{ .int_const = try alloc.dupe(u8, bytes) },
        .float_const => |bits| .{ .float_const = bits },
        .cmp => |pred| .{ .cmp = pred },
        .memory => |memory| .{ .memory = memory },
        .alloca => |info| .{ .alloca = info },
        .call => |info| .{ .call = info },
        .global => |global| .{ .global = global },
        .extract_index => |index| .{ .extract_index = index },
        .insert_lane => |lane| .{ .insert_lane = lane },
        .shuffle => |mask| .{ .shuffle = try alloc.dupe(u32, mask) },
        .vector => |info| .{ .vector = info },
        .atomic => |info| .{ .atomic = info },
        .fence => |ordering| .{ .fence = ordering },
        .prefetch => |info| .{ .prefetch = info },
        .inrange => |bytes| .{ .inrange = bytes },
        .asm_ => |info| .{ .asm_ = try info.dupe(alloc) },
        .param_abi => |abi| .{ .param_abi = abi },
        .br => |edge| .{ .br = try remapEdge(alloc, edge, value_map, block_map) },
        .switch_ => |info| blk: {
            const cases = try alloc.alloc(ir.SwitchCase, info.cases.len);
            for (cases, info.cases) |*case, source| {
                case.* = .{ .value = source.value, .edge = try remapEdge(alloc, source.edge, value_map, block_map) };
            }
            const default_edge = try remapEdge(alloc, info.default_edge, value_map, block_map);
            break :blk .{ .switch_ = .{ .default_edge = default_edge, .cases = cases } };
        },
        .brif => |info| .{ .brif = .{
            .then_edge = try remapEdge(alloc, info.then_edge, value_map, block_map),
            .else_edge = try remapEdge(alloc, info.else_edge, value_map, block_map),
        } },
    };
}

fn remapEdge(
    alloc: Allocator,
    edge: ir.Edge,
    value_map: *std.AutoHashMap(*Value, *Value),
    block_map: *std.AutoHashMap(*Block, *Block),
) !ir.Edge {
    const target = block_map.get(edge.block) orelse return error.InvalidBlock;
    var args: []?*Value = &.{};
    if (edge.args.len > 0) {
        const mapped = try alloc.alloc(?*Value, edge.args.len);
        for (edge.args, 0..) |maybe_arg, index| {
            mapped[index] = if (maybe_arg) |arg| value_map.get(arg) orelse return error.InvalidOperand else null;
        }
        args = mapped;
    }
    return .{ .block = target, .args = args };
}
