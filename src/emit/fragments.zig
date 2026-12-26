const std = @import("std");
const ir = @import("../ir/mod.zig");
const binary = @import("../ir/binary/mod.zig");
const binary_format = @import("../ir/binary/format.zig");
const object_types = @import("types.zig");
const runtime_stackmap = @import("../runtime/stackmap.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Key = [32]u8;

pub const Reloc = object_types.Reloc;
pub const TrapInfo = object_types.TrapInfo;
pub const FunctionInfo = object_types.FunctionInfo;
pub const CompileOptions = object_types.CompileOptions;

pub const Fragment = struct {
    code: []const u8,
    relocs: []const Reloc,
    traps: []const TrapInfo,
    sites: []const runtime_stackmap.Site,
    unwind: object_types.UnwindInfo,
};

pub const Stats = struct {
    hits: usize = 0,
    misses: usize = 0,
    writes: usize = 0,
    entries: usize = 0,
};

pub const Cache = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    entries: std.AutoHashMapUnmanaged(Key, *const Fragment) = .empty,
    mutex: std.atomic.Mutex = .unlocked,
    stats: Stats = .{},

    pub fn init(gpa: std.mem.Allocator) Cache {
        return .{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
    }

    pub fn deinit(self: *Cache) void {
        self.entries.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    fn lock(self: *Cache) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *Cache) void {
        self.mutex.unlock();
    }

    pub fn get(self: *Cache, key: Key) ?*const Fragment {
        self.lock();
        defer self.unlock();
        if (self.entries.get(key)) |found| {
            self.stats.hits += 1;
            return found;
        }
        self.stats.misses += 1;
        return null;
    }

    pub fn put(
        self: *Cache,
        key: Key,
        code: []const u8,
        relocs: []const Reloc,
        traps: []const TrapInfo,
        sites: []const runtime_stackmap.Site,
        unwind: object_types.UnwindInfo,
    ) !void {
        self.lock();
        defer self.unlock();
        if (self.entries.contains(key)) return;

        const arena = self.arena.allocator();
        const owned_code = try arena.dupe(u8, code);
        const owned_relocs = try arena.alloc(Reloc, relocs.len);
        for (relocs, owned_relocs) |reloc, *dest| {
            dest.* = reloc;
            dest.symbol = try arena.dupe(u8, reloc.symbol);
        }
        const owned_traps = try arena.dupe(TrapInfo, traps);
        const owned_sites = try arena.alloc(runtime_stackmap.Site, sites.len);
        for (sites, owned_sites) |site, *dest| {
            dest.* = site;
            dest.roots = try arena.dupe(i32, site.roots);
            dest.derived = try arena.dupe(runtime_stackmap.DerivedPair, site.derived);
        }
        const fragment = try arena.create(Fragment);
        fragment.* = .{
            .code = owned_code,
            .relocs = owned_relocs,
            .traps = owned_traps,
            .sites = owned_sites,
            .unwind = unwind,
        };

        try self.entries.put(self.gpa, key, fragment);
        self.stats.writes += 1;
        self.stats.entries = self.entries.count();
    }
};

pub const KeyError = error{
    OutOfMemory,
    Unsupported,
};

pub const KeyBuilder = struct {
    encoder: binary.KeyEncoder,
    base: Sha256,
    writer: binary_format.Writer,

    pub fn init(
        self: *KeyBuilder,
        gpa: std.mem.Allocator,
        module: *ir.Module,
        options: CompileOptions,
    ) KeyError!void {
        self.encoder.init(gpa, module) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unsupported,
        };
        errdefer self.encoder.deinit();
        self.writer = binary_format.Writer.init(gpa);
        self.base = Sha256.init(.{});
        self.base.update("ingot.x86_64.fragment.v2");
        hashOptionBytes(&self.base, options);
        self.base.update(self.encoder.prefix);
    }

    pub fn deinit(self: *KeyBuilder) void {
        self.writer.deinit();
        self.encoder.deinit();
        self.* = undefined;
    }

    pub fn compute(self: *KeyBuilder, func: *ir.Function) KeyError!Key {
        self.writer.buf.clearRetainingCapacity();
        self.encoder.encodeFunction(&self.writer, func) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unsupported,
        };

        var hasher = self.base;
        hasher.update(self.writer.buf.items);
        var digest: Key = undefined;
        hasher.final(&digest);
        return digest;
    }
};

// NOTE: every machine-affecting CompileOptions field must be hashed here.
fn hashOptionBytes(hasher: *Sha256, options: CompileOptions) void {
    hasher.update(&[_]u8{
        options.opt_level,
        @intFromBool(options.debug_info),
        @intFromBool(options.pic),
        @intFromBool(options.hardening.cet),
        @intFromBool(options.hardening.bti),
        @intFromBool(options.hardening.pac),
        @intFromBool(options.hardening.stack_protector),
        @intFromBool(options.hardening.stack_clash),
        @intFromBool(options.hardening.init_locals_zero),
        @intFromBool(options.hardening.clear_call_clobbered),
        @intCast(@backingInt(options.hardening.runtime)),
    });
}
