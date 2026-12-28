const std = @import("std");
const build_id = @import("build_id");
const ir = @import("../ir/mod.zig");
const binary = @import("../ir/binary/mod.zig");
const binary_format = @import("../ir/binary/format.zig");
const object_types = @import("../emit/types.zig");
const summary = @import("../summary/mod.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Digest = [32]u8;
pub const manifest_magic = [_]u8{ 'I', 'G', 'M', 'N' };
pub const manifest_version: u32 = 1;
pub const semantic_contract_id = "ingot-semantics-v1";
pub const max_manifest_bytes: usize = 64 * 1024 * 1024;

const header_len = manifest_magic.len + 4 + 8 + 32;
const max_modules: u32 = 4096;
const max_functions: u32 = 65536;
const max_dependencies: u32 = 65536;
const max_name_len: usize = 4096;

pub const DependencyState = enum(u8) {
    missing,
    ambiguous,
    resolved,
};

pub const Dependency = struct {
    symbol: []const u8,
    state: DependencyState,
    fingerprint: Digest,
};

pub const Function = struct {
    name: []const u8,
    body_hash: Digest,
    summary_hash: Digest,
    linkage: ir.Linkage,
    visibility: ir.Visibility,
    address_taken: bool,
    bodyless: bool,
    effects: summary.Effects,
    instructions: u32,
    blocks: u32,
    calls: u32,
    unresolved_calls: u32,
    scc: u32,
    dependencies: []const Dependency,
};

pub const Module = struct {
    index: u32,
    name: []const u8,
    functions: []const Function,
};

pub const Manifest = struct {
    arena: std.heap.ArenaAllocator,
    environment: Digest,
    modules: []const Module,

    pub fn deinit(self: *Manifest) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn build(
        gpa: std.mem.Allocator,
        modules: []const *ir.Module,
        environment: Digest,
    ) !Manifest {
        var index = try summary.Index.build(gpa, modules);
        defer index.deinit();
        return buildWithIndex(gpa, modules, &index, environment);
    }

    pub fn encode(self: *const Manifest, gpa: std.mem.Allocator) ![]u8 {
        var payload = binary_format.Writer.init(gpa);
        defer payload.deinit();

        try payload.writeBytes(&self.environment);
        try payload.writeU32(@intCast(self.modules.len));
        for (self.modules) |module| {
            try writeBoundedString(&payload, module.name);
            try payload.writeU32(module.index);
            try payload.writeU32(@intCast(module.functions.len));
            for (module.functions) |func| {
                try encodeFunction(&payload, func);
            }
        }

        if (payload.buf.items.len > max_manifest_bytes - header_len) return error.ManifestTooLarge;
        const total = header_len + payload.buf.items.len;
        const output = try gpa.alloc(u8, total);
        errdefer gpa.free(output);

        @memcpy(output[0..4], &manifest_magic);
        std.mem.writeInt(u32, output[4..8], manifest_version, .little);
        std.mem.writeInt(u64, output[8..16], @intCast(payload.buf.items.len), .little);
        Sha256.hash(payload.buf.items, output[16..48], .{});
        @memcpy(output[header_len..], payload.buf.items);
        return output;
    }

    pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) !Manifest {
        if (bytes.len < header_len) return error.UnexpectedEof;
        if (!std.mem.eql(u8, bytes[0..4], &manifest_magic)) return error.InvalidMagic;
        if (std.mem.readInt(u32, bytes[4..8], .little) != manifest_version) return error.UnsupportedVersion;
        if (bytes.len > max_manifest_bytes) return error.ManifestTooLarge;
        const payload_len = std.mem.readInt(u64, bytes[8..16], .little);
        if (payload_len != bytes.len - header_len) return error.InvalidLength;

        const payload = bytes[header_len..];
        var digest: Digest = undefined;
        Sha256.hash(payload, &digest, .{});
        if (!std.mem.eql(u8, &digest, bytes[16..48])) return error.CorruptManifest;

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();

        var reader = binary_format.Reader.init(payload);
        var environment: Digest = undefined;
        @memcpy(&environment, try reader.readBytes(32));
        const module_count = try reader.readCount(8);
        if (module_count > max_modules) return error.ManifestTooLarge;
        const modules = try arena.alloc(Module, module_count);
        for (modules) |*module| {
            const name = try readOwnedString(&reader, arena);
            const index = try reader.readU32();
            const function_count = try reader.readCount(96);
            if (function_count > max_functions) return error.ManifestTooLarge;
            const functions = try arena.alloc(Function, function_count);
            for (functions) |*func| {
                func.* = try decodeFunction(&reader, arena);
            }
            module.* = .{ .index = index, .name = name, .functions = functions };
        }
        if (!reader.atEnd()) return error.TrailingData;

        return .{
            .arena = arena_state,
            .environment = environment,
            .modules = modules,
        };
    }

    pub fn diff(
        self: *const Manifest,
        gpa: std.mem.Allocator,
        current: *const Manifest,
    ) !Changes {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();

        const environment_changed = !std.mem.eql(u8, &self.environment, &current.environment);
        const module_changes = try arena.alloc(ModuleChange, current.modules.len);
        var invalid_modules: usize = 0;
        var invalid_functions: usize = 0;

        for (current.modules, 0..) |module, module_position| {
            const previous = findModule(self, module.index, module.name);
            if (previous == null) {
                const changes = try arena.alloc(FunctionChange, module.functions.len);
                for (module.functions, changes) |func, *change| {
                    change.* = .{
                        .module_index = module.index,
                        .name = try arena.dupe(u8, func.name),
                        .added = true,
                    };
                }
                module_changes[module_position] = .{
                    .index = module.index,
                    .name = try arena.dupe(u8, module.name),
                    .invalid = true,
                    .functions = changes,
                };
                invalid_modules += 1;
                invalid_functions += module.functions.len;
                continue;
            }

            const old_module = previous.?;
            const changes = try arena.alloc(FunctionChange, module.functions.len);
            var module_changed = false;
            for (module.functions, changes) |func, *change| {
                change.* = .{
                    .module_index = module.index,
                    .name = try arena.dupe(u8, func.name),
                };
                const old_func = findFunction(old_module, func.name) orelse {
                    change.added = true;
                    module_changed = true;
                    invalid_functions += 1;
                    continue;
                };
                change.body_changed = !std.mem.eql(u8, &old_func.body_hash, &func.body_hash);
                change.summary_changed = !std.mem.eql(u8, &old_func.summary_hash, &func.summary_hash);
                change.dependency_changed = dependenciesChanged(old_func.dependencies, func.dependencies);
                change.environment_changed = environment_changed;
                if (change.invalid()) {
                    module_changed = true;
                    invalid_functions += 1;
                }
            }
            var removed_functions: usize = 0;
            for (old_module.functions) |old_func| {
                if (findFunction(&module, old_func.name) == null) removed_functions += 1;
            }
            const invalid = environment_changed or module_changed or removed_functions > 0;
            if (invalid) invalid_modules += 1;
            module_changes[module_position] = .{
                .index = module.index,
                .name = try arena.dupe(u8, module.name),
                .invalid = invalid,
                .removed_functions = removed_functions,
                .functions = changes,
            };
        }

        var removed_modules: usize = 0;
        for (self.modules) |module| {
            if (findModule(current, module.index, module.name) == null) removed_modules += 1;
        }

        return .{
            .arena = arena_state,
            .environment_changed = environment_changed,
            .modules = module_changes,
            .invalid_modules = invalid_modules,
            .invalid_functions = invalid_functions,
            .removed_modules = removed_modules,
        };
    }
};

