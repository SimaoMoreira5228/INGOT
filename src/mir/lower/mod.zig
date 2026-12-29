const std = @import("std");
const mir_analysis = @import("../analysis.zig");
const ir = @import("../../ir/mod.zig");
const mir = @import("../mod.zig");

const Type = ir.Type;
const Value = ir.Value;
const Function = ir.Function;

pub const Error = error{
    Unsupported,
    OutputTooLarge,
    MissingEntry,
    InvalidBlock,
    InvalidEdgeArg,
} || std.mem.Allocator.Error;

const validate = @import("validate.zig");

pub const LowerConfig = validate.LowerConfig;
pub const supports = validate.supports;

const mirTypeOf = validate.mirTypeOf;
const scalarTypeSupported = validate.scalarTypeSupported;
const typeSupported = validate.typeSupported;
const vectorElemSupported = validate.vectorElemSupported;

const no_vreg = mir.no_vreg;
const no_block: u32 = std.math.maxInt(u32);

fn vregOf(map: []const u32, value: *const Value) Error!mir.VReg {
    if (value.id >= map.len) return error.Unsupported;
    const vreg = map[value.id];
    if (vreg == no_vreg) return error.Unsupported;
    return vreg;
}

fn mirOpFor(op: ir.Op) ?mir.Op {
    return switch (op) {
        .add => .add,
        .va_area => .va_area,
        .stack_save => .stack_save,
        .stack_restore => .stack_restore,
        .frame_address => .frame_address,
        .prefetch => .prefetch,
        .sub => .sub,
        .mul => .mul,
        .umulh => .umulh,
        .udiv => .udiv,
        .sdiv => .sdiv,
        .urem => .urem,
        .srem => .srem,
        .and_ => .and_,
        .or_ => .or_,
        .xor => .xor,
        .shl => .shl,
        .lshr => .lshr,
        .ashr => .ashr,
        .popcount => .popcount,
        .ctz => .ctz,
        .clz => .clz,
        .byteswap => .byteswap,
        .udiv_safe => .udiv_safe,
        .sdiv_safe => .sdiv_safe,
        .urem_safe => .urem_safe,
        .srem_safe => .srem_safe,
        .fadd => .fadd,
        .fsub => .fsub,
        .fmul => .fmul,
        .fdiv => .fdiv,
        .fneg => .fneg,
        .fabs => .fabs,
        .icmp => .icmp,
        .fcmp => .fcmp,
        .sext => .sext,
        .zext => .zext,
        .trunc => .trunc,
        .bitcast => .bitcast,
        .sitofp => .sitofp,
        .uitofp => .uitofp,
        .fptosi => .fptosi,
        .fptoui => .fptoui,
        .fpext => .fpext,
        .fptrunc => .fptrunc,
        .select => .select,
        .freeze => .freeze,
        .ptradd => .ptradd,
        .ref_derive => .ref_derive,
        else => null,
    };
}

// NOTE: a default visibility symbol can be preempted, so shared code asks the GOT.
fn symbolAddress(global: *const ir.Global, pic: bool) mir.Extra {
    if (!pic) {
        return if (global.thread_local) .{ .tls_symbol = global.name } else .{ .symbol = global.name };
    }
    if (global.thread_local) return .{ .tls_descriptor = global.name };
    if (global.linkage != .local and global.visibility == .default) return .{ .got_symbol = global.name };
    return .{ .symbol = global.name };
}

