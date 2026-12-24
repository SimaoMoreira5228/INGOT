const ir = @import("../../ir/mod.zig");
const verifier = @import("../../ir/verifier.zig");

// NOTE: `fast` has no register assignment of its own yet, so it shares the platform ABI with `cold`.
fn usesPlatformAbi(cc: ir.CallingConvention) bool {
    return cc == .fast or cc == .cold;
}

pub fn lowerBuiltinConventions(module: *ir.Module) error{Unsupported}!bool {
    var changed = false;

    for (module.functions.items) |func| {
        if (usesPlatformAbi(func.cc)) {
            func.cc = .c;
            changed = true;
        }
    }

    for (module.functions.items) |func| {
        for (func.values.items) |value| {
            if (value.block == null or value.extra != .call) continue;

            var info = value.extra.call;
            if (!usesPlatformAbi(info.cc)) continue;

            info.cc = .c;
            value.extra = .{ .call = info };
            changed = true;

            if (info.tail) {
                verifier.verifyCTailSignature(func, value, info) catch return error.Unsupported;
            }
        }
    }

    return changed;
}
