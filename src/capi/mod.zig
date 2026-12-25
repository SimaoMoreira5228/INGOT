const std = @import("std");
const ir = @import("../ir/mod.zig");
const types = @import("../ir/types.zig");
const builder_mod = @import("../ir/builder.zig");
const verifier = @import("../ir/verifier.zig");

const Type = types.Type;
const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const Module = ir.Module;
const Context = ir.Context;

pub const Status = enum(c_int) {
    ok = 0,
    invalid_argument = 1,
    out_of_memory = 2,
    verify = 3,
    parse = 4,
    compile = 5,
    target = 6,
    unsupported = 7,
    io = 8,
    undefined_behavior = 9,
    not_found = 10,
};

pub const CmpPred = enum(c_int) {
    eq = 0,
    ne = 1,
    ult = 2,
    ule = 3,
    ugt = 4,
    uge = 5,
    slt = 6,
    sle = 7,
    sgt = 8,
    sge = 9,
    oeq = 10,
    one = 11,
    olt = 12,
    ole = 13,
    ogt = 14,
    oge = 15,
    ord = 16,
    uno = 17,
};

pub const CallingConvention = enum(c_int) {
    c = 0,
    fast = 1,
    cold = 2,
    preserve_most = 3,
    preserve_none = 4,
    custom = 5,
};

pub const TargetArch = enum(c_int) {
    x86_64 = 0,
    aarch64 = 1,
    riscv64 = 2,
};

pub const CallConvDesc = extern struct {
    name: ?[*:0]const u8,
    target: TargetArch,
    args: ?[*]const ?[*:0]const u8,
    arg_count: usize,
    fp_args: ?[*]const ?[*:0]const u8,
    fp_arg_count: usize,
    returns: ?[*]const ?[*:0]const u8,
    return_count: usize,
    preserved: ?[*]const ?[*:0]const u8,
    preserved_count: usize,
    stack_align: u32,
    red_zone: c_int,
};

pub const Options = extern struct {
    opt_level: i32 = 0,
    debug_info: i32 = 0,
    init_locals_zero: i32 = 0,
    clear_call_clobbered: i32 = 0,
};

pub const Builder = struct {
    fb: builder_mod.FunctionBuilder,
};

pub fn statusFromError(err: anyerror) Status {
    return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.UndefinedVariable, error.InvalidParamIndex, error.BlockTerminated, error.TooManyBlockArgs, error.MissingCallee => .invalid_argument,
        error.InvalidArgument, error.InvalidType => .invalid_argument,
        else => switch (err) {
            error.MissingEntry,
            error.MissingTerminator,
            error.InstructionAfterTerminator,
            error.InvalidParam,
            error.InvalidOperand,
            error.InvalidOperandCount,
            error.TypeMismatch,
            error.InvalidPredicate,
            error.InvalidExtra,
            error.InvalidEdge,
            error.MissingEdgeArg,
            error.EdgeArgCountMismatch,
            error.MissingPredecessor,
            error.DuplicatePredecessor,
            error.UnreachableBlock,
            error.UseNotDominated,
            error.InvalidAlloca,
            error.InvalidLoadStore,
            error.InvalidCall,
            error.InvalidTerminator,
            error.InvalidFunctionType,
            error.InvalidGlobalType,
            error.DuplicateFunction,
            error.DuplicateGlobal,
            error.DuplicateCallConv,
            error.InvalidCallConv,
            error.UndefinedCallConv,
            error.InvalidSourceLoc,
            error.InvalidVector,
            error.InvalidSafepoint,
            error.UndefinedGcStrategy,
            error.InvalidLinkage,
            error.InvalidBarrier,
            => .verify,
            else => .invalid_argument,
        },
    };
}

pub fn cString(ptr: ?[*:0]const u8) ?[]const u8 {
    const p = ptr orelse return null;
    return std.mem.span(p);
}

