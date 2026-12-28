const std = @import("std");
const ir = @import("../ir/mod.zig");
const ir_clone = @import("../ir/clone.zig");
const summary = @import("../summary/mod.zig");
const manifest_mod = @import("../manifest/mod.zig");
const inline_pass = @import("../opt/passes/inline.zig");

pub const Error = error{
    OutOfMemory,
    ManifestMismatch,
    Unsupported,
};

pub const Limits = struct {
    max_imports: usize = 16,
    max_instructions: u32 = 128,
    max_blocks: u32 = 32,
    max_calls: u32 = 16,
    max_total_instructions: u64 = 512,
};

pub const Options = struct {
    limits: Limits = .{},
};

pub const Imported = struct {
    name: []const u8,
    source: *const ir.Function,
    target: *ir.Function,
};

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    imported: []Imported,

    pub fn deinit(self: *Result) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

const Candidate = struct {
    name: []const u8,
    source: *const ir.Function,
    entry: *const summary.Entry,
};

pub fn importForModule(
    gpa: std.mem.Allocator,
    destination: *ir.Module,
    index: *const summary.Index,
    manifest: *const manifest_mod.Manifest,
    options: Options,
) Error!Result {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    var candidates: std.ArrayList(Candidate) = .empty;
    defer candidates.deinit(gpa);

    for (destination.functions.items) |func| {
        for (func.values.items) |value| {
            if (value.op != .call or value.extra != .call) continue;
            const name = switch (value.extra.call.callee) {
                .symbol => |symbol_name| symbol_name,
                else => continue,
            };
            if (seen.contains(name)) continue;
            try seen.put(gpa, name, {});

            const entry = switch (index.resolveSymbol(name)) {
                .found => |found| found,
                else => continue,
            };
            const source = entry.function;
            if (source.module == destination) continue;
            const manifest_function = try validateManifest(gpa, manifest, source, entry);
            if (!eligible(destination, index, source, entry, manifest_function, options.limits)) continue;
            try candidates.append(gpa, .{
                .name = name,
                .source = source,
                .entry = entry,
            });
        }
    }

    std.mem.sort(Candidate, candidates.items, {}, candidateLessThan);

    var chosen: std.ArrayList(Candidate) = .empty;
    defer chosen.deinit(gpa);
    var chosen_globals: std.StringHashMapUnmanaged(*const ir.Global) = .empty;
    defer chosen_globals.deinit(gpa);
    var total_instructions: u64 = 0;
    for (candidates.items) |candidate| {
        if (chosen.items.len >= options.limits.max_imports) break;
        const cost: u64 = candidate.entry.instructions;
        if (total_instructions + cost > options.limits.max_total_instructions) break;
        if (destination.findFunction(candidate.name) != null) continue;
        if (!try globalsCompatible(gpa, &chosen_globals, candidate.source)) continue;
        try chosen.append(gpa, candidate);
        total_instructions += cost;
    }

    const imported = try arena.alloc(Imported, chosen.items.len);
    var source_to_clone: std.ArrayList(*const ir.Function) = .empty;
    defer source_to_clone.deinit(gpa);
    var clones: std.ArrayList(*ir.Function) = .empty;
    defer clones.deinit(gpa);
    var type_map: std.AutoHashMapUnmanaged(*const ir.Type, *const ir.Type) = .empty;
    defer type_map.deinit(gpa);

    var count: usize = 0;
    for (chosen.items) |candidate| {
        const same_ctx = candidate.source.module.ctx == destination.ctx;
        const ret_type = if (same_ctx)
            candidate.source.ret_type
        else
            remapType(destination, gpa, &type_map, candidate.source.ret_type) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
        const clone = destination.createFunction(
            candidate.name,
            candidate.source.cc,
            &.{},
            ret_type,
        ) catch return error.OutOfMemory;
        clone.linkage = .available;
        clone.visibility = candidate.source.visibility;
        clone.variadic = candidate.source.variadic;
        clone.inlining = candidate.source.inlining;
        clone.features = candidate.source.features;
        clone.ret_layout = null;
        ir_clone.cloneInto(clone, candidate.source) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                dropClone(destination, candidate.name);
                continue;
            },
        };
        if (!same_ctx) {
            remapCloneTypes(destination, gpa, &type_map, clone, candidate.source) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    dropClone(destination, candidate.name);
                    continue;
                },
            };
        }
        try source_to_clone.append(gpa, candidate.source);
        try clones.append(gpa, clone);
        imported[count] = .{
            .name = candidate.name,
            .source = candidate.source,
            .target = clone,
        };
        count += 1;
    }
    const actual_imported = imported[0..count];

    for (destination.functions.items) |func| {
        const source_func = importedSource(actual_imported, func);
        const copy_symbols = source_func != null and source_func.?.module.ctx != destination.ctx;
        for (func.values.items) |value| {
            if (value.extra == .global) {
                const source_global = value.extra.global;
                if (source_global.module != destination) {
                    const target_global = try externGlobal(destination, gpa, &type_map, source_global);
                    value.extra = .{ .global = target_global };
                }
            }
            if (value.op != .call or value.extra != .call) continue;
            var info = value.extra.call;
            switch (info.callee) {
                .function => |callee| {
                    if (callee.module == destination) continue;
                    if (clonedTarget(source_to_clone.items, clones.items, callee)) |target| {
                        info.callee = .{ .function = target };
                    } else {
                        const name = if (callee.module.ctx == destination.ctx)
                            callee.name
                        else
                            try destination.ctx.alloc.dupe(u8, callee.name);
                        info.callee = .{ .symbol = name };
                    }
                    value.extra = .{ .call = info };
                },
                .symbol => |name| {
                    if (clonedTargetByName(actual_imported, name)) |target| {
                        info.callee = .{ .function = target };
                        value.extra = .{ .call = info };
                    } else if (copy_symbols) {
                        info.callee = .{ .symbol = try destination.ctx.alloc.dupe(u8, name) };
                        value.extra = .{ .call = info };
                    }
                },
                .indirect => {},
            }
        }
    }

    return .{ .arena = arena_state, .imported = actual_imported };
}

