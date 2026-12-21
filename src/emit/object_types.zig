pub const Arch = enum {
    x86_64,
    aarch64,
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
};

pub const Reloc = struct {
    offset: u32,
    symbol: []const u8,
    kind: RelocKind,
    addend: i64 = -4,
};

pub const GlobalInfo = struct {
    name: []const u8,
    offset: u32,
    size: u32,
    alignment: u32,
};

pub const CompiledModule = struct {
    text: []u8,
    functions: []FunctionInfo,
    relocs: []Reloc,
    data: []u8,
    globals: []GlobalInfo,
};
