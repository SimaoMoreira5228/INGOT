const std = @import("std");
const ir = @import("../ir/ir.zig");
const popcount = @import("bit_idiom/popcount.zig");
const byteswap = @import("bit_idiom/byteswap.zig");
const crc = @import("bit_idiom/crc.zig");

pub fn recognizeIdioms(temp: std.mem.Allocator, func: *ir.Function) std.mem.Allocator.Error!bool {
    if (func.entry == null) return false;
    var changed = false;
    var attempts: usize = 0;
    while (attempts < 32) : (attempts += 1) {
        if (try crc.recognizeOnce(temp, func)) {
            changed = true;
            continue;
        }
        if (try popcount.recognizeOnce(temp, func)) {
            changed = true;
            continue;
        }
        break;
    }
    if (try byteswap.rewriteOnce(func)) changed = true;
    return changed;
}
