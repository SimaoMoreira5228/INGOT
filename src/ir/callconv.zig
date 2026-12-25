const std = @import("std");

pub const TargetArch = enum(u8) {
    x86_64 = 0,
    aarch64 = 1,
    riscv64 = 2,

    pub fn parseName(text: []const u8) ?TargetArch {
        if (std.mem.eql(u8, text, "x86_64")) return .x86_64;
        if (std.mem.eql(u8, text, "aarch64")) return .aarch64;
        if (std.mem.eql(u8, text, "riscv64")) return .riscv64;
        return null;
    }

    pub fn name(self: TargetArch) []const u8 {
        return @tagName(self);
    }
};

pub const CallingConvention = union(enum) {
    c,
    fast,
    cold,
    preserve_most,
    preserve_none,
    win64,
    custom: []const u8,

    // NOTE: these name their own registers, unlike the conventions that follow the target's C ABI.
    pub fn hasRegisterAssignment(self: CallingConvention) bool {
        return self == .custom or self == .win64;
    }

    pub fn eql(a: CallingConvention, b: CallingConvention) bool {
        return switch (a) {
            .c => switch (b) {
                .c => true,
                else => false,
            },
            .fast => switch (b) {
                .fast => true,
                else => false,
            },
            .cold => switch (b) {
                .cold => true,
                else => false,
            },
            .preserve_most => switch (b) {
                .preserve_most => true,
                else => false,
            },
            .preserve_none => switch (b) {
                .preserve_none => true,
                else => false,
            },
            .win64 => switch (b) {
                .win64 => true,
                else => false,
            },
            .custom => |an| switch (b) {
                .custom => |bn| std.mem.eql(u8, an, bn),
                else => false,
            },
        };
    }

    pub fn isC(self: CallingConvention) bool {
        return switch (self) {
            .c => true,
            else => false,
        };
    }
};

pub const CallConvDesc = struct {
    name: []const u8,
    target: TargetArch,
    args: []const []const u8 = &.{},
    fp_args: []const []const u8 = &.{},
    returns: []const []const u8 = &.{},
    preserved: []const []const u8 = &.{},
    stack_align: u32 = 16,
    red_zone: bool = true,
};

pub const X86RegisterClass = enum {
    gpr,
    xmm,
};

pub fn x86RegisterClass(name: []const u8) ?X86RegisterClass {
    const gprs = [_][]const u8{
        "rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi",
        "r8",  "r9",  "r10", "r11", "r12", "r13", "r14", "r15",
    };
    for (gprs) |reg| {
        if (std.mem.eql(u8, name, reg)) return .gpr;
    }
    if (!std.mem.startsWith(u8, name, "xmm")) return null;
    if (name.len == 3) return null;

    const digits = name[3..];
    if (digits.len > 1 and digits[0] == '0') return null;
    const index = std.fmt.parseInt(u8, digits, 10) catch return null;
    if (index > 15) return null;
    return .xmm;
}

pub fn x86RegisterIsFrame(name: []const u8) bool {
    return std.mem.eql(u8, name, "rsp") or std.mem.eql(u8, name, "rbp");
}

pub const Aarch64RegisterClass = enum {
    gpr,
    fpr,
};

pub const Aarch64Register = struct {
    class: Aarch64RegisterClass,
    index: u5,
};

pub fn aarch64Register(name: []const u8) ?Aarch64Register {
    if (name.len < 2 or name.len > 3) return null;
    const digits = name[1..];
    if (digits.len == 2 and digits[0] == '0') return null;
    for (digits) |ch| {
        if (ch < '0' or ch > '9') return null;
    }
    const index = std.fmt.parseInt(u8, digits, 10) catch return null;
    switch (name[0]) {
        'x' => {
            if (index > 30) return null;
            return .{ .class = .gpr, .index = @intCast(index) };
        },
        'v', 's', 'd' => {
            if (index > 31) return null;
            return .{ .class = .fpr, .index = @intCast(index) };
        },
        else => return null,
    }
}

pub const RiscvRegisterClass = enum {
    gpr,
    fpr,
};

pub const RiscvRegister = struct {
    class: RiscvRegisterClass,
    index: u6,
};

