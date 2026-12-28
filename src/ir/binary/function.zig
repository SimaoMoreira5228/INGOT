const std = @import("std");
const ir = @import("../mod.zig");
const types = @import("../types.zig");
const format = @import("format.zig");
const struct_codec = @import("structs.zig");
const debug_codec = @import("debug.zig");
const extra_mod = @import("extra.zig");
const encodeExtra = extra_mod.encodeExtra;
const readExtra = extra_mod.readExtra;
const encodeCallingConvention = extra_mod.encodeCallingConvention;
const decodeCallingConvention = extra_mod.decodeCallingConvention;

pub const EncodeTables = struct {
    functions: std.AutoHashMap(*ir.Function, u32),
    globals: std.AutoHashMap(*ir.Global, u32),
    layouts: struct_codec.LayoutIndices,
};

pub const FunctionHeader = struct {
    id: u32,
    name: []const u8,
    cc: ir.CallingConvention,
    ret_type: *const types.Type,
    gc_strategy: ?[]const u8 = null,
    linkage: ir.Linkage,
    visibility: ir.Visibility,
    ret_layout: ?*const ir.StructLayout = null,
    variadic: bool = false,
    inlining: ir.Inlining,
    features: ir.TargetFeatures,
    used: bool,
    section: ?[]const u8 = null,
    entry: ?u32,
    next_value_id: u32,
    next_block_id: u32,
};

pub fn encodeFunctionSignature(
    writer: *format.Writer,
    func: *ir.Function,
    tables: *const EncodeTables,
) !void {
    try writer.writeU32(func.id);
    try writer.writeString(func.name);
    try encodeCallingConvention(writer, func.cc);
    try writer.writeType(func.ret_type, 0);
    try writer.writeOptionalString(func.gc_strategy);
    try writer.writeU8(@backingInt(func.linkage));
    try writer.writeU8(@backingInt(func.visibility));
    try struct_codec.writeReference(writer, func.ret_layout, &tables.layouts);
    try writer.writeBool(func.variadic);
    try writer.writeU8(@backingInt(func.inlining));
    try writer.writeU32(func.features.bits());
    try writer.writeBool(func.used);
    try writer.writeOptionalString(func.section);
}

pub fn encodeFunction(
    writer: *format.Writer,
    func: *ir.Function,
    tables: *const EncodeTables,
) !void {
    try encodeFunctionSignature(writer, func, tables);

    if (func.entry) |entry| {
        if (entry.func != func) return error.InvalidBlockReference;
        try writer.writeU8(1);
        try writer.writeU32(entry.id);
    } else {
        try writer.writeU8(0);
    }

    try writer.writeU32(func.next_value_id);
    try writer.writeU32(func.next_block_id);

    try writer.writeCount(func.params.items.len);
    for (func.params.items) |param| {
        try writer.writeU32(param.id);
    }

    try writer.writeCount(func.blocks.items.len);
    for (func.blocks.items) |block| {
        try encodeBlock(writer, block);
    }

    try writer.writeCount(func.values.items.len);
    for (func.values.items) |value| {
        try encodeValue(writer, func, value, tables);
    }
    try debug_codec.encodeFunction(writer, func);
}

fn encodeBlock(writer: *format.Writer, block: *ir.Block) !void {
    try writer.writeU32(block.id);
    try writer.writeOptionalString(block.name);
    try writer.writeBool(block.sealed);

    try writer.writeCount(block.params.items.len);
    for (block.params.items) |param| {
        try writer.writeU32(param.id);
    }

    var count: usize = 0;
    var current = block.first;
    while (current) |value| : (current = value.next) {
        count += 1;
    }

    try writer.writeCount(count);
    current = block.first;
    while (current) |value| : (current = value.next) {
        try writer.writeU32(value.id);
    }
}

fn encodeValue(
    writer: *format.Writer,
    func: *ir.Function,
    value: *ir.Value,
    tables: *const EncodeTables,
) !void {
    try writer.writeU32(value.id);
    try writer.writeType(value.ty, 0);
    try writer.writeU8(@backingInt(value.op));
    try writer.writeOptionalString(value.name);
    try writer.writeU16(@truncate(ir.flagsToBits(value.flags)));
    try writer.writeU16(value.trap_code);
    try writer.writeBool(value.secret);
    if (value.source_loc) |loc| {
        try writer.writeU8(1);
        try debug_codec.encodeLoc(writer, loc);
    } else {
        try writer.writeU8(0);
    }

    if (value.block) |block| {
        if (block.func != func) return error.InvalidBlockReference;
        try writer.writeU8(1);
        try writer.writeU32(block.id);
    } else {
        try writer.writeU8(0);
    }

    try writer.writeU32(value.param_index);
    try writer.writeCount(value.operands.len);
    for (value.operands) |operand| {
        try writer.writeU32(operand.id);
    }
    try writer.writeCount(value.frame_state.len);
    for (value.frame_state) |operand| {
        try writer.writeU32(operand.id);
    }

    try encodeExtra(writer, func, value.extra, tables);
}

