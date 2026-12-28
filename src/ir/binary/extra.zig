const std = @import("std");
const ir = @import("../mod.zig");
const types = @import("../types.zig");
const format = @import("format.zig");
const struct_codec = @import("structs.zig");
const function_codec = @import("function.zig");
const EncodeTables = function_codec.EncodeTables;
const PendingEdge = function_codec.PendingEdge;
const PendingExtra = function_codec.PendingExtra;

pub fn encodeExtra(
    writer: *format.Writer,
    func: *ir.Function,
    extra: ir.Extra,
    tables: *const EncodeTables,
) !void {
    switch (extra) {
        .param_abi => |abi| {
            try writer.writeU8(15);
            try struct_codec.writeArgAbi(writer, abi, &tables.layouts);
        },
        .none => try writer.writeU8(0),
        .asm_ => |info| {
            try writer.writeU8(19);
            try writer.writeString(info.template);
            try writeStrings(writer, info.outputs);
            try writeStrings(writer, info.inputs);
            try writeStrings(writer, info.clobbers);
        },
        .inrange => |bytes| {
            try writer.writeU8(18);
            try writer.writeU32(bytes);
        },
        .prefetch => |info| {
            try writer.writeU8(17);
            try writer.writeU8(@intFromBool(info.write));
            try writer.writeU8(info.locality);
        },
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
            try struct_codec.writeReference(writer, info.result_layout, &tables.layouts);
            try writer.writeU32(if (info.named_args) |named| named + 1 else 0);
            try writer.writeCount(info.args_abi.len);
            for (info.args_abi) |abi| {
                try struct_codec.writeArgAbi(writer, abi, &tables.layouts);
            }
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
        .switch_ => |info| {
            try writer.writeU8(16);
            if (info.default_edge.block.func != func) return error.InvalidEdgeReference;
            try encodeEdge(writer, info.default_edge);
            try writer.writeU32(@intCast(info.cases.len));
            for (info.cases) |case| {
                if (case.edge.block.func != func) return error.InvalidEdgeReference;
                try writer.writeU64(case.value);
                try encodeEdge(writer, case.edge);
            }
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
        .vector => |info| {
            try writer.writeU8(20);
            try writer.writeU8(@backingInt(info.op));
            try writer.writeU8(info.imm);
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

fn writeStrings(writer: *format.Writer, strings: []const []const u8) !void {
    try writer.writeCount(strings.len);
    for (strings) |string| {
        try writer.writeString(string);
    }
}

fn readStrings(reader: *format.Reader, tmp: std.mem.Allocator) ![]const []const u8 {
    const strings = try tmp.alloc([]const u8, try reader.readCount(4));
    for (strings) |*string| {
        string.* = try reader.readString();
    }
    return strings;
}

pub fn encodeEdge(writer: *format.Writer, edge: ir.Edge) !void {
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

pub fn readExtra(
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
            const result_layout = try struct_codec.readReference(reader, module);
            const named = try reader.readU32();
            const args_abi = try ctx.alloc.alloc(ir.ArgAbi, try reader.readCount(5));
            for (args_abi) |*abi| {
                abi.* = try struct_codec.readArgAbi(reader, module);
            }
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
            return .{ .resolved = .{ .call = .{
                .cc = cc,
                .callee = callee,
                .tail = tail,
                .nogc = nogc,
                .args_abi = args_abi,
                .result_layout = result_layout,
                .named_args = if (named == 0) null else named - 1,
            } } };
        },
        15 => return .{ .resolved = .{ .param_abi = try struct_codec.readArgAbi(reader, module) } },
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
        18 => return .{ .resolved = .{ .inrange = try reader.readU32() } },
        20 => {
            const op = std.enums.fromInt(ir.VectorOp, try reader.readU8()) orelse return error.InvalidExtraTag;
            const imm = try reader.readU8();
            return .{ .resolved = .{ .vector = .{ .op = op, .imm = imm } } };
        },
        19 => {
            const info = ir.AsmInfo{
                .template = try reader.readString(),
                .outputs = try readStrings(reader, tmp),
                .inputs = try readStrings(reader, tmp),
                .clobbers = try readStrings(reader, tmp),
            };
            return .{ .resolved = .{ .asm_ = try info.dupe(ctx.alloc) } };
        },
        17 => {
            const write = try reader.readU8();
            const locality = try reader.readU8();
            if (write > 1 or locality > 3) return error.InvalidExtraTag;
            return .{ .resolved = .{ .prefetch = .{ .write = write == 1, .locality = @intCast(locality) } } };
        },
        16 => {
            const default_edge = try readEdge(reader, tmp, block_map);
            const count = try reader.readCount(12);
            const cases = try tmp.alloc(function_codec.PendingCase, count);
            for (cases) |*case| {
                const value = try reader.readU64();
                case.* = .{ .value = value, .edge = try readEdge(reader, tmp, block_map) };
            }
            return .{ .switch_ = .{ .default_edge = default_edge, .cases = cases } };
        },
        else => return error.InvalidExtraTag,
    }
}

pub fn readEdge(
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

pub fn decodeOrdering(tag: u8) ?ir.MemoryOrdering {
    if (tag > @backingInt(ir.MemoryOrdering.seq_cst)) return null;
    return @fromBackingInt(@intCast(tag));
}

pub fn decodeAtomicRmwOp(tag: u8) ?ir.AtomicRmwOp {
    if (tag > @backingInt(ir.AtomicRmwOp.xor)) return null;
    return @fromBackingInt(@intCast(tag));
}

pub fn decodeCmpPred(tag: u8) !ir.CmpPred {
    if (tag > @backingInt(ir.CmpPred.uno)) return error.InvalidCmpPred;
    return @fromBackingInt(@intCast(tag));
}

pub fn encodeCallingConvention(writer: *format.Writer, cc: ir.CallingConvention) !void {
    switch (cc) {
        .c => try writer.writeU8(0),
        .fast => try writer.writeU8(1),
        .cold => try writer.writeU8(2),
        .preserve_most => try writer.writeU8(3),
        .preserve_none => try writer.writeU8(4),
        .win64 => try writer.writeU8(6),
        .custom => |name| {
            try writer.writeU8(5);
            try writer.writeString(name);
        },
    }
}

pub fn decodeCallingConvention(reader: *format.Reader, ctx: *ir.Context) !ir.CallingConvention {
    const tag = try reader.readU8();
    return switch (tag) {
        0 => .c,
        1 => .fast,
        2 => .cold,
        3 => .preserve_most,
        4 => .preserve_none,
        6 => .win64,
        5 => blk: {
            const name = try reader.readString();
            if (name.len == 0) return error.InvalidCallingConvention;
            break :blk .{ .custom = try ctx.alloc.dupe(u8, name) };
        },
        else => error.InvalidCallingConvention,
    };
}