fn dupeName(ctx: *Context, ptr: ?[*:0]const u8) ![]const u8 {
    const s = cString(ptr) orelse return error.InvalidArgument;
    return ctx.alloc.dupe(u8, s);
}

fn mapPred(pred: CmpPred) ir.CmpPred {
    return switch (pred) {
        .eq => .eq,
        .ne => .ne,
        .ult => .ult,
        .ule => .ule,
        .ugt => .ugt,
        .uge => .uge,
        .slt => .slt,
        .sle => .sle,
        .sgt => .sgt,
        .sge => .sge,
        .oeq => .oeq,
        .one => .one,
        .olt => .olt,
        .ole => .ole,
        .ogt => .ogt,
        .oge => .oge,
        .ord => .ord,
        .uno => .uno,
    };
}

pub fn mapCC(cc: CallingConvention) !ir.CallingConvention {
    return switch (cc) {
        .c => .c,
        .fast => .fast,
        .cold => .cold,
        .preserve_most => .preserve_most,
        .preserve_none => .preserve_none,
        .custom => error.InvalidArgument,
    };
}

pub fn mapTarget(target: TargetArch) ?ir.TargetArch {
    return switch (target) {
        .x86_64 => .x86_64,
        .aarch64 => .aarch64,
        .riscv64 => .riscv64,
    };
}

pub fn customCC(name: []const u8, alloc: std.mem.Allocator) !ir.CallingConvention {
    if (name.len == 0) return error.InvalidArgument;
    return .{ .custom = try alloc.dupe(u8, name) };
}

pub fn flagsFromU32(bits: u32) ir.Flags {
    return .{
        .nsw = bits & (1 << 0) != 0,
        .nuw = bits & (1 << 1) != 0,
        .exact = bits & (1 << 2) != 0,
        .inbounds = bits & (1 << 3) != 0,
        .nnan = bits & (1 << 4) != 0,
        .ninf = bits & (1 << 5) != 0,
        .nsz = bits & (1 << 6) != 0,
        .reassoc = bits & (1 << 7) != 0,
        .contract = bits & (1 << 8) != 0,
        .arcp = bits & (1 << 9) != 0,
        .volatile_ = bits & (1 << 10) != 0,
    };
}

fn naturalAlign(ty: *const Type) u32 {
    const scalar = ty.scalar();
    return switch (scalar.kind) {
        .int, .float => blk: {
            const bytes: u32 = @max(1, scalar.bits / 8);
            break :blk @min(bytes, 16);
        },
        .bf16 => 2,
        .ptr, .ref => 8,
        else => 1,
    };
}

pub fn valueSlice(ptr: ?[*]*Value, count: usize) ![]const *Value {
    if (count == 0) return &.{};
    const p = ptr orelse return error.InvalidArgument;
    return p[0..count];
}

pub export fn ig_status_string(status: Status) [*:0]const u8 {
    return switch (status) {
        .ok => "ok",
        .invalid_argument => "invalid argument",
        .out_of_memory => "out of memory",
        .verify => "verification failed",
        .parse => "parse error",
        .compile => "compile error",
        .target => "target error",
        .unsupported => "unsupported",
        .io => "io error",
        .undefined_behavior => "undefined behavior",
        .not_found => "not found",
    };
}

pub export fn ig_context_new() ?*Context {
    const gpa = std.heap.c_allocator;
    const ctx = gpa.create(Context) catch return null;
    ctx.* = Context.init(gpa) catch {
        gpa.destroy(ctx);
        return null;
    };
    return ctx;
}

pub export fn ig_context_free(ctx: ?*Context) void {
    const c = ctx orelse return;
    const gpa = c.gpa;
    c.deinit();
    gpa.destroy(c);
}

pub export fn ig_type_void(ctx: ?*Context) ?*const Type {
    const c = ctx orelse return null;
    return c.typeVoid() catch null;
}

