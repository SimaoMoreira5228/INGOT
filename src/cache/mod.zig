const std = @import("std");
const build_id = @import("build_id");
const ir = @import("../ir/mod.zig");
const binary = @import("../ir/binary/mod.zig");
const binary_format = @import("../ir/binary/format.zig");
const object_types = @import("../emit/types.zig");
const fragments_mod = @import("../emit/fragments.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const key_len: usize = 64;
pub const Key = [key_len]u8;
pub const schema_version: u32 = 2;
pub const entry_version: u32 = 1;

pub const entry_magic = [_]u8{ 'I', 'G', 'O', 'C' };
const key_domain = "ingot.object-cache.v1";
const cpu_model_tag = "default";
const max_entry_bytes: usize = 256 * 1024 * 1024;
pub const default_memory_limit: usize = 64 * 1024 * 1024;
pub const default_max_entries: usize = 4096;

const magic_len = entry_magic.len;
const version_len = 4;
const length_len = 8;
const hash_len = 32;

const magic_offset = 0;
const version_offset = magic_offset + magic_len;
const key_offset = version_offset + version_len;
const length_offset = key_offset + key_len;
const hash_offset = length_offset + length_len;
const payload_offset = hash_offset + hash_len;
const header_len = payload_offset;

pub const Stats = struct {
    hits: usize = 0,
    misses: usize = 0,
    writes: usize = 0,
    corrupt: usize = 0,
    entries: usize = 0,
    evictions: usize = 0,
    rejected: usize = 0,
    memory_bytes: usize = 0,
};

pub const Cache = struct {
    gpa: std.mem.Allocator,
    directory: ?[]u8,
    memory: std.AutoHashMapUnmanaged(Key, []u8) = .empty,
    memory_limit: usize = default_memory_limit,
    max_entries: usize = default_max_entries,
    memory_bytes: usize = 0,
    order: std.ArrayListUnmanaged(Key) = .empty,
    order_head: usize = 0,
    fragments: fragments_mod.Cache,
    stats: Stats = .{},

    pub fn init(gpa: std.mem.Allocator, directory: ?[]const u8) !Cache {
        if (directory) |path| {
            if (path.len == 0) return error.InvalidCacheDirectory;
            const owned = try gpa.dupe(u8, path);
            errdefer gpa.free(owned);
            var threaded = std.Io.Threaded.init_single_threaded;
            const io = threaded.io();
            std.Io.Dir.cwd().createDirPath(io, owned) catch {};
            const fragments = try fragments_mod.Cache.initPersistent(gpa, owned);
            return .{ .gpa = gpa, .directory = owned, .fragments = fragments };
        }
        return .{ .gpa = gpa, .directory = null, .fragments = fragments_mod.Cache.init(gpa) };
    }

    pub fn deinit(self: *Cache) void {
        self.fragments.deinit();
        if (self.directory) |directory| {
            self.gpa.free(directory);
            self.directory = null;
        }
        var iterator = self.memory.iterator();
        while (iterator.next()) |entry| {
            self.gpa.free(entry.value_ptr.*);
        }
        self.memory.deinit(self.gpa);
        self.memory = .empty;
        self.order.deinit(self.gpa);
        self.memory_bytes = 0;
    }

    pub fn get(self: *Cache, key: *const Key) !?[]u8 {
        if (!isValidKey(key)) return error.InvalidKey;
        if (self.directory) |directory| {
            return self.getFromDirectory(directory, key);
        }
        return self.getFromMemory(key);
    }

    pub fn put(self: *Cache, key: *const Key, bytes: []const u8) !void {
        if (!isValidKey(key)) return error.InvalidKey;
        if (self.directory) |directory| {
            return self.putToDirectory(directory, key, bytes);
        }
        return self.putToMemory(key, bytes);
    }

    fn getFromMemory(self: *Cache, key: *const Key) !?[]u8 {
        const stored = self.memory.get(key.*) orelse {
            self.stats.misses += 1;
            return null;
        };
        const copy = try self.gpa.dupe(u8, stored);
        self.stats.hits += 1;
        return copy;
    }

    fn putToMemory(self: *Cache, key: *const Key, bytes: []const u8) !void {
        if (bytes.len > self.memory_limit or self.max_entries == 0) {
            self.stats.rejected += 1;
            return;
        }
        if (self.memory.contains(key.*)) {
            const old = self.memory.get(key.*).?;
            const copy = try self.gpa.dupe(u8, bytes);
            self.memory_bytes -= old.len;
            self.memory_bytes += copy.len;
            self.gpa.free(old);
            self.memory.putAssumeCapacity(key.*, copy);
            self.stats.writes += 1;
            self.stats.memory_bytes = self.memory_bytes;
            self.stats.entries = self.memory.count();
            return;
        }
        while (self.memory_bytes + bytes.len > self.memory_limit or self.memory.count() >= self.max_entries) {
            if (!self.evictOldestMemory()) break;
        }
        if (self.memory_bytes + bytes.len > self.memory_limit or self.memory.count() >= self.max_entries) {
            self.stats.rejected += 1;
            return;
        }
        const copy = try self.gpa.dupe(u8, bytes);
        errdefer self.gpa.free(copy);
        try self.order.ensureUnusedCapacity(self.gpa, 1);
        const result = self.memory.getOrPut(self.gpa, key.*) catch |err| return err;
        if (result.found_existing) {
            self.gpa.free(result.value_ptr.*);
        }
        result.value_ptr.* = copy;
        self.memory_bytes += copy.len;
        self.order.appendAssumeCapacity(key.*);
        self.stats.writes += 1;
        self.stats.memory_bytes = self.memory_bytes;
        self.stats.entries = self.memory.count();
    }

    fn evictOldestMemory(self: *Cache) bool {
        while (self.order_head < self.order.items.len) {
            const key = self.order.items[self.order_head];
            self.order_head += 1;
            if (self.memory.fetchRemove(key)) |removed| {
                self.memory_bytes -= removed.value.len;
                self.gpa.free(removed.value);
                self.stats.evictions += 1;
                self.stats.memory_bytes = self.memory_bytes;
                self.stats.entries = self.memory.count();
                self.compactOrder();
                return true;
            }
        }
        self.compactOrder();
        return false;
    }

    fn compactOrder(self: *Cache) void {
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

    fn getFromDirectory(self: *Cache, directory: []const u8, key: *const Key) !?[]u8 {
        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        const path = try entryPath(self.gpa, directory, key);
        defer self.gpa.free(path);

        const data = std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            self.gpa,
            .limited(max_entry_bytes),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => {
                self.stats.corrupt += 1;
                self.stats.misses += 1;
                return null;
            },
            else => {
                self.stats.misses += 1;
                return null;
            },
        };
        defer self.gpa.free(data);

        const payload = decodeEntry(data, key) catch {
            self.stats.corrupt += 1;
            self.stats.misses += 1;
            return null;
        };
        const copy = try self.gpa.dupe(u8, payload);
        self.stats.hits += 1;
        return copy;
    }

    fn putToDirectory(self: *Cache, directory: []const u8, key: *const Key, bytes: []const u8) !void {
        const entry = try encodeEntry(self.gpa, key, bytes);
        defer self.gpa.free(entry);
        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        const wrote = try self.writeEntryAtomic(io, directory, key, entry);
        if (wrote) self.stats.writes += 1;
    }

    fn writeEntryAtomic(
        self: *Cache,
        io: std.Io,
        directory: []const u8,
        key: *const Key,
        entry: []const u8,
    ) !bool {
        const cwd = std.Io.Dir.cwd();
        const parent_path = try entryDirPath(self.gpa, directory, key);
        defer self.gpa.free(parent_path);
        const entry_path = try entryPath(self.gpa, directory, key);
        defer self.gpa.free(entry_path);

        cwd.createDirPath(io, directory) catch {};
        cwd.createDirPath(io, parent_path) catch return false;

        var nonce: [8]u8 = undefined;
        io.random(&nonce);
        const nonce_hex = std.fmt.bytesToHex(nonce, .lower);
        var temp_name_buffer: [key_len + 32]u8 = undefined;
        const temp_name = std.fmt.bufPrint(
            &temp_name_buffer,
            ".{s}.tmp-{s}",
            .{ key[0..], nonce_hex },
        ) catch unreachable;
        const temp_path = try std.fs.path.join(self.gpa, &.{ parent_path, temp_name });
        defer self.gpa.free(temp_path);

        const file = cwd.createFile(io, temp_path, .{ .exclusive = true }) catch return false;
        file.writeStreamingAll(io, entry) catch {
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

pub fn computeObjectKey(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    options: object_types.CompileOptions,
    arch: object_types.Arch,
    format: object_types.ObjectFormat,
) !Key {
    return computeObjectKeyWithPolicy(gpa, module, options, arch, format, null);
}

pub fn computeObjectKeyWithPolicy(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    options: object_types.CompileOptions,
    arch: object_types.Arch,
    format: object_types.ObjectFormat,
    policy_identity: ?*const [32]u8,
) !Key {
    const ir_bytes = try binary.encodeModule(gpa, module);
    defer gpa.free(ir_bytes);

    var hasher = Sha256.init(.{});
    hasher.update(key_domain);
    hashU32(&hasher, schema_version);
    hashString(&hasher, build_id.source_hash);
    hashU32(&hasher, binary_format.version);
    hashU8(&hasher, archTag(arch));
    hashU8(&hasher, formatTag(format));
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
    hashU8(&hasher, @intFromBool(options.optimize_size));
    hashString(&hasher, cpu_model_tag);
    if (policy_identity) |identity| {
        hashU8(&hasher, 1);
        hasher.update(identity);
    } else {
        hashU8(&hasher, 0);
    }
    hashU64(&hasher, @intCast(ir_bytes.len));
    hasher.update(ir_bytes);

    var digest: [hash_len]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn isValidKey(key: *const Key) bool {
    for (key.*) |char| {
        const is_digit = char >= '0' and char <= '9';
        const is_hex_letter = char >= 'a' and char <= 'f';
        if (!is_digit and !is_hex_letter) return false;
    }
    return true;
}

fn entryDirPath(gpa: std.mem.Allocator, directory: []const u8, key: *const Key) ![]u8 {
    return std.fs.path.join(gpa, &.{ directory, key[0..2] });
}

fn entryPath(gpa: std.mem.Allocator, directory: []const u8, key: *const Key) ![]u8 {
    var name_buffer: [key_len + ".igoc".len]u8 = undefined;
    const filename = std.fmt.bufPrint(&name_buffer, "{s}.igoc", .{key[0..]}) catch unreachable;
    return std.fs.path.join(gpa, &.{ directory, key[0..2], filename });
}

fn encodeEntry(gpa: std.mem.Allocator, key: *const Key, payload: []const u8) ![]u8 {
    const payload_len = std.math.cast(u64, payload.len) orelse return error.OutputTooLarge;
    const total_len = std.math.add(usize, header_len, payload.len) catch return error.OutputTooLarge;
    const entry = try gpa.alloc(u8, total_len);
    errdefer gpa.free(entry);

    @memcpy(entry[magic_offset..][0..magic_len], &entry_magic);
    writeU32(entry, version_offset, entry_version);
    @memcpy(entry[key_offset..][0..key_len], key[0..]);
    writeU64(entry, length_offset, payload_len);
    Sha256.hash(payload, entry[hash_offset..][0..hash_len], .{});
    @memcpy(entry[payload_offset..], payload);
    return entry;
}

fn decodeEntry(data: []const u8, key: *const Key) error{CorruptEntry}![]const u8 {
    if (data.len < header_len) return error.CorruptEntry;
    if (!std.mem.eql(u8, data[magic_offset..][0..magic_len], &entry_magic)) {
        return error.CorruptEntry;
    }
    if (readU32(data, version_offset) != entry_version) return error.CorruptEntry;
    if (!std.mem.eql(u8, data[key_offset..][0..key_len], key[0..])) {
        return error.CorruptEntry;
    }
    const payload_len_u64 = readU64(data, length_offset);
    if (payload_len_u64 > std.math.maxInt(usize)) return error.CorruptEntry;
    const payload_len: usize = @intCast(payload_len_u64);
    if (data.len - header_len != payload_len) return error.CorruptEntry;

    const payload = data[payload_offset..];
    var digest: [hash_len]u8 = undefined;
    Sha256.hash(payload, &digest, .{});
    if (!std.mem.eql(u8, data[hash_offset..][0..hash_len], &digest)) {
        return error.CorruptEntry;
    }
    return payload;
}

fn readU32(data: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, data[offset..][0..4], .little);
}

fn readU64(data: []const u8, offset: usize) u64 {
    return std.mem.readInt(u64, data[offset..][0..8], .little);
}

fn writeU32(data: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, data[offset..][0..4], value, .little);
}

fn writeU64(data: []u8, offset: usize, value: u64) void {
    std.mem.writeInt(u64, data[offset..][0..8], value, .little);
}

fn archTag(arch: object_types.Arch) u8 {
    return switch (arch) {
        .x86_64 => 1,
        .aarch64 => 2,
        .riscv64 => 3,
    };
}

fn formatTag(format: object_types.ObjectFormat) u8 {
    return switch (format) {
        .elf => 1,
        .coff => 2,
        .rdi => 3,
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

fn hashU64(hasher: *Sha256, value: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    hasher.update(&bytes);
}

fn hashString(hasher: *Sha256, value: []const u8) void {
    hashU32(hasher, @intCast(value.len));
    hasher.update(value);
}