fn candidateLessThan(_: void, a: Candidate, b: Candidate) bool {
    if (a.entry.instructions != b.entry.instructions) return a.entry.instructions < b.entry.instructions;
    return std.mem.lessThan(u8, a.name, b.name);
}

fn dropClone(destination: *ir.Module, name: []const u8) void {
    _ = destination.func_map.remove(name);
    _ = destination.functions.pop();
}

fn importedSource(imported: []const Imported, target: *const ir.Function) ?*const ir.Function {
    for (imported) |entry| {
        if (entry.target == target) return entry.source;
    }
    return null;
}

fn globalsCompatible(
    gpa: std.mem.Allocator,
    chosen_globals: *std.StringHashMapUnmanaged(*const ir.Global),
    source: *const ir.Function,
) Error!bool {
    const values = source.values.items;
    for (values, 0..) |value, index| {
        if (value.extra != .global) continue;
        const global = value.extra.global;
        if (chosen_globals.get(global.name)) |existing| {
            if (!typeEquivalent(existing.ty, global.ty, 0)) return false;
            if (!existing.is_extern and !global.is_extern and existing != global) return false;
        }
        for (values[0..index]) |earlier| {
            if (earlier.extra != .global) continue;
            const previous = earlier.extra.global;
            if (!std.mem.eql(u8, previous.name, global.name)) continue;
            if (!typeEquivalent(previous.ty, global.ty, 0)) return false;
            if (!previous.is_extern and !global.is_extern and previous != global) return false;
        }
    }
    for (values) |value| {
        if (value.extra != .global) continue;
        const global = value.extra.global;
        if (chosen_globals.contains(global.name)) continue;
        try chosen_globals.put(gpa, global.name, global);
    }
    return true;
}

