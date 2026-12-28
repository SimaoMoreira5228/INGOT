const std = @import("std");
const ir = @import("../ir/mod.zig");
const builtin = @import("builtin");

pub const Arch = enum {
    x86_64,
    aarch64,
    riscv64,
};

pub const ObjectFormat = enum {
    elf,
    coff,
    rdi,
};

pub const RuntimeAbi = enum {
    linux,
    posix,
    windows,

    pub const native: RuntimeAbi = switch (builtin.os.tag) {
        .linux => .linux,
        .windows => .windows,
        else => .posix,
    };
};

pub const HardeningOptions = struct {
    cet: bool = true,
    bti: bool = true,
    pac: bool = true,
    stack_protector: bool = true,
    stack_clash: bool = true,
    init_locals_zero: bool = false,
    clear_call_clobbered: bool = false,
    keep_frame_pointer: bool = false,
    runtime: RuntimeAbi = RuntimeAbi.native,

    pub fn signedPrologueBytes(self: HardeningOptions) u32 {
        return if (self.bti) 8 else 4;
    }

    pub fn applyFlag(self: *HardeningOptions, arg: []const u8) bool {
        if (std.mem.eql(u8, arg, "--no-hardening")) {
            self.* = .{
                .cet = false,
                .bti = false,
                .pac = false,
                .stack_protector = false,
                .stack_clash = false,
                .init_locals_zero = false,
                .clear_call_clobbered = false,
            };
            return true;
        }
        if (std.mem.eql(u8, arg, "--init-locals=zero")) {
            self.init_locals_zero = true;
            return true;
        }
        if (std.mem.eql(u8, arg, "--keep-frame-pointer")) {
            self.keep_frame_pointer = true;
            return true;
        }
        if (std.mem.eql(u8, arg, "--clear-call-clobbered")) {
            self.clear_call_clobbered = true;
            return true;
        }
        if (std.mem.eql(u8, arg, "--no-cet")) {
            self.cet = false;
            return true;
        }
        if (std.mem.eql(u8, arg, "--no-bti")) {
            self.bti = false;
            return true;
        }
        if (std.mem.eql(u8, arg, "--no-pac")) {
            self.pac = false;
            return true;
        }
        if (std.mem.eql(u8, arg, "--no-stack-protector")) {
            self.stack_protector = false;
            return true;
        }
        if (std.mem.eql(u8, arg, "--no-stack-clash")) {
            self.stack_clash = false;
            return true;
        }
        return false;
    }
};

// NOTE: the C API passes these bits as they are and the cache keys hash them; append only.
pub const TargetFeatures = packed struct(u32) {
    avx2: bool = false,
    reserved: u31 = 0,

    pub fn availableOn(self: TargetFeatures, arch: Arch) bool {
        if (self.reserved != 0) return false;
        return arch == .x86_64 or !self.avx2;
    }

    pub fn bits(self: TargetFeatures) u32 {
        return @bitCast(self);
    }

    pub fn applyFlag(self: *TargetFeatures, arg: []const u8) bool {
        if (std.mem.eql(u8, arg, "--features=avx2")) {
            self.avx2 = true;
            return true;
        }
        return false;
    }
};

pub const CompileOptions = struct {
    opt_level: u8 = 0,
    // NOTE: drops what `opt_level` would copy to gain speed.
    optimize_size: bool = false,
    debug_info: bool = false,
    pic: bool = false,
    hardening: HardeningOptions = .{},
    features: TargetFeatures = .{},
};

pub const SavedReg = struct {
    reg: u16 = 0,
    cfa_offset: i32 = 0,
    code_offset: u32 = 0,
    pushed: bool = false,
};

pub const max_saved_regs: usize = 64;

pub const UnwindInfo = struct {
    ra_signed_from: u32 = 0,
    prologue_end: u32 = 0,
    cfa_offset: u32 = 8,
    frame_size: u32 = 0,
    alloc_end: u32 = 0,
    // NOTE: realigned frames only: the CFA is the pointer stored at `sp` plus this offset, plus `anchor_bias`.
    anchor_slot: ?u32 = null,
    anchor_bias: u32 = 16,
    cfa_register: ?u16 = null,
    cfa_register_end: u32 = 0,
    saved_regs: [max_saved_regs]SavedReg = std.mem.zeroes([max_saved_regs]SavedReg),
    saved_count: u8 = 0,

    pub fn addSavedReg(self: *UnwindInfo, reg: u16, cfa_offset: i32) error{OutputTooLarge}!void {
        if (self.saved_count >= max_saved_regs) return error.OutputTooLarge;
        self.saved_regs[self.saved_count] = .{ .reg = reg, .cfa_offset = cfa_offset };
        self.saved_count += 1;
    }

    pub fn saved(self: *const UnwindInfo) []const SavedReg {
        return self.saved_regs[0..self.saved_count];
    }
};