pub fn lower(arena: std.mem.Allocator, func: *const Function, config: *const LowerConfig) Error!*mir.Function {
    const map = try arena.alloc(u32, func.next_value_id);
    @memset(map, no_vreg);

    const block_map = try arena.alloc(u32, func.next_block_id);
    @memset(block_map, no_block);

    for (func.blocks.items, 0..) |block, index| {
        if (block.id >= block_map.len) return error.InvalidBlock;
        block_map[block.id] = @intCast(index);
    }

    const entry = func.entry orelse return error.MissingEntry;
    if (entry.id >= block_map.len) return error.InvalidBlock;
    const entry_index = block_map[entry.id];
    if (entry_index == no_block) return error.InvalidBlock;

    var vreg_infos: std.ArrayList(mir.VRegInfo) = .empty;
    const extra_vregs = try arena.alloc(u32, func.next_value_id);
    @memset(extra_vregs, no_vreg);
    const mir_params = try arena.alloc(mir.VReg, func.params.items.len);
    for (func.params.items, 0..) |param, i| {
        const ty = mirTypeOf(param.ty, config) orelse return error.Unsupported;
        const vreg = try addVReg(arena, &vreg_infos, map, param, ty, null, .function);
        mir_params[i] = vreg;
    }

    for (func.blocks.items, 0..) |block, block_index| {
        for (block.params.items) |param| {
            const ty = mirTypeOf(param.ty, config) orelse return error.Unsupported;
            _ = try addVReg(arena, &vreg_infos, map, param, ty, @intCast(block_index), .block);
        }
    }

    for (func.blocks.items, 0..) |block, block_index| {
        var current = block.first;
        while (current) |v| : (current = v.next) {
            if (v.op == .param) continue;
            if (v.ty.isVoid()) continue;
            if (validate.foldedCompare(v, config)) continue;
            if (v.op == .extract and v.operands.len == 1 and v.operands[0].ty.isTuple()) continue;
            if (v.ty.isTuple()) {
                if ((v.op != .call and v.op != .asm_) or v.ty.elems.len == 0) return error.Unsupported;
                for (v.ty.elems, 0..) |elem, i| {
                    const ty = mirTypeOf(elem, config) orelse return error.Unsupported;
                    if (i == 0) {
                        _ = try addVReg(arena, &vreg_infos, map, v, ty, @intCast(block_index), .none);
                        continue;
                    }
                    const extra = try addExtraVReg(arena, &vreg_infos, ty, @intCast(block_index));
                    if (i == 1) extra_vregs[v.id] = extra;
                }
                continue;
            }
            const ty = mirTypeOf(v.ty, config) orelse return error.Unsupported;
            _ = try addVReg(arena, &vreg_infos, map, v, ty, @intCast(block_index), .none);
        }
    }

    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |v| : (current = v.next) {
            if (v.op != .extract or v.operands.len != 1) continue;
            const source = v.operands[0];
            if (!source.ty.isTuple()) continue;
            const index = switch (v.extra) {
                .extract_index => |i| i,
                else => return error.Unsupported,
            };
            if (index >= source.ty.elems.len) return error.Unsupported;
            if (index == 0) {
                if (map[source.id] == no_vreg) return error.Unsupported;
                map[v.id] = map[source.id];
            } else {
                if (extra_vregs[source.id] == no_vreg) return error.Unsupported;
                map[v.id] = extra_vregs[source.id] + index - 1;
            }
        }
    }

    const strategy: ?*const ir.gc.Strategy = if (func.gc_strategy) |name|
        func.module.findGcStrategy(name) orelse return error.Unsupported
    else
        null;

    const mir_blocks = try arena.alloc(mir.Block, func.blocks.items.len);
    for (func.blocks.items, 0..) |block, block_index| {
        const params = try arena.alloc(mir.VReg, block.params.items.len);
        for (block.params.items, 0..) |param, i| {
            params[i] = try vregOf(map, param);
        }

        var insts: std.ArrayList(mir.Inst) = .empty;
        var current = block.first;
        while (current) |v| : (current = v.next) {
            if (v.op == .param) continue;
            if (validate.foldedCompare(v, config)) continue;
            if (v.op == .extract and v.operands.len == 1 and v.operands[0].ty.isTuple()) continue;
            if (v.op == .asm_) {
                try appendAsm(arena, &insts, v, map, extra_vregs, config);
                continue;
            }
            const inst = try lowerInst(arena, v, map, block_map, config, strategy);
            try insts.append(arena, inst);
            if (v.op == .call and v.ty.isTuple()) try appendCallResults(arena, &insts, v, inst, extra_vregs, config);
        }

        mir_blocks[block_index] = .{
            .params = params,
            .insts = try arena.dupe(mir.Inst, insts.items),
        };
    }

    if (config.vector_compare) try dropDeadConstants(arena, mir_blocks, vreg_infos.items.len);

    const out = try arena.create(mir.Function);
    var ret_ty: mir.MirType = undefined;
    var ret_arity: u8 = 1;
    if (func.ret_type.isTuple()) {
        if (!validate.resultsFit(func.ret_type.elems, config)) return error.Unsupported;
        ret_ty = mirTypeOf(func.ret_type.elems[0], config) orelse return error.Unsupported;
        ret_arity = @intCast(func.ret_type.elems.len);
    } else {
        ret_ty = mirTypeOf(func.ret_type, config) orelse return error.Unsupported;
    }
    const param_places = try arena.alloc(ir.ArgPlace, func.params.items.len);
    for (func.params.items, param_places) |param, *place| {
        place.* = if (param.extra == .param_abi) param.extra.param_abi.place else .assigned;
    }

    out.* = .{
        .name = func.name,
        .variadic = func.variadic,
        .param_places = param_places,
        .gc_strategy = strategy,
        .ret_ty = ret_ty,
        .ret_arity = ret_arity,
        .params = mir_params,
        .entry = entry_index,
        .blocks = mir_blocks,
        .vregs = try arena.dupe(mir.VRegInfo, vreg_infos.items),
        .value_vregs = map,
    };
    return out;
}

