const std = @import("std");
const builtin = @import("builtin");
const ir = @import("../ir/ir.zig");
const codegen = @import("../target/x86_64/codegen.zig");

pub const CompileOptions = codegen.CompileOptions;

const is_posix = switch (builtin.os.tag) {
    .linux,
    .macos,
    .ios,
    .tvos,
    .watchos,
    .visionos,
    .driverkit,
    .freebsd,
    .netbsd,
    .openbsd,
    .dragonfly,
    .illumos,
    .haiku,
    => true,
    else => false,
};

const Mapping = []align(std.heap.page_size_min) u8;

pub const Jit = struct {
    gpa: std.mem.Allocator,
    symbols: std.StringHashMap(usize),
    mappings: std.ArrayList(Mapping),

    pub fn init(gpa: std.mem.Allocator) Jit {
        return .{
            .gpa = gpa,
            .symbols = std.StringHashMap(usize).init(gpa),
            .mappings = .empty,
        };
    }

    pub fn deinit(self: *Jit) void {
        if (is_posix) {
            for (self.mappings.items) |mapping| {
                std.posix.munmap(mapping);
            }
        }
        self.mappings.deinit(self.gpa);
        self.symbols.deinit();
    }

    pub fn addModule(self: *Jit, module: *ir.Module, options: CompileOptions) !void {
        if (is_posix) {
            return self.addModulePosix(module, options);
        } else {
            return error.Unsupported;
        }
    }

    pub fn lookup(self: *Jit, name: []const u8) ?*anyopaque {
        const address = self.symbols.get(name) orelse return null;
        const ptr: *anyopaque = @ptrFromInt(address);
        return ptr;
    }

    fn addModulePosix(self: *Jit, module: *ir.Module, options: CompileOptions) !void {
        const compiled = try codegen.compileModule(self.gpa, module, options);
        defer {
            self.gpa.free(compiled.text);
            self.gpa.free(compiled.functions);
            self.gpa.free(compiled.relocs);
        }

        if (compiled.text.len == 0) {
            if (compiled.functions.len == 0 and compiled.relocs.len == 0) return;
            return error.InvalidModule;
        }

        const symbol_count = std.math.cast(u32, compiled.functions.len) orelse return error.OutputTooLarge;
        try self.symbols.ensureUnusedCapacity(symbol_count);
        try self.mappings.ensureUnusedCapacity(self.gpa, 1);

        const page_size = std.heap.pageSize();
        const rounded = std.math.add(usize, compiled.text.len, page_size - 1) catch return error.OutputTooLarge;
        const map_len = rounded & ~(page_size - 1);

        const rw_prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
        const map_flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
        const memory = try std.posix.mmap(null, map_len, rw_prot, map_flags, -1, 0);
        errdefer std.posix.munmap(memory);

        @memcpy(memory[0..compiled.text.len], compiled.text);

        const base = @intFromPtr(memory.ptr);
        for (compiled.relocs) |reloc| {
            const field_offset: usize = reloc.offset;
            if (field_offset > compiled.text.len or compiled.text.len - field_offset < 4) {
                return error.InvalidRelocation;
            }
            const symbol_address = try self.resolveTarget(compiled.functions, base, reloc.symbol);
            const field_address = base + field_offset;
            const displacement: i128 = @as(i128, @intCast(symbol_address)) +
                @as(i128, reloc.addend) -
                @as(i128, @intCast(field_address));
            if (displacement < std.math.minInt(i32) or displacement > std.math.maxInt(i32)) {
                return error.RelocationOutOfRange;
            }
            std.mem.writeInt(i32, memory[field_offset..][0..4], @intCast(displacement), .little);
        }

        const rx_prot: std.posix.PROT = .{ .READ = true, .EXEC = true };
        switch (std.posix.errno(std.posix.system.mprotect(memory.ptr, memory.len, rx_prot))) {
            .SUCCESS => {},
            else => return error.MemoryProtectionFailed,
        }

        for (compiled.functions) |func| {
            self.symbols.putAssumeCapacity(func.name, base + func.offset);
        }
        self.mappings.appendAssumeCapacity(memory);
    }

    fn resolveTarget(self: *Jit, functions: []const codegen.FunctionInfo, base: usize, name: []const u8) !usize {
        for (functions) |func| {
            if (std.mem.eql(u8, func.name, name)) return base + func.offset;
        }
        if (self.symbols.get(name)) |address| return address;
        return self.resolveHostSymbol(name);
    }

    fn resolveHostSymbol(self: *Jit, name: []const u8) !usize {
        if (!builtin.link_libc) return error.SymbolNotFound;

        var stack_buffer: [256]u8 = undefined;
        if (name.len < stack_buffer.len) {
            @memcpy(stack_buffer[0..name.len], name);
            stack_buffer[name.len] = 0;
            const symbol_name: [*:0]const u8 = @ptrCast(&stack_buffer);
            const address = @call(.never_tail, std.c.dlsym, .{ defaultDlHandle(), symbol_name }) orelse
                return error.SymbolNotFound;
            return @intFromPtr(address);
        }

        const buffer = try self.gpa.allocSentinel(u8, name.len, 0);
        defer self.gpa.free(buffer);
        @memcpy(buffer, name);
        const address = @call(.never_tail, std.c.dlsym, .{ defaultDlHandle(), buffer.ptr }) orelse
            return error.SymbolNotFound;
        return @intFromPtr(address);
    }
};

fn defaultDlHandle() ?*anyopaque {
    return switch (builtin.os.tag) {
        .macos,
        .ios,
        .tvos,
        .watchos,
        .visionos,
        .driverkit,
        .freebsd,
        .netbsd,
        .openbsd,
        .dragonfly,
        => @ptrFromInt(std.math.maxInt(usize) - 1),
        else => null,
    };
}