pub const FunctionInfo = struct {
    name: []const u8,
    linkage: ir.Linkage = .exported,
    visibility: ir.Visibility = .default,
    offset: u32,
    size: u32,
    unwind: UnwindInfo = .{},
};

pub const DebugLine = struct {
    offset: u32,
    file: u32,
    line: u32,
    column: u32,
    scope: u32 = 0,
    prologue: bool = false,
};

pub const DebugLocation = union(enum) {
    none,
    frame_offset: i64,
    realigned: struct {
        offset: i64,
        alignment: u32,
    },
    symbol: []const u8,
};

pub const DebugFunctionLocations = struct {
    values: []const DebugLocation = &.{},
};

pub const DebugRange = struct {
    start: u32,
    end: u32,
};

pub const DebugScope = struct {
    parent: u32,
    ranges: []const DebugRange = &.{},
};

pub const DebugVariable = struct {
    name: []const u8,
    type: ir.debug.TypeRef,
    file: u32,
    line: u32,
    column: u32,
    scope: u32 = 0,
    parameter: u32 = 0,
    location: DebugLocation = .none,
};

pub const DebugDeclaration = struct {
    file: u32,
    line: u32,
    column: u32,
};

pub const DebugFunction = struct {
    name: []const u8,
    offset: u32,
    size: u32,
    external: bool = true,
    decl: ?DebugDeclaration = null,
    result: ir.debug.TypeRef = ir.debug.void_type,
    variadic: bool = false,
    prototyped: bool = false,
    scopes: []const DebugScope = &.{},
    variables: []const DebugVariable = &.{},
};

pub const DebugGlobal = struct {
    name: []const u8,
    type: ir.debug.TypeRef,
    file: u32,
    line: u32,
    column: u32,
    symbol: []const u8,
    external: bool,
    declaration: bool = false,
    located: bool,
};

pub const DebugInfo = struct {
    arena: ?*std.heap.ArenaAllocator = null,
    types: []const ir.debug.Type = &.{},
    functions: []DebugFunction = &.{},
    globals: []const DebugGlobal = &.{},
};

pub const RelocKind = enum {
    call32,
    jump32,
    pc32,
    call26,
    jump26,
    adr_prel_pg_hi21,
    add_abs_lo12_nc,
    riscv_64,
    riscv_branch,
    riscv_jal,
    riscv_call_plt,
    riscv_pcrel_hi20,
    riscv_pcrel_lo12_i,
    x86_gottpoff,
    aarch64_tlsie_page21,
    aarch64_tlsie_lo12,
    riscv_tls_got_hi20,
    x86_gotpcrel,
    x86_tlsdesc,
    x86_tlsdesc_call,
    aarch64_got_page,
    aarch64_got_lo12,
    aarch64_tlsdesc_page,
    aarch64_tlsdesc_load,
    aarch64_tlsdesc_add,
    aarch64_tlsdesc_call,
    riscv_got_hi20,

    pub fn isThreadLocal(self: RelocKind) bool {
        return switch (self) {
            .x86_gottpoff,
            .x86_tlsdesc,
            .x86_tlsdesc_call,
            .aarch64_tlsie_page21,
            .aarch64_tlsie_lo12,
            .aarch64_tlsdesc_page,
            .aarch64_tlsdesc_load,
            .aarch64_tlsdesc_add,
            .aarch64_tlsdesc_call,
            .riscv_tls_got_hi20,
            => true,
            else => false,
        };
    }
};

pub const Reloc = struct {
    offset: u32,
    symbol: []const u8,
    kind: RelocKind,
    addend: i64 = -4,
    anchor: ?u32 = null,
};

pub const GlobalInfo = struct {
    name: []const u8,
    linkage: ir.Linkage = .exported,
    visibility: ir.Visibility = .default,
    section: ?[]const u8 = null,
    is_const: bool = false,
    is_extern: bool = false,
    thread_local: bool = false,
    relocs: []const ir.GlobalReloc = &.{},
    offset: u32,
    size: u32,
    alignment: u32,
};

pub const TrapInfo = struct {
    offset: u32,
    code: u16,
    file: u32 = 0,
    line: u32 = 0,
    column: u32 = 0,
};

pub const CompiledModule = struct {
    text: []u8,
    functions: []FunctionInfo,
    relocs: []Reloc,
    data: []u8,
    globals: []GlobalInfo,
    traps: []TrapInfo,
    debug_lines: []DebugLine = &.{},
    source_files: []const []const u8 = &.{},
    debug: DebugInfo = .{},
    stackmaps: []u8 = &.{},
    owned_fragment_arena: ?*std.heap.ArenaAllocator = null,
};
