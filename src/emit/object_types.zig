pub const Arch = enum {
    x86_64,
    aarch64,
    riscv64,
};

pub const ObjectFormat = enum {
    elf,
    coff,
};

pub const CompileOptions = struct {
    opt_level: u8 = 0,
    debug_info: bool = false,
};

pub const FunctionInfo = struct {
    name: []const u8,
    offset: u32,
    size: u32,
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
    offset: u32,
    size: u32,
    alignment: u32,
};

pub const TrapInfo = struct {
    offset: u32,
    code: u16,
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
};
