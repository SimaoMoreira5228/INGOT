const std = @import("std");
const ir = @import("../../ir/mod.zig");
const mir = @import("../mod.zig");
const object_types = @import("../../emit/types.zig");

pub const Guard = union(enum) {
    thread_pointer,
    symbol: []const u8,
};

pub fn platformGuard(arch: object_types.Arch, runtime: object_types.RuntimeAbi) Guard {
    return switch (runtime) {
        .windows => .{ .symbol = "__security_cookie" },
        .linux => if (arch == .x86_64) .thread_pointer else .{ .symbol = "__stack_chk_guard" },
        .posix => .{ .symbol = "__stack_chk_guard" },
    };
}

pub fn allocaBytes(v: *const ir.Value) !u32 {
    const info = switch (v.extra) {
        .alloca => |a| a,
        else => return error.Unsupported,
    };
    const elem_size = info.elem_ty.sizeBytes();
    var count: u64 = 1;
    if (v.operands.len == 1) {
        const count_value = v.operands[0];
        if (count_value.op != .const_int) return error.Unsupported;
        const bytes = switch (count_value.extra) {
            .int_const => |b| b,
            else => return error.Unsupported,
        };
        const raw = ir.intConstToU64(bytes) orelse return error.Unsupported;
        if (raw > std.math.maxInt(u32)) return error.Unsupported;
        count = raw;
    }
    const total = std.math.mul(u64, elem_size, count) catch return error.OutputTooLarge;
    const size = @max(total, 1);
    if (size > std.math.maxInt(u32)) return error.OutputTooLarge;
    return @intCast(size);
}

pub fn mirNeedsCanary(func: *const mir.Function) bool {
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op == .alloca or inst.op == .alloca_dynamic) return true;
        }
    }
    return false;
}
