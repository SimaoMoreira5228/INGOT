const std = @import("std");
const build_id = @import("build_id");
const ir = @import("../ir/mod.zig");
const binary = @import("../ir/binary/mod.zig");
const binary_format = @import("../ir/binary/format.zig");
const object_types = @import("types.zig");
const runtime_stackmap = @import("../runtime/stackmap.zig");
const entry = @import("fragment_entry.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Key = entry.Key;
pub const Reloc = entry.Reloc;
pub const TrapInfo = entry.TrapInfo;
pub const FunctionInfo = object_types.FunctionInfo;
pub const CompileOptions = object_types.CompileOptions;
pub const UnwindInfo = entry.UnwindInfo;
pub const Fragment = entry.Fragment;
pub const entry_magic = entry.entry_magic;
pub const entry_version = entry.entry_version;
pub const entry_extension = entry.entry_extension;
pub const key_hex_len = entry.key_hex_len;

pub const schema_version: u32 = 1;
pub const key_domain = "ingot.x86_64.elf.fragment.v3";
pub const semantic_contract_id = "ingot-semantics-v1";
pub const cpu_model_tag = "default";
pub const target_arch_tag = "x86_64";
pub const object_format_tag = "elf";
pub const max_entry_bytes: usize = 64 * 1024 * 1024;
pub const max_memory_bytes: usize = 64 * 1024 * 1024;

pub const default_max_entries: usize = 4096;

pub const Stats = struct {
    hits: usize = 0,
    misses: usize = 0,
    writes: usize = 0,
    entries: usize = 0,
    corrupt: usize = 0,
    evictions: usize = 0,
    rejected: usize = 0,
    memory_bytes: usize = 0,
};

const StoredFragment = struct {
    arena: std.heap.ArenaAllocator,
    fragment: Fragment,
};

pub const Cache = struct {
    gpa: std.mem.Allocator,
    entries: std.AutoHashMapUnmanaged(Key, *StoredFragment) = .empty,
    order: std.ArrayListUnmanaged(Key) = .empty,
    order_head: usize = 0,
    memory_bytes: usize = 0,
    memory_limit: usize = max_memory_bytes,
    entry_limit: usize = max_entry_bytes,
    max_entries: usize = default_max_entries,
    directory: ?[]u8 = null,
    mutex: std.atomic.Mutex = .unlocked,
    stats: Stats = .{},

    pub fn init(gpa: std.mem.Allocator) Cache {
        return .{ .gpa = gpa };
    }

    pub fn initPersistent(gpa: std.mem.Allocator, directory: []const u8) !Cache {
        if (directory.len == 0) return error.InvalidCacheDirectory;
        var cache = Cache.init(gpa);
        errdefer cache.deinit();
        cache.directory = try gpa.dupe(u8, directory);
        var threaded = std.Io.Threaded.init_single_threaded;
        std.Io.Dir.cwd().createDirPath(threaded.io(), cache.directory.?) catch {};
        return cache;
    }

    pub fn deinit(self: *Cache) void {
        var stored_values = self.entries.valueIterator();
        while (stored_values.next()) |stored_ptr| {
            stored_ptr.*.arena.deinit();
            self.gpa.destroy(stored_ptr.*);
        }
        self.entries.deinit(self.gpa);
        self.order.deinit(self.gpa);
        if (self.directory) |directory| self.gpa.free(directory);
        self.* = undefined;
    }

    fn lock(self: *Cache) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *Cache) void {
        self.mutex.unlock();
    }

    pub fn get(self: *Cache, arena: std.mem.Allocator, key: Key) error{OutOfMemory}!?Fragment {
        self.lock();
        defer self.unlock();

        if (self.entries.get(key)) |found| {
            const fragment = try cloneFragment(arena, &found.fragment);
            self.stats.hits += 1;
            return fragment;
        }

        const loaded = try self.loadPersistentLocked(arena, key);
        switch (loaded) {
            .hit => |fragment| {
                self.cacheFragmentLocked(key, &fragment) catch {};
                self.stats.hits += 1;
                return fragment;
            },
            .corrupt => {
                self.stats.corrupt += 1;
                self.stats.misses += 1;
                return null;
            },
            .missing => {
                self.stats.misses += 1;
                return null;
            },
        }
    }

    pub fn put(
        self: *Cache,
        key: Key,
        code: []const u8,
        relocs: []const Reloc,
        traps: []const TrapInfo,
        sites: []const runtime_stackmap.Site,
        unwind: UnwindInfo,
    ) !void {
        self.lock();
        defer self.unlock();
        if (self.entries.contains(key)) return;

        var written = false;
        const source = Fragment{
            .code = code,
            .relocs = relocs,
            .traps = traps,
            .sites = sites,
            .unwind = unwind,
        };
        if (try self.insertLocked(key, &source)) {
            written = true;
        }
        if (self.directory) |directory| {
            if (try self.persistLocked(directory, key, code, relocs, traps, sites, unwind)) {
                written = true;
            }
        }
        if (written) self.stats.writes += 1;
    }

    fn cacheFragmentLocked(self: *Cache, key: Key, fragment: *const Fragment) !void {
        if (self.entries.contains(key)) return;
        _ = try self.insertLocked(key, fragment);
    }

    fn insertLocked(self: *Cache, key: Key, source: *const Fragment) !bool {
        if (self.entries.contains(key)) return false;
        const needed = fragmentBytes(source.code, source.relocs, source.traps, source.sites);
        if (needed > self.memory_limit or needed > self.entry_limit or self.max_entries == 0) {
            self.stats.rejected += 1;
            return false;
        }
        while (self.entries.count() >= self.max_entries or
            self.memory_bytes + needed > self.memory_limit)
        {
            if (!self.evictOldestLocked()) break;
        }
        if (self.entries.count() >= self.max_entries or
            self.memory_bytes + needed > self.memory_limit)
        {
            self.stats.rejected += 1;
            return false;
        }
        try self.order.ensureUnusedCapacity(self.gpa, 1);
        const stored = try self.gpa.create(StoredFragment);
        stored.* = .{
            .arena = std.heap.ArenaAllocator.init(self.gpa),
            .fragment = undefined,
        };
        errdefer {
            stored.arena.deinit();
            self.gpa.destroy(stored);
        }
        stored.fragment = try cloneFragment(stored.arena.allocator(), source);
        const slot = try self.entries.getOrPut(self.gpa, key);
        if (slot.found_existing) {
            stored.arena.deinit();
            self.gpa.destroy(stored);
            return false;
        }
        slot.value_ptr.* = stored;
        self.order.appendAssumeCapacity(key);
        self.memory_bytes += needed;
        self.stats.entries = self.entries.count();
        self.stats.memory_bytes = self.memory_bytes;
        return true;
    }

    fn evictOldestLocked(self: *Cache) bool {
        while (self.order_head < self.order.items.len) {
            const key = self.order.items[self.order_head];
            self.order_head += 1;
            if (self.entries.fetchRemove(key)) |removed| {
                const stored = removed.value;
                const needed = fragmentBytes(
                    stored.fragment.code,
                    stored.fragment.relocs,
                    stored.fragment.traps,
                    stored.fragment.sites,
                );
                self.memory_bytes -= @min(self.memory_bytes, needed);
                stored.arena.deinit();
                self.gpa.destroy(stored);
                self.stats.evictions += 1;
                self.stats.entries = self.entries.count();
                self.stats.memory_bytes = self.memory_bytes;
                self.compactOrderLocked();
                return true;
            }
        }
        self.compactOrderLocked();
        return false;
    }

    fn compactOrderLocked(self: *Cache) void {
        if (self.order_head == 0) return;
        if (self.order_head >= self.order.items.len) {
            self.order.clearRetainingCapacity();
            self.order_head = 0;
            return;
        }
        if (self.order_head < 1024 and self.order_head * 2 < self.order.items.len) return;
        const remaining = self.order.items.len - self.order_head;
        std.mem.copyForwards(Key, self.order.items[0..remaining], self.order.items[self.order_head..]);
        self.order.items.len = remaining;
        self.order_head = 0;
    }

    const LoadResult = union(enum) {
        hit: Fragment,
        missing,
        corrupt,
    };

    fn loadPersistentLocked(self: *Cache, arena: std.mem.Allocator, key: Key) error{OutOfMemory}!LoadResult {
        const directory = self.directory orelse return .missing;
        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        const path = fragmentPath(self.gpa, directory, key) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .missing,
        };
        defer self.gpa.free(path);

        const data = std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            self.gpa,
            .limited(self.entry_limit),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return .corrupt,
            else => return .missing,
        };
        defer self.gpa.free(data);

        const fragment = entry.decode(arena, data, key, self.entry_limit) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.CorruptEntry => return .corrupt,
        };
        return .{ .hit = fragment };
    }

    fn persistLocked(
        self: *Cache,
        directory: []const u8,
        key: Key,
        code: []const u8,
        relocs: []const Reloc,
        traps: []const TrapInfo,
        sites: []const runtime_stackmap.Site,
        unwind: UnwindInfo,
    ) error{OutOfMemory}!bool {
        const encoded = entry.encode(
            self.gpa,
            key,
            code,
            relocs,
            traps,
            sites,
            unwind,
            self.entry_limit,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.OutputTooLarge => return false,
        };
        defer self.gpa.free(encoded);

        var threaded = std.Io.Threaded.init_single_threaded;
        return self.writeEntryAtomic(threaded.io(), directory, key, encoded);
    }

    fn writeEntryAtomic(
        self: *Cache,
        io: std.Io,
        directory: []const u8,
        key: Key,
        data: []const u8,
    ) bool {
        const hex = std.fmt.bytesToHex(key, .lower);
        const parent_path = std.fs.path.join(self.gpa, &.{ directory, hex[0..2] }) catch return false;
        defer self.gpa.free(parent_path);
        const entry_path = fragmentPath(self.gpa, directory, key) catch return false;
        defer self.gpa.free(entry_path);

        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(io, directory) catch {};
        cwd.createDirPath(io, parent_path) catch return false;

        var nonce: [8]u8 = undefined;
        io.random(&nonce);
        const nonce_hex = std.fmt.bytesToHex(nonce, .lower);
        var temp_name_buffer: [key_hex_len + 32]u8 = undefined;
        const temp_name = std.fmt.bufPrint(
            &temp_name_buffer,
            ".{s}{s}.tmp-{s}",
            .{ hex[0..], entry_extension, nonce_hex },
        ) catch unreachable;
        const temp_path = std.fs.path.join(self.gpa, &.{ parent_path, temp_name }) catch return false;
        defer self.gpa.free(temp_path);

        const file = cwd.createFile(io, temp_path, .{ .exclusive = true }) catch return false;
        file.writeStreamingAll(io, data) catch {
            file.close(io);
            cwd.deleteFile(io, temp_path) catch {};
            return false;
        };
        file.close(io);

        cwd.rename(temp_path, cwd, entry_path, io) catch {
            // WORKAROUND: Windows rename does not replace an existing destination.
            cwd.deleteFile(io, entry_path) catch {};
            cwd.rename(temp_path, cwd, entry_path, io) catch {
                cwd.deleteFile(io, temp_path) catch {};
                return false;
            };
        };
        return true;
    }
};

