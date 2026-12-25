const std = @import("std");
const ir = @import("../../ir/mod.zig");
const call_verify = @import("../../ir/call_verify.zig");
const checked = @import("checked.zig");

fn followsPlatform(cc: ir.CallingConvention) bool {
    return cc == .c or cc == .fast or cc == .cold;
}

// NOTE: every function changes before any call is checked, since a tail call compares both ends.
pub fn useWindowsConvention(module: *ir.Module) (error{Unsupported} || std.mem.Allocator.Error)!void {
    // NOTE: only the MIR backend knows `win64`, and it has no null check of its own.
    for (module.functions.items) |func| {
        _ = try checked.lowerNullChecks(func);
    }

    for (module.functions.items) |func| {
        if (!followsPlatform(func.cc)) continue;
        func.cc = .win64;
        call_verify.verifyWin64Function(func) catch return error.Unsupported;
    }

    for (module.functions.items) |func| {
        for (func.values.items) |value| {
            if (value.block == null or value.extra != .call) continue;

            var info = value.extra.call;
            if (!followsPlatform(info.cc)) continue;

            info.cc = .win64;
            value.extra = .{ .call = info };
            call_verify.verifyWin64Call(func, value) catch return error.Unsupported;
        }
    }
}
