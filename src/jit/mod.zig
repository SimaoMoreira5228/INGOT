const std = @import("std");
const builtin = @import("builtin");
const ir = @import("../ir/mod.zig");
const codegen = @import("../backend/x86_64/mod.zig");
const debug_info = @import("../emit/dwarf/debug_info.zig");
const lazy = @import("../ir/lazy.zig");
const host_cpu = @import("../ir/host_cpu.zig");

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
    owned_symbols: std.ArrayList([]const u8) = .empty,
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
        for (self.owned_symbols.items) |name| self.gpa.free(name);
        self.owned_symbols.deinit(self.gpa);
        self.symbols.deinit();
    }

    pub fn addModule(self: *Jit, module: *ir.Module, options: CompileOptions) !void {
        if (options.features.avx2 and !host_cpu.hasAvx2()) return error.UnsupportedTargetFeature;
        if (is_posix) {
            return self.addModulePosix(module, options);
        } else {
            return error.Unsupported;
        }
    }

    pub fn addHostSymbol(self: *Jit, name: []const u8, address: *const anyopaque) !void {
        if (self.symbols.contains(name)) return error.DuplicateSymbol;
        try self.owned_symbols.ensureUnusedCapacity(self.gpa, 1);
        try self.symbols.ensureUnusedCapacity(1);
        const owned = try self.gpa.dupe(u8, name);
        self.owned_symbols.appendAssumeCapacity(owned);
        self.symbols.putAssumeCapacity(owned, @intFromPtr(address));
    }

    pub fn lookup(self: *Jit, name: []const u8) ?*anyopaque {
        const address = self.symbols.get(name) orelse return null;
        const ptr: *anyopaque = @ptrFromInt(address);
        return ptr;
    }

    fn addModulePosix(self: *Jit, module: *ir.Module, options: CompileOptions) !void {
        if (module.symbol_aliases.count() > 0) return error.Unsupported;
        try lazy.materializeNeeded(self.gpa, module);
        const compiled = try codegen.compileModule(self.gpa, module, options);
        defer {
            self.gpa.free(compiled.text);
            self.gpa.free(compiled.functions);
            self.gpa.free(compiled.relocs);
            self.gpa.free(compiled.data);
            self.gpa.free(compiled.globals);
            self.gpa.free(compiled.traps);
            if (compiled.debug_lines.len > 0) self.gpa.free(compiled.debug_lines);
            if (compiled.source_files.len > 0) {
                for (compiled.source_files) |path| self.gpa.free(path);
                self.gpa.free(compiled.source_files);
            }
            debug_info.freeDebug(self.gpa, &compiled.debug);
            if (compiled.stackmaps.len > 0) self.gpa.free(compiled.stackmaps);
            if (compiled.owned_fragment_arena) |holder| {
                holder.deinit();
                self.gpa.destroy(holder);
            }
        }

        if (compiled.text.len == 0 and compiled.data.len == 0 and
            compiled.functions.len == 0 and compiled.globals.len == 0 and
            compiled.relocs.len == 0) return;
        if (compiled.text.len == 0 and (compiled.functions.len != 0 or compiled.relocs.len != 0)) {
            return error.InvalidModule;
        }
        var defined_global_count: usize = 0;
        for (compiled.globals) |global| {
            if (!global.is_extern) defined_global_count += 1;
        }
        if (compiled.data.len == 0 and defined_global_count != 0) return error.InvalidModule;

        const total_symbols = std.math.add(usize, compiled.functions.len, defined_global_count) catch return error.OutputTooLarge;
        const symbol_count = std.math.cast(u32, total_symbols) orelse return error.OutputTooLarge;
        try self.symbols.ensureUnusedCapacity(symbol_count);
        try self.mappings.ensureUnusedCapacity(self.gpa, 2);

        const page_size = std.heap.pageSize();
        const rw_prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
        const map_flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };

        var text_memory: ?Mapping = null;
        errdefer if (text_memory) |memory| std.posix.munmap(memory);
        var text_base: usize = 0;
        if (compiled.text.len > 0) {
            const rounded = std.math.add(usize, compiled.text.len, page_size - 1) catch return error.OutputTooLarge;
            const map_len = rounded & ~(page_size - 1);
            const memory = try std.posix.mmap(null, map_len, rw_prot, map_flags, -1, 0);
            text_memory = memory;
            @memcpy(memory[0..compiled.text.len], compiled.text);
            text_base = @intFromPtr(memory.ptr);
        }

        var data_memory: ?Mapping = null;
        errdefer if (data_memory) |memory| std.posix.munmap(memory);
        var data_base: usize = 0;
        if (compiled.data.len > 0) {
            const rounded = std.math.add(usize, compiled.data.len, page_size - 1) catch return error.OutputTooLarge;
            const map_len = rounded & ~(page_size - 1);
            const memory = try std.posix.mmap(null, map_len, rw_prot, map_flags, -1, 0);
            data_memory = memory;
            @memcpy(memory[0..compiled.data.len], compiled.data);
            data_base = @intFromPtr(memory.ptr);
        }

        // NOTE: mapped code has no thread-local block of its own.
        for (compiled.globals) |global| {
            if (global.is_extern) continue;
            if (global.thread_local or global.section != null) return error.Unsupported;
        }

        for (compiled.relocs) |reloc| {
            if (reloc.kind.isThreadLocal()) return error.Unsupported;
            const memory = text_memory orelse return error.InvalidRelocation;
            const field_offset: usize = reloc.offset;
            if (field_offset > compiled.text.len or compiled.text.len - field_offset < 4) {
                return error.InvalidRelocation;
            }
            const symbol_address = try self.resolveTarget(
                compiled.functions,
                compiled.globals,
                text_base,
                data_base,
                reloc.symbol,
            );
            const field_address = text_base + field_offset;
            const displacement: i128 = @as(i128, @intCast(symbol_address)) +
                @as(i128, reloc.addend) -
                @as(i128, @intCast(field_address));
            if (displacement < std.math.minInt(i32) or displacement > std.math.maxInt(i32)) {
                return error.RelocationOutOfRange;
            }
            std.mem.writeInt(i32, memory[field_offset..][0..4], @intCast(displacement), .little);
        }

        if (data_memory) |memory| {
            for (compiled.globals) |global| {
                for (global.relocs) |reloc| {
                    const field_offset = @as(usize, global.offset) + reloc.offset;
                    if (field_offset + 8 > compiled.data.len) return error.InvalidRelocation;
                    const address = try self.resolveTarget(
                        compiled.functions,
                        compiled.globals,
                        text_base,
                        data_base,
                        reloc.symbol,
                    );
                    const value = @as(u64, address) +% @as(u64, @bitCast(reloc.addend));
                    std.mem.writeInt(u64, memory[field_offset..][0..8], value, .little);
                }
            }
        }

        if (text_memory) |memory| {
            const rx_prot: std.posix.PROT = .{ .READ = true, .EXEC = true };
            switch (std.posix.errno(std.posix.system.mprotect(memory.ptr, memory.len, rx_prot))) {
                .SUCCESS => {},
                else => return error.MemoryProtectionFailed,
            }
        }

        for (compiled.functions) |func| {
            self.publish(func.name, func.linkage, text_base + func.offset);
        }
        for (compiled.globals) |global| {
            if (global.is_extern) continue;
            self.publish(global.name, global.linkage, data_base + global.offset);
        }
        if (text_memory) |memory| self.mappings.appendAssumeCapacity(memory);
        if (data_memory) |memory| self.mappings.appendAssumeCapacity(memory);
    }

    fn publish(self: *Jit, name: []const u8, linkage: ir.Linkage, address: usize) void {
        if (linkage == .local or linkage == .available) return;
        if (linkage == .weak and self.symbols.contains(name)) return;
        self.symbols.putAssumeCapacity(name, address);
    }

    fn resolveTarget(
        self: *Jit,
        functions: []const codegen.FunctionInfo,
        globals: []const codegen.GlobalInfo,
        text_base: usize,
        data_base: usize,
        name: []const u8,
    ) !usize {
        for (functions) |func| {
            if (func.linkage == .available or !std.mem.eql(u8, func.name, name)) continue;
            if (func.linkage == .weak) {
                if (self.symbols.get(name)) |address| return address;
            }
            return text_base + func.offset;
        }
        for (globals) |global| {
            if (!std.mem.eql(u8, global.name, name)) continue;
            if (global.is_extern) {
                if (self.symbols.get(name)) |address| return address;
                return self.resolveHostSymbol(name) catch |err| {
                    if (global.linkage == .weak) return 0;
                    return err;
                };
            }
            if (global.linkage == .weak) {
                if (self.symbols.get(name)) |address| return address;
            }
            return data_base + global.offset;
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
