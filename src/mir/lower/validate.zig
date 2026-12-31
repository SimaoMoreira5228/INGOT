const std = @import("std");
const ir = @import("../../ir/mod.zig");
const mir = @import("../mod.zig");

const Type = ir.Type;
const Value = ir.Value;
const Function = ir.Function;

pub const VectorGate = struct {
    type_supported: *const fn (ty: *const Type) bool,
    op_supported: *const fn (op: ir.Op, ty: *const Type) bool,
};

pub const LowerConfig = struct {
    pic: bool = false,
    max_int_results: usize = 2,
    max_float_results: usize = 2,
    int_widths: []const u16 = &.{ 1, 8, 16, 32, 64 },
    float_widths: []const u16 = &.{ 32, 64 },
    max_alloca_alignment: u32 = 16,
    vector_gate: ?VectorGate = null,
    custom_conventions: bool = false,
    inline_asm: bool = false,
    win64_convention: bool = false,
    c_vectors: bool = false,
    x87: bool = false,
    vector_compare: bool = false,
    vector_bits: u16 = 128,
    vector_ops: bool = false,
    overflow_flags: bool = false,
    tail_calls: bool = false,
};

const no_vreg = mir.no_vreg;
const no_block: u32 = std.math.maxInt(u32);

pub fn widthSupported(widths: []const u16, bits: u16) bool {
    for (widths) |width| {
        if (width == bits) return true;
    }
    return false;
}

pub fn mirTypeOf(ty: *const Type, config: *const LowerConfig) ?mir.MirType {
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
        .x87 => if (config.x87) mir.MirType{ .kind = .x87, .bits = 80 } else null,
        .vector => blk: {
            const gate = config.vector_gate orelse break :blk null;
            if (ty.scalable or ty.lanes == 0 or ty.lanes > std.math.maxInt(u16)) break :blk null;
            const elem = ty.elem orelse break :blk null;
            if (elem.kind != .int and elem.kind != .float) break :blk null;
            if (elem.bits == 0 or elem.bits > std.math.maxInt(u16)) break :blk null;
            if (!gate.type_supported(ty)) break :blk null;
            const elem_kind: mir.TypeKind = if (elem.kind == .float) .float else .int;
            break :blk mir.MirType{
                .kind = .vector,
                .bits = elem.bits,
                .lanes = @intCast(ty.lanes),
                .elem_kind = elem_kind,
            };
        },
        else => null,
    };
}

pub fn scalarTypeSupported(ty: *const Type, config: *const LowerConfig) bool {
    const mt = mirTypeOf(ty, config) orelse return false;
    return mt.kind == .int or mt.kind == .float or mt.kind == .ptr or mt.kind == .ref;
}

pub fn typeSupported(ty: *const Type, config: *const LowerConfig) bool {
    const mt = mirTypeOf(ty, config) orelse return false;
    return mt.kind != .void;
}

pub fn vectorElemSupported(ty: *const Type, config: *const LowerConfig, expect_float: bool) bool {
    const mt = mirTypeOf(ty, config) orelse return false;
    if (mt.kind != .vector) return false;
    return (mt.elem_kind == .float) == expect_float;
}

fn x87Supported(ty: *const Type, config: *const LowerConfig) bool {
    return ty.isX87() and config.x87;
}

fn customArgsSupported(args: []const *Value, config: *const LowerConfig) bool {
    for (args) |arg| {
        if (!scalarTypeSupported(arg.ty, config)) return false;
    }
    return true;
}

const max_scalar_args = 256;

pub fn resultsFit(elems: []const *const Type, config: *const LowerConfig) bool {
    var ints: usize = 0;
    var floats: usize = 0;
    for (elems) |elem| {
        if (elem.isFloat() or elem.isVector()) floats += 1 else ints += 1;
    }
    return elems.len > 0 and ints <= config.max_int_results and floats <= config.max_float_results;
}

fn tupleElemSupported(ty: *const Type, cc: ir.CallingConvention, config: *const LowerConfig) bool {
    return cVector(ty, cc, config) or scalarTypeSupported(ty, config);
}

pub fn callArgsSupported(args: []const *Value, config: *const LowerConfig) bool {
    if (args.len > max_scalar_args) return false;
    for (args) |arg| {
        const mt = mirTypeOf(arg.ty, config) orelse return false;
        switch (mt.kind) {
            .float, .int, .ptr, .ref => {},
            .vector => if (!config.c_vectors) return false,
            .x87 => {},
            else => return false,
        }
    }
    return true;
}

