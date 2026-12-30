const std = @import("std");
const ir = @import("../ir/mod.zig");
const types = @import("../ir/types.zig");
const Type = types.Type;
const Value = ir.Value;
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
    resource_limit = 11,
    cancelled = 12,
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
    win64 = 6,
};

pub const TargetArch = enum(c_int) {
    x86_64 = 0,
    aarch64 = 1,
    riscv64 = 2,
    _,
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
    pic: i32 = 0,
    keep_frame_pointer: i32 = 0,
    features: u32 = 0,
    optimize_size: i32 = 0,
    no_stack_protector: i32 = 0,
    no_cet: i32 = 0,
    codegen_report: ?[*:0]const u8 = null,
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
            error.InvalidLazy,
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

pub fn dupeName(ctx: *Context, ptr: ?[*:0]const u8) ![]const u8 {
    const s = cString(ptr) orelse return error.InvalidArgument;
    return ctx.alloc.dupe(u8, s);
}

pub fn mapPred(pred: CmpPred) ir.CmpPred {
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
        .win64 => .win64,
        .custom => error.InvalidArgument,
    };
}

pub fn mapTarget(target: TargetArch) ?ir.TargetArch {
    return switch (target) {
        .x86_64 => .x86_64,
        .aarch64 => .aarch64,
        .riscv64 => .riscv64,
        _ => null,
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

pub fn naturalAlign(ty: *const Type) u32 {
    const scalar = ty.scalar();
    return switch (scalar.kind) {
        .int, .float => blk: {
            const bytes: u32 = @max(1, scalar.bits / 8);
            break :blk @min(bytes, 16);
        },
        .bf16 => 2,
        .x87 => 16,
        .ptr, .ref => 8,
        else => 1,
    };
}

pub fn valueSlice(ptr: ?[*]*Value, count: usize) ![]const *Value {
    if (count == 0) return &.{};
    const p = ptr orelse return error.InvalidArgument;
    return p[0..count];
}
