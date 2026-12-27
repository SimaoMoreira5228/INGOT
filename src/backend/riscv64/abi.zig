const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const callconv_mod = @import("../../ir/callconv.zig");
const encode = @import("riscv64_gen");
const ct = @import("types.zig");
const mir = @import("../../mir/mod.zig");

const Reg = encode.Reg;
const FReg = encode.FReg;
const R = encode.Regs;
const F = encode.FRegs;
const Type = types.Type;

pub const int_arg_regs = [_]Reg{ R.a0, R.a1, R.a2, R.a3, R.a4, R.a5, R.a6, R.a7 };
pub const float_arg_regs = [_]FReg{ F.fa0, F.fa1, F.fa2, F.fa3, F.fa4, F.fa5, F.fa6, F.fa7 };
pub const max_int_args: usize = 8;
pub const max_float_args: usize = 8;

pub const Preserved = union(enum) {
    gpr: Reg,
    fpr: FReg,
};

pub const ReturnLoc = union(enum) {
    void,
    gpr: Reg,
    fpr: FReg,
};

pub const Convention = struct {
    desc: *const ir.CallConvDesc,
    args: []Reg,
    fp_args: []FReg,
    returns_gpr: []Reg,
    returns_fpr: []FReg,
    preserved: []Preserved,
    stack_align: u32,
    red_zone: bool,

    pub fn firstReturnGpr(self: *const Convention) ?Reg {
        if (self.returns_gpr.len == 0) return null;
        return self.returns_gpr[0];
    }

    pub fn firstReturnFpr(self: *const Convention) ?FReg {
        if (self.returns_fpr.len == 0) return null;
        return self.returns_fpr[0];
    }

    pub fn returnLocation(self: *const Convention, ty: *const Type) !ReturnLoc {
        if (ty.kind == .void) return .void;
        switch (ty.kind) {
            .int, .ptr, .ref => {
                const reg = self.firstReturnGpr() orelse return error.Unsupported;
                return .{ .gpr = reg };
            },
            .float => {
                if (ty.bits != 32 and ty.bits != 64) return error.Unsupported;
                const fpr = self.firstReturnFpr() orelse return error.Unsupported;
                return .{ .fpr = fpr };
            },
            else => return error.Unsupported,
        }
    }

    pub fn usesArgGpr(self: *const Convention, reg: Reg) bool {
        for (self.args) |candidate| {
            if (candidate == reg) return true;
        }
        return false;
    }

    pub fn isPreservedGpr(self: *const Convention, reg: Reg) bool {
        return preservedHasGpr(self.preserved, reg);
    }

    pub fn isPreservedFpr(self: *const Convention, fpr: FReg) bool {
        return preservedHasFpr(self.preserved, fpr);
    }
};

pub fn preservedHasGpr(preserved: []const Preserved, reg: Reg) bool {
    for (preserved) |item| {
        switch (item) {
            .gpr => |candidate| if (candidate == reg) return true,
            else => {},
        }
    }
    return false;
}

pub fn withoutGpr(arena: std.mem.Allocator, preserved: []const Preserved, reg: Reg) ![]const Preserved {
    if (!preservedHasGpr(preserved, reg)) return preserved;
    const result = try arena.alloc(Preserved, preserved.len - 1);
    var count: usize = 0;
    for (preserved) |item| {
        if (item == .gpr and item.gpr == reg) continue;
        result[count] = item;
        count += 1;
    }
    return result;
}

pub fn preservedHasFpr(preserved: []const Preserved, fpr: FReg) bool {
    for (preserved) |item| {
        switch (item) {
            .fpr => |candidate| if (candidate == fpr) return true,
            else => {},
        }
    }
    return false;
}

pub fn locationPreserved(preserved: []const Preserved, loc: ReturnLoc) bool {
    return switch (loc) {
        .void => false,
        .gpr => |reg| preservedHasGpr(preserved, reg),
        .fpr => |fpr| preservedHasFpr(preserved, fpr),
    };
}

pub const CallArgCounts = struct {
    int_count: usize,
    float_count: usize,
};

pub fn countCallArgs(arg_values: []const *ir.Value) ct.Error!CallArgCounts {
    return countCallArgsInto(&int_arg_regs, &float_arg_regs, arg_values);
}

