const std = @import("std");
const ir = @import("../../ir/ir.zig");
const mir = @import("../mir.zig");
const object_types = @import("../../emit/object_types.zig");

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;
const guard_mix: u64 = 0x9e3779b97f4a7c15;

pub const Guard = struct {
    name: []const u8,
    value: u64,
};

fn fnvUpdate(hash: u64, bytes: []const u8) u64 {
    var h = hash;
    for (bytes) |byte| {
        h ^= byte;
        h *%= fnv_prime;
    }
    return h;
}

fn moduleHash(module: *const ir.Module, salt: u64) u64 {
    var h = fnvUpdate(fnv_offset, module.name);
    h = fnvUpdate(h, &.{0});
    for (module.functions.items) |func| {
        h = fnvUpdate(h, func.name);
        h = fnvUpdate(h, &.{1});
    }
    for (module.globals.items) |global| {
        h = fnvUpdate(h, global.name);
        h = fnvUpdate(h, &.{2});
    }
    h = fnvUpdate(h, &.{3});
    const salt_bytes: [8]u8 = @bitCast(salt);
    return fnvUpdate(h, &salt_bytes);
}

fn nameCollides(module: *const ir.Module, name: []const u8) bool {
    for (module.globals.items) |global| {
        if (std.mem.eql(u8, global.name, name)) return true;
    }
    for (module.functions.items) |func| {
        if (std.mem.eql(u8, func.name, name)) return true;
    }
    return false;
}

pub fn guardForModule(module: *const ir.Module) !Guard {
    const alloc = module.ctx.alloc;
    var salt: u64 = 0;
    while (true) {
        const hash = moduleHash(module, salt);
        const name = try std.fmt.allocPrint(alloc, "__ingot_stack_guard_{x:0>16}", .{hash});
        if (!nameCollides(module, name)) {
            var value = fnvUpdate(hash ^ guard_mix, name);
            if (value == 0) value = guard_mix;
            return .{ .name = name, .value = value };
        }
        salt +%= 1;
    }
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
            if (inst.op == .alloca) return true;
        }
    }
    return false;
}

pub fn relocsUseGuard(relocs: []const object_types.Reloc, guard: Guard) bool {
    for (relocs) |reloc| {
        if (std.mem.eql(u8, reloc.symbol, guard.name)) return true;
    }
    return false;
}

pub fn ensureGuardGlobal(
    gpa: std.mem.Allocator,
    module: *const ir.Module,
    relocs: []const object_types.Reloc,
    data: *std.ArrayList(u8),
    globals: *std.ArrayList(object_types.GlobalInfo),
) !void {
    const guard = try guardForModule(module);
    if (!relocsUseGuard(relocs, guard)) return;
    const alignment: usize = 8;
    const offset = (data.items.len + alignment - 1) & ~(alignment - 1);
    if (offset > std.math.maxInt(u32)) return error.OutputTooLarge;
    const end = std.math.add(usize, offset, 8) catch return error.OutputTooLarge;
    const old_len = data.items.len;
    try data.resize(gpa, end);
    @memset(data.items[old_len..end], 0);
    std.mem.writeInt(u64, data.items[offset..][0..8], guard.value, .little);
    try globals.append(gpa, .{
        .name = guard.name,
        .offset = @intCast(offset),
        .size = 8,
        .alignment = alignment,
    });
}
