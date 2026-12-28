const std = @import("std");
const Value = @import("../ir/mod.zig").Value;
const Function = @import("../ir/mod.zig").Function;
const capi = @import("mod.zig");
const ir = @import("../ir/mod.zig");

const Status = capi.Status;

pub const Linkage = enum(c_int) {
    exported = 0,
    local = 1,
    weak = 2,
    available = 3,
    _,

    fn toIr(self: Linkage) ?ir.Linkage {
        return switch (self) {
            .exported => .exported,
            .local => .local,
            .weak => .weak,
            .available => .available,
            _ => null,
        };
    }
};

pub export fn ig_func_set_linkage(func: ?*ir.Function, linkage: Linkage) Status {
    const f = func orelse return .invalid_argument;
    f.linkage = linkage.toIr() orelse return .invalid_argument;
    return .ok;
}

pub export fn ig_global_set_linkage(global: ?*ir.Global, linkage: Linkage) Status {
    const g = global orelse return .invalid_argument;
    g.linkage = linkage.toIr() orelse return .invalid_argument;
    return .ok;
}

pub export fn ig_global_set_initializer(global: ?*ir.Global, bytes: ?[*]const u8, len: usize) Status {
    const g = global orelse return .invalid_argument;
    const source = bytes orelse return .invalid_argument;
    if (g.is_extern or len == 0) return .invalid_argument;
    const owned = g.module.ctx.alloc.dupe(u8, source[0..len]) catch return .out_of_memory;
    g.init = owned;
    return .ok;
}

pub export fn ig_global_set_const(global: ?*ir.Global, is_const: c_int) Status {
    const g = global orelse return .invalid_argument;
    g.is_const = is_const != 0;
    return .ok;
}

pub export fn ig_global_set_alignment(global: ?*ir.Global, alignment: u32) Status {
    const g = global orelse return .invalid_argument;
    if (!std.math.isPowerOfTwo(alignment)) return .invalid_argument;
    g.alignment = alignment;
    return .ok;
}

pub export fn ig_global_set_section(global: ?*ir.Global, section: ?[*:0]const u8) Status {
    const g = global orelse return .invalid_argument;
    const name = std.mem.span(section orelse return .invalid_argument);
    if (name.len == 0 or g.is_extern or g.thread_local) return .invalid_argument;
    if (!ir.Global.acceptsSection(name)) return .unsupported;
    g.section = g.module.ctx.alloc.dupe(u8, name) catch return .out_of_memory;
    return .ok;
}

pub export fn ig_global_add_reloc(global: ?*ir.Global, offset: u32, symbol: ?[*:0]const u8, addend: i64) Status {
    const g = global orelse return .invalid_argument;
    const name = std.mem.span(symbol orelse return .invalid_argument);
    if (g.is_extern or name.len == 0) return .invalid_argument;
    g.addReloc(.{ .offset = offset, .symbol = name, .addend = addend }) catch return .out_of_memory;
    return .ok;
}

pub export fn ig_func_addr(builder: ?*capi.Builder, func: ?*Function) ?*Value {
    const b = builder orelse return null;
    const target = func orelse return null;
    const module = b.fb.func.module;
    if (target.module != module) return null;

    const symbol = module.global_map.get(target.name) orelse blk: {
        const byte = module.ctx.typeInt(8) catch return null;
        break :blk module.createGlobal(target.name, byte, true) catch return null;
    };
    return b.fb.globalAddr(symbol) catch null;
}

pub export fn ig_global_set_thread_local(global: ?*ir.Global, is_thread_local: c_int) Status {
    const target = global orelse return .invalid_argument;
    target.thread_local = is_thread_local != 0;
    return .ok;
}

pub const Visibility = enum(c_int) {
    default = 0,
    hidden = 1,
    protected = 2,
    _,

    fn toIr(self: Visibility) ?ir.Visibility {
        return switch (self) {
            .default => .default,
            .hidden => .hidden,
            .protected => .protected,
            _ => null,
        };
    }
};

pub export fn ig_func_set_inlining(func: ?*ir.Function, inlining: c_int) Status {
    const target = func orelse return .invalid_argument;
    if (inlining < 0 or inlining > @backingInt(ir.Inlining.never)) return .invalid_argument;
    target.inlining = @fromBackingInt(@intCast(inlining));
    return .ok;
}

pub export fn ig_host_features() u32 {
    return ir.TargetFeatures.host().bits();
}

pub export fn ig_func_set_features(func: ?*ir.Function, features: u32) Status {
    const target = func orelse return .invalid_argument;
    const wanted: ir.TargetFeatures = @bitCast(features);
    if (wanted.reserved != 0) return .invalid_argument;
    target.features = wanted;
    return .ok;
}

pub export fn ig_func_set_used(func: ?*ir.Function, used: c_int) Status {
    const target = func orelse return .invalid_argument;
    target.used = used != 0;
    return .ok;
}

pub export fn ig_func_set_section(func: ?*ir.Function, name: ?[*:0]const u8) Status {
    const target = func orelse return .invalid_argument;
    const given = std.mem.span(name orelse return .invalid_argument);
    if (!ir.Global.acceptsCodeSection(given)) return .invalid_argument;
    target.section = target.module.ctx.alloc.dupe(u8, given) catch return .out_of_memory;
    return .ok;
}

pub export fn ig_func_set_visibility(func: ?*ir.Function, visibility: Visibility) Status {
    const target = func orelse return .invalid_argument;
    target.visibility = visibility.toIr() orelse return .invalid_argument;
    return .ok;
}

pub export fn ig_global_set_visibility(global: ?*ir.Global, visibility: Visibility) Status {
    const target = global orelse return .invalid_argument;
    target.visibility = visibility.toIr() orelse return .invalid_argument;
    return .ok;
}

pub export fn ig_module_add_symbol_alias(
    module: ?*ir.Module,
    name: ?[*:0]const u8,
    target: ?[*:0]const u8,
    linkage: Linkage,
    visibility: Visibility,
) Status {
    const m = module orelse return .invalid_argument;
    const alias = ir.symbol_alias.SymbolAlias{
        .name = std.mem.span(name orelse return .invalid_argument),
        .target = std.mem.span(target orelse return .invalid_argument),
        .linkage = linkage.toIr() orelse return .invalid_argument,
        .visibility = visibility.toIr() orelse return .invalid_argument,
    };
    ir.symbol_alias.add(m, alias) catch |err| return switch (err) {
        error.OutOfMemory => .out_of_memory,
        else => .invalid_argument,
    };
    return .ok;
}
