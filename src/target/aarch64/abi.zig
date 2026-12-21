const std = @import("std");
const ir = @import("../../ir/ir.zig");
const types = @import("../../ir/types.zig");
const callconv_mod = @import("../../ir/callconv.zig");
const encode = @import("aarch64_gen");
const ct = @import("codegen_types.zig");

const Reg = encode.Reg;
const FReg = encode.FReg;
const R = encode.Regs;
const Type = types.Type;

pub const int_arg_regs = [_]Reg{ R.x0, R.x1, R.x2, R.x3, R.x4, R.x5, R.x6, R.x7 };
pub const float_arg_regs = [_]FReg{ 0, 1, 2, 3, 4, 5, 6, 7 };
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

    pub fn isPreservedGpr(self: *const Convention, reg: Reg) bool {
        return preservedHasGpr(self.preserved, reg);
    }

    pub fn isPreservedFpr(self: *const Convention, fpr: FReg) bool {
        return preservedHasFpr(self.preserved, fpr);
    }

    pub fn usesArgGpr(self: *const Convention, reg: Reg) bool {
        for (self.args) |candidate| {
            if (candidate == reg) return true;
        }
        return false;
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

pub fn preservedHasFpr(preserved: []const Preserved, fpr: FReg) bool {
    for (preserved) |item| {
        switch (item) {
            .fpr => |candidate| if (candidate == fpr) return true,
            else => {},
        }
    }
    return false;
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
    const reg = callconv_mod.aarch64Register(name) orelse return null;
    if (reg.class != .gpr) return null;
    return reg.index;
}

fn parseFpr(name: []const u8) ?FReg {
    const reg = callconv_mod.aarch64Register(name) orelse return null;
    if (reg.class != .fpr) return null;
    return reg.index;
}

fn isFrameGpr(reg: Reg) bool {
    return reg == R.x29 or reg == R.x30;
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
    const desc = module.findCallConv(name, .aarch64) orelse return error.Unsupported;
    if (desc.stack_align == 0 or !std.math.isPowerOfTwo(desc.stack_align)) {
        return error.Unsupported;
    }
    if (desc.stack_align > 1 << 20) return error.Unsupported;

    const args = try arena.alloc(Reg, desc.args.len);
    var seen_gpr = @as([32]bool, @splat(false));
    for (desc.args, 0..) |raw, i| {
        const reg = parseGpr(raw) orelse return error.Unsupported;
        if (isFrameGpr(reg)) return error.Unsupported;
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
            if (isFrameGpr(reg)) return error.Unsupported;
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
            if (isFrameGpr(reg)) continue;
            preserved_buf[preserved_count] = .{ .gpr = reg };
            preserved_count += 1;
            continue;
        }
        if (parseFpr(raw)) |fpr| {
            if (seen_preserved_fpr[fpr]) return error.Unsupported;
            seen_preserved_fpr[fpr] = true;
            preserved_buf[preserved_count] = .{ .fpr = fpr };
            preserved_count += 1;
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
                    if (param.ty.kind == .int and !ct.intWidthValid(param.ty.bits)) {
                        return error.Unsupported;
                    }
                    int_params += 1;
                    if (int_params > conv.args.len) return error.Unsupported;
                },
                else => return error.Unsupported,
            }
        }
        return;
    }

    if (func.cc != .c) return error.Unsupported;
    if (!ct.typeSupported(func.ret_type)) return error.Unsupported;

    var int_params: usize = 0;
    var float_params: usize = 0;
    for (func.params.items) |param| {
        if (!ct.typeSupported(param.ty) or param.ty.isVoid()) return error.Unsupported;
        switch (param.ty.kind) {
            .float => {
                float_params += 1;
                if (float_params > max_float_args) return error.Unsupported;
            },
            .int, .ptr, .ref => {
                int_params += 1;
                if (int_params > max_int_args) return error.Unsupported;
            },
            else => return error.Unsupported,
        }
    }
}

pub fn cPreserved(arena: std.mem.Allocator) ![]Preserved {
    const list = try arena.alloc(Preserved, 18);
    list[0] = .{ .gpr = R.x19 };
    list[1] = .{ .gpr = R.x20 };
    list[2] = .{ .gpr = R.x21 };
    list[3] = .{ .gpr = R.x22 };
    list[4] = .{ .gpr = R.x23 };
    list[5] = .{ .gpr = R.x24 };
    list[6] = .{ .gpr = R.x25 };
    list[7] = .{ .gpr = R.x26 };
    list[8] = .{ .gpr = R.x27 };
    list[9] = .{ .gpr = R.x28 };
    list[10] = .{ .fpr = 8 };
    list[11] = .{ .fpr = 9 };
    list[12] = .{ .fpr = 10 };
    list[13] = .{ .fpr = 11 };
    list[14] = .{ .fpr = 12 };
    list[15] = .{ .fpr = 13 };
    list[16] = .{ .fpr = 14 };
    list[17] = .{ .fpr = 15 };
    return list;
}