pub fn readFunctionHeader(reader: *format.Reader, module: *const ir.Module) !FunctionHeader {
    const ctx = module.ctx;
    const id = try reader.readU32();
    const name = try reader.readString();
    const cc = try decodeCallingConvention(reader, ctx);
    const ret_type = try format.readType(reader, ctx, 0);
    const gc_strategy = try reader.readOptionalString();
    const linkage_tag = try reader.readU8();
    if (linkage_tag > @backingInt(ir.Linkage.available)) return error.InvalidLinkage;
    const visibility_tag = try reader.readU8();
    if (visibility_tag > @backingInt(ir.Visibility.protected)) return error.InvalidLinkage;
    const ret_layout = try struct_codec.readReference(reader, module);
    const variadic = try reader.readBool();
    const inlining_tag = try reader.readU8();
    if (inlining_tag > @backingInt(ir.Inlining.never)) return error.InvalidAttribute;
    const features: ir.TargetFeatures = @bitCast(try reader.readU32());
    if (features.reserved != 0) return error.InvalidAttribute;
    const used = try reader.readBool();
    const section = try reader.readOptionalString();

    const entry_tag = try reader.readU8();
    const entry: ?u32 = switch (entry_tag) {
        0 => null,
        1 => try reader.readU32(),
        else => return error.InvalidEntryTag,
    };

    const next_value_id = try reader.readU32();
    const next_block_id = try reader.readU32();
    return .{
        .id = id,
        .name = name,
        .cc = cc,
        .ret_type = ret_type,
        .linkage = @fromBackingInt(@intCast(linkage_tag)),
        .visibility = @fromBackingInt(@intCast(visibility_tag)),
        .ret_layout = ret_layout,
        .variadic = variadic,
        .inlining = @fromBackingInt(@intCast(inlining_tag)),
        .features = features,
        .used = used,
        .section = if (section) |placed| try ctx.alloc.dupe(u8, placed) else null,
        .gc_strategy = if (gc_strategy) |strategy| try ctx.alloc.dupe(u8, strategy) else null,
        .entry = entry,
        .next_value_id = next_value_id,
        .next_block_id = next_block_id,
    };
}

pub const PendingEdge = struct {
    block: *ir.Block,
    arg_ids: []?u32,
};

pub const PendingCase = struct {
    value: u64,
    edge: PendingEdge,
};

pub const PendingExtra = union(enum) {
    switch_: struct {
        default_edge: PendingEdge,
        cases: []PendingCase,
    },
    resolved: ir.Extra,
    br: PendingEdge,
    brif: struct {
        then_edge: PendingEdge,
        else_edge: PendingEdge,
    },
};

const PendingBlock = struct {
    block: *ir.Block,
    param_ids: []u32,
    inst_ids: []u32,
};

const PendingValue = struct {
    value: *ir.Value,
    operand_ids: []u32,
    frame_state_ids: []u32,
    extra: PendingExtra,
};

