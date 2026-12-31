const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const popcount = @import("popcount.zig");
const byteswap = @import("byteswap.zig");
const crc = @import("crc.zig");

pub const Options = struct {
    // NOTE: off when optimizing for size, since a table is larger than the loop.
    tables: bool = true,
};

pub fn recognizeIdioms(temp: std.mem.Allocator, func: *ir.Function, options: Options) std.mem.Allocator.Error!bool {
    if (func.entry == null) return false;
    var changed = false;
    var attempts: usize = 0;
    while (attempts < 32) : (attempts += 1) {
        if (options.tables and try crc.recognizeOnce(temp, func)) {
            changed = true;
            continue;
        }
        if (try popcount.recognizeOnce(temp, func)) {
            changed = true;
            continue;
        }
        break;
    }
    if (try byteswap.rewriteOnce(temp, func)) changed = true;
    return changed;
}