pub export fn ig_type_int(ctx: ?*Context, bits: u32) ?*const Type {
    const c = ctx orelse return null;
    if (bits == 0 or bits > types.max_int_bits) return null;
    return c.typeInt(bits) catch null;
}

pub export fn ig_type_float(ctx: ?*Context, bits: u32) ?*const Type {
    const c = ctx orelse return null;
    if (bits != 16 and bits != 32 and bits != 64) return null;
    return c.typeFloat(@intCast(bits)) catch null;
}

pub export fn ig_type_bf16(ctx: ?*Context) ?*const Type {
    const c = ctx orelse return null;
    return c.typeBf16() catch null;
}

pub export fn ig_type_ptr(ctx: ?*Context) ?*const Type {
    const c = ctx orelse return null;
    return c.typePtr(0) catch null;
}

pub export fn ig_type_ref(ctx: ?*Context) ?*const Type {
    const c = ctx orelse return null;
    return c.typeRef() catch null;
}

pub export fn ig_type_vector(ctx: ?*Context, lanes: u32, elem: ?*const Type, scalable: c_int) ?*const Type {
    const c = ctx orelse return null;
    const e = elem orelse return null;
    if (lanes == 0) return null;
    if (e.kind == .void or e.kind == .vector or e.kind == .tuple) return null;
    return c.typeVector(lanes, e, scalable != 0) catch null;
}

pub export fn ig_type_tuple(ctx: ?*Context, elems: ?[*]*const Type, count: usize) ?*const Type {
    const c = ctx orelse return null;
    if (count == 0) return null;
    const p = elems orelse return null;
    const slice: []const *const Type = p[0..count];
    return c.typeTuple(slice) catch null;
}

pub export fn ig_module_new(ctx: ?*Context, name: ?[*:0]const u8) ?*Module {
    const c = ctx orelse return null;
    const n = cString(name) orelse return null;
    return c.createModule(n) catch null;
}

pub export fn ig_func_new(
    module: ?*Module,
    name: ?[*:0]const u8,
    cc: CallingConvention,
    param_types: ?[*]*const Type,
    param_count: usize,
    ret_type: ?*const Type,
) ?*Function {
    const m = module orelse return null;
    const n = cString(name) orelse return null;
    const ret = ret_type orelse return null;
    const ir_cc = mapCC(cc) catch return null;
    var params: []const *const Type = &.{};
    if (param_count > 0) {
        const p = param_types orelse return null;
        params = p[0..param_count];
    }
    return m.createFunction(n, ir_cc, params, ret) catch null;
}

pub export fn ig_func_set_gc_strategy(func: ?*Function, strategy: ?[*:0]const u8) Status {
    const f = func orelse return .invalid_argument;
    const s = cString(strategy) orelse return .invalid_argument;
    if (s.len == 0) return .invalid_argument;
    const owned = f.module.ctx.alloc.dupe(u8, s) catch |err| return statusFromError(err);
    f.gc_strategy = owned;
    return .ok;
}

pub export fn ig_module_find_func(module: ?*Module, name: ?[*:0]const u8) ?*Function {
    const m = module orelse return null;
    const n = cString(name) orelse return null;
    return m.findFunction(n);
}

pub export fn ig_global_new(
    module: ?*Module,
    name: ?[*:0]const u8,
    ty: ?*const Type,
    is_extern: c_int,
) ?*ir.Global {
    const m = module orelse return null;
    const n = cString(name) orelse return null;
    const t = ty orelse return null;
    return m.createGlobal(n, t, is_extern != 0) catch null;
}

pub export fn ig_module_verify(module: ?*Module) Status {
    const m = module orelse return .invalid_argument;
    verifier.verifyModule(m.ctx.gpa, m) catch |err| return statusFromError(err);
    return .ok;
}