fn parseRiscvNumber(digits: []const u8) ?u6 {
    if (digits.len == 0 or digits.len > 2) return null;
    if (digits.len > 1 and digits[0] == '0') return null;
    for (digits) |ch| {
        if (ch < '0' or ch > '9') return null;
    }
    const index = std.fmt.parseInt(u8, digits, 10) catch return null;
    if (index > 31) return null;
    return @intCast(index);
}

pub fn riscv64Register(name: []const u8) ?RiscvRegister {
    if (name.len >= 2 and name[0] == 'x') {
        const index = parseRiscvNumber(name[1..]) orelse return null;
        return .{ .class = .gpr, .index = index };
    }
    if (name.len >= 2 and name[0] == 'f') {
        if (parseRiscvNumber(name[1..])) |index| {
            return .{ .class = .fpr, .index = index };
        }
    }

    const gpr_aliases = [_]struct { []const u8, u6 }{
        .{ "zero", 0 }, .{ "ra", 1 },  .{ "sp", 2 },   .{ "gp", 3 },   .{ "tp", 4 },
        .{ "t0", 5 },   .{ "t1", 6 },  .{ "t2", 7 },   .{ "s0", 8 },   .{ "fp", 8 },
        .{ "s1", 9 },   .{ "a0", 10 }, .{ "a1", 11 },  .{ "a2", 12 },  .{ "a3", 13 },
        .{ "a4", 14 },  .{ "a5", 15 }, .{ "a6", 16 },  .{ "a7", 17 },  .{ "s2", 18 },
        .{ "s3", 19 },  .{ "s4", 20 }, .{ "s5", 21 },  .{ "s6", 22 },  .{ "s7", 23 },
        .{ "s8", 24 },  .{ "s9", 25 }, .{ "s10", 26 }, .{ "s11", 27 }, .{ "t3", 28 },
        .{ "t4", 29 },  .{ "t5", 30 }, .{ "t6", 31 },
    };
    for (gpr_aliases) |pair| {
        if (std.mem.eql(u8, name, pair[0])) return .{ .class = .gpr, .index = pair[1] };
    }

    const fpr_aliases = [_]struct { []const u8, u6 }{
        .{ "ft0", 0 },  .{ "ft1", 1 },  .{ "ft2", 2 },   .{ "ft3", 3 },
        .{ "ft4", 4 },  .{ "ft5", 5 },  .{ "ft6", 6 },   .{ "ft7", 7 },
        .{ "fs0", 8 },  .{ "fs1", 9 },  .{ "fa0", 10 },  .{ "fa1", 11 },
        .{ "fa2", 12 }, .{ "fa3", 13 }, .{ "fa4", 14 },  .{ "fa5", 15 },
        .{ "fa6", 16 }, .{ "fa7", 17 }, .{ "fs2", 18 },  .{ "fs3", 19 },
        .{ "fs4", 20 }, .{ "fs5", 21 }, .{ "fs6", 22 },  .{ "fs7", 23 },
        .{ "fs8", 24 }, .{ "fs9", 25 }, .{ "fs10", 26 }, .{ "fs11", 27 },
        .{ "ft8", 28 }, .{ "ft9", 29 }, .{ "ft10", 30 }, .{ "ft11", 31 },
    };
    for (fpr_aliases) |pair| {
        if (std.mem.eql(u8, name, pair[0])) return .{ .class = .fpr, .index = pair[1] };
    }
    return null;
}

pub fn riscv64RegisterIsReserved(reg: RiscvRegister) bool {
    if (reg.class != .gpr) return false;
    return switch (reg.index) {
        0, 1, 2, 3, 4, 8 => true,
        else => false,
    };
}

pub fn aarch64RegisterIsFrame(reg: Aarch64Register) bool {
    return reg.class == .gpr and (reg.index == 29 or reg.index == 30);
}