pub fn environmentDigest(
    arch: object_types.Arch,
    format: object_types.ObjectFormat,
    options: object_types.CompileOptions,
) Digest {
    var hasher = Sha256.init(.{});
    hasher.update("ingot.manifest.environment.v1");
    hashString(&hasher, build_id.source_hash);
    hashString(&hasher, semantic_contract_id);
    hashU32(&hasher, binary_format.version);
    hashString(&hasher, @tagName(arch));
    hashString(&hasher, @tagName(format));
    hashU8(&hasher, options.opt_level);
    hashBool(&hasher, options.debug_info);
    hashBool(&hasher, options.pic);
    hashBool(&hasher, options.hardening.cet);
    hashBool(&hasher, options.hardening.bti);
    hashBool(&hasher, options.hardening.pac);
    hashBool(&hasher, options.hardening.stack_protector);
    hashBool(&hasher, options.hardening.stack_clash);
    hashBool(&hasher, options.hardening.init_locals_zero);
    hashBool(&hasher, options.hardening.clear_call_clobbered);
    hashBool(&hasher, options.hardening.keep_frame_pointer);
    hashString(&hasher, @tagName(options.hardening.runtime));
    hashU32(&hasher, options.features.bits());
    var digest: Digest = undefined;
    hasher.final(&digest);
    return digest;
}

