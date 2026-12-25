const std = @import("std");
const ir = @import("../mod.zig");
const types = @import("../types.zig");
const format = @import("format.zig");

pub const EncodeTables = struct {
    functions: std.AutoHashMap(*ir.Function, u32),
    globals: std.AutoHashMap(*ir.Global, u32),
};

pub const FunctionHeader = struct {
    id: u32,
    name: []const u8,
    cc: ir.CallingConvention,
    ret_type: *const types.Type,
    gc_strategy: ?[]const u8 = null,
    linkage: ir.Linkage,
    entry: ?u32,
    next_value_id: u32,
    next_block_id: u32,
};

pub fn encodeFunction(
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
        try writer.writeU32(loc.file);
        try writer.writeU32(loc.line);
        try writer.writeU32(loc.column);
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

fn encodeExtra(
    writer: *format.Writer,
    func: *ir.Function,
    extra: ir.Extra,
    tables: *const EncodeTables,
) !void {
    switch (extra) {
        .none => try writer.writeU8(0),
        .int_const => |bytes| {
            try writer.writeU8(1);
            try writer.writeCount(bytes.len);
            try writer.writeBytes(bytes);
        },
        .float_const => |bits| {
            try writer.writeU8(2);
            try writer.writeU64(bits);
        },
        .cmp => |pred| {
            try writer.writeU8(3);
            try writer.writeU8(@backingInt(pred));
        },
        .memory => |info| {
            try writer.writeU8(4);
            try writer.writeU32(info.alignment);
            try writer.writeBool(info.volatile_);
            try writer.writeU32(info.alias_class);
            try writer.writeU32(info.scope);
            try writer.writeU8(@backingInt(info.scope_kind));
        },
        .alloca => |info| {
            try writer.writeU8(5);
            try writer.writeType(info.elem_ty, 0);
            try writer.writeU32(info.alignment);
        },
        .call => |info| {
            try writer.writeU8(6);
            try encodeCallingConvention(writer, info.cc);
            try writer.writeBool(info.tail);
            try writer.writeBool(info.nogc);
            switch (info.callee) {
                .function => |callee| {
                    const index = tables.functions.get(callee) orelse return error.UndefinedCallee;
                    try writer.writeU8(0);
                    try writer.writeU32(index);
                },
                .symbol => |name| {
                    try writer.writeU8(1);
                    try writer.writeString(name);
                },
                .indirect => try writer.writeU8(2),
            }
        },
        .global => |global| {
            const index = tables.globals.get(global) orelse return error.UndefinedGlobal;
            try writer.writeU8(7);
            try writer.writeU32(index);
        },
        .br => |edge| {
            if (edge.block.func != func) return error.InvalidEdgeReference;
            try writer.writeU8(8);
            try encodeEdge(writer, edge);
        },
        .brif => |info| {
            if (info.then_edge.block.func != func or info.else_edge.block.func != func) {
                return error.InvalidEdgeReference;
            }
            try writer.writeU8(9);
            try encodeEdge(writer, info.then_edge);
            try encodeEdge(writer, info.else_edge);
        },
        .extract_index => |index| {
            try writer.writeU8(10);
            try writer.writeU32(index);
        },
        .insert_lane => |lane| {
            try writer.writeU8(11);
            try writer.writeU32(lane);
        },
        .shuffle => |mask| {
            try writer.writeU8(12);
            try writer.writeCount(mask.len);
            for (mask) |lane| {
                try writer.writeU32(lane);
            }
        },
        .atomic => |info| {
            try writer.writeU8(13);
            try writer.writeU8(@backingInt(info.ordering));
            try writer.writeU8(@backingInt(info.failure_ordering));
            try writer.writeU8(@backingInt(info.rmw_op));
            try writer.writeU32(info.memory.alignment);
            try writer.writeBool(info.memory.volatile_);
            try writer.writeU32(info.memory.alias_class);
            try writer.writeU32(info.memory.scope);
            try writer.writeU8(@backingInt(info.memory.scope_kind));
        },
        .fence => |ordering| {
            try writer.writeU8(14);
            try writer.writeU8(@backingInt(ordering));
        },
    }
}

fn encodeEdge(writer: *format.Writer, edge: ir.Edge) !void {
    try writer.writeU32(edge.block.id);
    try writer.writeCount(edge.args.len);
    for (edge.args) |maybe_arg| {
        if (maybe_arg) |arg| {
            try writer.writeU8(1);
            try writer.writeU32(arg.id);
        } else {
            try writer.writeU8(0);
        }
    }
}

pub fn readFunctionHeader(reader: *format.Reader, ctx: *ir.Context) !FunctionHeader {
    const id = try reader.readU32();
    const name = try reader.readString();
    const cc = try decodeCallingConvention(reader, ctx);
    const ret_type = try format.readType(reader, ctx, 0);
    const gc_strategy = try reader.readOptionalString();
    const linkage_tag = try reader.readU8();
    if (linkage_tag > @backingInt(ir.Linkage.weak)) return error.InvalidLinkage;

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
        .gc_strategy = if (gc_strategy) |strategy| try ctx.alloc.dupe(u8, strategy) else null,
        .entry = entry,
        .next_value_id = next_value_id,
        .next_block_id = next_block_id,
    };
}