pub export fn ig_builder_new(func: ?*Function) ?*Builder {
    const f = func orelse return null;
    const b = f.module.ctx.alloc.create(Builder) catch return null;
    b.* = .{ .fb = builder_mod.FunctionBuilder.init(f) catch return null };
    return b;
}

pub export fn ig_builder_at(builder: ?*Builder, block: ?*Block) void {
    const b = builder orelse return;
    const blk = block orelse return;
    b.fb.at(blk);
}

pub export fn ig_block_new(builder: ?*Builder) ?*Block {
    const b = builder orelse return null;
    return b.fb.newBlock(null) catch null;
}

pub export fn ig_block_new_named(builder: ?*Builder, name: ?[*:0]const u8) ?*Block {
    const b = builder orelse return null;
    const n = cString(name) orelse return null;
    return b.fb.newBlock(n) catch null;
}

pub export fn ig_builder_var(builder: ?*Builder, ty: ?*const Type) ?*builder_mod.Var {
    const b = builder orelse return null;
    const t = ty orelse return null;
    return b.fb.newVar(t, null) catch null;
}

pub export fn ig_builder_param_var(builder: ?*Builder, index: u32) ?*builder_mod.Var {
    const b = builder orelse return null;
    return b.fb.paramVar(index, null) catch null;
}

pub export fn ig_builder_def(builder: ?*Builder, variable: ?*builder_mod.Var, value: ?*Value) Status {
    const b = builder orelse return .invalid_argument;
    const v = variable orelse return .invalid_argument;
    const val = value orelse return .invalid_argument;
    b.fb.def(v, val) catch |err| return statusFromError(err);
    return .ok;
}

pub export fn ig_builder_use(builder: ?*Builder, variable: ?*builder_mod.Var) ?*Value {
    const b = builder orelse return null;
    const v = variable orelse return null;
    return b.fb.use(v) catch null;
}

pub export fn ig_builder_seal(builder: ?*Builder, block: ?*Block) Status {
    const b = builder orelse return .invalid_argument;
    const blk = block orelse return .invalid_argument;
    b.fb.seal(blk) catch |err| return statusFromError(err);
    return .ok;
}

pub export fn ig_builder_br(builder: ?*Builder, target: ?*Block) Status {
    const b = builder orelse return .invalid_argument;
    const t = target orelse return .invalid_argument;
    _ = b.fb.br(t) catch |err| return statusFromError(err);
    return .ok;
}

pub export fn ig_builder_br_args(
    builder: ?*Builder,
    target: ?*Block,
    args: ?[*]*Value,
    arg_count: usize,
) Status {
    const b = builder orelse return .invalid_argument;
    const t = target orelse return .invalid_argument;
    const vals = valueSlice(args, arg_count) catch return .invalid_argument;
    _ = b.fb.brArgs(t, vals) catch |err| return statusFromError(err);
    return .ok;
}

pub export fn ig_builder_brif(
    builder: ?*Builder,
    cond: ?*Value,
    then_block: ?*Block,
    else_block: ?*Block,
) Status {
    const b = builder orelse return .invalid_argument;
    const c = cond orelse return .invalid_argument;
    const t = then_block orelse return .invalid_argument;
    const e = else_block orelse return .invalid_argument;
    _ = b.fb.brif(c, t, e) catch |err| return statusFromError(err);
    return .ok;
}

pub export fn ig_builder_brif_args(
    builder: ?*Builder,
    cond: ?*Value,
    then_block: ?*Block,
    then_args: ?[*]*Value,
    then_arg_count: usize,
    else_block: ?*Block,
    else_args: ?[*]*Value,
    else_arg_count: usize,
) Status {
    const b = builder orelse return .invalid_argument;
    const c = cond orelse return .invalid_argument;
    const t = then_block orelse return .invalid_argument;
    const e = else_block orelse return .invalid_argument;
    const targs = valueSlice(then_args, then_arg_count) catch return .invalid_argument;
    const eargs = valueSlice(else_args, else_arg_count) catch return .invalid_argument;
    _ = b.fb.brifArgs(c, t, targs, e, eargs) catch |err| return statusFromError(err);
    return .ok;
}