pub fn countCallArgsInto(
    gpr_regs: []const Reg,
    fpr_regs: []const FReg,
    arg_values: []const *ir.Value,
) ct.Error!CallArgCounts {
    var int_count: usize = 0;
    var float_count: usize = 0;
    for (arg_values) |arg| {
        if (arg.ty.isVoid()) return error.Unsupported;
        if (!ct.typeSupported(arg.ty)) return error.Unsupported;
        switch (arg.ty.kind) {
            .float => {
                float_count += 1;
                if (float_count > fpr_regs.len) return error.Unsupported;
            },
            .int, .ptr, .ref => {
                int_count += 1;
                if (int_count > gpr_regs.len) return error.Unsupported;
            },
            else => return error.Unsupported,
        }
    }
    return .{ .int_count = int_count, .float_count = float_count };
}

fn parseGpr(name: []const u8) ?Reg {
    const reg = callconv_mod.riscv64Register(name) orelse return null;
    if (reg.class != .gpr) return null;
    return @intCast(reg.index);
}

fn parseFpr(name: []const u8) ?FReg {
    const reg = callconv_mod.riscv64Register(name) orelse return null;
    if (reg.class != .fpr) return null;
    return @intCast(reg.index);
}

pub fn resolve(
    arena: std.mem.Allocator,
    module: *const ir.Module,
    cc: ir.CallingConvention,
) !Convention {
    const name = switch (cc) {
        .custom => |n| n,
        else => return error.Unsupported,
    };
    if (name.len == 0) return error.Unsupported;
    const desc = module.findCallConv(name, .riscv64) orelse return error.Unsupported;
    if (desc.stack_align == 0 or !std.math.isPowerOfTwo(desc.stack_align)) {
        return error.Unsupported;
    }
    if (desc.stack_align > 1 << 20) return error.Unsupported;

    const args = try arena.alloc(Reg, desc.args.len);
    var seen_gpr = @as([32]bool, @splat(false));
    for (desc.args, 0..) |raw, i| {
        const reg = parseGpr(raw) orelse return error.Unsupported;
        if (seen_gpr[reg]) return error.Unsupported;
        seen_gpr[reg] = true;
        args[i] = reg;
    }

    const fp_args = try arena.alloc(FReg, desc.fp_args.len);
    var seen_fp = @as([32]bool, @splat(false));
    for (desc.fp_args, 0..) |raw, i| {
        const fpr = parseFpr(raw) orelse return error.Unsupported;
        if (seen_fp[fpr]) return error.Unsupported;
        seen_fp[fpr] = true;
        fp_args[i] = fpr;
    }

    const returns_gpr = try arena.alloc(Reg, desc.returns.len);
    const returns_fpr = try arena.alloc(FReg, desc.returns.len);
    var returns_gpr_count: usize = 0;
    var returns_fpr_count: usize = 0;
    var seen_ret_gpr = @as([32]bool, @splat(false));
    var seen_ret_fpr = @as([32]bool, @splat(false));
    for (desc.returns) |raw| {
        if (parseGpr(raw)) |reg| {
            if (seen_ret_gpr[reg]) return error.Unsupported;
            seen_ret_gpr[reg] = true;
            returns_gpr[returns_gpr_count] = reg;
            returns_gpr_count += 1;
            continue;
        }
        if (parseFpr(raw)) |fpr| {
            if (seen_ret_fpr[fpr]) return error.Unsupported;
            seen_ret_fpr[fpr] = true;
            returns_fpr[returns_fpr_count] = fpr;
            returns_fpr_count += 1;
            continue;
        }
        return error.Unsupported;
    }

    const preserved_buf = try arena.alloc(Preserved, desc.preserved.len);
    var preserved_count: usize = 0;
    var seen_preserved_gpr = @as([32]bool, @splat(false));
    var seen_preserved_fpr = @as([32]bool, @splat(false));
    for (desc.preserved) |raw| {
        if (parseGpr(raw)) |reg| {
            if (seen_preserved_gpr[reg]) return error.Unsupported;
            seen_preserved_gpr[reg] = true;
            preserved_buf[preserved_count] = .{ .gpr = reg };
            preserved_count += 1;
            if (seen_gpr[reg]) return error.Unsupported;
            for (returns_gpr[0..returns_gpr_count]) |ret_reg| {
                if (ret_reg == reg) return error.Unsupported;
            }
            continue;
        }
        if (parseFpr(raw)) |fpr| {
            if (seen_preserved_fpr[fpr]) return error.Unsupported;
            seen_preserved_fpr[fpr] = true;
            preserved_buf[preserved_count] = .{ .fpr = fpr };
            preserved_count += 1;
            if (seen_fp[fpr]) return error.Unsupported;
            for (returns_fpr[0..returns_fpr_count]) |ret_fpr| {
                if (ret_fpr == fpr) return error.Unsupported;
            }
            continue;
        }
        return error.Unsupported;
    }

    const preserved = preserved_buf[0..preserved_count];
    for (returns_gpr[0..returns_gpr_count]) |reg| {
        if (preservedHasGpr(preserved, reg)) return error.Unsupported;
    }
    for (returns_fpr[0..returns_fpr_count]) |fpr| {
        if (preservedHasFpr(preserved, fpr)) return error.Unsupported;
    }

    return .{
        .desc = desc,
        .args = args,
        .fp_args = fp_args,
        .returns_gpr = returns_gpr[0..returns_gpr_count],
        .returns_fpr = returns_fpr[0..returns_fpr_count],
        .preserved = preserved,
        .stack_align = desc.stack_align,
        .red_zone = desc.red_zone,
    };
}