pub const Changes = struct {
    arena: std.heap.ArenaAllocator,
    environment_changed: bool,
    modules: []const ModuleChange,
    invalid_modules: usize,
    invalid_functions: usize,
    removed_modules: usize,

    pub fn deinit(self: *Changes) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn moduleInvalid(self: *const Changes, index: u32) bool {
        if (self.environment_changed) return true;
        for (self.modules) |module| {
            if (module.index == index) return module.invalid;
        }
        return true;
    }

    pub fn blockedFunctions(
        self: *const Changes,
        gpa: std.mem.Allocator,
        module_index: u32,
        function_count: usize,
    ) ![]bool {
        const mask = try gpa.alloc(bool, function_count);
        @memset(mask, true);
        if (self.environment_changed) return mask;
        for (self.modules) |module| {
            if (module.index != module_index) continue;
            for (0..function_count) |index| {
                if (index < module.functions.len) {
                    mask[index] = module.functions[index].invalid();
                }
            }
            return mask;
        }
        return mask;
    }
};

pub const ModuleChange = struct {
    index: u32,
    name: []const u8,
    invalid: bool,
    removed_functions: usize = 0,
    functions: []const FunctionChange,
};

pub const FunctionChange = struct {
    module_index: u32,
    name: []const u8,
    added: bool = false,
    body_changed: bool = false,
    summary_changed: bool = false,
    dependency_changed: bool = false,
    environment_changed: bool = false,

    pub fn invalid(self: FunctionChange) bool {
        return self.added or self.body_changed or self.summary_changed or
            self.dependency_changed or self.environment_changed;
    }
};

pub fn functionBodyHash(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    func: *ir.Function,
) !Digest {
    var encoder: binary.KeyEncoder = undefined;
    encoder.init(gpa, module) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidManifest,
    };
    defer encoder.deinit();
    var writer = binary_format.Writer.init(gpa);
    defer writer.deinit();
    encoder.encodeFunction(&writer, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidManifest,
    };
    var hasher = Sha256.init(.{});
    hasher.update("ingot.function.body.v1");
    hasher.update(writer.buf.items);
    var digest: Digest = undefined;
    hasher.final(&digest);
    return digest;
}

