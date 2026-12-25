const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const encode = @import("x86_64_gen");

const Reg = encode.Reg;
const Type = types.Type;

pub const Xmm = u8;

pub const Preserved = union(enum) {
    gpr: Reg,
    xmm: Xmm,
};

pub const ReturnLoc = union(enum) {
    void,
    gpr: Reg,
    xmm: Xmm,
};

pub const Convention = struct {
    desc: *const ir.CallConvDesc,
    args: []Reg,
    fp_args: []Xmm,
    returns_gpr: []Reg,
    returns_xmm: []Xmm,
    preserved: []Preserved,
    stack_align: u32,
    red_zone: bool,
    // NOTE: an argument's position picks its register, and later ones follow the shadow space on the stack.
    positional: bool = false,

    pub fn firstReturnGpr(self: *const Convention) ?Reg {
        if (self.returns_gpr.len == 0) return null;
        return self.returns_gpr[0];
    }

    pub fn firstReturnXmm(self: *const Convention) ?Xmm {
        if (self.returns_xmm.len == 0) return null;
        return self.returns_xmm[0];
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
                const xmm = self.firstReturnXmm() orelse return error.Unsupported;
                return .{ .xmm = xmm };
            },
            .vector => return .{ .xmm = self.firstReturnXmm() orelse return error.Unsupported },
            else => return error.Unsupported,
        }
    }

    pub fn isPreservedGpr(self: *const Convention, reg: Reg) bool {
        for (self.preserved) |item| {
            switch (item) {
                .gpr => |candidate| if (candidate == reg) return true,
                else => {},
            }
        }
        return false;
    }

    pub fn isPreservedXmm(self: *const Convention, xmm: Xmm) bool {
        for (self.preserved) |item| {
            switch (item) {
                .xmm => |candidate| if (candidate == xmm) return true,
                else => {},
            }
        }
        return false;
    }

    pub fn usesArgGpr(self: *const Convention, reg: Reg) bool {
        for (self.args) |candidate| {
            if (candidate == reg) return true;
        }
        return false;
    }
};

const win64_desc = ir.CallConvDesc{
    .name = "win64",
    .target = .x86_64,
    .args = &.{},
    .fp_args = &.{},
    .returns = &.{},
    .preserved = &.{},
};

var win64_args = [_]Reg{ .rcx, .rdx, .r8, .r9 };
var win64_fp_args = [_]Xmm{ 0, 1, 2, 3 };
var win64_returns = [_]Reg{.rax};
var win64_fp_returns = [_]Xmm{0};
var win64_preserved = [_]Preserved{
    .{ .gpr = .rbx }, .{ .gpr = .rbp }, .{ .gpr = .rsi }, .{ .gpr = .rdi }, .{ .gpr = .r12 },
    .{ .gpr = .r13 }, .{ .gpr = .r14 }, .{ .gpr = .r15 }, .{ .xmm = 6 },    .{ .xmm = 7 },
    .{ .xmm = 8 },    .{ .xmm = 9 },    .{ .xmm = 10 },   .{ .xmm = 11 },   .{ .xmm = 12 },
    .{ .xmm = 13 },   .{ .xmm = 14 },   .{ .xmm = 15 },
};

const win64 = Convention{
    .desc = &win64_desc,
    .args = &win64_args,
    .fp_args = &win64_fp_args,
    .returns_gpr = &win64_returns,
    .returns_xmm = &win64_fp_returns,
    .preserved = &win64_preserved,
    .stack_align = 16,
    .red_zone = false,
    .positional = true,
};

fn parseGpr(name: []const u8) ?Reg {
    const pairs = [_]struct { []const u8, Reg }{
        .{ "rax", .rax }, .{ "rcx", .rcx }, .{ "rdx", .rdx }, .{ "rbx", .rbx },
        .{ "rsp", .rsp }, .{ "rbp", .rbp }, .{ "rsi", .rsi }, .{ "rdi", .rdi },
        .{ "r8", .r8 },   .{ "r9", .r9 },   .{ "r10", .r10 }, .{ "r11", .r11 },
        .{ "r12", .r12 }, .{ "r13", .r13 }, .{ "r14", .r14 }, .{ "r15", .r15 },
    };
    for (pairs) |pair| {
        if (std.mem.eql(u8, name, pair[0])) return pair[1];
    }
    return null;
}