fn fragmentPath(gpa: std.mem.Allocator, directory: []const u8, key: Key) ![]u8 {
    const hex = std.fmt.bytesToHex(key, .lower);
    var name_buffer: [key_hex_len + entry_extension.len]u8 = undefined;
    const filename = try std.fmt.bufPrint(&name_buffer, "{s}{s}", .{ hex[0..], entry_extension });
    return std.fs.path.join(gpa, &.{ directory, hex[0..2], filename });
}

fn cloneFragment(arena: std.mem.Allocator, source: *const Fragment) !Fragment {
    const owned_code = try arena.dupe(u8, source.code);
    const owned_relocs = try arena.alloc(Reloc, source.relocs.len);
    for (source.relocs, owned_relocs) |reloc, *dest| {
        dest.* = reloc;
        dest.symbol = try arena.dupe(u8, reloc.symbol);
    }
    const owned_traps = try arena.dupe(TrapInfo, source.traps);
    const owned_sites = try arena.alloc(runtime_stackmap.Site, source.sites.len);
    for (source.sites, owned_sites) |site, *dest| {
        dest.* = site;
        dest.roots = try arena.dupe(i32, site.roots);
        dest.derived = try arena.dupe(runtime_stackmap.DerivedPair, site.derived);
    }
    return .{
        .code = owned_code,
        .relocs = owned_relocs,
        .traps = owned_traps,
        .sites = owned_sites,
        .unwind = source.unwind,
    };
}