const PendingEdge = struct {
    block: *ir.Block,
    arg_ids: []?u32,
};

const PendingExtra = union(enum) {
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
    const header = try readFunctionHeader(reader, ctx);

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
                const file = try reader.readU32();
                const line = try reader.readU32();
                const column = try reader.readU32();
                if (file >= module.source_files.items.len) return error.InvalidSourceLoc;
                break :blk .{ .file = file, .line = line, .column = column };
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
        switch (last.extra) {
            .br => |edge| try func.addPred(edge.block, block, .br),
            .brif => |info| {
                try func.addPred(info.then_edge.block, block, .then_);
                try func.addPred(info.else_edge.block, block, .else_);
            },
            else => {},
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

fn readExtra(
    reader: *format.Reader,
    ctx: *ir.Context,
    tmp: std.mem.Allocator,
    block_map: *const std.AutoHashMap(u32, *ir.Block),
    module: *ir.Module,
    ty: *const types.Type,
) !PendingExtra {
    const tag = try reader.readU8();
    switch (tag) {
        0 => return .{ .resolved = .none },
        1 => {
            if (!ty.isInt()) return error.InvalidIntConst;
            const length = try reader.readU32();
            if (length != ty.sizeBytes()) return error.InvalidIntConstLength;
            const raw = try reader.readBytes(length);
            if (!ir.intConstIsCanonical(ty, raw)) return error.InvalidIntConst;
            const bytes = try ctx.alloc.dupe(u8, raw);
            return .{ .resolved = .{ .int_const = bytes } };
        },
        2 => {
            const bits = try reader.readU64();
            return .{ .resolved = .{ .float_const = bits } };
        },
        3 => {
            const pred_tag = try reader.readU8();
            const pred = try decodeCmpPred(pred_tag);
            return .{ .resolved = .{ .cmp = pred } };
        },
        4 => {
            const alignment = try reader.readU32();
            const is_volatile = try reader.readBool();
            const alias_class = try reader.readU32();
            const scope = try reader.readU32();
            const scope_kind_tag = try reader.readU8();
            const scope_kind: ir.ScopeKind = switch (scope_kind_tag) {
                0 => .none,
                1 => .alias,
                2 => .no_alias,
                else => return error.InvalidLoadStore,
            };
            const info: ir.MemoryInfo = .{
                .alignment = alignment,
                .volatile_ = is_volatile,
                .alias_class = alias_class,
                .scope = scope,
                .scope_kind = scope_kind,
            };
            return .{ .resolved = .{ .memory = info } };
        },
        5 => {
            const elem_ty = try format.readType(reader, ctx, 0);
            const alignment = try reader.readU32();
            return .{ .resolved = .{ .alloca = .{ .elem_ty = elem_ty, .alignment = alignment } } };
        },
        6 => {
            const cc = try decodeCallingConvention(reader, ctx);
            const tail = try reader.readBool();
            const nogc = try reader.readBool();
            const callee_tag = try reader.readU8();
            var callee: ir.Callee = undefined;
            switch (callee_tag) {
                0 => {
                    const function_index = try reader.readU32();
                    if (@as(usize, function_index) >= module.functions.items.len) {
                        return error.UnknownFunctionIndex;
                    }
                    callee = .{ .function = module.functions.items[function_index] };
                },
                1 => {
                    const symbol_name = try reader.readString();
                    callee = .{ .symbol = try ctx.alloc.dupe(u8, symbol_name) };
                },
                2 => callee = .indirect,
                else => return error.InvalidCalleeTag,
            }
            return .{ .resolved = .{ .call = .{ .cc = cc, .callee = callee, .tail = tail, .nogc = nogc } } };
        },
        7 => {
            const global_index = try reader.readU32();
            if (@as(usize, global_index) >= module.globals.items.len) {
                return error.UnknownGlobalIndex;
            }
            return .{ .resolved = .{ .global = module.globals.items[global_index] } };
        },
        8 => {
            const edge = try readEdge(reader, tmp, block_map);
            return .{ .br = edge };
        },
        9 => {
            const then_edge = try readEdge(reader, tmp, block_map);
            const else_edge = try readEdge(reader, tmp, block_map);
            return .{ .brif = .{ .then_edge = then_edge, .else_edge = else_edge } };
        },
        10 => {
            const index = try reader.readU32();
            return .{ .resolved = .{ .extract_index = index } };
        },
        11 => {
            const lane = try reader.readU32();
            return .{ .resolved = .{ .insert_lane = lane } };
        },
        12 => {
            if (!ty.isVector() or ty.scalable) return error.InvalidShuffleMask;
            const count = try reader.readCount(4);
            if (count != ty.lanes) return error.InvalidShuffleMask;
            const mask = try ctx.alloc.alloc(u32, @as(usize, count));
            for (mask) |*slot| {
                slot.* = try reader.readU32();
            }
            return .{ .resolved = .{ .shuffle = mask } };
        },
        13 => {
            const ordering_tag = try reader.readU8();
            const ordering = decodeOrdering(ordering_tag) orelse return error.InvalidOrdering;
            const failure_tag = try reader.readU8();
            const failure = decodeOrdering(failure_tag) orelse return error.InvalidOrdering;
            const rmw_tag = try reader.readU8();
            const rmw_op = decodeAtomicRmwOp(rmw_tag) orelse return error.InvalidOrdering;
            const alignment = try reader.readU32();
            const is_volatile = try reader.readBool();
            const alias_class = try reader.readU32();
            const scope = try reader.readU32();
            const scope_kind_tag = try reader.readU8();
            const scope_kind: ir.ScopeKind = switch (scope_kind_tag) {
                0 => .none,
                1 => .alias,
                2 => .no_alias,
                else => return error.InvalidLoadStore,
            };
            const info: ir.AtomicInfo = .{
                .ordering = ordering,
                .failure_ordering = failure,
                .rmw_op = rmw_op,
                .memory = .{
                    .alignment = alignment,
                    .volatile_ = is_volatile,
                    .alias_class = alias_class,
                    .scope = scope,
                    .scope_kind = scope_kind,
                },
            };
            return .{ .resolved = .{ .atomic = info } };
        },
        14 => {
            const ordering_tag = try reader.readU8();
            const ordering = decodeOrdering(ordering_tag) orelse return error.InvalidOrdering;
            return .{ .resolved = .{ .fence = ordering } };
        },
        else => return error.InvalidExtraTag,
    }
}

fn decodeOrdering(tag: u8) ?ir.MemoryOrdering {
    if (tag > @backingInt(ir.MemoryOrdering.seq_cst)) return null;
    return @fromBackingInt(@intCast(tag));
}

fn decodeAtomicRmwOp(tag: u8) ?ir.AtomicRmwOp {
    if (tag > @backingInt(ir.AtomicRmwOp.xor)) return null;
    return @fromBackingInt(@intCast(tag));
}

fn readEdge(
    reader: *format.Reader,
    tmp: std.mem.Allocator,
    block_map: *const std.AutoHashMap(u32, *ir.Block),
) !PendingEdge {
    const block_id = try reader.readU32();
    const block = block_map.get(block_id) orelse return error.UnknownBlockId;
    const arg_count = try reader.readCount(1);
    const arg_ids = try tmp.alloc(?u32, @as(usize, arg_count));
    for (arg_ids) |*slot| {
        const tag = try reader.readU8();
        switch (tag) {
            0 => slot.* = null,
            1 => slot.* = try reader.readU32(),
            else => return error.InvalidEdgeArgTag,
        }
    }
    return .{ .block = block, .arg_ids = arg_ids };
}

fn decodeOp(tag: u8) !ir.Op {
    if (tag > @backingInt(ir.Op.fence)) return error.InvalidOpTag;
    return @fromBackingInt(@intCast(tag));
}

fn decodeCmpPred(tag: u8) !ir.CmpPred {
    if (tag > @backingInt(ir.CmpPred.uno)) return error.InvalidCmpPred;
    return @fromBackingInt(@intCast(tag));
}

fn encodeCallingConvention(writer: *format.Writer, cc: ir.CallingConvention) !void {
    switch (cc) {
        .c => try writer.writeU8(0),
        .fast => try writer.writeU8(1),
        .cold => try writer.writeU8(2),
        .preserve_most => try writer.writeU8(3),
        .preserve_none => try writer.writeU8(4),
        .custom => |name| {
            try writer.writeU8(5);
            try writer.writeString(name);
        },
    }
}

fn decodeCallingConvention(reader: *format.Reader, ctx: *ir.Context) !ir.CallingConvention {
    const tag = try reader.readU8();
    return switch (tag) {
        0 => .c,
        1 => .fast,
        2 => .cold,
        3 => .preserve_most,
        4 => .preserve_none,
        5 => blk: {
            const name = try reader.readString();
            if (name.len == 0) return error.InvalidCallingConvention;
            break :blk .{ .custom = try ctx.alloc.dupe(u8, name) };
        },
        else => error.InvalidCallingConvention,
    };
}