pub export fn ig_builder_ret(builder: ?*Builder, value: ?*Value) Status {
    const b = builder orelse return .invalid_argument;
    _ = b.fb.ret(value) catch |err| return statusFromError(err);
    return .ok;
}

pub export fn ig_builder_unreachable(builder: ?*Builder) Status {
    const b = builder orelse return .invalid_argument;
    _ = b.fb.unreachable_() catch |err| return statusFromError(err);
    return .ok;
}

pub export fn ig_const_int(builder: ?*Builder, ty: ?*const Type, value: i64) ?*Value {
    const b = builder orelse return null;
    const t = ty orelse return null;
    return b.fb.constInt(t, value) catch null;
}

pub export fn ig_const_uint(builder: ?*Builder, ty: ?*const Type, value: u64) ?*Value {
    const b = builder orelse return null;
    const t = ty orelse return null;
    return b.fb.constInt(t, @intCast(value)) catch null;
}

pub export fn ig_const_int_bytes(
    builder: ?*Builder,
    ty: ?*const Type,
    bytes: ?[*]const u8,
    len: usize,
) ?*Value {
    const b = builder orelse return null;
    const t = ty orelse return null;
    const slice: []const u8 = if (len == 0) &.{} else (bytes orelse return null)[0..len];
    return b.fb.constIntBytes(t, slice) catch null;
}

pub export fn ig_const_float(builder: ?*Builder, ty: ?*const Type, value: f64) ?*Value {
    const b = builder orelse return null;
    const t = ty orelse return null;
    if (!t.isFloat()) return null;
    const bits: u64 = if (t.isBf16()) blk: {
        const narrowed: f32 = @floatCast(value);
        break :blk types.f32ToBf16Bits(@bitCast(narrowed));
    } else switch (t.bits) {
        16 => @as(u16, @bitCast(@as(f16, @floatCast(value)))),
        32 => @as(u32, @bitCast(@as(f32, @floatCast(value)))),
        64 => @bitCast(value),
        else => return null,
    };
    return b.fb.constFloat(t, bits) catch null;
}

pub export fn ig_const_null(builder: ?*Builder, ty: ?*const Type) ?*Value {
    const b = builder orelse return null;
    const t = ty orelse return null;
    return b.fb.constNull(t) catch null;
}

pub fn binaryExport(builder: ?*Builder, op: ir.Op, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    const b = builder orelse return null;
    const lhs = a orelse return null;
    const rhs = c orelse return null;
    return b.fb.binary(op, lhs, rhs, flagsFromU32(flags)) catch null;
}

fn unaryExport(builder: ?*Builder, op: ir.Op, a: ?*Value, flags: u32) ?*Value {
    const b = builder orelse return null;
    const x = a orelse return null;
    return b.fb.unary(op, x, flagsFromU32(flags)) catch null;
}

pub export fn ig_add(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return binaryExport(b, .add, a, c, flags);
}
pub export fn ig_sub(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return binaryExport(b, .sub, a, c, flags);
}
pub export fn ig_mul(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return binaryExport(b, .mul, a, c, flags);
}
pub export fn ig_udiv(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return binaryExport(b, .udiv, a, c, flags);
}
pub export fn ig_sdiv(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return binaryExport(b, .sdiv, a, c, flags);
}
pub export fn ig_urem(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return binaryExport(b, .urem, a, c, flags);
}
pub export fn ig_srem(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return binaryExport(b, .srem, a, c, flags);
}
pub export fn ig_and(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return binaryExport(b, .and_, a, c, flags);
}
pub export fn ig_or(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return binaryExport(b, .or_, a, c, flags);
}
pub export fn ig_xor(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return binaryExport(b, .xor, a, c, flags);
}
pub export fn ig_shl(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return binaryExport(b, .shl, a, c, flags);
}
pub export fn ig_lshr(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return binaryExport(b, .lshr, a, c, flags);
}
pub export fn ig_ashr(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return binaryExport(b, .ashr, a, c, flags);
}

