const std = @import("std");
const ir = @import("../ir/mod.zig");

const Status = @import("mod.zig").Status;

pub const ScopeKind = enum(c_int) {
    alias = 1,
    no_alias = 2,
    _,
};

// NOTE: zero means no class, both as the parent of a root class and as the failure result.
pub export fn ig_module_add_alias_class(module: ?*ir.Module, name: ?[*:0]const u8, parent: u32) u32 {
    const owner = module orelse return 0;
    const class_name = name orelse return 0;
    return owner.addAliasClassWithParent(std.mem.span(class_name), parent) catch 0;
}

fn memoryInfo(value: ?*ir.Value) ?*ir.MemoryInfo {
    const access = value orelse return null;
    return switch (access.extra) {
        .memory => |*memory| memory,
        .atomic => |*atomic| &atomic.memory,
        else => null,
    };
}

pub export fn ig_value_set_alias_class(access: ?*ir.Value, alias_class: u32) Status {
    const memory = memoryInfo(access) orelse return .invalid_argument;
    memory.alias_class = alias_class;
    return .ok;
}

pub export fn ig_value_set_alias_scope(access: ?*ir.Value, scope: u32, kind: ScopeKind) Status {
    const memory = memoryInfo(access) orelse return .invalid_argument;
    if (scope == 0) return .invalid_argument;
    memory.scope_kind = switch (kind) {
        .alias => .alias,
        .no_alias => .no_alias,
        _ => return .invalid_argument,
    };
    memory.scope = scope;
    return .ok;
}