fn dupeCanonicalList(
    alloc: std.mem.Allocator,
    target: TargetArch,
    list: []const []const u8,
) ![]const []const u8 {
    if (list.len == 0) return &.{};
    const out = try alloc.alloc([]const u8, list.len);
    for (list, 0..) |item, i| {
        if (target == .riscv64) {
            const reg = riscv64Register(item) orelse {
                out[i] = try alloc.dupe(u8, item);
                continue;
            };
            const prefix: u8 = if (reg.class == .gpr) 'x' else 'f';
            var buf: [4]u8 = undefined;
            buf[0] = prefix;
            if (reg.index >= 10) {
                buf[1] = '0' + @as(u8, reg.index / 10);
                buf[2] = '0' + @as(u8, reg.index % 10);
                out[i] = try alloc.dupe(u8, buf[0..3]);
            } else {
                buf[1] = '0' + @as(u8, reg.index);
                out[i] = try alloc.dupe(u8, buf[0..2]);
            }
            continue;
        }
        if (target != .aarch64) {
            out[i] = try alloc.dupe(u8, item);
            continue;
        }
        const reg = aarch64Register(item) orelse {
            out[i] = try alloc.dupe(u8, item);
            continue;
        };
        const prefix: u8 = if (reg.class == .gpr) 'x' else 'v';
        var buf: [4]u8 = undefined;
        buf[0] = prefix;
        if (reg.index >= 10) {
            buf[1] = '0' + @as(u8, reg.index / 10);
            buf[2] = '0' + @as(u8, reg.index % 10);
            out[i] = try alloc.dupe(u8, buf[0..3]);
        } else {
            buf[1] = '0' + @as(u8, reg.index);
            out[i] = try alloc.dupe(u8, buf[0..2]);
        }
    }
    return out;
}

fn callConvKey(buf: []u8, name: []const u8, target: TargetArch) ?[]const u8 {
    const target_name = target.name();
    const total = name.len + 1 + target_name.len;
    if (total > buf.len) return null;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    @memcpy(buf[name.len + 1 ..][0..target_name.len], target_name);
    return buf[0..total];
}

fn makeCallConvKey(alloc: std.mem.Allocator, name: []const u8, target: TargetArch) ![]const u8 {
    const target_name = target.name();
    const total = name.len + 1 + target_name.len;
    const key = try alloc.alloc(u8, total);
    @memcpy(key[0..name.len], name);
    key[name.len] = 0;
    @memcpy(key[name.len + 1 ..][0..target_name.len], target_name);
    return key;
}

pub fn findCallConv(module: anytype, name: []const u8, target: TargetArch) ?*const CallConvDesc {
    var buf: [512]u8 = undefined;
    if (callConvKey(&buf, name, target)) |key| {
        if (module.callconv_map.get(key)) |desc| return desc;
    }
    for (module.callconvs.items) |desc| {
        if (desc.target != target) continue;
        if (std.mem.eql(u8, desc.name, name)) return desc;
    }
    return null;
}

pub fn hasCallConvNamed(module: anytype, name: []const u8) bool {
    for (module.callconvs.items) |desc| {
        if (std.mem.eql(u8, desc.name, name)) return true;
    }
    return false;
}

pub fn addCallConv(module: anytype, desc: CallConvDesc) !*CallConvDesc {
    if (findCallConv(module, desc.name, desc.target) != null) return error.DuplicateCallConv;
    const alloc = module.ctx.alloc;
    const name = try alloc.dupe(u8, desc.name);
    const args = try dupeCanonicalList(alloc, desc.target, desc.args);
    const fp_args = try dupeCanonicalList(alloc, desc.target, desc.fp_args);
    const returns = try dupeCanonicalList(alloc, desc.target, desc.returns);
    const preserved = try dupeCanonicalList(alloc, desc.target, desc.preserved);
    const owned = try alloc.create(CallConvDesc);
    owned.* = .{
        .name = name,
        .target = desc.target,
        .args = args,
        .fp_args = fp_args,
        .returns = returns,
        .preserved = preserved,
        .stack_align = desc.stack_align,
        .red_zone = desc.red_zone,
    };
    const key = try makeCallConvKey(alloc, name, desc.target);
    try module.callconvs.append(alloc, owned);
    try module.callconv_map.put(key, owned);
    return owned;
}

pub const VerifyError = error{
    DuplicateCallConv,
    InvalidCallConv,
};

pub fn verifyModuleCallConvs(module: anytype) VerifyError!void {
    for (module.callconvs.items, 0..) |desc, i| {
        try verifyCallConv(desc);
        for (module.callconvs.items[0..i]) |previous| {
            if (previous.target != desc.target) continue;
            if (std.mem.eql(u8, previous.name, desc.name)) return error.DuplicateCallConv;
        }
    }
}

