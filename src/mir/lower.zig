const std = @import("std");
const ir = @import("../ir/ir.zig");
const mir = @import("mir.zig");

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

pub const LowerConfig = struct {
    max_int_args: usize,
    max_float_args: usize,
    int_widths: []const u16 = &.{ 1, 8, 16, 32, 64 },
    float_widths: []const u16 = &.{ 32, 64 },
    max_alloca_alignment: u32 = 16,
};

const no_vreg = mir.no_vreg;
const no_block: u32 = std.math.maxInt(u32);

fn widthSupported(widths: []const u16, bits: u16) bool {
    for (widths) |width| {
        if (width == bits) return true;
    }
    return false;
}

fn mirTypeOf(ty: *const Type, config: *const LowerConfig) ?mir.MirType {
    return switch (ty.kind) {
        .void => mir.MirType{ .kind = .void, .bits = 0 },
        .int => if (widthSupported(config.int_widths, ty.bits))
            mir.MirType{ .kind = .int, .bits = ty.bits }
        else
            null,
        .float => if (widthSupported(config.float_widths, ty.bits))
            mir.MirType{ .kind = .float, .bits = ty.bits }
        else
            null,
        .ptr => mir.MirType{ .kind = .ptr, .bits = 64 },
        .ref => mir.MirType{ .kind = .ref, .bits = 64 },
        else => null,
    };
}

fn scalarTypeSupported(ty: *const Type, config: *const LowerConfig) bool {
    const mt = mirTypeOf(ty, config) orelse return false;
    return mt.kind != .void;
}

fn callArgsSupported(args: []const *Value, config: *const LowerConfig) bool {
    var int_count: usize = 0;
    var float_count: usize = 0;
    for (args) |arg| {
        const mt = mirTypeOf(arg.ty, config) orelse return false;
        switch (mt.kind) {
            .float => {
                float_count += 1;
                if (float_count > config.max_float_args) return false;
            },
            .int, .ptr, .ref => {
                int_count += 1;
                if (int_count > config.max_int_args) return false;
            },
            else => return false,
        }
    }
    return true;
}