pub export fn ig_fadd(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return binaryExport(b, .fadd, a, c, flags);
}
pub export fn ig_fsub(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return binaryExport(b, .fsub, a, c, flags);
}
pub export fn ig_fmul(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return binaryExport(b, .fmul, a, c, flags);
}
pub export fn ig_fdiv(b: ?*Builder, a: ?*Value, c: ?*Value, flags: u32) ?*Value {
    return binaryExport(b, .fdiv, a, c, flags);
}
pub export fn ig_fneg(b: ?*Builder, a: ?*Value, flags: u32) ?*Value {
    return unaryExport(b, .fneg, a, flags);
}
pub export fn ig_fabs(b: ?*Builder, a: ?*Value, flags: u32) ?*Value {
    return unaryExport(b, .fabs, a, flags);
}

pub export fn ig_icmp(builder: ?*Builder, pred: CmpPred, a: ?*Value, c: ?*Value) ?*Value {
    const b = builder orelse return null;
    const lhs = a orelse return null;
    const rhs = c orelse return null;
    return b.fb.icmp(mapPred(pred), lhs, rhs) catch null;
}

pub export fn ig_fcmp(builder: ?*Builder, pred: CmpPred, a: ?*Value, c: ?*Value) ?*Value {
    const b = builder orelse return null;
    const lhs = a orelse return null;
    const rhs = c orelse return null;
    return b.fb.fcmp(mapPred(pred), lhs, rhs) catch null;
}

fn convertExport(builder: ?*Builder, op: ir.Op, v: ?*Value, to: ?*const Type) ?*Value {
    const b = builder orelse return null;
    const x = v orelse return null;
    const t = to orelse return null;
    return b.fb.convert(op, x, t) catch null;
}

pub export fn ig_sext(b: ?*Builder, v: ?*Value, to: ?*const Type) ?*Value {
    return convertExport(b, .sext, v, to);
}
pub export fn ig_zext(b: ?*Builder, v: ?*Value, to: ?*const Type) ?*Value {
    return convertExport(b, .zext, v, to);
}
pub export fn ig_trunc(b: ?*Builder, v: ?*Value, to: ?*const Type) ?*Value {
    return convertExport(b, .trunc, v, to);
}
pub export fn ig_bitcast(b: ?*Builder, v: ?*Value, to: ?*const Type) ?*Value {
    return convertExport(b, .bitcast, v, to);
}
pub export fn ig_sitofp(b: ?*Builder, v: ?*Value, to: ?*const Type) ?*Value {
    return convertExport(b, .sitofp, v, to);
}
pub export fn ig_uitofp(b: ?*Builder, v: ?*Value, to: ?*const Type) ?*Value {
    return convertExport(b, .uitofp, v, to);
}
pub export fn ig_fptosi(b: ?*Builder, v: ?*Value, to: ?*const Type) ?*Value {
    return convertExport(b, .fptosi, v, to);
}
pub export fn ig_fptoui(b: ?*Builder, v: ?*Value, to: ?*const Type) ?*Value {
    return convertExport(b, .fptoui, v, to);
}
pub export fn ig_fpext(b: ?*Builder, v: ?*Value, to: ?*const Type) ?*Value {
    return convertExport(b, .fpext, v, to);
}
pub export fn ig_fptrunc(b: ?*Builder, v: ?*Value, to: ?*const Type) ?*Value {
    return convertExport(b, .fptrunc, v, to);
}

pub export fn ig_select(builder: ?*Builder, cond: ?*Value, if_true: ?*Value, if_false: ?*Value) ?*Value {
    const b = builder orelse return null;
    const c = cond orelse return null;
    const t = if_true orelse return null;
    const f = if_false orelse return null;
    return b.fb.select(c, t, f) catch null;
}