pub fn resolveConvention(arena: std.mem.Allocator, func: *const ir.Function) !?Convention {
    switch (func.cc) {
        .c => return null,
        .custom => {
            const conv = try resolve(arena, func.module, func.cc);
            return conv;
        },
        else => return error.Unsupported,
    }
}

pub fn validateFunctionSignature(func: *const ir.Function, custom: ?*const Convention) ct.Error!void {
    if (custom) |conv| {
        if (!ct.typeSupported(func.ret_type)) return error.Unsupported;
        if (func.ret_type.kind == .tuple or func.ret_type.kind == .vector) return error.Unsupported;
        if (!func.ret_type.isVoid()) {
            _ = try conv.returnLocation(func.ret_type);
        }

        var int_params: usize = 0;
        var float_params: usize = 0;
        for (func.params.items) |param| {
            if (!ct.typeSupported(param.ty) or param.ty.isVoid()) return error.Unsupported;
            switch (param.ty.kind) {
                .float => {
                    if (param.ty.bits != 32 and param.ty.bits != 64) return error.Unsupported;
                    float_params += 1;
                    if (float_params > conv.fp_args.len) return error.Unsupported;
                },
                .int, .ptr, .ref => {
                    int_params += 1;
                    if (int_params > conv.args.len) return error.Unsupported;
                },
                else => return error.Unsupported,
            }
        }
        return;
    }

    if (func.cc != .c) return error.Unsupported;
    if (func.ret_type.isTuple()) {
        var float_results: usize = 0;
        for (func.ret_type.elems) |elem| {
            if (!ct.typeSupported(elem)) return error.Unsupported;
            if (elem.kind == .float) float_results += 1;
        }
        const int_results = func.ret_type.elems.len - float_results;
        if (func.ret_type.elems.len == 0 or int_results > 2 or float_results > 2) return error.Unsupported;
    } else if (!ct.typeSupported(func.ret_type)) {
        return error.Unsupported;
    }

    for (func.params.items) |param| {
        if (!ct.typeSupported(param.ty) or param.ty.isVoid()) return error.Unsupported;
        switch (param.ty.kind) {
            .float => if (param.ty.bits != 32 and param.ty.bits != 64) return error.Unsupported,
            .int, .ptr, .ref => {},
            else => return error.Unsupported,
        }
    }
}

pub fn cReturnLocation(ty: *const Type) ct.Error!ReturnLoc {
    if (ty.kind == .void) return .void;
    return switch (ty.kind) {
        .float => if (ty.bits == 32 or ty.bits == 64) .{ .fpr = F.fa0 } else error.Unsupported,
        .int, .ptr, .ref => .{ .gpr = R.a0 },
        else => error.Unsupported,
    };
}

pub fn returnLocationForMir(conv: ?*const Convention, ty: mir.MirType) ct.Error!ReturnLoc {
    if (ty.kind == .void) return .void;
    if (conv) |custom| {
        return switch (ty.kind) {
            .float => blk: {
                if (ty.bits != 32 and ty.bits != 64) return error.Unsupported;
                const fpr = custom.firstReturnFpr() orelse return error.Unsupported;
                break :blk .{ .fpr = fpr };
            },
            .int, .ptr, .ref => blk: {
                const reg = custom.firstReturnGpr() orelse return error.Unsupported;
                break :blk .{ .gpr = reg };
            },
            else => error.Unsupported,
        };
    }
    return switch (ty.kind) {
        .float => if (ty.bits == 32 or ty.bits == 64) .{ .fpr = F.fa0 } else error.Unsupported,
        .int, .ptr, .ref => .{ .gpr = R.a0 },
        else => error.Unsupported,
    };
}

