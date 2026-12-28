const ir = @import("../ir/mod.zig");
const types = @import("../ir/types.zig");
const capi = @import("mod.zig");
const std = @import("std");

const Type = types.Type;
const Value = ir.Value;
const Builder = capi.Builder;
const CallingConvention = capi.CallingConvention;
const Status = capi.Status;

pub export fn ig_module_add_source_file(module: ?*ir.Module, path: ?[*:0]const u8) c_int {
    const m = module orelse return -1;
    const p = capi.cString(path) orelse return -1;
    const id = m.addSourceFile(p) catch return -1;
    if (id > std.math.maxInt(c_int)) return -1;
    return @intCast(id);
}

pub export fn ig_builder_set_loc(
    builder: ?*Builder,
    file: u32,
    line: u32,
    column: u32,
) Status {
    const b = builder orelse return .invalid_argument;
    if (file >= b.fb.func.module.source_files.items.len) return .invalid_argument;
    b.fb.setSourceLoc(.{ .file = file, .line = line, .column = column });
    return .ok;
}

pub export fn ig_builder_ret_multi(builder: ?*Builder, values: ?[*]*Value, count: usize) Status {
    const b = builder orelse return .invalid_argument;
    const vals = capi.valueSlice(values, count) catch return .invalid_argument;
    _ = b.fb.retMulti(vals) catch |err| return capi.statusFromError(err);
    return .ok;
}

pub export fn ig_call_symbol_ex(
    builder: ?*Builder,
    symbol: ?[*:0]const u8,
    ret_type: ?*const Type,
    args: ?[*]*Value,
    arg_count: usize,
    cc: CallingConvention,
    tail: c_int,
) ?*Value {
    const b = builder orelse return null;
    const sym = capi.cString(symbol) orelse return null;
    const ret = ret_type orelse return null;
    const vals = capi.valueSlice(args, arg_count) catch return null;
    const ir_cc = capi.mapCC(cc) catch return null;
    const owned = b.fb.alloc.dupe(u8, sym) catch return null;
    return b.fb.callWithTail(.{ .symbol = owned }, vals, ret, ir_cc, tail != 0) catch null;
}

pub export fn ig_call_indirect_ex(
    builder: ?*Builder,
    callee: ?*Value,
    args: ?[*]*Value,
    arg_count: usize,
    ret_type: ?*const Type,
    cc: CallingConvention,
    tail: c_int,
) ?*Value {
    const b = builder orelse return null;
    const fn_ptr = callee orelse return null;
    const ret = ret_type orelse return null;
    const vals = capi.valueSlice(args, arg_count) catch return null;
    const ir_cc = capi.mapCC(cc) catch return null;
    return b.fb.callIndirectWithTail(fn_ptr, vals, ret, ir_cc, tail != 0) catch null;
}

pub export fn ig_ref_derive(builder: ?*Builder, base: ?*Value, offset: ?*Value) ?*Value {
    const b = builder orelse return null;
    const p = base orelse return null;
    const o = offset orelse return null;
    return b.fb.refDerive(p, o) catch null;
}

pub export fn ig_gc_load_ref(builder: ?*Builder, ptr: ?*Value) ?*Value {
    const b = builder orelse return null;
    const p = ptr orelse return null;
    return b.fb.gcLoadRef(p) catch null;
}

pub export fn ig_gc_store_ref(builder: ?*Builder, ptr: ?*Value, value: ?*Value) ?*Value {
    const b = builder orelse return null;
    const p = ptr orelse return null;
    const v = value orelse return null;
    return b.fb.gcStoreRef(p, v) catch null;
}

pub export fn ig_extract(builder: ?*Builder, tuple: ?*Value, index: u32) ?*Value {
    const b = builder orelse return null;
    const t = tuple orelse return null;
    return b.fb.extract(t, index) catch null;
}