fn cVector(ty: *const Type, cc: ir.CallingConvention, config: *const LowerConfig) bool {
    if (cc != .c or !config.c_vectors) return false;
    const mt = mirTypeOf(ty, config) orelse return false;
    if (mt.kind != .vector) return false;
    const bits = ty.totalBits();
    return bits == 64 or bits == 128 or bits == config.vector_bits;
}

pub fn foldedCompare(v: *const ir.Value, config: *const LowerConfig) bool {
    if (!config.vector_compare or v.op != .icmp or !v.ty.isVector() or v.extra != .cmp) return false;
    const operand = v.operands[0].ty;
    const elem = operand.elem orelse return false;
    // NOTE: 64-bit lane comparisons need AVX2.
    const widest: u16 = if (config.vector_bits == 256) 64 else 32;
    if (!elem.isInt() or elem.bits < 8 or elem.bits > widest or !std.math.isPowerOfTwo(elem.bits)) return false;
    const bits = operand.totalBits();
    if ((bits != 128 and bits != config.vector_bits) or !vectorElemSupported(operand, config, false)) return false;
    return v.extra.cmp == .eq or v.extra.cmp == .sgt;
}

fn vectorOpSupported(op: ir.Op, ty: *const Type, config: *const LowerConfig) bool {
    const gate = config.vector_gate orelse return false;
    return gate.op_supported(op, ty);
}

pub fn isOverflowOp(op: ir.Op) bool {
    return switch (op) {
        .add_ovf_s,
        .add_ovf_u,
        .sub_ovf_s,
        .sub_ovf_u,
        .mul_ovf_s,
        .mul_ovf_u,
        => true,
        else => false,
    };
}

fn overflowSupported(v: *const Value, config: *const LowerConfig) bool {
    if (!config.overflow_flags or !isOverflowOp(v.op)) return false;
    if (v.operands.len != 2 or v.ty.elems.len != 2) return false;
    const result = v.ty.elems[0];
    const flag = v.ty.elems[1];
    if (!result.isInt() or (result.bits != 32 and result.bits != 64)) return false;
    if (!flag.isInt() or flag.bits != 1) return false;
    return result.eql(v.operands[0].ty) and result.eql(v.operands[1].ty);
}