pub fn returnLocEql(a: ReturnLoc, b: ReturnLoc) bool {
    return switch (a) {
        .void => switch (b) {
            .void => true,
            else => false,
        },
        .gpr => |ar| switch (b) {
            .gpr => |br| ar == br,
            else => false,
        },
        .fpr => |af| switch (b) {
            .fpr => |bf| af == bf,
            else => false,
        },
    };
}

pub fn cPreserved(arena: std.mem.Allocator) ![]Preserved {
    const list = try arena.alloc(Preserved, 23);
    const gprs = [_]Reg{ R.s1, R.s2, R.s3, R.s4, R.s5, R.s6, R.s7, R.s8, R.s9, R.s10, R.s11 };
    for (gprs, 0..) |reg, index| {
        list[index] = .{ .gpr = reg };
    }
    const fprs = [_]FReg{ F.fs0, F.fs1, F.fs2, F.fs3, F.fs4, F.fs5, F.fs6, F.fs7, F.fs8, F.fs9, F.fs10, F.fs11 };
    for (fprs, 0..) |fpr, index| {
        list[11 + index] = .{ .fpr = fpr };
    }
    return list;
}
pub const scratch_candidates = [_]Reg{
    R.t3, R.t4,  R.t5,  R.t6,
    R.a0, R.a1,  R.a2,  R.a3,
    R.a4, R.a5,  R.a6,  R.a7,
    R.s1, R.s2,  R.s3,  R.s4,
    R.s5, R.s6,  R.s7,  R.s8,
    R.s9, R.s10, R.s11,
};

pub fn pickScratch(excluded: *const [32]bool, preserved: []const Preserved, blocked: ?Reg) ?Reg {
    for (scratch_candidates) |candidate| {
        if (excluded[candidate]) continue;
        if (blocked) |reg| if (reg == candidate) continue;
        if (preservedHasGpr(preserved, candidate)) continue;
        return candidate;
    }
    return null;
}

pub fn functionHasAlloca(func: *const ir.Function) bool {
    for (func.values.items) |value| {
        if (value.op == .alloca) return true;
    }
    return false;
}

pub fn functionHasTailCall(func: *const ir.Function) bool {
    for (func.values.items) |value| {
        if (value.op != .call) continue;
        const info = switch (value.extra) {
            .call => |call| call,
            else => continue,
        };
        if (info.tail) return true;
    }
    return false;
}

pub fn functionHasCustomNonTailCall(func: *const ir.Function) bool {
    for (func.values.items) |value| {
        if (value.op != .call) continue;
        const info = switch (value.extra) {
            .call => |call| call,
            else => continue,
        };
        if (info.tail) continue;
        switch (info.cc) {
            .custom => return true,
            else => {},
        }
    }
    return false;
}

pub fn needsSlotMode(func: *const ir.Function) bool {
    if (func.cc != .c) return true;
    for (func.values.items) |value| {
        if (value.op != .call) continue;
        const info = switch (value.extra) {
            .call => |call| call,
            else => continue,
        };
        if (info.tail) return true;
        switch (info.cc) {
            .c => {},
            .custom => return true,
            else => return true,
        }
    }
    return false;
}

pub fn collectParamArgRegs(conv: ?*const Convention, func: *const ir.Function, excluded: *[32]bool) void {
    var int_index: usize = 0;
    for (func.params.items) |param| {
        switch (param.ty.kind) {
            .int, .ptr, .ref => {
                const reg: ?Reg = if (conv) |custom|
                    (if (int_index < custom.args.len) custom.args[int_index] else null)
                else
                    (if (int_index < int_arg_regs.len) int_arg_regs[int_index] else null);
                if (reg) |gpr| excluded[gpr] = true;
                int_index += 1;
            },
            else => {},
        }
    }
}

pub fn collectObligationGprs(obligations: []const Preserved, excluded: *[32]bool) void {
    for (obligations) |item| {
        switch (item) {
            .gpr => |reg| excluded[reg] = true,
            .fpr => {},
        }
    }
}

pub fn collectReturnGprs(conv: ?*const Convention, func: *const ir.Function, excluded: *[32]bool) void {
    if (conv) |custom| {
        if (func.ret_type.isVoid()) return;
        const loc = custom.returnLocation(func.ret_type) catch return;
        switch (loc) {
            .gpr => |reg| excluded[reg] = true,
            else => {},
        }
        return;
    }
    if (func.ret_type.isVoid()) return;
    if (func.ret_type.isTuple()) {
        excluded[R.a0] = true;
        excluded[R.a1] = true;
        return;
    }
    if (func.ret_type.kind != .float) {
        excluded[R.a0] = true;
    }
}