fn fragmentBytes(
    code: []const u8,
    relocs: []const Reloc,
    traps: []const TrapInfo,
    sites: []const runtime_stackmap.Site,
) usize {
    var total: usize = @sizeOf(Fragment) + code.len;
    addBytes(&total, @sizeOf(Reloc) *| relocs.len);
    addBytes(&total, @sizeOf(TrapInfo) *| traps.len);
    addBytes(&total, @sizeOf(runtime_stackmap.Site) *| sites.len);
    for (relocs) |reloc| addBytes(&total, reloc.symbol.len);
    for (sites) |site| {
        addBytes(&total, @sizeOf(i32) *| site.roots.len);
        addBytes(&total, @sizeOf(runtime_stackmap.DerivedPair) *| site.derived.len);
    }
    const allocation_count = 5 + relocs.len + sites.len * 2;
    addBytes(&total, allocation_count *| 16);
    return total;
}

fn addBytes(total: *usize, extra: usize) void {
    total.* = std.math.add(usize, total.*, extra) catch std.math.maxInt(usize);
}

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
        self.base.update(key_domain);
        hashU32(&self.base, schema_version);
        hashString(&self.base, build_id.source_hash);
        hashString(&self.base, semantic_contract_id);
        hashU32(&self.base, binary_format.version);
        hashString(&self.base, target_arch_tag);
        hashString(&self.base, object_format_tag);
        hashString(&self.base, cpu_model_tag);
        hashOptions(&self.base, options);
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
fn hashOptions(hasher: *Sha256, options: CompileOptions) void {
    hashU8(hasher, options.opt_level);
    hashBool(hasher, options.debug_info);
    hashBool(hasher, options.pic);
    hashBool(hasher, options.hardening.cet);
    hashBool(hasher, options.hardening.bti);
    hashBool(hasher, options.hardening.pac);
    hashBool(hasher, options.hardening.stack_protector);
    hashBool(hasher, options.hardening.stack_clash);
    hashBool(hasher, options.hardening.init_locals_zero);
    hashBool(hasher, options.hardening.clear_call_clobbered);
    hashBool(hasher, options.hardening.keep_frame_pointer);
    hashString(hasher, @tagName(options.hardening.runtime));
    hashU32(hasher, options.features.bits());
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

fn hashString(hasher: *Sha256, value: []const u8) void {
    hashU32(hasher, @intCast(value.len));
    hasher.update(value);
}