fn validateManifest(
    gpa: std.mem.Allocator,
    manifest: *const manifest_mod.Manifest,
    source: *const ir.Function,
    entry: *const summary.Entry,
) Error!*const manifest_mod.Function {
    const module_name = source.module.name;
    for (manifest.modules) |module| {
        if (!std.mem.eql(u8, module.name, module_name)) continue;
        for (module.functions) |*func| {
            if (!std.mem.eql(u8, func.name, source.name)) continue;
            const fingerprint = summary.fingerprint(entry);
            if (!std.mem.eql(u8, &func.summary_hash, &fingerprint)) return error.ManifestMismatch;
            const body_hash = manifest_mod.functionBodyHash(gpa, source.module, @constCast(source)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.ManifestMismatch,
            };
            if (!std.mem.eql(u8, &func.body_hash, &body_hash)) return error.ManifestMismatch;
            if (func.instructions != entry.instructions or
                func.blocks != entry.blocks or
                func.calls != entry.calls or
                func.linkage != entry.linkage or
                func.visibility != entry.visibility or
                func.address_taken != entry.address_taken or
                func.bodyless != entry.bodyless)
            {
                return error.ManifestMismatch;
            }
            return func;
        }
    }
    return error.ManifestMismatch;
}

fn eligible(
    destination: *const ir.Module,
    index: *const summary.Index,
    source: *const ir.Function,
    entry: *const summary.Entry,
    manifest_function: *const manifest_mod.Function,
    limits: Limits,
) bool {
    if (manifest_function.bodyless or entry.bodyless) return false;
    if (entry.address_taken) return false;
    if (entry.linkage == .weak or entry.linkage == .local) return false;
    if (entry.linkage == .exported and entry.visibility == .default) return false;
    if (entry.effects.unknown_call or entry.effects.may_collect or entry.effects.may_allocate) return false;
    if (entry.instructions > limits.max_instructions) return false;
    if (entry.blocks > limits.max_blocks) return false;
    if (entry.calls > limits.max_calls) return false;
    if (ir.hasAbiMarks(source)) return false;
    if (!inline_pass.calleeAllowed(source)) return false;
    for (source.values.items) |value| {
        if (value.extra == .call and value.extra.call.result_layout != null) return false;
        if (value.extra == .call and value.extra.call.args_abi.len != 0) return false;
        if (value.extra == .param_abi) return false;
        if (value.op == .call and value.extra == .call) {
            switch (value.extra.call.callee) {
                .function => |callee| {
                    if (callee == source) return false;
                    if (callee.linkage == .local) return false;
                },
                .symbol => |name| {
                    if (std.mem.eql(u8, name, source.name)) return false;
                    switch (index.resolveSymbol(name)) {
                        .found => |target| if (target.linkage == .local) return false,
                        else => {},
                    }
                },
                .indirect => {},
            }
        }
        if (value.extra != .global) continue;
        const source_global = value.extra.global;
        if (!source_global.is_extern and source_global.linkage == .local) return false;
        if (destination.global_map.get(source_global.name)) |known| {
            if (!typeEquivalent(known.ty, source_global.ty, 0)) return false;
            if (!known.is_extern and !source_global.is_extern) return false;
        }
    }
    return typeRemappable(source.ret_type, 0);
}

fn typeRemappable(ty: *const ir.Type, depth: usize) bool {
    if (depth > 64) return false;
    return switch (ty.kind) {
        .vector => if (ty.elem) |elem| typeRemappable(elem, depth + 1) else false,
        .tuple => blk: {
            if (ty.elems.len == 0) break :blk false;
            for (ty.elems) |elem| {
                if (!typeRemappable(elem, depth + 1)) break :blk false;
            }
            break :blk true;
        },
        else => true,
    };
}