fn parseXmm(name: []const u8) ?Xmm {
    if (!std.mem.startsWith(u8, name, "xmm")) return null;
    if (name.len <= 3) return null;
    const digits = name[3..];
    if (digits.len > 1 and digits[0] == '0') return null;
    const index = std.fmt.parseInt(u8, digits, 10) catch return null;
    if (index > 15) return null;
    return index;
}

fn isFrameReg(reg: Reg) bool {
    return reg == .rsp or reg == .rbp;
}

pub fn resolve(
    arena: std.mem.Allocator,
    module: *const ir.Module,
    cc: ir.CallingConvention,
) !Convention {
    const name = switch (cc) {
        .custom => |n| n,
        .win64 => return win64,
        else => return error.Unsupported,
    };
    if (name.len == 0) return error.Unsupported;
    const desc = module.findCallConv(name, .x86_64) orelse return error.Unsupported;
    if (desc.stack_align == 0 or !std.math.isPowerOfTwo(desc.stack_align)) {
        return error.Unsupported;
    }
    if (desc.stack_align > 1 << 20) return error.Unsupported;

    const args = try arena.alloc(Reg, desc.args.len);
    var seen_gpr = @as([16]bool, @splat(false));
    for (desc.args, 0..) |raw, i| {
        const reg = parseGpr(raw) orelse return error.Unsupported;
        if (isFrameReg(reg)) return error.Unsupported;
        if (seen_gpr[@backingInt(reg)]) return error.Unsupported;
        seen_gpr[@backingInt(reg)] = true;
        args[i] = reg;
    }

    const fp_args = try arena.alloc(Xmm, desc.fp_args.len);
    var seen_fp = @as([16]bool, @splat(false));
    for (desc.fp_args, 0..) |raw, i| {
        const xmm = parseXmm(raw) orelse return error.Unsupported;
        if (seen_fp[xmm]) return error.Unsupported;
        seen_fp[xmm] = true;
        fp_args[i] = xmm;
    }

    var returns_gpr_count: usize = 0;
    var returns_xmm_count: usize = 0;
    var seen_ret_gpr = @as([16]bool, @splat(false));
    var seen_ret_xmm = @as([16]bool, @splat(false));
    for (desc.returns) |raw| {
        if (parseGpr(raw)) |reg| {
            if (isFrameReg(reg)) return error.Unsupported;
            if (seen_ret_gpr[@backingInt(reg)]) return error.Unsupported;
            seen_ret_gpr[@backingInt(reg)] = true;
            returns_gpr_count += 1;
            continue;
        }
        if (parseXmm(raw)) |xmm| {
            if (seen_ret_xmm[xmm]) return error.Unsupported;
            seen_ret_xmm[xmm] = true;
            returns_xmm_count += 1;
            continue;
        }
        return error.Unsupported;
    }
    const returns_gpr = try arena.alloc(Reg, returns_gpr_count);
    const returns_xmm = try arena.alloc(Xmm, returns_xmm_count);
    var gpr_index: usize = 0;
    var xmm_index: usize = 0;
    for (desc.returns) |raw| {
        if (parseGpr(raw)) |reg| {
            returns_gpr[gpr_index] = reg;
            gpr_index += 1;
        } else if (parseXmm(raw)) |xmm| {
            returns_xmm[xmm_index] = xmm;
            xmm_index += 1;
        }
    }

    const preserved = try arena.alloc(Preserved, desc.preserved.len);
    var seen_preserved_gpr = @as([16]bool, @splat(false));
    var seen_preserved_xmm = @as([16]bool, @splat(false));
    for (desc.preserved, 0..) |raw, i| {
        if (parseGpr(raw)) |reg| {
            if (isFrameReg(reg)) return error.Unsupported;
            if (seen_preserved_gpr[@backingInt(reg)]) return error.Unsupported;
            seen_preserved_gpr[@backingInt(reg)] = true;
            preserved[i] = .{ .gpr = reg };
            continue;
        }
        if (parseXmm(raw)) |xmm| {
            if (seen_preserved_xmm[xmm]) return error.Unsupported;
            seen_preserved_xmm[xmm] = true;
            preserved[i] = .{ .xmm = xmm };
            continue;
        }
        return error.Unsupported;
    }

    return .{
        .desc = desc,
        .args = args,
        .fp_args = fp_args,
        .returns_gpr = returns_gpr,
        .returns_xmm = returns_xmm,
        .preserved = preserved,
        .stack_align = desc.stack_align,
        .red_zone = desc.red_zone,
    };
}