pub export fn ig_extract_lane(builder: ?*Builder, vec: ?*Value, index: u32) ?*Value {
    const b = builder orelse return null;
    const v = vec orelse return null;
    return b.fb.extract(v, index) catch null;
}

pub export fn ig_splat(builder: ?*Builder, scalar: ?*Value, vec_ty: ?*const Type) ?*Value {
    const b = builder orelse return null;
    const x = scalar orelse return null;
    const ty = vec_ty orelse return null;
    return b.fb.splat(x, ty) catch null;
}

pub export fn ig_insert(builder: ?*Builder, vec: ?*Value, scalar: ?*Value, lane: u32) ?*Value {
    const b = builder orelse return null;
    const v = vec orelse return null;
    const x = scalar orelse return null;
    return b.fb.insert(v, x, lane) catch null;
}

pub export fn ig_shuffle(
    builder: ?*Builder,
    a: ?*Value,
    c: ?*Value,
    result_ty: ?*const Type,
    mask: ?[*]const u32,
    mask_count: usize,
) ?*Value {
    const b = builder orelse return null;
    const lhs = a orelse return null;
    const rhs = c orelse return null;
    const ty = result_ty orelse return null;
    var lanes: []const u32 = &.{};
    if (mask_count > 0) {
        const ptr = mask orelse return null;
        lanes = ptr[0..mask_count];
    }
    return b.fb.shuffle(lhs, rhs, ty, lanes) catch null;
}

pub export fn ig_vector_op(
    builder: ?*Builder,
    op: c_int,
    imm: u32,
    a: ?*Value,
    c: ?*Value,
    result_ty: ?*const Type,
) ?*Value {
    const b = builder orelse return null;
    const operand = a orelse return null;
    const ty = result_ty orelse return null;
    const kind = std.enums.fromInt(ir.VectorOp, op) orelse return null;
    const immediate = std.math.cast(u8, imm) orelse return null;
    return b.fb.vectorOp(kind, immediate, operand, c, ty) catch null;
}

fn ovfExport(builder: ?*Builder, op: ir.Op, a: ?*Value, c: ?*Value) ?*Value {
    const b = builder orelse return null;
    const lhs = a orelse return null;
    const rhs = c orelse return null;
    return b.fb.ovfBinary(op, lhs, rhs) catch null;
}

fn trapExport(builder: ?*Builder, op: ir.Op, a: ?*Value, c: ?*Value, trap_code: u16) ?*Value {
    const b = builder orelse return null;
    const lhs = a orelse return null;
    const rhs = c orelse return null;
    return b.fb.trapBinary(op, lhs, rhs, trap_code) catch null;
}

fn unaryExport(b: ?*Builder, op: ir.Op, a: ?*Value) ?*Value {
    const builder = b orelse return null;
    const x = a orelse return null;
    if (x.ty.kind != .int) return null;
    return builder.fb.unary(op, x, .{}) catch null;
}

pub export fn ig_popcount(b: ?*Builder, a: ?*Value) ?*Value {
    return unaryExport(b, .popcount, a);
}

pub export fn ig_ctz(b: ?*Builder, a: ?*Value) ?*Value {
    return unaryExport(b, .ctz, a);
}

pub export fn ig_clz(b: ?*Builder, a: ?*Value) ?*Value {
    return unaryExport(b, .clz, a);
}

pub export fn ig_byteswap(b: ?*Builder, a: ?*Value) ?*Value {
    return unaryExport(b, .byteswap, a);
}