fn valueSupported(v: *const Value, config: *const LowerConfig) bool {
    if (mirTypeOf(v.ty, config) == null) return false;
    if (v.secret or v.frame_state.len != 0) return false;

    switch (v.op) {
        .param => {
            return scalarTypeSupported(v.ty, config);
        },
        .const_int => {
            if (!v.ty.isInt()) return false;
            const bytes = switch (v.extra) {
                .int_const => |b| b,
                else => return false,
            };
            return ir.intConstToU64(bytes) != null;
        },
        .const_float => {
            if (v.ty.kind != .float or (v.ty.bits != 32 and v.ty.bits != 64)) return false;
            return v.extra == .float_const;
        },
        .const_null => {
            return v.ty.kind == .ptr;
        },
        .add,
        .sub,
        .mul,
        .udiv,
        .sdiv,
        .urem,
        .srem,
        .and_,
        .or_,
        .xor,
        .shl,
        .lshr,
        .ashr,
        .udiv_safe,
        .sdiv_safe,
        .urem_safe,
        .srem_safe,
        => {
            return v.operands.len == 2 and v.ty.isInt() and v.ty.eql(v.operands[0].ty) and v.ty.eql(v.operands[1].ty);
        },
        .fadd, .fsub, .fmul, .fdiv => {
            return v.operands.len == 2 and v.ty.kind == .float and v.ty.eql(v.operands[0].ty) and v.ty.eql(v.operands[1].ty);
        },
        .fneg, .fabs => {
            return v.operands.len == 1 and v.ty.kind == .float and v.ty.eql(v.operands[0].ty);
        },
        .icmp => {
            if (v.operands.len != 2 or !v.ty.isInt() or v.ty.bits != 1) return false;
            if (v.extra != .cmp) return false;
            if (!v.operands[0].ty.eql(v.operands[1].ty)) return false;
            return v.operands[0].ty.isInt() or v.operands[0].ty.isPointer();
        },
        .fcmp => {
            if (v.operands.len != 2 or !v.ty.isInt() or v.ty.bits != 1) return false;
            if (v.extra != .cmp) return false;
            return v.operands[0].ty.kind == .float and v.operands[0].ty.eql(v.operands[1].ty);
        },
        .sext, .zext, .trunc => {
            if (v.operands.len != 1) return false;
            return v.ty.isInt() and v.operands[0].ty.isInt();
        },
        .bitcast => {
            if (v.operands.len != 1) return false;
            if (!scalarTypeSupported(v.ty, config) or !scalarTypeSupported(v.operands[0].ty, config)) return false;
            const bits = v.ty.totalBits();
            if (bits == 0 or bits > 64) return false;
            return bits == v.operands[0].ty.totalBits();
        },
        .sitofp, .uitofp => {
            if (v.operands.len != 1) return false;
            return v.operands[0].ty.isInt() and v.ty.kind == .float;
        },
        .fptosi, .fptoui => {
            if (v.operands.len != 1) return false;
            return v.operands[0].ty.kind == .float and v.ty.isInt();
        },
        .fpext, .fptrunc => {
            if (v.operands.len != 1) return false;
            return v.operands[0].ty.kind == .float and v.ty.kind == .float;
        },
        .select => {
            if (v.operands.len != 3) return false;
            if (!scalarTypeSupported(v.ty, config)) return false;
            if (!v.ty.eql(v.operands[1].ty) or !v.ty.eql(v.operands[2].ty)) return false;
            return v.operands[0].ty.isInt() and v.operands[0].ty.bits == 1;
        },
        .freeze => {
            if (v.operands.len != 1) return false;
            return scalarTypeSupported(v.ty, config) and v.ty.eql(v.operands[0].ty);
        },
        .ptradd => {
            if (v.operands.len != 2) return false;
            if (!v.ty.isPointer() or !v.operands[0].ty.eql(v.ty)) return false;
            return v.operands[1].ty.isInt();
        },
        .alloca => {
            if (v.ty.kind != .ptr or v.extra != .alloca) return false;
            const info = v.extra.alloca;
            if (info.elem_ty.isVoid() or !scalarTypeSupported(info.elem_ty, config)) return false;
            if (info.alignment == 0 or !std.math.isPowerOfTwo(info.alignment) or info.alignment > config.max_alloca_alignment) return false;
            if (v.operands.len == 0) return true;
            if (v.operands.len != 1) return false;
            const count = v.operands[0];
            if (count.op != .const_int) return false;
            if (!scalarTypeSupported(count.ty, config) or count.ty.bits > 64) return false;
            const bytes = switch (count.extra) {
                .int_const => |b| b,
                else => return false,
            };
            const raw = ir.intConstToU64(bytes) orelse return false;
            if (raw > std.math.maxInt(u32)) return false;
            const elem_size = info.elem_ty.sizeBytes();
            _ = std.math.mul(u64, elem_size, raw) catch return false;
            return true;
        },
        .load => {
            if (v.operands.len != 1) return false;
            if (!scalarTypeSupported(v.ty, config)) return false;
            if (!v.operands[0].ty.isPointer()) return false;
            return v.extra == .memory;
        },
        .store => {
            if (v.operands.len != 2 or !v.ty.isVoid()) return false;
            if (!v.operands[0].ty.isPointer()) return false;
            if (!scalarTypeSupported(v.operands[1].ty, config)) return false;
            return v.extra == .memory;
        },
        .call => {
            if (v.extra != .call) return false;
            const info = v.extra.call;
            switch (info.cc) {
                .c => {},
                else => return false,
            }
            if (info.tail) return false;
            if (mirTypeOf(v.ty, config) == null) return false;
            if (!v.ty.isVoid() and !scalarTypeSupported(v.ty, config)) return false;
            const args: []const *Value = switch (info.callee) {
                .indirect => blk: {
                    if (v.operands.len == 0) return false;
                    if (!v.operands[0].ty.isPointer()) return false;
                    break :blk v.operands[1..];
                },
                .function => v.operands,
                .symbol => |name| blk: {
                    if (name.len == 0) return false;
                    break :blk v.operands;
                },
            };
            return callArgsSupported(args, config);
        },
        .global_addr => {
            if (v.ty.kind != .ptr or v.operands.len != 0) return false;
            if (v.extra != .global) return false;
            return v.extra.global.name.len != 0;
        },
        .br => {
            if (v.operands.len != 0 or !v.ty.isVoid()) return false;
            if (v.extra != .br) return false;
            return edgeSupported(v.extra.br);
        },
        .brif => {
            if (v.operands.len != 1 or !v.ty.isVoid()) return false;
            if (!v.operands[0].ty.isInt() or v.operands[0].ty.bits != 1) return false;
            if (v.extra != .brif) return false;
            return edgeSupported(v.extra.brif.then_edge) and edgeSupported(v.extra.brif.else_edge);
        },
        .ret => {
            if (!v.ty.isVoid()) return false;
            if (v.operands.len == 0) return true;
            if (v.operands.len != 1) return false;
            return scalarTypeSupported(v.operands[0].ty, config);
        },
        .unreachable_ => {
            return v.operands.len == 0 and v.ty.isVoid();
        },
        else => return false,
    }
}