pub export fn ig_freeze(builder: ?*Builder, v: ?*Value) ?*Value {
    const b = builder orelse return null;
    const x = v orelse return null;
    return b.fb.freeze(x) catch null;
}

pub export fn ig_ptradd(builder: ?*Builder, base: ?*Value, offset: ?*Value, flags: u32) ?*Value {
    const b = builder orelse return null;
    const p = base orelse return null;
    const o = offset orelse return null;
    return b.fb.ptradd(p, o, flagsFromU32(flags).inbounds) catch null;
}

pub export fn ig_global_addr(builder: ?*Builder, global: ?*ir.Global) ?*Value {
    const b = builder orelse return null;
    const g = global orelse return null;
    return b.fb.globalAddr(g) catch null;
}

pub export fn ig_alloca(builder: ?*Builder, elem_ty: ?*const Type, count: ?*Value, alignment: u32) ?*Value {
    const b = builder orelse return null;
    const t = elem_ty orelse return null;
    const align_value = if (alignment == 0) naturalAlign(t) else alignment;
    return b.fb.alloca(t, count, align_value) catch null;
}

pub export fn ig_load(
    builder: ?*Builder,
    ty: ?*const Type,
    ptr: ?*Value,
    alignment: u32,
    flags: u32,
) ?*Value {
    const b = builder orelse return null;
    const t = ty orelse return null;
    const p = ptr orelse return null;
    const align_value = if (alignment == 0) naturalAlign(t) else alignment;
    const f = flagsFromU32(flags);
    return b.fb.load(t, p, .{ .alignment = align_value, .volatile_ = f.volatile_ }) catch null;
}

pub export fn ig_store(
    builder: ?*Builder,
    ptr: ?*Value,
    value: ?*Value,
    alignment: u32,
    flags: u32,
) ?*Value {
    const b = builder orelse return null;
    const p = ptr orelse return null;
    const v = value orelse return null;
    const align_value = if (alignment == 0) naturalAlign(v.ty) else alignment;
    const f = flagsFromU32(flags);
    return b.fb.store(p, v, .{ .alignment = align_value, .volatile_ = f.volatile_ }) catch null;
}

pub export fn ig_call(
    builder: ?*Builder,
    callee: ?*Function,
    args: ?[*]*Value,
    arg_count: usize,
) ?*Value {
    const b = builder orelse return null;
    const f = callee orelse return null;
    const vals = valueSlice(args, arg_count) catch return null;
    return b.fb.call(.{ .function = f }, vals, f.ret_type, f.cc) catch null;
}

pub export fn ig_call_symbol(
    builder: ?*Builder,
    symbol: ?[*:0]const u8,
    ret_type: ?*const Type,
    args: ?[*]*Value,
    arg_count: usize,
    cc: CallingConvention,
) ?*Value {
    const b = builder orelse return null;
    const sym = cString(symbol) orelse return null;
    const ret = ret_type orelse return null;
    const vals = valueSlice(args, arg_count) catch return null;
    const ir_cc = mapCC(cc) catch return null;
    const owned = b.fb.alloc.dupe(u8, sym) catch return null;
    return b.fb.call(.{ .symbol = owned }, vals, ret, ir_cc) catch null;
}

pub export fn ig_call_indirect(
    builder: ?*Builder,
    callee: ?*Value,
    args: ?[*]*Value,
    arg_count: usize,
    ret_type: ?*const Type,
    cc: CallingConvention,
) ?*Value {
    const b = builder orelse return null;
    const fn_ptr = callee orelse return null;
    const ret = ret_type orelse return null;
    const vals = valueSlice(args, arg_count) catch return null;
    const ir_cc = mapCC(cc) catch return null;
    return b.fb.callIndirect(fn_ptr, vals, ret, ir_cc) catch null;
}