pub fn valueSupported(v: *const Value, config: *const LowerConfig) bool {
    if (v.ty.isTuple() and isOverflowOp(v.op)) return overflowSupported(v, config);
    if (mirTypeOf(v.ty, config) == null and !foldedCompare(v, config)) {
        if (!(v.ty.isTuple() and (v.op == .call or v.op == .asm_))) return false;
    }

    switch (v.op) {
        .va_area => return v.operands.len == 0 and v.ty.isPtr(),
        .stack_save => return v.operands.len == 0 and v.ty.isPtr(),
        .frame_address => return v.operands.len == 0 and v.ty.isPtr(),
        .stack_restore => return v.operands.len == 1 and v.operands[0].ty.isPtr(),
        .prefetch => return v.operands.len == 1 and v.operands[0].ty.isPtr() and v.extra == .prefetch,
        .param => {
            if (scalarTypeSupported(v.ty, config) or x87Supported(v.ty, config)) return true;
            if (v.block == null) return cVector(v.ty, .c, config);
            if (!vectorElemSupported(v.ty, config, false) and !vectorElemSupported(v.ty, config, true)) return false;
            return true;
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
        .and_,
        .or_,
        .xor,
        .shl,
        .lshr,
        .ashr,
        => {
            if (v.operands.len != 2) return false;
            if (!v.ty.eql(v.operands[0].ty) or !v.ty.eql(v.operands[1].ty)) return false;
            if (v.ty.isVector()) return vectorElemSupported(v.ty, config, false) and vectorOpSupported(v.op, v.ty, config);
            return v.ty.isInt();
        },
        .umulh => {
            if (v.operands.len != 2 or !v.ty.isInt() or v.ty.bits != 64) return false;
            return v.ty.eql(v.operands[0].ty) and v.ty.eql(v.operands[1].ty);
        },
        .udiv,
        .sdiv,
        .urem,
        .srem,
        .udiv_safe,
        .sdiv_safe,
        .urem_safe,
        .srem_safe,
        => {
            if (v.ty.isVector()) return vectorElemSupported(v.ty, config, false) and vectorOpSupported(v.op, v.ty, config);
            return v.operands.len == 2 and v.ty.isInt() and v.ty.eql(v.operands[0].ty) and v.ty.eql(v.operands[1].ty);
        },
        .fadd, .fsub, .fmul, .fdiv => {
            if (v.operands.len != 2) return false;
            if (!v.ty.eql(v.operands[0].ty) or !v.ty.eql(v.operands[1].ty)) return false;
            if (v.ty.isVector()) return vectorElemSupported(v.ty, config, true) and vectorOpSupported(v.op, v.ty, config);
            return v.ty.kind == .float or x87Supported(v.ty, config);
        },
        .fneg, .fabs => {
            if (v.operands.len != 1) return false;
            if (!v.ty.eql(v.operands[0].ty)) return false;
            if (v.ty.isVector()) return vectorElemSupported(v.ty, config, true) and vectorOpSupported(v.op, v.ty, config);
            return v.ty.kind == .float or x87Supported(v.ty, config);
        },
        .popcount, .byteswap, .ctz, .clz => {
            if (v.operands.len != 1) return false;
            if (!v.ty.isInt() or !v.ty.eql(v.operands[0].ty)) return false;
            return v.ty.bits == 8 or v.ty.bits == 16 or v.ty.bits == 32 or v.ty.bits == 64;
        },
        .icmp => {
            if (foldedCompare(v, config)) return v.operands.len == 2 and v.operands[0].ty.eql(v.operands[1].ty);
            if (v.operands.len != 2 or !v.ty.isInt() or v.ty.bits != 1) return false;
            if (v.extra != .cmp) return false;
            if (!v.operands[0].ty.eql(v.operands[1].ty)) return false;
            return v.operands[0].ty.isInt() or v.operands[0].ty.isPointer();
        },
        .fcmp => {
            if (v.operands.len != 2 or !v.ty.isInt() or v.ty.bits != 1) return false;
            if (v.extra != .cmp) return false;
            const operand = v.operands[0].ty;
            if (operand.kind != .float and !x87Supported(operand, config)) return false;
            return operand.eql(v.operands[1].ty);
        },
        .sext, .zext, .trunc => {
            if (v.operands.len != 1) return false;
            if (v.op == .sext and foldedCompare(v.operands[0], config)) return v.ty.eql(v.operands[0].operands[0].ty);
            return v.ty.isInt() and v.operands[0].ty.isInt();
        },
        .bitcast => {
            if (v.operands.len != 1) return false;
            if (foldedCompare(v.operands[0], config)) return !v.ty.isVector() and v.ty.isInt();
            if (v.ty.isVector()) {
                const from = v.operands[0].ty;
                if (!from.isVector() or from.totalBits() != v.ty.totalBits()) return false;
                return vectorOpSupported(.bitcast, v.ty, config) and vectorOpSupported(.bitcast, from, config);
            }
            if (!scalarTypeSupported(v.ty, config) or !scalarTypeSupported(v.operands[0].ty, config)) return false;
            const bits = v.ty.totalBits();
            if (bits == 0 or bits > 64) return false;
            return bits == v.operands[0].ty.totalBits();
        },
        .sitofp, .uitofp => {
            if (v.operands.len != 1) return false;
            return v.operands[0].ty.isInt() and (v.ty.kind == .float or x87Supported(v.ty, config));
        },
        .fptosi, .fptoui => {
            if (v.operands.len != 1) return false;
            const from = v.operands[0].ty;
            return (from.kind == .float or x87Supported(from, config)) and v.ty.isInt();
        },
        .fpext, .fptrunc => {
            if (v.operands.len != 1) return false;
            const from = v.operands[0].ty;
            if (x87Supported(from, config)) return v.ty.kind == .float;
            if (x87Supported(v.ty, config)) return from.kind == .float;
            return from.kind == .float and v.ty.kind == .float;
        },
        .splat => {
            if (v.operands.len != 1) return false;
            if (!vectorElemSupported(v.ty, config, false) and !vectorElemSupported(v.ty, config, true)) return false;
            if (!vectorOpSupported(.splat, v.ty, config)) return false;
            if (!scalarTypeSupported(v.operands[0].ty, config)) return false;
            const elem = v.ty.elem orelse return false;
            return v.operands[0].ty.eql(elem);
        },
        .extract => {
            if (v.operands.len != 1) return false;
            const source_ty = v.operands[0].ty;
            const extract_index = switch (v.extra) {
                .extract_index => |index| index,
                else => return false,
            };
            if (source_ty.isTuple()) {
                if (v.operands[0].op != .asm_ and !resultsFit(source_ty.elems, config)) return false;
                if (extract_index >= source_ty.elems.len) return false;
                if (!v.ty.eql(source_ty.elems[extract_index])) return false;
                return tupleElemSupported(v.ty, .c, config);
            }
            if (!source_ty.isVector()) return false;
            if (!vectorElemSupported(source_ty, config, false) and !vectorElemSupported(source_ty, config, true)) return false;
            if (!vectorOpSupported(.extract, source_ty, config)) return false;
            const elem = source_ty.elem orelse return false;
            if (!v.ty.eql(elem)) return false;
            if (!scalarTypeSupported(v.ty, config)) return false;
            return extract_index < source_ty.lanes;
        },
        .insert => {
            if (v.operands.len != 2) return false;
            if (!vectorElemSupported(v.ty, config, false) and !vectorElemSupported(v.ty, config, true)) return false;
            if (!vectorOpSupported(.insert, v.ty, config)) return false;
            if (!v.ty.eql(v.operands[0].ty)) return false;
            const elem = v.ty.elem orelse return false;
            if (!v.operands[1].ty.eql(elem)) return false;
            if (!scalarTypeSupported(v.operands[1].ty, config)) return false;
            const lane = switch (v.extra) {
                .insert_lane => |index| index,
                else => return false,
            };
            return lane < v.ty.lanes;
        },
        .vector_op => {
            if (!config.vector_ops) return false;
            for (v.operands) |operand| {
                if (operand.ty.isVector()) {
                    if (!vectorElemSupported(operand.ty, config, operand.ty.elem.?.isFloat())) return false;
                } else if (!scalarTypeSupported(operand.ty, config)) return false;
            }
            if (v.ty.isVector()) return vectorElemSupported(v.ty, config, v.ty.elem.?.isFloat());
            return scalarTypeSupported(v.ty, config);
        },
        .shuffle => {
            if (v.operands.len != 2) return false;
            if (!vectorElemSupported(v.ty, config, false) and !vectorElemSupported(v.ty, config, true)) return false;
            if (!vectorOpSupported(.shuffle, v.ty, config)) return false;
            const lhs_ty = v.operands[0].ty;
            if (!lhs_ty.isVector()) return false;
            if (!vectorElemSupported(lhs_ty, config, false) and !vectorElemSupported(lhs_ty, config, true)) return false;
            if (!v.operands[1].ty.eql(lhs_ty)) return false;
            const lhs_elem = lhs_ty.elem orelse return false;
            const result_elem = v.ty.elem orelse return false;
            if (!lhs_elem.eql(result_elem)) return false;
            const mask = switch (v.extra) {
                .shuffle => |indices| indices,
                else => return false,
            };
            if (mask.len != v.ty.lanes) return false;
            const source_lanes = @as(u64, lhs_ty.lanes) * 2;
            for (mask) |lane| {
                if (lane >= source_lanes) return false;
            }
            return true;
        },
        .select => {
            if (v.operands.len != 3) return false;
            if (!scalarTypeSupported(v.ty, config) and !x87Supported(v.ty, config)) return false;
            if (!v.ty.eql(v.operands[1].ty) or !v.ty.eql(v.operands[2].ty)) return false;
            return v.operands[0].ty.isInt() and v.operands[0].ty.bits == 1;
        },
        .freeze => {
            if (v.operands.len != 1) return false;
            if (!typeSupported(v.ty, config)) return false;
            if (v.ty.isVector() and !vectorOpSupported(.freeze, v.ty, config)) return false;
            return v.ty.eql(v.operands[0].ty);
        },
        .ptradd => {
            if (v.operands.len != 2) return false;
            if (!v.ty.isPointer() or !v.operands[0].ty.eql(v.ty)) return false;
            return v.operands[1].ty.isInt();
        },
        .ref_derive => {
            if (v.operands.len != 2) return false;
            if (!v.ty.isRef() or !v.operands[0].ty.eql(v.ty)) return false;
            return v.operands[1].ty.isInt() and v.extra == .none;
        },
        .gc_load_ref => {
            if (v.operands.len != 1) return false;
            if (!v.ty.isRef() or !v.operands[0].ty.isPointer()) return false;
            return v.extra == .none;
        },
        .gc_store_ref => {
            if (v.operands.len != 2) return false;
            if (!v.ty.isVoid() or !v.operands[0].ty.isPointer()) return false;
            return v.operands[1].ty.isRef() and v.extra == .none;
        },
        .alloca => {
            if (v.ty.kind != .ptr or v.extra != .alloca) return false;
            const info = v.extra.alloca;
            if (info.elem_ty.isVoid() or !typeSupported(info.elem_ty, config)) return false;
            if (info.alignment == 0 or !std.math.isPowerOfTwo(info.alignment) or info.alignment > config.max_alloca_alignment) return false;
            if (v.operands.len == 0) return true;
            if (v.operands.len != 1) return false;
            const count = v.operands[0];
            if (count.op != .const_int) return count.ty.isInt() and count.ty.bits == 64 and info.elem_ty.sizeBytes() > 0;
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
            if (!typeSupported(v.ty, config)) return false;
            if (v.ty.isVector() and !vectorOpSupported(.load, v.ty, config)) return false;
            if (!v.operands[0].ty.isPointer()) return false;
            return v.extra == .memory;
        },
        .store => {
            if (v.operands.len != 2 or !v.ty.isVoid()) return false;
            if (!v.operands[0].ty.isPointer()) return false;
            if (!typeSupported(v.operands[1].ty, config)) return false;
            if (v.operands[1].ty.isVector() and !vectorOpSupported(.store, v.operands[1].ty, config)) return false;
            return v.extra == .memory;
        },
        .call => {
            if (v.extra != .call) return false;
            const info = v.extra.call;
            switch (info.cc) {
                .c => {},
                .custom => if (!config.custom_conventions) return false,
                .win64 => if (!config.win64_convention) return false,
                else => return false,
            }
            if (info.tail and !config.tail_calls) return false;
            if (v.ty.isTuple()) {
                if (!resultsFit(v.ty.elems, config)) return false;
                for (v.ty.elems) |elem| {
                    if (!tupleElemSupported(elem, info.cc, config)) return false;
                }
            } else {
                if (mirTypeOf(v.ty, config) == null) return false;
                const vector_result = v.ty.isVector() and
                    (info.cc == .win64 or (info.cc == .c and config.c_vectors));
                const x87_result = info.cc == .c and x87Supported(v.ty, config);
                if (!v.ty.isVoid() and !vector_result and !x87_result and !scalarTypeSupported(v.ty, config)) return false;
            }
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
            if (info.cc.hasRegisterAssignment()) return customArgsSupported(args, config);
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
            if (v.operands.len > config.max_int_results + config.max_float_results) return false;
            for (v.operands) |operand| {
                if (operand.ty.isVector() or x87Supported(operand.ty, config)) continue;
                if (!scalarTypeSupported(operand.ty, config)) return false;
            }
            return true;
        },
        .unreachable_ => {
            return v.operands.len == 0 and v.ty.isVoid();
        },
        .trap => {
            return v.operands.len == 0 and v.ty.isVoid();
        },
        .check_bounds => {
            if (v.operands.len != 2 or !v.ty.isVoid()) return false;
            if (!v.operands[0].ty.isInt() or !v.operands[1].ty.isInt()) return false;
            if (!v.operands[0].ty.eql(v.operands[1].ty)) return false;
            return scalarTypeSupported(v.operands[0].ty, config);
        },
        .safepoint_poll => {
            return v.operands.len == 0 and v.ty.isVoid() and v.extra == .none;
        },
        .atomic_load => {
            if (v.operands.len != 1) return false;
            if (!atomicTypeSupported(v.ty, config)) return false;
            if (!v.operands[0].ty.isPointer()) return false;
            if (v.extra != .atomic) return false;
            return atomicMemoryValid(v.ty, v.extra.atomic.memory);
        },
        .atomic_store => {
            if (v.operands.len != 2 or !v.ty.isVoid()) return false;
            if (!v.operands[0].ty.isPointer()) return false;
            if (!atomicTypeSupported(v.operands[1].ty, config)) return false;
            if (v.extra != .atomic) return false;
            return atomicMemoryValid(v.operands[1].ty, v.extra.atomic.memory);
        },
        .atomic_rmw => {
            if (v.operands.len != 2) return false;
            if (!v.operands[0].ty.isPointer()) return false;
            if (!atomicTypeSupported(v.ty, config)) return false;
            if (!v.ty.eql(v.operands[1].ty)) return false;
            if (v.extra != .atomic) return false;
            if (v.extra.atomic.rmw_op != .xchg and !v.ty.isInt()) return false;
            return atomicMemoryValid(v.ty, v.extra.atomic.memory);
        },
        .atomic_cmpxchg => {
            if (v.operands.len != 3) return false;
            if (!v.operands[0].ty.isPointer()) return false;
            if (!atomicTypeSupported(v.ty, config)) return false;
            if (!v.ty.eql(v.operands[1].ty) or !v.ty.eql(v.operands[2].ty)) return false;
            if (v.extra != .atomic) return false;
            return atomicMemoryValid(v.ty, v.extra.atomic.memory);
        },
        .asm_ => {
            if (v.extra != .asm_) return false;
            const info = v.extra.asm_;
            if (info.isBlank()) return true;
            if (!config.inline_asm) return false;
            for (v.operands) |operand| {
                if (!asmTypeSupported(operand.ty)) return false;
            }
            if (v.ty.isVoid()) return true;
            const types: []const *const Type = if (v.ty.isTuple()) v.ty.elems else &.{v.ty};
            for (types) |ty| {
                if (!asmTypeSupported(ty)) return false;
            }
            return true;
        },
        .fence => {
            if (v.operands.len != 0 or !v.ty.isVoid()) return false;
            if (v.extra != .fence) return false;
            return v.extra.fence != .relaxed;
        },
        else => return false,
    }
}

fn asmTypeSupported(ty: *const Type) bool {
    return ty.isPointer() or (ty.isInt() and ty.bits <= 64);
}

fn atomicTypeSupported(ty: *const Type, config: *const LowerConfig) bool {
    if (!scalarTypeSupported(ty, config)) return false;
    if (ty.isPointer()) return true;
    if (!ty.isInt()) return false;
    return ty.bits == 8 or ty.bits == 16 or ty.bits == 32 or ty.bits == 64;
}

fn atomicMemoryValid(ty: *const Type, mem: ir.MemoryInfo) bool {
    const natural: u32 = if (ty.isPointer()) 8 else ty.sizeBytes();
    if (mem.alignment < natural or !std.math.isPowerOfTwo(mem.alignment)) return false;
    if (mem.volatile_) return false;
    if ((mem.scope == 0) != (mem.scope_kind == .none)) return false;
    return true;
}

pub fn edgeSupported(edge: ir.Edge) bool {
    for (edge.args) |arg| {
        if (arg == null) return false;
    }
    return true;
}

pub fn supports(func: *const Function, config: *const LowerConfig) bool {
    switch (func.cc) {
        .c => {},
        .custom => if (!config.custom_conventions) return false,
        .win64 => if (!config.win64_convention) return false,
        else => return false,
    }
    if (func.ret_type.isTuple()) {
        if (!resultsFit(func.ret_type.elems, config)) return false;
        for (func.ret_type.elems) |elem| {
            if (!tupleElemSupported(elem, func.cc, config)) return false;
        }
    } else {
        if (mirTypeOf(func.ret_type, config) == null) return false;
        if (func.ret_type.isX87() and func.cc != .c) return false;
        if (func.ret_type.isVector() and func.cc != .win64 and !cVector(func.ret_type, func.cc, config)) return false;
    }
    if (func.entry == null) return false;
    if (func.next_block_id == 0) return false;

    if (func.params.items.len > max_scalar_args) return false;
    for (func.params.items) |param| {
        if (param.op != .param or param.block != null) return false;
        if (param.ty.isVector()) {
            if (!cVector(param.ty, func.cc, config)) return false;
        } else if (param.ty.isX87()) {
            if (func.cc != .c or !config.x87) return false;
        } else {
            if (!scalarTypeSupported(param.ty, config)) return false;
            switch (param.ty.kind) {
                .float, .int, .ptr, .ref => {},
                else => return false,
            }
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