fn dropDeadConstants(arena: std.mem.Allocator, blocks: []mir.Block, vregs: usize) !void {
    const uses = try arena.alloc(u32, vregs);
    @memset(uses, 0);
    const freed = try arena.alloc(bool, vregs);
    @memset(freed, false);
    for (blocks) |block| {
        for (block.insts) |inst| mir_analysis.addInstUses(uses, inst);
    }
    // NOTE: backwards, so that dropping a splat frees the constant it splats.
    var index = blocks.len;
    while (index > 0) {
        index -= 1;
        const block = &blocks[index];
        const kept = try arena.alloc(mir.Inst, block.insts.len);
        var from = kept.len;
        var at = block.insts.len;
        while (at > 0) {
            at -= 1;
            const inst = block.insts[at];
            if (inst.op == .splat or inst.op == .const_int) {
                const dst = inst.dst.?;
                if (uses[dst] == 0 and (inst.op == .splat or freed[dst])) {
                    for (inst.operands) |operand| {
                        uses[operand] -= 1;
                        freed[operand] = true;
                    }
                    continue;
                }
            }
            from -= 1;
            kept[from] = inst;
        }
        block.insts = kept[from..];
    }
}

fn addVReg(
    arena: std.mem.Allocator,
    infos: *std.ArrayList(mir.VRegInfo),
    map: []u32,
    value: *const Value,
    ty: mir.MirType,
    def_block: ?u32,
    param: mir.ParamKind,
) Error!mir.VReg {
    if (value.id >= map.len) return error.Unsupported;
    if (map[value.id] != no_vreg) return error.Unsupported;
    if (infos.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;
    const vreg: mir.VReg = @intCast(infos.items.len);
    try infos.append(arena, .{
        .ty = ty,
        .def_block = def_block,
        .param = param,
    });
    map[value.id] = vreg;
    return vreg;
}

// NOTE: each result lists the earlier ones to keep their registers apart.
fn appendCallResults(
    arena: std.mem.Allocator,
    insts: *std.ArrayList(mir.Inst),
    v: *const Value,
    call: mir.Inst,
    extra_vregs: []const u32,
    config: *const LowerConfig,
) Error!void {
    if (!validate.resultsFit(v.ty.elems, config) or call.dst == null) return error.Unsupported;

    var earlier: std.ArrayList(mir.VReg) = .empty;
    try earlier.append(arena, call.dst.?);

    var int_used: u8 = @intFromBool(!v.ty.elems[0].isFloat());
    var float_used: u8 = @intFromBool(v.ty.elems[0].isFloat());
    for (v.ty.elems[1..], 0..) |elem, i| {
        const used = if (elem.isFloat()) &float_used else &int_used;
        const dst: mir.VReg = @intCast(extra_vregs[v.id] + i);
        try insts.append(arena, .{
            .op = .call_result,
            .dst = dst,
            .ty = mirTypeOf(elem, config) orelse return error.Unsupported,
            .operands = try arena.dupe(mir.VReg, earlier.items),
            .extra = .{ .result_register = used.* },
            .source_loc = v.source_loc,
        });
        try earlier.append(arena, dst);
        used.* += 1;
    }
}

fn appendAsm(
    arena: std.mem.Allocator,
    insts: *std.ArrayList(mir.Inst),
    v: *const Value,
    map: []const u32,
    extra_vregs: []const u32,
    config: *const LowerConfig,
) Error!void {
    const info = v.extra.asm_;
    const operands = try mapOperands(arena, v.operands, map);
    const types: []const *const ir.Type = if (v.ty.isTuple()) v.ty.elems else &.{v.ty};

    if (info.isBlank()) {
        for (info.outputs, 0..) |_, output| {
            const dst: mir.VReg = if (output == 0) try vregOf(map, v) else @intCast(extra_vregs[v.id] + output - 1);
            const ty = mirTypeOf(types[output], config) orelse return error.Unsupported;
            var copy = mir.Inst{ .op = .const_int, .dst = dst, .ty = ty, .source_loc = v.source_loc };
            if (info.inputTiedTo(output)) |input| {
                copy.op = .mov;
                copy.operands = try arena.dupe(mir.VReg, &.{operands[input]});
            } else if (ty.isFloat() or ty.isWide()) {
                return error.Unsupported;
            }
            try insts.append(arena, copy);
        }
        return;
    }

    if (!config.inline_asm) return error.Unsupported;
    var first = mir.Inst{ .op = .asm_, .operands = operands, .extra = .{ .asm_ = info }, .source_loc = v.source_loc };
    if (info.outputs.len != 0) {
        first.dst = try vregOf(map, v);
        first.ty = mirTypeOf(types[0], config) orelse return error.Unsupported;
    }
    try insts.append(arena, first);

    for (1..@max(info.outputs.len, 1)) |output| {
        try insts.append(arena, .{
            .op = .asm_result,
            .dst = @intCast(extra_vregs[v.id] + output - 1),
            .ty = mirTypeOf(types[output], config) orelse return error.Unsupported,
            .extra = .{ .asm_ = info },
            .imm = @intCast(output),
            .source_loc = v.source_loc,
        });
    }
}

fn argPlaces(arena: std.mem.Allocator, args_abi: []const ir.ArgAbi) Error![]const ir.ArgPlace {
    const places = try arena.alloc(ir.ArgPlace, args_abi.len);
    for (args_abi, places) |abi, *place| {
        place.* = abi.place;
    }
    return places;
}

fn addExtraVReg(
    arena: std.mem.Allocator,
    infos: *std.ArrayList(mir.VRegInfo),
    ty: mir.MirType,
    def_block: ?u32,
) Error!mir.VReg {
    if (infos.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;
    const vreg: mir.VReg = @intCast(infos.items.len);
    try infos.append(arena, .{
        .ty = ty,
        .def_block = def_block,
        .param = .none,
    });
    return vreg;
}

fn mapOperands(arena: std.mem.Allocator, values: []const *Value, map: []const u32) Error![]mir.VReg {
    const out = try arena.alloc(mir.VReg, values.len);
    for (values, 0..) |value, i| {
        out[i] = try vregOf(map, value);
    }
    return out;
}

fn lowerEdge(arena: std.mem.Allocator, edge: ir.Edge, map: []const u32, block_map: []const u32) Error!mir.Edge {
    if (edge.block.id >= block_map.len) return error.InvalidBlock;
    const target = block_map[edge.block.id];
    if (target == no_block) return error.InvalidBlock;
    const args = try arena.alloc(mir.VReg, edge.args.len);
    for (edge.args, 0..) |maybe_arg, i| {
        const arg = maybe_arg orelse return error.InvalidEdgeArg;
        args[i] = try vregOf(map, arg);
    }
    return .{ .target = target, .args = args };
}

fn lowerInst(
    arena: std.mem.Allocator,
    v: *const Value,
    map: []const u32,
    block_map: []const u32,
    config: *const LowerConfig,
    strategy: ?*const ir.gc.Strategy,
) Error!mir.Inst {
    const ty = if (v.ty.isTuple()) blk: {
        if (v.op != .call or v.ty.elems.len == 0) return error.Unsupported;
        break :blk mirTypeOf(v.ty.elems[0], config) orelse return error.Unsupported;
    } else mirTypeOf(v.ty, config) orelse return error.Unsupported;
    var dst: ?mir.VReg = null;
    if (!v.ty.isVoid()) {
        dst = try vregOf(map, v);
    }

    if ((v.op == .sext or v.op == .bitcast) and validate.foldedCompare(v.operands[0], config)) {
        const compare = v.operands[0];
        const operands = if (v.op == .sext) compare.operands else compare.operands[1..];
        return .{
            .op = if (v.op == .sext) .icmp else .bitcast,
            .dst = dst,
            .ty = ty,
            .operands = try mapOperands(arena, operands, map),
            .extra = if (v.op == .sext) .{ .cmp = compare.extra.cmp } else .none,
            .source_loc = v.source_loc,
        };
    }

    if (mirOpFor(v.op)) |mir_op| {
        const operands = try mapOperands(arena, v.operands, map);
        var extra: mir.Extra = .none;
        switch (v.op) {
            .icmp, .fcmp => {
                const pred = switch (v.extra) {
                    .cmp => |p| p,
                    else => return error.Unsupported,
                };
                extra = .{ .cmp = pred };
            },
            .prefetch => extra = .{ .prefetch = switch (v.extra) {
                .prefetch => |p| p,
                else => return error.Unsupported,
            } },
            else => {},
        }
        return .{
            .op = mir_op,
            .dst = dst,
            .ty = ty,
            .operands = operands,
            .extra = extra,
            .source_loc = v.source_loc,
        };
    }

    switch (v.op) {
        .splat => {
            const operands = try mapOperands(arena, v.operands, map);
            return .{
                .op = .splat,
                .dst = dst,
                .ty = ty,
                .operands = operands,
                .source_loc = v.source_loc,
            };
        },
        .extract => {
            const lane = switch (v.extra) {
                .extract_index => |index| index,
                else => return error.Unsupported,
            };
            const operands = try mapOperands(arena, v.operands, map);
            return .{
                .op = .extract,
                .dst = dst,
                .ty = ty,
                .operands = operands,
                .imm = lane,
                .source_loc = v.source_loc,
            };
        },
        .insert => {
            const lane = switch (v.extra) {
                .insert_lane => |index| index,
                else => return error.Unsupported,
            };
            const operands = try mapOperands(arena, v.operands, map);
            return .{
                .op = .insert,
                .dst = dst,
                .ty = ty,
                .operands = operands,
                .imm = lane,
                .source_loc = v.source_loc,
            };
        },
        .vector_op => {
            const operands = try mapOperands(arena, v.operands, map);
            const extra: mir.Extra = switch (v.extra) {
                .vector => |info| .{ .vector = info },
                else => return error.Unsupported,
            };
            return .{
                .op = .vector_op,
                .dst = dst,
                .ty = ty,
                .operands = operands,
                .extra = extra,
                .source_loc = v.source_loc,
            };
        },
        .shuffle => {
            const mask = switch (v.extra) {
                .shuffle => |indices| indices,
                else => return error.Unsupported,
            };
            const operands = try mapOperands(arena, v.operands, map);
            return .{
                .op = .shuffle,
                .dst = dst,
                .ty = ty,
                .operands = operands,
                .extra = .{ .shuffle = try arena.dupe(u32, mask) },
                .source_loc = v.source_loc,
            };
        },
        .const_int => {
            if (!v.ty.isInt()) return error.Unsupported;
            const bytes = switch (v.extra) {
                .int_const => |b| b,
                else => return error.Unsupported,
            };
            const raw = ir.intConstToU64(bytes) orelse return error.Unsupported;
            const bits = v.ty.bits;
            const masked: u64 = if (bits == 64) raw else raw & ((@as(u64, 1) << @intCast(bits)) - 1);
            return .{ .op = .const_int, .dst = dst, .ty = ty, .imm = masked, .source_loc = v.source_loc };
        },
        .const_float => {
            const raw = switch (v.extra) {
                .float_const => |bits| bits,
                else => return error.Unsupported,
            };
            const value: u64 = if (v.ty.bits == 32) @as(u32, @truncate(raw)) else raw;
            return .{ .op = .const_float, .dst = dst, .ty = ty, .imm = value, .source_loc = v.source_loc };
        },
        .const_null => {
            return .{ .op = .const_null, .dst = dst, .ty = ty, .imm = 0, .source_loc = v.source_loc };
        },
        .alloca => {
            const info = switch (v.extra) {
                .alloca => |a| a,
                else => return error.Unsupported,
            };
            if (info.elem_ty.isVoid() or !typeSupported(info.elem_ty, config)) return error.Unsupported;
            if (info.alignment == 0 or !std.math.isPowerOfTwo(info.alignment) or info.alignment > config.max_alloca_alignment) {
                return error.Unsupported;
            }
            const elem_size = info.elem_ty.sizeBytes();
            if (v.operands.len == 1 and v.operands[0].op != .const_int) {
                if (v.operands[0].ty.bits != 64 or elem_size == 0) return error.Unsupported;
                return .{
                    .op = .alloca_dynamic,
                    .dst = dst,
                    .ty = ty,
                    .operands = try mapOperands(arena, v.operands, map),
                    .extra = .{ .alloca = .{ .alignment = info.alignment, .bytes = elem_size } },
                    .source_loc = v.source_loc,
                };
            }
            var count: u64 = 1;
            if (v.operands.len == 1) {
                const count_value = v.operands[0];
                if (count_value.op != .const_int) return error.Unsupported;
                if (!scalarTypeSupported(count_value.ty, config) or count_value.ty.bits > 64) return error.Unsupported;
                const bytes = switch (count_value.extra) {
                    .int_const => |b| b,
                    else => return error.Unsupported,
                };
                const raw = ir.intConstToU64(bytes) orelse return error.Unsupported;
                if (raw > std.math.maxInt(u32)) return error.Unsupported;
                count = raw;
            } else if (v.operands.len != 0) {
                return error.Unsupported;
            }
            const total = std.math.mul(u64, elem_size, count) catch return error.OutputTooLarge;
            const bytes = @max(total, 1);
            return .{
                .op = .alloca,
                .dst = dst,
                .ty = ty,
                .extra = .{ .alloca = .{ .alignment = info.alignment, .bytes = bytes } },
                .source_loc = v.source_loc,
            };
        },
        .load, .store => {
            const operands = try mapOperands(arena, v.operands, map);
            return .{
                .op = if (v.op == .load) .load else .store,
                .dst = dst,
                .ty = ty,
                .operands = operands,
                .source_loc = v.source_loc,
            };
        },
        .call => {
            const info = switch (v.extra) {
                .call => |c| c,
                else => return error.Unsupported,
            };
            switch (info.cc) {
                .c => {},
                .custom => if (!config.custom_conventions) return error.Unsupported,
                .win64 => if (!config.win64_convention) return error.Unsupported,
                else => return error.Unsupported,
            }
            if (info.tail and !config.tail_calls) return error.Unsupported;
            const arg_values: []const *Value = switch (info.callee) {
                .indirect => blk: {
                    if (v.operands.len == 0) return error.Unsupported;
                    break :blk v.operands[1..];
                },
                .function => v.operands,
                .symbol => |name| blk: {
                    if (name.len == 0) return error.Unsupported;
                    break :blk v.operands;
                },
            };
            const operands = try mapOperands(arena, arg_values, map);
            const target: mir.CallTarget = switch (info.callee) {
                .indirect => .{ .indirect = try vregOf(map, v.operands[0]) },
                .function => |callee| .{ .symbol = callee.name },
                .symbol => |name| .{ .symbol = name },
            };
            return .{
                .op = .call,
                .dst = dst,
                .ty = ty,
                .operands = operands,
                .extra = .{ .call = target },
                .arg_places = try argPlaces(arena, info.args_abi),
                .tail = info.tail,
                .nogc = info.nogc,
                .variadic_call = info.named_args != null or (info.callee == .function and info.callee.function.variadic),
                .call_cc = info.cc,
                .source_loc = v.source_loc,
            };
        },
        .global_addr => {
            const global = switch (v.extra) {
                .global => |g| g,
                else => return error.Unsupported,
            };
            if (global.name.len == 0) return error.Unsupported;
            return .{
                .op = .global_addr,
                .dst = dst,
                .ty = ty,
                .extra = symbolAddress(global, config.pic),
                .source_loc = v.source_loc,
            };
        },
        .br => {
            const edge = switch (v.extra) {
                .br => |e| e,
                else => return error.Unsupported,
            };
            return .{
                .op = .br,
                .ty = ty,
                .extra = .{ .edge = try lowerEdge(arena, edge, map, block_map) },
                .source_loc = v.source_loc,
            };
        },
        .brif => {
            const info = switch (v.extra) {
                .brif => |b| b,
                else => return error.Unsupported,
            };
            const operands = try mapOperands(arena, v.operands, map);
            return .{
                .op = .brif,
                .ty = ty,
                .operands = operands,
                .extra = .{ .brif = .{
                    .then_edge = try lowerEdge(arena, info.then_edge, map, block_map),
                    .else_edge = try lowerEdge(arena, info.else_edge, map, block_map),
                } },
                .source_loc = v.source_loc,
            };
        },
        .ret => {
            const operands = try mapOperands(arena, v.operands, map);
            return .{
                .op = .ret,
                .ty = ty,
                .operands = operands,
                .source_loc = v.source_loc,
            };
        },
        .unreachable_ => {
            return .{ .op = .unreachable_, .ty = ty, .source_loc = v.source_loc };
        },
        .trap => {
            return .{ .op = .unreachable_, .ty = ty, .trap_code = v.trap_code, .source_loc = v.source_loc };
        },
        .check_bounds => {
            const operands = try mapOperands(arena, v.operands, map);
            return .{
                .op = .check_bounds,
                .ty = ty,
                .operands = operands,
                .trap_code = v.trap_code,
                .source_loc = v.source_loc,
            };
        },
        .gc_load_ref => {
            const operands = try mapOperands(arena, v.operands, map);
            const hooks = if (strategy) |active| active.load else null;
            return .{
                .op = if (hooks == null) .load else .gc_load_ref,
                .dst = dst,
                .ty = ty,
                .operands = operands,
                .source_loc = v.source_loc,
            };
        },
        .gc_store_ref => {
            const operands = try mapOperands(arena, v.operands, map);
            const hooks = if (strategy) |active| active.store else null;
            return .{
                .op = if (hooks == null) .store else .gc_store_ref,
                .dst = dst,
                .ty = ty,
                .operands = operands,
                .source_loc = v.source_loc,
            };
        },
        .safepoint_poll => {
            const active = strategy orelse return error.Unsupported;
            return .{
                .op = .call,
                .ty = ty,
                .extra = .{ .call = .{ .symbol = active.poll orelse return error.Unsupported } },
                .source_loc = v.source_loc,
            };
        },
        .atomic_load => {
            const info = switch (v.extra) {
                .atomic => |a| a,
                else => return error.Unsupported,
            };
            const operands = try mapOperands(arena, v.operands, map);
            return .{
                .op = .atomic_load,
                .dst = dst,
                .ty = ty,
                .operands = operands,
                .extra = .{ .atomic = .{
                    .ordering = info.ordering,
                    .failure_ordering = info.failure_ordering,
                    .rmw_op = info.rmw_op,
                } },
                .source_loc = v.source_loc,
            };
        },
        .atomic_store => {
            const info = switch (v.extra) {
                .atomic => |a| a,
                else => return error.Unsupported,
            };
            const operands = try mapOperands(arena, v.operands, map);
            return .{
                .op = .atomic_store,
                .ty = ty,
                .operands = operands,
                .extra = .{ .atomic = .{
                    .ordering = info.ordering,
                    .failure_ordering = info.failure_ordering,
                    .rmw_op = info.rmw_op,
                } },
                .source_loc = v.source_loc,
            };
        },
        .atomic_rmw => {
            const info = switch (v.extra) {
                .atomic => |a| a,
                else => return error.Unsupported,
            };
            const operands = try mapOperands(arena, v.operands, map);
            return .{
                .op = .atomic_rmw,
                .dst = dst,
                .ty = ty,
                .operands = operands,
                .extra = .{ .atomic = .{
                    .ordering = info.ordering,
                    .failure_ordering = info.failure_ordering,
                    .rmw_op = info.rmw_op,
                } },
                .source_loc = v.source_loc,
            };
        },
        .atomic_cmpxchg => {
            const info = switch (v.extra) {
                .atomic => |a| a,
                else => return error.Unsupported,
            };
            const operands = try mapOperands(arena, v.operands, map);
            return .{
                .op = .atomic_cmpxchg,
                .dst = dst,
                .ty = ty,
                .operands = operands,
                .extra = .{ .atomic = .{
                    .ordering = info.ordering,
                    .failure_ordering = info.failure_ordering,
                    .rmw_op = info.rmw_op,
                } },
                .source_loc = v.source_loc,
            };
        },
        .fence => {
            const ordering = switch (v.extra) {
                .fence => |o| o,
                else => return error.Unsupported,
            };
            return .{
                .op = .fence,
                .ty = ty,
                .extra = .{ .atomic = .{ .ordering = ordering } },
                .source_loc = v.source_loc,
            };
        },
        else => return error.Unsupported,
    }
}
