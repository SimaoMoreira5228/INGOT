const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const encode = @import("riscv64_gen");
const abi = @import("../abi.zig");

const R = encode.Regs;

fn namedRegisters(func: *const mir.Function) usize {
    var count: usize = 0;
    var floats: usize = 0;
    for (func.params, 0..) |vreg, i| {
        const place = if (i < func.param_places.len) func.param_places[i] else .assigned;
        if (place == .stack) continue;
        if (func.vregs[vreg].ty.kind == .float and place != .integer and floats < abi.float_arg_regs.len) {
            floats += 1;
        } else {
            count += 1;
        }
    }
    return @min(count, abi.int_arg_regs.len);
}

pub fn unnamedBytes(func: *const mir.Function) u32 {
    return @intCast((abi.int_arg_regs.len - namedRegisters(func)) * 8);
}

pub fn saveBytes(func: *const mir.Function) u32 {
    if (!func.variadic) return 0;
    return std.mem.alignForward(u32, unnamedBytes(func), 16);
}

// NOTE: the unnamed registers end exactly where the caller's stack arguments begin, so va_arg walks both.
pub fn emitSaveArea(self: anytype) !void {
    if (self.va_save_bytes == 0) return;
    try self.adjustSpWithScratch(-@as(i64, self.va_save_bytes), self.prologue_scratch);

    const first = namedRegisters(self.func);
    const start = self.va_save_bytes - unnamedBytes(self.func);
    for (abi.int_arg_regs[first..], 0..) |reg, i| {
        try encode.encode_SD(self.enc, reg, R.sp, @intCast(start + i * 8));
    }
}