pub fn buildWithIndex(
    gpa: std.mem.Allocator,
    modules: []const *ir.Module,
    index: *const summary.Index,
    environment: Digest,
) !Manifest {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    const out_modules = try arena.alloc(Module, modules.len);
    for (modules, 0..) |module, module_position| {
        var encoder: binary.KeyEncoder = undefined;
        encoder.init(gpa, module) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidManifest,
        };
        defer encoder.deinit();
        var writer = binary_format.Writer.init(gpa);
        defer writer.deinit();

        const functions = try arena.alloc(Function, module.functions.items.len);
        for (module.functions.items, 0..) |func, function_position| {
            const entry = index.find(func) orelse return error.InvalidManifest;
            writer.buf.clearRetainingCapacity();
            encoder.encodeFunction(&writer, func) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidManifest,
            };
            var body_hasher = Sha256.init(.{});
            body_hasher.update("ingot.function.body.v1");
            body_hasher.update(writer.buf.items);
            var body_hash: Digest = undefined;
            body_hasher.final(&body_hash);

            const dependencies = try arena.alloc(Dependency, entry.call_symbols.len);
            for (entry.call_symbols, 0..) |symbol, dependency_position| {
                const state: DependencyState = switch (index.resolveSymbol(symbol)) {
                    .missing => .missing,
                    .ambiguous => .ambiguous,
                    .found => .resolved,
                };
                dependencies[dependency_position] = .{
                    .symbol = try arena.dupe(u8, symbol),
                    .state = state,
                    .fingerprint = index.symbolFingerprint(symbol),
                };
            }
            functions[function_position] = .{
                .name = try arena.dupe(u8, func.name),
                .body_hash = body_hash,
                .summary_hash = summary.fingerprint(entry),
                .linkage = entry.linkage,
                .visibility = entry.visibility,
                .address_taken = entry.address_taken,
                .bodyless = entry.bodyless,
                .effects = entry.effects,
                .instructions = entry.instructions,
                .blocks = entry.blocks,
                .calls = entry.calls,
                .unresolved_calls = entry.unresolved_calls,
                .scc = entry.scc,
                .dependencies = dependencies,
            };
        }
        out_modules[module_position] = .{
            .index = @intCast(module_position),
            .name = try arena.dupe(u8, module.name),
            .functions = functions,
        };
    }

    return .{
        .arena = arena_state,
        .environment = environment,
        .modules = out_modules,
    };
}

fn findModule(manifest: *const Manifest, index: u32, name: []const u8) ?*const Module {
    for (manifest.modules) |*module| {
        if (module.index == index and std.mem.eql(u8, module.name, name)) return module;
    }
    return null;
}

fn findFunction(module: *const Module, name: []const u8) ?*const Function {
    for (module.functions) |*func| {
        if (std.mem.eql(u8, func.name, name)) return func;
    }
    return null;
}

fn dependenciesChanged(old: []const Dependency, current: []const Dependency) bool {
    if (old.len != current.len) return true;
    for (current) |dependency| {
        const previous = blk: {
            for (old) |candidate| {
                if (std.mem.eql(u8, candidate.symbol, dependency.symbol)) break :blk candidate;
            }
            return true;
        };
        if (previous.state != dependency.state) return true;
        if (!std.mem.eql(u8, &previous.fingerprint, &dependency.fingerprint)) return true;
    }
    return false;
}

fn encodeFunction(writer: *binary_format.Writer, func: Function) !void {
    try writeBoundedString(writer, func.name);
    try writer.writeBytes(&func.body_hash);
    try writer.writeBytes(&func.summary_hash);
    try writer.writeU8(@backingInt(func.linkage));
    try writer.writeU8(@backingInt(func.visibility));
    var flags: u8 = 0;
    if (func.address_taken) flags |= 1;
    if (func.bodyless) flags |= 2;
    try writer.writeU8(flags);
    try writer.writeU8(effectsBits(func.effects));
    try writer.writeU32(func.instructions);
    try writer.writeU32(func.blocks);
    try writer.writeU32(func.calls);
    try writer.writeU32(func.unresolved_calls);
    try writer.writeU32(func.scc);
    try writer.writeU32(@intCast(func.dependencies.len));
    for (func.dependencies) |dependency| {
        try writeBoundedString(writer, dependency.symbol);
        try writer.writeU8(@backingInt(dependency.state));
        try writer.writeBytes(&dependency.fingerprint);
    }
}