pub fn verifyCallConv(desc: *const CallConvDesc) VerifyError!void {
    if (desc.name.len == 0) return error.InvalidCallConv;
    if (desc.stack_align == 0 or !std.math.isPowerOfTwo(desc.stack_align)) {
        return error.InvalidCallConv;
    }
    switch (desc.target) {
        .x86_64 => {
            try validateRegList(desc.args, .gpr, false);
            try validateRegList(desc.fp_args, .xmm, false);
            try validateRegList(desc.returns, null, false);
            try validateRegList(desc.preserved, null, false);
        },
        .aarch64 => {
            try validateAarch64RegList(desc.args, .gpr, false);
            try validateAarch64RegList(desc.fp_args, .fpr, false);
            try validateAarch64RegList(desc.returns, null, false);
            try validateAarch64RegList(desc.preserved, null, true);
        },
        .riscv64 => {
            try validateRiscv64RegList(desc.args, .gpr);
            try validateRiscv64RegList(desc.fp_args, .fpr);
            try validateRiscv64RegList(desc.returns, null);
            try validateRiscv64RegList(desc.preserved, null);
            try validateRiscv64Disjoint(desc);
        },
    }
}

fn validateRiscv64RegList(
    list: []const []const u8,
    required_class: ?RiscvRegisterClass,
) VerifyError!void {
    var seen_gpr = @as([32]bool, @splat(false));
    var seen_fpr = @as([32]bool, @splat(false));
    for (list) |name| {
        const reg = riscv64Register(name) orelse return error.InvalidCallConv;
        if (riscv64RegisterIsReserved(reg)) return error.InvalidCallConv;
        if (required_class) |expected| {
            if (reg.class != expected) return error.InvalidCallConv;
        }
        if (reg.class == .gpr) {
            if (seen_gpr[reg.index]) return error.InvalidCallConv;
            seen_gpr[reg.index] = true;
        } else {
            if (seen_fpr[reg.index]) return error.InvalidCallConv;
            seen_fpr[reg.index] = true;
        }
    }
}

fn riscv64ListHas(list: []const []const u8, target: RiscvRegister) bool {
    for (list) |name| {
        const reg = riscv64Register(name) orelse continue;
        if (reg.class == target.class and reg.index == target.index) return true;
    }
    return false;
}

fn validateRiscv64Disjoint(desc: *const CallConvDesc) VerifyError!void {
    for (desc.preserved) |name| {
        const reg = riscv64Register(name) orelse return error.InvalidCallConv;
        if (riscv64ListHas(desc.args, reg)) return error.InvalidCallConv;
        if (riscv64ListHas(desc.fp_args, reg)) return error.InvalidCallConv;
        if (riscv64ListHas(desc.returns, reg)) return error.InvalidCallConv;
    }
}

fn validateAarch64RegList(
    list: []const []const u8,
    required_class: ?Aarch64RegisterClass,
    allow_frame: bool,
) VerifyError!void {
    var seen_gpr = @as([32]bool, @splat(false));
    var seen_fpr = @as([32]bool, @splat(false));
    for (list) |name| {
        const reg = aarch64Register(name) orelse return error.InvalidCallConv;
        if (required_class) |expected| {
            if (reg.class != expected) return error.InvalidCallConv;
        }
        if (reg.class == .gpr) {
            if (!allow_frame and aarch64RegisterIsFrame(reg)) return error.InvalidCallConv;
            if (seen_gpr[reg.index]) return error.InvalidCallConv;
            seen_gpr[reg.index] = true;
        } else {
            if (seen_fpr[reg.index]) return error.InvalidCallConv;
            seen_fpr[reg.index] = true;
        }
    }
}

fn validateRegList(
    list: []const []const u8,
    required_class: ?X86RegisterClass,
    generic: bool,
) VerifyError!void {
    for (list, 0..) |name, i| {
        if (name.len == 0) return error.InvalidCallConv;
        if (!generic) {
            const class = x86RegisterClass(name) orelse return error.InvalidCallConv;
            if (required_class) |expected| {
                if (class != expected) return error.InvalidCallConv;
            }
            if (class == .gpr and x86RegisterIsFrame(name)) {
                return error.InvalidCallConv;
            }
        }
        for (list[0..i]) |previous| {
            if (std.mem.eql(u8, previous, name)) return error.InvalidCallConv;
        }
    }
}
