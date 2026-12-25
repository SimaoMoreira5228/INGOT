const std = @import("std");
const capi = @import("mod.zig");

const Module = @import("../ir/mod.zig").Module;
const Status = capi.Status;

pub const GcStrategyDesc = extern struct {
    name: ?[*:0]const u8,
    poll: ?[*:0]const u8,
    load_barrier: ?[*:0]const u8,
    load_flag: ?[*:0]const u8,
    store_barrier: ?[*:0]const u8,
    store_flag: ?[*:0]const u8,
};

fn optionalSymbol(symbol: ?[*:0]const u8) ?[]const u8 {
    return std.mem.span(symbol orelse return null);
}

fn barrierOf(function: ?[*:0]const u8, flag: ?[*:0]const u8) error{InvalidGcStrategy}!?@import("../ir/gc.zig").Barrier {
    if (function == null and flag == null) return null;
    return .{
        .function = std.mem.span(function orelse return error.InvalidGcStrategy),
        .flag = std.mem.span(flag orelse return error.InvalidGcStrategy),
    };
}

pub export fn ig_module_add_gc_strategy(module: ?*Module, desc_ptr: ?*const GcStrategyDesc) Status {
    const m = module orelse return .invalid_argument;
    const desc = desc_ptr orelse return .invalid_argument;
    const name = desc.name orelse return .invalid_argument;
    const load = barrierOf(desc.load_barrier, desc.load_flag) catch return .invalid_argument;
    const store = barrierOf(desc.store_barrier, desc.store_flag) catch return .invalid_argument;

    _ = m.addGcStrategy(.{
        .name = std.mem.span(name),
        .poll = optionalSymbol(desc.poll),
        .load = load,
        .store = store,
    }) catch |err| return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.DuplicateGcStrategy, error.InvalidGcStrategy => .invalid_argument,
    };
    return .ok;
}
