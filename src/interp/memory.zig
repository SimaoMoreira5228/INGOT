const std = @import("std");
const ir = @import("../ir/mod.zig");
const types = @import("../ir/types.zig");
const value = @import("value.zig");

const Type = types.Type;
const Error = value.Error;

const Allocation = struct {
    base: usize,
    size: usize,
};

pub const Memory = struct {
    alloc: std.mem.Allocator,
    allocations: std.ArrayList(Allocation) = .empty,
    global_addrs: std.AutoHashMap(*ir.Global, usize),

    pub fn init(alloc: std.mem.Allocator) Memory {
        return .{
            .alloc = alloc,
            .global_addrs = std.AutoHashMap(*ir.Global, usize).init(alloc),
        };
    }

    pub fn initGlobals(self: *Memory, module: *ir.Module) Error!void {
        for (module.globals.items) |global| {
            if (global.is_extern) continue;
            const size = try typeByteSize(global.ty);
            if (size == 0) continue;

            const addr = try self.allocate(size, global.alignment);
            try self.global_addrs.put(global, addr);
            if (global.init) |init_bytes| {
                const count = @min(size, init_bytes.len);
                if (count > 0) {
                    const dest: [*]u8 = @ptrFromInt(addr);
                    @memcpy(dest[0..count], init_bytes[0..count]);
                }
            }
        }

        try self.applyRelocs(module);
    }

    // NOTE: function addresses have no interpreter representation, so only references to defined globals resolve.
    fn applyRelocs(self: *Memory, module: *ir.Module) Error!void {
        for (module.globals.items) |global| {
            for (global.relocs) |reloc| {
                const base = self.global_addrs.get(global) orelse return error.UnsupportedGlobal;
                const referenced = module.global_map.get(reloc.symbol) orelse return error.UnsupportedGlobal;
                const address = self.global_addrs.get(referenced) orelse return error.UnsupportedGlobal;
                const pointer = @as(u64, address) +% @as(u64, @bitCast(reloc.addend));
                const field: *[8]u8 = @ptrFromInt(base + reloc.offset);
                std.mem.writeInt(u64, field, pointer, .little);
            }
        }
    }

    pub fn allocate(self: *Memory, size: usize, alignment: u32) Error!usize {
        if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return error.InvalidAllocation;
        if (alignment > 1 << 20) return error.InvalidAllocation;

        const align_usize: usize = alignment;
        const extra = align_usize - 1;
        const requested = std.math.add(usize, size, extra) catch return error.InvalidAllocation;
        const total = if (requested == 0) 1 else requested;
        const raw = self.alloc.alloc(u8, total) catch return error.OutOfMemory;
        @memset(raw, 0);

        const raw_addr = @intFromPtr(raw.ptr);
        const aligned_addr = std.mem.alignForward(usize, raw_addr, align_usize);
        try self.allocations.append(self.alloc, .{ .base = aligned_addr, .size = size });
        return aligned_addr;
    }

    pub fn checkBounds(self: *Memory, addr: usize, size: usize) Error!void {
        for (self.allocations.items) |alloc| {
            if (addr < alloc.base) continue;
            const offset = addr - alloc.base;
            if (offset > alloc.size) continue;
            if (size > alloc.size - offset) continue;
            return;
        }
        return error.InvalidMemoryAccess;
    }

    pub fn inboundsValid(self: *Memory, base: u64, result: u64, offset: i128) bool {
        if (base == 0) return offset == 0 and result == 0;

        const sum = @as(i128, @intCast(base)) + offset;
        if (sum < 0 or sum > std.math.maxInt(u64)) return false;
        if (@as(u64, @intCast(sum)) != result) return false;

        const base_addr = std.math.cast(usize, base) orelse return false;
        const result_addr = std.math.cast(usize, result) orelse return false;

        for (self.allocations.items) |alloc| {
            if (base_addr < alloc.base) continue;
            if (base_addr - alloc.base > alloc.size) continue;
            if (result_addr < alloc.base) continue;
            if (result_addr - alloc.base > alloc.size) continue;
            return true;
        }
        return false;
    }
};

pub fn typeByteSize(ty: *const Type) Error!usize {
    if (ty.isVoid()) return 0;
    if (ty.isTuple()) return error.UnsupportedType;
    if (ty.isInt()) {
        if (ty.bits == 0 or ty.bits > types.max_int_bits) return error.UnsupportedType;
        return ty.storageSizeBytes();
    }
    const bits = ty.totalBits();
    if (bits == 0) return error.UnsupportedType;
    if (!ty.isVector() and bits > 128) return error.UnsupportedType;
    return ty.sizeBytes();
}

pub fn pointerAddress(bits: u128) Error!usize {
    if (bits > std.math.maxInt(usize)) return error.InvalidMemoryAccess;
    return @intCast(bits);
}

pub fn loadBytes(addr: usize, dest: []u8) void {
    const bytes: [*]const u8 = @ptrFromInt(addr);
    @memcpy(dest, bytes[0..dest.len]);
}

pub fn storeBytes(addr: usize, src: []const u8) void {
    const bytes: [*]u8 = @ptrFromInt(addr);
    @memcpy(bytes[0..src.len], src);
}

pub fn loadLittleEndian(addr: usize, size: usize) u128 {
    const bytes: [*]const u8 = @ptrFromInt(addr);
    var result: u128 = 0;
    var i: usize = 0;
    while (i < size) : (i += 1) {
        const shift: u7 = @intCast(i * 8);
        result |= @as(u128, bytes[i]) << shift;
    }
    return result;
}

pub fn storeLittleEndian(addr: usize, size: usize, value_bits: u128) void {
    const bytes: [*]u8 = @ptrFromInt(addr);
    var i: usize = 0;
    while (i < size) : (i += 1) {
        const shift: u7 = @intCast(i * 8);
        bytes[i] = @truncate(value_bits >> shift);
    }
}