fn decodeFunction(reader: *binary_format.Reader, arena: std.mem.Allocator) !Function {
    const name = try readOwnedString(reader, arena);
    var body_hash: Digest = undefined;
    @memcpy(&body_hash, try reader.readBytes(32));
    var summary_hash: Digest = undefined;
    @memcpy(&summary_hash, try reader.readBytes(32));
    const linkage_tag = try reader.readU8();
    if (linkage_tag > @backingInt(ir.Linkage.available)) return error.InvalidManifest;
    const visibility_tag = try reader.readU8();
    if (visibility_tag > @backingInt(ir.Visibility.protected)) return error.InvalidManifest;
    const flags = try reader.readU8();
    if (flags & ~@as(u8, 3) != 0) return error.InvalidManifest;
    const effects = effectsFromBits(try reader.readU8()) orelse return error.InvalidManifest;
    const instructions = try reader.readU32();
    const blocks = try reader.readU32();
    const calls = try reader.readU32();
    const unresolved_calls = try reader.readU32();
    const scc = try reader.readU32();
    const dependency_count = try reader.readCount(37);
    if (dependency_count > max_dependencies) return error.ManifestTooLarge;
    const dependencies = try arena.alloc(Dependency, dependency_count);
    for (dependencies) |*dependency| {
        const symbol = try readOwnedString(reader, arena);
        const state_tag = try reader.readU8();
        if (state_tag > @backingInt(DependencyState.resolved)) return error.InvalidManifest;
        var fingerprint: Digest = undefined;
        @memcpy(&fingerprint, try reader.readBytes(32));
        dependency.* = .{
            .symbol = symbol,
            .state = @fromBackingInt(@intCast(state_tag)),
            .fingerprint = fingerprint,
        };
    }
    return .{
        .name = name,
        .body_hash = body_hash,
        .summary_hash = summary_hash,
        .linkage = @fromBackingInt(@intCast(linkage_tag)),
        .visibility = @fromBackingInt(@intCast(visibility_tag)),
        .address_taken = flags & 1 != 0,
        .bodyless = flags & 2 != 0,
        .effects = effects,
        .instructions = instructions,
        .blocks = blocks,
        .calls = calls,
        .unresolved_calls = unresolved_calls,
        .scc = scc,
        .dependencies = dependencies,
    };
}

fn writeBoundedString(writer: *binary_format.Writer, text: []const u8) !void {
    if (text.len > max_name_len) return error.NameTooLong;
    try writer.writeString(text);
}

fn readOwnedString(reader: *binary_format.Reader, arena: std.mem.Allocator) ![]const u8 {
    const text = try reader.readString();
    if (text.len > max_name_len) return error.NameTooLong;
    return arena.dupe(u8, text);
}

fn effectsBits(effects: summary.Effects) u8 {
    var bits: u8 = 0;
    if (effects.reads_memory) bits |= 1;
    if (effects.writes_memory) bits |= 2;
    if (effects.may_trap) bits |= 4;
    if (effects.may_allocate) bits |= 8;
    if (effects.may_collect) bits |= 16;
    if (effects.unknown_call) bits |= 32;
    if (effects.may_return) bits |= 64;
    return bits;
}

fn effectsFromBits(bits: u8) ?summary.Effects {
    if (bits & ~@as(u8, 127) != 0) return null;
    return .{
        .reads_memory = bits & 1 != 0,
        .writes_memory = bits & 2 != 0,
        .may_trap = bits & 4 != 0,
        .may_allocate = bits & 8 != 0,
        .may_collect = bits & 16 != 0,
        .unknown_call = bits & 32 != 0,
        .may_return = bits & 64 != 0,
    };
}

fn hashU8(hasher: *Sha256, value: u8) void {
    hasher.update(&.{value});
}

fn hashBool(hasher: *Sha256, value: bool) void {
    hashU8(hasher, @intFromBool(value));
}

fn hashU32(hasher: *Sha256, value: u32) void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    hasher.update(&bytes);
}

fn hashString(hasher: *Sha256, text: []const u8) void {
    hashU32(hasher, @intCast(text.len));
    hasher.update(text);
}