pub fn decodeFunctionBody(
    reader: *format.Reader,
    module: *ir.Module,
    func: *ir.Function,
    tmp: std.mem.Allocator,
) !void {
    const ctx = module.ctx;
    const alloc = ctx.alloc;
    const header = try readFunctionHeader(reader, module);

    const param_count = try reader.readCount(4);
    const param_ids = try tmp.alloc(u32, @as(usize, param_count));
    for (param_ids) |*slot| {
        slot.* = try reader.readU32();
    }

    const block_count = try reader.readCount(14);
    var block_map = std.AutoHashMap(u32, *ir.Block).init(tmp);
    const pending_blocks = try tmp.alloc(PendingBlock, @as(usize, block_count));
    for (pending_blocks) |*pending| {
        const block_id = try reader.readU32();
        if (block_id >= func.next_block_id) return error.BlockIdOutOfRange;
        if (block_map.contains(block_id)) return error.DuplicateBlockId;

        const name = try reader.readOptionalString();
        const sealed = try reader.readBool();
        const block = try alloc.create(ir.Block);
        block.* = .{
            .id = block_id,
            .func = func,
            .sealed = sealed,
        };
        block.name = if (name) |n| try alloc.dupe(u8, n) else null;
        try block_map.put(block_id, block);
        try func.blocks.append(alloc, block);

        const block_param_count = try reader.readCount(4);
        const block_param_ids = try tmp.alloc(u32, @as(usize, block_param_count));
        for (block_param_ids) |*slot| {
            slot.* = try reader.readU32();
        }

        const inst_count = try reader.readCount(4);
        const inst_ids = try tmp.alloc(u32, @as(usize, inst_count));
        for (inst_ids) |*slot| {
            slot.* = try reader.readU32();
        }

        pending.* = .{
            .block = block,
            .param_ids = block_param_ids,
            .inst_ids = inst_ids,
        };
    }

    const value_count = try reader.readCount(30);
    var value_map = std.AutoHashMap(u32, *ir.Value).init(tmp);
    const pending_values = try tmp.alloc(PendingValue, @as(usize, value_count));
    for (pending_values) |*pending| {
        const value_id = try reader.readU32();
        if (value_id >= func.next_value_id) return error.ValueIdOutOfRange;
        if (value_map.contains(value_id)) return error.DuplicateValueId;

        const ty = try format.readType(reader, ctx, 0);
        const op_tag = try reader.readU8();
        const op = try decodeOp(op_tag);
        const name = try reader.readOptionalString();
        const flags_bits = try reader.readU16();
        const flags = ir.flagsFromBits(@as(u32, flags_bits));
        const trap_code = try reader.readU16();
        const secret = try reader.readBool();

        const loc_tag = try reader.readU8();
        const source_loc: ?ir.SourceLoc = switch (loc_tag) {
            0 => null,
            1 => blk: {
                const loc = try debug_codec.decodeLoc(reader);
                if (loc.file >= module.source_files.items.len) return error.InvalidSourceLoc;
                break :blk loc;
            },
            else => return error.InvalidSourceLocTag,
        };

        const block_tag = try reader.readU8();
        const block: ?*ir.Block = switch (block_tag) {
            0 => null,
            1 => blk: {
                const block_id = try reader.readU32();
                break :blk block_map.get(block_id) orelse return error.UnknownBlockId;
            },
            else => return error.InvalidBlockTag,
        };

        const param_index = try reader.readU32();
        const operand_count = try reader.readCount(4);
        const operand_ids = try tmp.alloc(u32, @as(usize, operand_count));
        for (operand_ids) |*slot| {
            slot.* = try reader.readU32();
        }
        const frame_state_count = try reader.readCount(4);
        const frame_state_ids = try tmp.alloc(u32, @as(usize, frame_state_count));
        for (frame_state_ids) |*slot| {
            slot.* = try reader.readU32();
        }

        const extra = try readExtra(reader, ctx, tmp, &block_map, module, ty);
        const value = try alloc.create(ir.Value);
        value.* = .{
            .id = value_id,
            .ty = ty,
            .op = op,
            .flags = flags,
            .trap_code = trap_code,
            .secret = secret,
            .source_loc = source_loc,
            .block = block,
            .param_index = param_index,
        };
        value.name = if (name) |n| try alloc.dupe(u8, n) else null;
        try func.values.append(alloc, value);
        try value_map.put(value_id, value);

        pending.* = .{
            .value = value,
            .operand_ids = operand_ids,
            .frame_state_ids = frame_state_ids,
            .extra = extra,
        };
    }

    try debug_codec.decodeFunction(reader, func, &value_map);
    try reader.expectEnd();
    try resolveValues(pending_values, &value_map, alloc);
    try linkParamsAndBlocks(func, param_ids, pending_blocks, &value_map, alloc, tmp);
    try rebuildControlFlow(func);
    try setEntry(func, header.entry, &block_map);
}

fn resolveValues(
    pending_values: []const PendingValue,
    value_map: *const std.AutoHashMap(u32, *ir.Value),
    alloc: std.mem.Allocator,
) !void {
    for (pending_values) |pending| {
        const value = pending.value;
        if (pending.operand_ids.len > 0) {
            const operands = try alloc.alloc(*ir.Value, pending.operand_ids.len);
            for (pending.operand_ids, 0..) |operand_id, i| {
                operands[i] = value_map.get(operand_id) orelse return error.UnknownValueId;
            }
            value.operands = operands;
        }
        if (pending.frame_state_ids.len > 0) {
            const frame_state = try alloc.alloc(*ir.Value, pending.frame_state_ids.len);
            for (pending.frame_state_ids, 0..) |operand_id, i| {
                frame_state[i] = value_map.get(operand_id) orelse return error.UnknownValueId;
            }
            value.frame_state = frame_state;
        }

        switch (pending.extra) {
            .resolved => |extra| value.extra = extra,
            .br => |edge| value.extra = .{ .br = try resolveEdge(edge, value_map, alloc) },
            .switch_ => |info| {
                const cases = try alloc.alloc(ir.SwitchCase, info.cases.len);
                for (cases, info.cases) |*case, source| {
                    case.* = .{ .value = source.value, .edge = try resolveEdge(source.edge, value_map, alloc) };
                }
                const default_edge = try resolveEdge(info.default_edge, value_map, alloc);
                value.extra = .{ .switch_ = .{ .default_edge = default_edge, .cases = cases } };
            },
            .brif => |info| {
                const then_edge = try resolveEdge(info.then_edge, value_map, alloc);
                const else_edge = try resolveEdge(info.else_edge, value_map, alloc);
                value.extra = .{ .brif = .{ .then_edge = then_edge, .else_edge = else_edge } };
            },
        }
    }
}