pub export fn ig_add_ovf_s(b: ?*Builder, a: ?*Value, c: ?*Value) ?*Value {
    return ovfExport(b, .add_ovf_s, a, c);
}
pub export fn ig_add_ovf_u(b: ?*Builder, a: ?*Value, c: ?*Value) ?*Value {
    return ovfExport(b, .add_ovf_u, a, c);
}
pub export fn ig_sub_ovf_s(b: ?*Builder, a: ?*Value, c: ?*Value) ?*Value {
    return ovfExport(b, .sub_ovf_s, a, c);
}
pub export fn ig_sub_ovf_u(b: ?*Builder, a: ?*Value, c: ?*Value) ?*Value {
    return ovfExport(b, .sub_ovf_u, a, c);
}
pub export fn ig_mul_ovf_s(b: ?*Builder, a: ?*Value, c: ?*Value) ?*Value {
    return ovfExport(b, .mul_ovf_s, a, c);
}
pub export fn ig_mul_ovf_u(b: ?*Builder, a: ?*Value, c: ?*Value) ?*Value {
    return ovfExport(b, .mul_ovf_u, a, c);
}

pub export fn ig_add_trap_s(b: ?*Builder, a: ?*Value, c: ?*Value, trap_code: u16) ?*Value {
    return trapExport(b, .add_trap_s, a, c, trap_code);
}
pub export fn ig_add_trap_u(b: ?*Builder, a: ?*Value, c: ?*Value, trap_code: u16) ?*Value {
    return trapExport(b, .add_trap_u, a, c, trap_code);
}
pub export fn ig_sub_trap_s(b: ?*Builder, a: ?*Value, c: ?*Value, trap_code: u16) ?*Value {
    return trapExport(b, .sub_trap_s, a, c, trap_code);
}
pub export fn ig_sub_trap_u(b: ?*Builder, a: ?*Value, c: ?*Value, trap_code: u16) ?*Value {
    return trapExport(b, .sub_trap_u, a, c, trap_code);
}
pub export fn ig_mul_trap_s(b: ?*Builder, a: ?*Value, c: ?*Value, trap_code: u16) ?*Value {
    return trapExport(b, .mul_trap_s, a, c, trap_code);
}
pub export fn ig_mul_trap_u(b: ?*Builder, a: ?*Value, c: ?*Value, trap_code: u16) ?*Value {
    return trapExport(b, .mul_trap_u, a, c, trap_code);
}

pub export fn ig_udiv_safe(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return capi.binaryExport(b, .udiv_safe, a, c, flags);
}
pub export fn ig_sdiv_safe(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return capi.binaryExport(b, .sdiv_safe, a, c, flags);
}
pub export fn ig_urem_safe(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return capi.binaryExport(b, .urem_safe, a, c, flags);
}
pub export fn ig_srem_safe(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return capi.binaryExport(b, .srem_safe, a, c, flags);
}

pub export fn ig_check_bounds(builder: ?*Builder, index: ?*Value, len: ?*Value, trap_code: u16) ?*Value {
    const b = builder orelse return null;
    const i = index orelse return null;
    const l = len orelse return null;
    return b.fb.checkBounds(i, l, trap_code) catch null;
}

pub export fn ig_check_null(builder: ?*Builder, ptr: ?*Value, trap_code: u16) ?*Value {
    const b = builder orelse return null;
    const p = ptr orelse return null;
    return b.fb.checkNull(p, trap_code) catch null;
}

pub export fn ig_trap(builder: ?*Builder, trap_code: u16) Status {
    const b = builder orelse return .invalid_argument;
    _ = b.fb.trap(trap_code) catch |err| return capi.statusFromError(err);
    return .ok;
}

pub export fn ig_mark_secret(builder: ?*Builder, v: ?*Value) Status {
    const b = builder orelse return .invalid_argument;
    const value = v orelse return .invalid_argument;
    b.fb.markSecret(value);
    return .ok;
}

pub export fn ig_set_frame_state(
    builder: ?*Builder,
    v: ?*Value,
    values: ?[*]*Value,
    count: usize,
) Status {
    const b = builder orelse return .invalid_argument;
    const value = v orelse return .invalid_argument;
    const vals = capi.valueSlice(values, count) catch return .invalid_argument;
    b.fb.setFrameState(value, vals) catch |err| return capi.statusFromError(err);
    return .ok;
}