fn edgeSupported(edge: ir.Edge) bool {
    for (edge.args) |arg| {
        if (arg == null) return false;
    }
    return true;
}

pub fn supports(func: *const Function, config: *const LowerConfig) bool {
    switch (func.cc) {
        .c => {},
        else => return false,
    }
    if (mirTypeOf(func.ret_type, config) == null) return false;
    if (func.entry == null) return false;
    if (func.next_block_id == 0) return false;

    var int_params: usize = 0;
    var float_params: usize = 0;
    for (func.params.items) |param| {
        if (param.op != .param or param.block != null) return false;
        if (!scalarTypeSupported(param.ty, config)) return false;
        switch (param.ty.kind) {
            .float => {
                float_params += 1;
                if (float_params > config.max_float_args) return false;
            },
            .int, .ptr, .ref => {
                int_params += 1;
                if (int_params > config.max_int_args) return false;
            },
            else => return false,
        }
    }

    for (func.blocks.items) |block| {
        if (block.id >= func.next_block_id) return false;
    }

    for (func.values.items) |v| {
        if (!valueSupported(v, config)) return false;
    }

    return true;
}

fn vregOf(map: []const u32, value: *const Value) Error!mir.VReg {
    if (value.id >= map.len) return error.Unsupported;
    const vreg = map[value.id];
    if (vreg == no_vreg) return error.Unsupported;
    return vreg;
}

fn mirOpFor(op: ir.Op) ?mir.Op {
    return switch (op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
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
        else => null,
    };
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
            const ty = mirTypeOf(v.ty, config) orelse return error.Unsupported;
            _ = try addVReg(arena, &vreg_infos, map, v, ty, @intCast(block_index), .none);
        }
    }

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
            const inst = try lowerInst(arena, v, map, block_map, config);
            try insts.append(arena, inst);
        }

        mir_blocks[block_index] = .{
            .params = params,
            .insts = try arena.dupe(mir.Inst, insts.items),
        };
    }

    const out = try arena.create(mir.Function);
    out.* = .{
        .name = func.name,
        .ret_ty = mirTypeOf(func.ret_type, config) orelse return error.Unsupported,
        .params = mir_params,
        .entry = entry_index,
        .blocks = mir_blocks,
        .vregs = try arena.dupe(mir.VRegInfo, vreg_infos.items),
        .value_vregs = map,
    };
    return out;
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
) Error!mir.Inst {
    const ty = mirTypeOf(v.ty, config) orelse return error.Unsupported;
    var dst: ?mir.VReg = null;
    if (!v.ty.isVoid()) {
        dst = try vregOf(map, v);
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
            if (info.elem_ty.isVoid() or !scalarTypeSupported(info.elem_ty, config)) return error.Unsupported;
            if (info.alignment == 0 or !std.math.isPowerOfTwo(info.alignment) or info.alignment > config.max_alloca_alignment) {
                return error.Unsupported;
            }
            const elem_size = info.elem_ty.sizeBytes();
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
                else => return error.Unsupported,
            }
            if (info.tail) return error.Unsupported;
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
                .extra = .{ .symbol = global.name },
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
        else => return error.Unsupported,
    }
}