fn resolveEdge(
    pending: PendingEdge,
    value_map: *const std.AutoHashMap(u32, *ir.Value),
    alloc: std.mem.Allocator,
) !ir.Edge {
    if (pending.arg_ids.len == 0) {
        return .{ .block = pending.block, .args = &.{} };
    }

    const args = try alloc.alloc(?*ir.Value, pending.arg_ids.len);
    for (pending.arg_ids, 0..) |maybe_id, i| {
        const arg_id = maybe_id orelse return error.MissingEdgeArg;
        args[i] = value_map.get(arg_id) orelse return error.UnknownValueId;
    }

    return .{ .block = pending.block, .args = args };
}

fn linkParamsAndBlocks(
    func: *ir.Function,
    param_ids: []const u32,
    pending_blocks: []const PendingBlock,
    value_map: *const std.AutoHashMap(u32, *ir.Value),
    alloc: std.mem.Allocator,
    tmp: std.mem.Allocator,
) !void {
    var claimed_params = std.AutoHashMap(u32, void).init(tmp);
    var claimed_instructions = std.AutoHashMap(u32, void).init(tmp);

    for (param_ids, 0..) |param_id, i| {
        const param = value_map.get(param_id) orelse return error.UnknownValueId;
        if (param.op != .param) return error.InvalidParam;
        if (param.block != null) return error.InvalidParam;
        if (param.param_index != @as(u32, @intCast(i))) return error.InvalidParam;
        if (claimed_params.contains(param_id)) return error.DuplicateParamReference;
        try claimed_params.put(param_id, {});
        try func.params.append(alloc, param);
    }

    for (pending_blocks) |pending| {
        const block = pending.block;
        for (pending.param_ids, 0..) |param_id, i| {
            const param = value_map.get(param_id) orelse return error.UnknownValueId;
            if (param.op != .param) return error.InvalidParam;
            if (param.block != block) return error.InvalidParam;
            if (param.param_index != @as(u32, @intCast(i))) return error.InvalidParam;
            if (claimed_params.contains(param_id)) return error.DuplicateParamReference;
            try claimed_params.put(param_id, {});
            try block.params.append(alloc, param);
        }

        for (pending.inst_ids) |value_id| {
            const value = value_map.get(value_id) orelse return error.UnknownValueId;
            if (value.op == .param) return error.InvalidBlockInstruction;
            if (value.block != block) return error.InvalidBlockLink;
            if (claimed_instructions.contains(value_id)) return error.DuplicateInstructionReference;
            try claimed_instructions.put(value_id, {});
            value.prev = block.last;
            value.next = null;
            if (block.last) |last| {
                last.next = value;
            } else {
                block.first = value;
            }
            block.last = value;
        }
    }

    for (func.values.items) |value| {
        if (value.op == .param) {
            if (!claimed_params.contains(value.id)) return error.UnreferencedParam;
        } else if (value.block != null) {
            if (!claimed_instructions.contains(value.id)) return error.UnreferencedInstruction;
        }
    }
}

fn rebuildControlFlow(func: *ir.Function) !void {
    for (func.blocks.items) |block| {
        const last = block.last orelse continue;
        var last_edges = last.edges();
        while (last_edges.next()) |edge| {
            const index = last_edges.index - 1;
            try func.addPred(edge.block, block, last.edgeKind(index));
        }
    }
}

fn setEntry(
    func: *ir.Function,
    entry_id: ?u32,
    block_map: *const std.AutoHashMap(u32, *ir.Block),
) !void {
    if (entry_id) |id| {
        func.entry = block_map.get(id) orelse return error.UnknownBlockId;
    } else {
        func.entry = null;
    }
}

fn decodeOp(tag: u8) !ir.Op {
    return std.enums.fromInt(ir.Op, tag) orelse error.InvalidOpTag;
}