fn externGlobal(
    destination: *ir.Module,
    gpa: std.mem.Allocator,
    type_map: *std.AutoHashMapUnmanaged(*const ir.Type, *const ir.Type),
    source_global: *ir.Global,
) Error!*ir.Global {
    if (destination.global_map.get(source_global.name)) |known| return known;
    const ty = if (source_global.module.ctx == destination.ctx)
        source_global.ty
    else
        try remapType(destination, gpa, type_map, source_global.ty);
    const created = try destination.createGlobal(source_global.name, ty, true);
    created.is_const = source_global.is_const;
    created.thread_local = source_global.thread_local;
    created.alignment = source_global.alignment;
    return created;
}

fn remapType(
    destination: *ir.Module,
    gpa: std.mem.Allocator,
    type_map: *std.AutoHashMapUnmanaged(*const ir.Type, *const ir.Type),
    source: *const ir.Type,
) Error!*const ir.Type {
    if (type_map.get(source)) |mapped| return mapped;
    const mapped = switch (source.kind) {
        .vector => blk: {
            const elem = source.elem orelse return error.Unsupported;
            const remapped_elem = try remapType(destination, gpa, type_map, elem);
            break :blk destination.ctx.internType(.{
                .kind = .vector,
                .lanes = source.lanes,
                .scalable = source.scalable,
                .elem = remapped_elem,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Unsupported,
            };
        },
        .tuple => blk: {
            if (source.elems.len == 0) return error.Unsupported;
            const elems = try gpa.alloc(*const ir.Type, source.elems.len);
            defer gpa.free(elems);
            for (source.elems, elems) |elem, *dest| {
                dest.* = try remapType(destination, gpa, type_map, elem);
            }
            break :blk destination.ctx.typeTuple(elems) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Unsupported,
            };
        },
        else => destination.ctx.internType(source.*) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unsupported,
        },
    };
    type_map.put(gpa, source, mapped) catch return error.OutOfMemory;
    return mapped;
}

fn remapCloneTypes(
    destination: *ir.Module,
    gpa: std.mem.Allocator,
    type_map: *std.AutoHashMapUnmanaged(*const ir.Type, *const ir.Type),
    clone: *ir.Function,
    source: *const ir.Function,
) Error!void {
    var file_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer file_map.deinit(gpa);
    for (source.module.source_files.items, 0..) |file_name, index| {
        const mapped = destination.addSourceFile(file_name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unsupported,
        };
        try file_map.put(gpa, @intCast(index), mapped);
    }
    for (clone.values.items) |value| {
        if (value.name) |name| {
            value.name = try destination.ctx.alloc.dupe(u8, name);
        }
        if (value.source_loc) |*loc| {
            if (file_map.get(loc.file)) |mapped| loc.file = mapped;
        }
        value.ty = try remapType(destination, gpa, type_map, value.ty);
        switch (value.extra) {
            .alloca => |*info| info.elem_ty = try remapType(destination, gpa, type_map, info.elem_ty),
            else => {},
        }
    }
}

fn typeEquivalent(a: *const ir.Type, b: *const ir.Type, depth: usize) bool {
    if (a == b) return true;
    if (depth > 64) return false;
    if (a.kind != b.kind or a.bits != b.bits or a.lanes != b.lanes or
        a.scalable != b.scalable or a.address_space != b.address_space)
    {
        return false;
    }
    switch (a.kind) {
        .vector => {
            const ae = a.elem orelse return false;
            const be = b.elem orelse return false;
            return typeEquivalent(ae, be, depth + 1);
        },
        .tuple => {
            if (a.elems.len != b.elems.len) return false;
            for (a.elems, b.elems) |ae, be| {
                if (!typeEquivalent(ae, be, depth + 1)) return false;
            }
            return true;
        },
        else => return true,
    }
}

fn clonedTarget(
    sources: []*const ir.Function,
    clones: []*ir.Function,
    callee: *const ir.Function,
) ?*ir.Function {
    for (sources, clones) |source, clone| {
        if (source == callee) return clone;
    }
    return null;
}

fn clonedTargetByName(imported: []const Imported, name: []const u8) ?*ir.Function {
    for (imported) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.target;
    }
    return null;
}
