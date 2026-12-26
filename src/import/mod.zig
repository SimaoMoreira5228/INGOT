const std = @import("std");
const ir = @import("../ir/mod.zig");
const ir_clone = @import("../ir/clone.zig");
const summary = @import("../summary/mod.zig");
const manifest_mod = @import("../manifest/mod.zig");
const inline_pass = @import("../opt/passes/inline.zig");

pub const Error = error{
    OutOfMemory,
    ManifestMismatch,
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
            if (!eligible(destination, source, entry, manifest_function, options.limits)) continue;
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
    var total_instructions: u64 = 0;
    for (candidates.items) |candidate| {
        if (chosen.items.len >= options.limits.max_imports) break;
        const cost: u64 = candidate.entry.instructions;
        if (total_instructions + cost > options.limits.max_total_instructions) break;
        if (destination.findFunction(candidate.name) != null) continue;
        try chosen.append(gpa, candidate);
        total_instructions += cost;
    }

    const imported = try arena.alloc(Imported, chosen.items.len);
    const source_to_clone = try arena.alloc(*const ir.Function, chosen.items.len);
    const clones = try arena.alloc(*ir.Function, chosen.items.len);

    var count: usize = 0;
    for (chosen.items) |candidate| {
        const clone = destination.createFunction(
            candidate.name,
            candidate.source.cc,
            &.{},
            candidate.source.ret_type,
        ) catch return error.OutOfMemory;
        clone.linkage = .available;
        clone.visibility = candidate.source.visibility;
        clone.variadic = candidate.source.variadic;
        clone.ret_layout = candidate.source.ret_layout;
        ir_clone.cloneInto(clone, candidate.source) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                _ = destination.func_map.remove(candidate.name);
                _ = destination.functions.pop();
                continue;
            },
        };
        source_to_clone[count] = candidate.source;
        clones[count] = clone;
        imported[count] = .{
            .name = candidate.name,
            .source = candidate.source,
            .target = clone,
        };
        count += 1;
    }
    const actual_imported = imported[0..count];

    for (destination.functions.items) |func| {
        for (func.values.items) |value| {
            if (value.extra == .global) {
                const source_global = value.extra.global;
                if (source_global.module != destination) {
                    const target_global = try externGlobal(destination, source_global);
                    value.extra = .{ .global = target_global };
                }
            }
            if (value.op != .call or value.extra != .call) continue;
            var info = value.extra.call;
            switch (info.callee) {
                .function => |callee| {
                    if (callee.module == destination) continue;
                    if (clonedTarget(source_to_clone[0..count], clones[0..count], callee)) |target| {
                        info.callee = .{ .function = target };
                    } else {
                        info.callee = .{ .symbol = try destination.ctx.alloc.dupe(u8, callee.name) };
                    }
                    value.extra = .{ .call = info };
                },
                .symbol => |name| {
                    if (clonedTargetByName(actual_imported, name)) |target| {
                        info.callee = .{ .function = target };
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
    source: *const ir.Function,
    entry: *const summary.Entry,
    manifest_function: *const manifest_mod.Function,
    limits: Limits,
) bool {
    if (manifest_function.bodyless or entry.bodyless) return false;
    if (entry.address_taken) return false;
    if (entry.linkage == .weak) return false;
    if (entry.linkage == .exported and entry.visibility == .default) return false;
    if (entry.effects.unknown_call or entry.effects.may_collect or entry.effects.may_allocate) return false;
    if (entry.instructions > limits.max_instructions) return false;
    if (entry.blocks > limits.max_blocks) return false;
    if (entry.calls > limits.max_calls) return false;
    if (source.module.ctx != destination.ctx) return false;
    if (!inline_pass.calleeAllowed(source)) return false;
    for (source.values.items) |value| {
        if (value.op != .call or value.extra != .call) continue;
        switch (value.extra.call.callee) {
            .function => |callee| if (callee == source) return false,
            .symbol => |name| if (std.mem.eql(u8, name, source.name)) return false,
            .indirect => {},
        }
    }
    for (source.values.items) |value| {
        if (value.extra != .global) continue;
        const source_global = value.extra.global;
        if (destination.global_map.get(source_global.name)) |known| {
            if (known.ty != source_global.ty) return false;
        }
    }
    return true;
}

fn externGlobal(destination: *ir.Module, source_global: *ir.Global) !*ir.Global {
    if (destination.global_map.get(source_global.name)) |known| return known;
    const created = try destination.createGlobal(source_global.name, source_global.ty, true);
    created.is_const = source_global.is_const;
    created.thread_local = source_global.thread_local;
    created.linkage = source_global.linkage;
    created.visibility = source_global.visibility;
    created.alignment = source_global.alignment;
    return created;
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
