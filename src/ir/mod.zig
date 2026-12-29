const std = @import("std");
const host_cpu = @import("host_cpu.zig");
const types = @import("types.zig");
const callconv_mod = @import("callconv.zig");

pub const Type = types.Type;
pub const TypeKey = types.TypeKey;
pub const TargetArch = callconv_mod.TargetArch;
const struct_abi = @import("struct_abi.zig");
pub const StructLayout = struct_abi.StructLayout;
pub const StructField = struct_abi.StructField;
pub const ArgAbi = struct_abi.ArgAbi;
pub const ArgPlace = struct_abi.ArgPlace;
pub const StackBlock = struct_abi.StackBlock;
pub const CallingConvention = callconv_mod.CallingConvention;
pub const CallConvDesc = callconv_mod.CallConvDesc;
pub const debug = @import("debug.zig");
pub const gc = @import("gc.zig");
pub const Forwarding = @import("forwarding.zig").Forwarding;
pub const UseIndex = @import("use_index.zig").UseIndex;
const int_const_mod = @import("int_const.zig");
const instruction_mod = @import("instruction.zig");
pub const VectorOp = @import("vector_op.zig").VectorOp;
pub const Flags = instruction_mod.Flags;
pub const Op = instruction_mod.Op;
pub const CmpPred = instruction_mod.CmpPred;
pub const ScopeKind = instruction_mod.ScopeKind;
pub const MemoryInfo = instruction_mod.MemoryInfo;
pub const AllocaInfo = instruction_mod.AllocaInfo;
pub const MemoryOrdering = instruction_mod.MemoryOrdering;
pub const AtomicRmwOp = instruction_mod.AtomicRmwOp;
pub const AtomicInfo = instruction_mod.AtomicInfo;
pub const SourceLoc = instruction_mod.SourceLoc;
pub const flagsFromBits = instruction_mod.flagsFromBits;
pub const flagsToBits = instruction_mod.flagsToBits;
pub const intConstIsCanonical = int_const_mod.intConstIsCanonical;
pub const maskIntConstBytes = int_const_mod.maskIntConstBytes;
pub const canonicalIntConst = int_const_mod.canonicalIntConst;
pub const intConstFromI128 = int_const_mod.intConstFromI128;
pub const intConstToU64 = int_const_mod.intConstToU64;

pub const Edge = struct {
    block: *Block,
    args: []?*Value = &.{},
};

pub const EdgeKind = union(enum) {
    br,
    then_,
    else_,
    default,
    case: u32,
};

pub const Pred = struct {
    block: *Block,
    edge: EdgeKind,
};

pub const BrIfInfo = struct {
    then_edge: Edge,
    else_edge: Edge,
};

pub const SwitchCase = struct {
    // NOTE: the selector's bits, zero extended.
    value: u64,
    edge: Edge,
};

pub const SwitchInfo = struct {
    default_edge: Edge,
    cases: []SwitchCase,
};

pub const Callee = union(enum) {
    function: *Function,
    symbol: []const u8,
    indirect,
};

pub const CallInfo = struct {
    cc: CallingConvention = .c,
    callee: Callee,
    tail: bool = false,
    nogc: bool = false,
    // NOTE: empty, or one entry per argument, not counting an indirect callee.
    args_abi: []const ArgAbi = &.{},
    named_args: ?u32 = null,
    result_layout: ?*const StructLayout = null,
};

pub const Extra = union(enum) {
    none,
    int_const: []const u8,
    float_const: u64,
    cmp: CmpPred,
    memory: MemoryInfo,
    alloca: AllocaInfo,
    call: CallInfo,
    global: *Global,
    br: Edge,
    brif: BrIfInfo,
    switch_: SwitchInfo,
    extract_index: u32,
    insert_lane: u32,
    shuffle: []const u32,
    atomic: AtomicInfo,
    fence: MemoryOrdering,
    param_abi: ArgAbi,
    prefetch: PrefetchInfo,
    // NOTE: the result and its derivations stay this many bytes from the base; `inrange_end` sets no upper bound.
    inrange: u32,
    asm_: *const AsmInfo,
    vector: VectorExtra,
};

pub const VectorExtra = struct {
    op: VectorOp,
    imm: u8 = 0,
};

pub const AsmInfo = struct {
    template: []const u8,
    outputs: []const []const u8 = &.{},
    inputs: []const []const u8 = &.{},
    clobbers: []const []const u8 = &.{},

    pub fn usesRegisters(self: *const AsmInfo) bool {
        if (self.outputs.len != 0 or self.inputs.len != 0) return true;
        for (self.clobbers) |clobber| {
            if (!std.mem.eql(u8, clobber, "cc") and !std.mem.eql(u8, clobber, "memory")) return true;
        }
        return false;
    }

    pub fn isBlank(self: *const AsmInfo) bool {
        return std.mem.trim(u8, self.template, " \t\r\n;").len == 0;
    }

    pub fn tiedOutput(self: *const AsmInfo, input: usize) ?usize {
        const index = std.fmt.parseInt(usize, self.inputs[input], 10) catch return null;
        return if (index < self.outputs.len) index else null;
    }

    pub fn inputTiedTo(self: *const AsmInfo, output: usize) ?usize {
        for (0..self.inputs.len) |input| {
            if (self.tiedOutput(input) == output) return input;
        }
        return null;
    }

    pub fn dupe(self: *const AsmInfo, alloc: std.mem.Allocator) !*const AsmInfo {
        const copy = try alloc.create(AsmInfo);
        copy.* = .{
            .template = try alloc.dupe(u8, self.template),
            .outputs = try dupeAll(alloc, self.outputs),
            .inputs = try dupeAll(alloc, self.inputs),
            .clobbers = try dupeAll(alloc, self.clobbers),
        };
        return copy;
    }

    fn dupeAll(alloc: std.mem.Allocator, strings: []const []const u8) ![]const []const u8 {
        const copies = try alloc.alloc([]const u8, strings.len);
        for (copies, strings) |*copy, string| {
            copy.* = try alloc.dupe(u8, string);
        }
        return copies;
    }
};

pub const inrange_end = std.math.maxInt(u32);

pub const PrefetchInfo = struct {
    write: bool = false,
    locality: u2 = 3,
};

pub const Value = struct {
    id: u32,
    ty: *const Type,
    op: Op,
    name: ?[]const u8 = null,
    flags: Flags = .{},
    operands: []*Value = &.{},
    extra: Extra = .none,
    block: ?*Block = null,
    prev: ?*Value = null,
    next: ?*Value = null,
    param_index: u32 = 0,
    trap_code: u16 = 0,
    secret: bool = false,
    frame_state: []const *Value = &.{},
    source_loc: ?SourceLoc = null,

    pub fn isParam(self: *const Value) bool {
        return self.op == .param;
    }

    pub fn isTerminator(self: *const Value) bool {
        return self.op.isTerminator();
    }

    pub fn isPure(self: *const Value) bool {
        return self.op.isPure();
    }

    pub fn edgeKind(self: *const Value, index: usize) EdgeKind {
        return switch (self.extra) {
            .br => .br,
            .switch_ => if (index == 0) .default else .{ .case = @intCast(index - 1) },
            else => if (index == 0) .then_ else .else_,
        };
    }

    // NOTE: walk control flow through these, so that a new terminator is seen everywhere.
    pub fn edges(self: *Value) EdgeIterator {
        return .{ .terminator = self };
    }

    pub fn edgeAt(self: *Value, index: usize) ?*Edge {
        return switch (self.extra) {
            .br => |*edge| if (index == 0) edge else null,
            .brif => |*branch| switch (index) {
                0 => &branch.then_edge,
                1 => &branch.else_edge,
                else => null,
            },
            .switch_ => |*info| if (index == 0)
                &info.default_edge
            else if (index - 1 < info.cases.len)
                &info.cases[index - 1].edge
            else
                null,
            else => null,
        };
    }
};

pub const EdgeIterator = struct {
    terminator: *Value,
    index: usize = 0,

    pub fn next(self: *EdgeIterator) ?*Edge {
        const edge = self.terminator.edgeAt(self.index) orelse return null;
        self.index += 1;
        return edge;
    }
};

pub const Block = struct {
    id: u32,
    func: *Function,
    name: ?[]const u8 = null,
    params: std.ArrayList(*Value) = .empty,
    first: ?*Value = null,
    last: ?*Value = null,
    preds: std.ArrayList(Pred) = .empty,
    sealed: bool = false,

    pub fn addParam(self: *Block, ty: *const Type, name: ?[]const u8) !*Value {
        const alloc = self.func.module.ctx.alloc;
        const v = try self.func.newValue(.param, ty, &.{}, .{}, .none);
        v.block = self;
        v.param_index = @intCast(self.params.items.len);
        v.name = if (name) |n| try alloc.dupe(u8, n) else null;
        try self.params.append(alloc, v);

        for (self.preds.items) |pred| {
            const term = pred.block.last orelse continue;
            const edge = self.func.edgePtr(term, pred.edge) orelse continue;
            const old_len = edge.args.len;
            const new_args = try alloc.alloc(?*Value, self.params.items.len);
            @memset(new_args, null);
            @memcpy(new_args[0..old_len], edge.args);
            edge.args = new_args;
        }

        return v;
    }

    pub fn paramCount(self: *const Block) usize {
        return self.params.items.len;
    }
};

pub const BodyProvider = struct {
    context: *anyopaque,
    materialize: *const fn (context: *anyopaque, func: *Function) anyerror!void,
};

pub const Function = struct {
    id: u32,
    module: *Module,
    name: []const u8,
    cc: CallingConvention = .c,
    linkage: Linkage = .exported,
    visibility: Visibility = .default,
    lazy: bool = false,
    gc_strategy: ?[]const u8 = null,
    inlining: Inlining = .automatic,
    // NOTE: added to what the whole module is compiled for.
    features: TargetFeatures = .{},
    used: bool = false,
    section: ?[]const u8 = null,
    ret_type: *const Type,
    ret_layout: ?*const StructLayout = null,
    variadic: bool = false,
    debug: ?*debug.Function = null,
    params: std.ArrayList(*Value) = .empty,
    blocks: std.ArrayList(*Block) = .empty,
    values: std.ArrayList(*Value) = .empty,
    entry: ?*Block = null,
    next_value_id: u32 = 0,
    next_block_id: u32 = 0,

    pub fn takesFrameAddress(self: *const Function) bool {
        for (self.blocks.items) |block| {
            var current = block.first;
            while (current) |value| : (current = value.next) {
                if (value.op == .frame_address) return true;
            }
        }
        return false;
    }

    pub fn newValue(
        self: *Function,
        op: Op,
        ty: *const Type,
        operands: []const *Value,
        flags: Flags,
        extra: Extra,
    ) !*Value {
        const alloc = self.module.ctx.alloc;
        const v = try alloc.create(Value);
        v.* = .{
            .id = self.next_value_id,
            .ty = ty,
            .op = op,
            .flags = flags,
            .operands = if (operands.len == 0) &.{} else try alloc.dupe(*Value, operands),
            .extra = extra,
        };
        self.next_value_id += 1;
        try self.values.append(alloc, v);
        return v;
    }

    pub fn describe(self: *Function, loc: SourceLoc, result: debug.TypeRef) !*debug.Function {
        if (self.debug) |found| return found;
        const described = try self.module.ctx.alloc.create(debug.Function);
        described.* = .{ .loc = loc, .result = result };
        self.debug = described;
        return described;
    }

    pub fn createBlock(self: *Function, name: ?[]const u8) !*Block {
        const alloc = self.module.ctx.alloc;
        const b = try alloc.create(Block);
        b.* = .{
            .id = self.next_block_id,
            .func = self,
            .name = if (name) |n| try alloc.dupe(u8, n) else null,
        };
        self.next_block_id += 1;
        try self.blocks.append(alloc, b);
        if (self.entry == null) self.entry = b;
        return b;
    }

    pub fn appendInst(self: *Function, block: *Block, v: *Value) !void {
        _ = self;
        v.block = block;
        v.prev = block.last;
        v.next = null;
        if (block.last) |last| {
            last.next = v;
        } else {
            block.first = v;
        }
        block.last = v;
    }

    pub fn addPred(self: *Function, target: *Block, pred_block: *Block, kind: EdgeKind) !void {
        const alloc = self.module.ctx.alloc;
        try target.preds.append(alloc, .{ .block = pred_block, .edge = kind });
    }

    pub fn edgePtr(self: *Function, term: *Value, kind: EdgeKind) ?*Edge {
        _ = self;
        const index: usize = switch (kind) {
            .br => if (term.extra == .br) 0 else return null,
            .then_ => if (term.extra == .brif) 0 else return null,
            .else_ => if (term.extra == .brif) 1 else return null,
            .default => if (term.extra == .switch_) 0 else return null,
            .case => |case| if (term.extra == .switch_) @as(usize, case) + 1 else return null,
        };
        return term.edgeAt(index);
    }

    pub fn initEdgeArgs(self: *Function, target: *Block) ![]?*Value {
        const alloc = self.module.ctx.alloc;
        const args = try alloc.alloc(?*Value, target.params.items.len);
        @memset(args, null);
        return args;
    }

    pub fn replaceAllUses(self: *Function, old: *Value, new: *Value) void {
        if (old == new) return;
        for (self.values.items) |v| {
            for (v.operands) |*op| {
                if (op.* == old) op.* = new;
            }
            const frame_state = @constCast(v.frame_state);
            for (frame_state) |*fs| {
                if (fs.* == old) fs.* = new;
            }
            var v_edges = v.edges();
            while (v_edges.next()) |edge| {
                replaceInArgs(edge.args, old, new);
            }
        }
    }

    pub fn removeParams(self: *Function, block: *Block, dead: *const std.AutoHashMapUnmanaged(*Value, void)) void {
        const params = block.params.items;
        var kept: usize = 0;
        for (params, 0..) |param, index| {
            if (dead.contains(param)) {
                param.block = null;
                continue;
            }
            if (kept != index) {
                for (block.preds.items) |pred| {
                    const term = pred.block.last orelse continue;
                    const edge = self.edgePtr(term, pred.edge) orelse continue;
                    edge.args[kept] = edge.args[index];
                }
            }
            params[kept] = param;
            param.param_index = @intCast(kept);
            kept += 1;
        }
        if (kept == params.len) return;
        for (block.preds.items) |pred| {
            const term = pred.block.last orelse continue;
            const edge = self.edgePtr(term, pred.edge) orelse continue;
            edge.args = edge.args[0..kept];
        }
        block.params.items.len = kept;
    }

    pub fn findBlock(self: *Function, name: []const u8) ?*Block {
        for (self.blocks.items) |b| {
            if (b.name) |n| {
                if (std.mem.eql(u8, n, name)) return b;
            }
        }
        return null;
    }
};

fn replaceInArgs(args: []?*Value, old: *Value, new: *Value) void {
    for (args) |*arg| {
        if (arg.*) |a| {
            if (a == old) arg.* = new;
        }
    }
}

pub fn hasAbiMarks(func: *const Function) bool {
    if (func.ret_layout != null) return true;
    for (func.params.items) |param| {
        if (param.extra == .param_abi) return true;
    }
    return false;
}

pub const symbol_alias = @import("symbol_alias.zig");

pub const Linkage = enum(u8) {
    exported,
    local,
    weak,
    available,
};

// NOTE: the C API passes these bits as they are and the cache keys hash them; append only.
pub const TargetFeatures = packed struct(u32) {
    avx2: bool = false,
    ssse3: bool = false,
    sse41: bool = false,
    reserved: u29 = 0,

    pub fn availableOn(self: TargetFeatures, arch: anytype) bool {
        if (self.reserved != 0) return false;
        return arch == .x86_64 or self.bits() == 0;
    }

    // NOTE: with the features each one implies.
    pub fn closed(self: TargetFeatures) TargetFeatures {
        var found = self;
        found.sse41 = found.sse41 or found.avx2;
        found.ssse3 = found.ssse3 or found.sse41;
        return found;
    }

    pub fn contains(self: TargetFeatures, other: TargetFeatures) bool {
        const needed = other.closed().bits();
        return self.closed().bits() & needed == needed;
    }

    pub fn bits(self: TargetFeatures) u32 {
        return @bitCast(self);
    }

    pub fn host() TargetFeatures {
        return .{ .avx2 = host_cpu.hasAvx2(), .ssse3 = host_cpu.hasSsse3(), .sse41 = host_cpu.hasSse41() };
    }

    pub fn applyFlag(self: *TargetFeatures, arg: []const u8) bool {
        if (std.mem.eql(u8, arg, "--features=native")) {
            self.* = host();
        } else if (std.mem.eql(u8, arg, "--features=avx2")) {
            self.avx2 = true;
        } else if (std.mem.eql(u8, arg, "--features=sse4.1")) {
            self.sse41 = true;
        } else if (std.mem.eql(u8, arg, "--features=ssse3")) {
            self.ssse3 = true;
        } else return false;
        return true;
    }
};

pub const Inlining = enum(u8) {
    automatic,
    always,
    never,
};

pub const Visibility = enum(u8) {
    default,
    hidden,
    protected,
};

pub const TargetContract = struct {
    semantic_contract: []const u8 = "ingot-semantics-v1",
    arch: TargetArch,
    object_format: []const u8,
};

pub const GlobalReloc = struct {
    offset: u32,
    symbol: []const u8,
    addend: i64 = 0,
};

pub const Global = struct {
    id: u32,
    module: *Module,
    name: []const u8,
    ty: *const Type,
    is_extern: bool = false,
    is_const: bool = false,
    thread_local: bool = false,
    linkage: Linkage = .exported,
    visibility: Visibility = .default,
    section: ?[]const u8 = null,
    alignment: u32 = 1,
    init: ?[]const u8 = null,
    relocs: []const GlobalReloc = &.{},

    pub fn acceptsCodeSection(name: []const u8) bool {
        if (std.mem.eql(u8, name, ".text") or std.mem.startsWith(u8, name, ".text.")) return true;
        const data = [_][]const u8{ ".data", ".bss", ".rodata" };
        for (data) |reserved| {
            if (std.mem.eql(u8, name, reserved)) return false;
        }
        return acceptsSection(name);
    }

    pub fn acceptsSection(name: []const u8) bool {
        if (name.len == 0 or std.mem.findScalar(u8, name, 0) != null) return false;
        const reserved = [_][]const u8{
            ".text",   ".tdata",          ".tbss",          ".symtab",
            ".strtab", ".shstrtab",       ".eh_frame",      ".ingot_traps",
            ".rela",   ".note.GNU-stack", ".debug",         "ingot_stackmaps",
            ".rel.",   ".group",          ".note.gnu.prop",
        };
        for (reserved) |prefix| {
            if (std.mem.startsWith(u8, name, prefix)) return false;
        }
        return true;
    }

    pub fn isArraySection(name: []const u8) bool {
        for ([_][]const u8{ ".init_array", ".fini_array", ".preinit_array" }) |prefix| {
            if (!std.mem.startsWith(u8, name, prefix)) continue;
            if (name.len == prefix.len or name[prefix.len] == '.') return true;
        }
        return false;
    }

    // NOTE: aliased storage cannot be told apart by name.
    pub fn isSymbolAlias(self: *const Global) bool {
        return self.module.symbol_aliases.contains(self.name);
    }

    pub fn addReloc(self: *Global, reloc: GlobalReloc) !void {
        const alloc = self.module.ctx.alloc;
        const relocs = try alloc.alloc(GlobalReloc, self.relocs.len + 1);
        @memcpy(relocs[0..self.relocs.len], self.relocs);
        relocs[self.relocs.len] = .{
            .offset = reloc.offset,
            .symbol = try alloc.dupe(u8, reloc.symbol),
            .addend = reloc.addend,
        };
        self.relocs = relocs;
    }
};

pub const Module = struct {
    ctx: *Context,
    name: []const u8,
    functions: std.ArrayList(*Function) = .empty,
    globals: std.ArrayList(*Global) = .empty,
    callconvs: std.ArrayList(*CallConvDesc) = .empty,
    body_provider: ?BodyProvider = null,
    target_contract: ?TargetContract = null,
    // NOTE: lowering rewrites signatures, so afterwards only the same x86_64 ABI can be compiled.
    lowered_for_windows: ?bool = null,
    layouts: std.ArrayList(*const StructLayout) = .empty,
    gc_strategies: std.ArrayList(*gc.Strategy) = .empty,
    func_map: std.StringHashMap(*Function),
    global_map: std.StringHashMap(*Global),
    symbol_aliases: std.StringArrayHashMapUnmanaged(symbol_alias.SymbolAlias) = .empty,
    callconv_map: std.StringHashMap(*CallConvDesc),
    alias_names: std.ArrayList([]const u8) = .empty,
    alias_parents: std.ArrayList(u32) = .empty,
    alias_map: std.StringHashMap(u32),
    source_files: std.ArrayList([]const u8) = .empty,
    debug: debug.Info = .{},
    source_file_map: std.StringHashMap(u32),

    pub fn createFunction(
        self: *Module,
        name: []const u8,
        cc: CallingConvention,
        param_types: []const *const Type,
        ret_type: *const Type,
    ) !*Function {
        const alloc = self.ctx.alloc;
        const f = try alloc.create(Function);
        f.* = .{
            .id = @intCast(self.functions.items.len),
            .module = self,
            .name = try alloc.dupe(u8, name),
            .cc = cc,
            .ret_type = ret_type,
        };

        for (param_types, 0..) |ty, i| {
            const p = try f.newValue(.param, ty, &.{}, .{}, .none);
            p.param_index = @intCast(i);
            try f.params.append(alloc, p);
        }

        try self.functions.append(alloc, f);
        try self.func_map.put(f.name, f);
        return f;
    }

    pub fn findFunction(self: *Module, name: []const u8) ?*Function {
        return self.func_map.get(name);
    }

    pub fn createGlobal(self: *Module, name: []const u8, ty: *const Type, is_extern: bool) !*Global {
        const alloc = self.ctx.alloc;
        const g = try alloc.create(Global);
        g.* = .{
            .id = @intCast(self.globals.items.len),
            .module = self,
            .name = try alloc.dupe(u8, name),
            .ty = ty,
            .is_extern = is_extern,
        };
        try self.globals.append(alloc, g);
        try self.global_map.put(g.name, g);
        return g;
    }

    pub fn findLayout(self: *const Module, name: []const u8) ?*const StructLayout {
        for (self.layouts.items) |layout| {
            if (std.mem.eql(u8, layout.name, name)) return layout;
        }
        return null;
    }

    pub fn addLayout(self: *Module, layout: StructLayout) !*const StructLayout {
        if (self.findLayout(layout.name) != null) return error.DuplicateLayout;
        // NOTE: an empty struct of C has neither size nor fields, and nothing is passed for it.
        if (!std.math.isPowerOfTwo(layout.alignment) or (layout.fields.len == 0) != (layout.size == 0)) {
            return error.InvalidLayout;
        }
        for (layout.fields) |field| {
            const scalar = field.ty.isInt() or field.ty.isFloat() or field.ty.isPtr() or field.ty.isRef();
            const width: u32 = if (field.ty.isPtr() or field.ty.isRef()) 8 else field.ty.sizeBytes();
            const fits = (scalar and width <= 8) or field.ty.isX87();
            if (!fits or @as(u64, field.offset) + width > layout.size) return error.InvalidLayout;
        }

        const alloc = self.ctx.alloc;
        const owned = try alloc.create(StructLayout);
        owned.* = layout;
        owned.name = try alloc.dupe(u8, layout.name);
        owned.fields = try alloc.dupe(StructField, layout.fields);
        try self.layouts.append(alloc, owned);
        return owned;
    }

    pub fn findCallConv(self: *const Module, name: []const u8, target: TargetArch) ?*const CallConvDesc {
        return callconv_mod.findCallConv(self, name, target);
    }

    pub fn hasCallConvNamed(self: *const Module, name: []const u8) bool {
        return callconv_mod.hasCallConvNamed(self, name);
    }

    pub fn addCallConv(self: *Module, desc: CallConvDesc) !*CallConvDesc {
        return callconv_mod.addCallConv(self, desc);
    }

    pub fn findGcStrategy(self: *const Module, name: []const u8) ?*const gc.Strategy {
        return gc.find(self.gc_strategies.items, name);
    }

    pub fn addGcStrategy(self: *Module, desc: gc.Strategy) gc.AddError!*gc.Strategy {
        return gc.add(self.ctx.alloc, &self.gc_strategies, desc);
    }

    pub fn aliasClass(self: *Module, name: []const u8) !u32 {
        if (self.alias_map.get(name)) |id| return id;
        return self.addAliasClassWithParent(name, 0);
    }

    pub fn addAliasClassWithParent(self: *Module, name: []const u8, parent: u32) !u32 {
        if (name.len == 0) return error.InvalidAliasClass;
        if (self.alias_map.contains(name)) return error.InvalidAliasClass;
        if (parent >= self.alias_names.items.len or parent == self.alias_names.items.len) {
            return error.InvalidAliasClass;
        }
        const alloc = self.ctx.alloc;
        const id: u32 = @intCast(self.alias_names.items.len);
        const owned = try alloc.dupe(u8, name);
        try self.alias_names.append(alloc, owned);
        try self.alias_parents.append(alloc, parent);
        try self.alias_map.put(owned, id);
        return id;
    }

    pub fn defineAliasClass(self: *Module, name: []const u8, parent_name: ?[]const u8) !u32 {
        if (name.len == 0 or self.alias_map.contains(name)) return error.InvalidAliasClass;
        var parent: u32 = 0;
        if (parent_name) |parent_text| {
            if (parent_text.len == 0 or std.mem.eql(u8, parent_text, name)) return error.InvalidAliasClass;
            parent = try self.aliasClass(parent_text);
        }
        return self.addAliasClassWithParent(name, parent);
    }

    pub fn addSourceFile(self: *Module, name: []const u8) !u32 {
        if (self.source_file_map.get(name)) |id| return id;
        const alloc = self.ctx.alloc;
        if (self.source_files.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;
        const id: u32 = @intCast(self.source_files.items.len);
        const owned = try alloc.dupe(u8, name);
        try self.source_files.append(alloc, owned);
        try self.source_file_map.put(owned, id);
        return id;
    }
};

pub const Context = struct {
    gpa: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    alloc: std.mem.Allocator,
    types: std.AutoHashMap(TypeKey, *const Type),
    tuple_types: std.ArrayList(*const Type) = .empty,
    modules: std.ArrayList(*Module) = .empty,

    pub fn init(gpa: std.mem.Allocator) !Context {
        const arena = try gpa.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(gpa);
        const alloc = arena.allocator();
        return .{
            .gpa = gpa,
            .arena = arena,
            .alloc = alloc,
            .types = std.AutoHashMap(TypeKey, *const Type).init(alloc),
        };
    }

    pub fn deinit(self: *Context) void {
        self.types.deinit();
        self.arena.deinit();
        self.gpa.destroy(self.arena);
    }

    pub fn internType(self: *Context, ty: Type) !*const Type {
        if (ty.kind == .tuple) return self.typeTuple(ty.elems);
        const key = ty.key();
        if (self.types.get(key)) |existing| return existing;
        const p = try self.alloc.create(Type);
        p.* = ty;
        try self.types.put(key, p);
        return p;
    }

    pub fn typeVoid(self: *Context) !*const Type {
        return self.internType(.{ .kind = .void });
    }

    pub fn typeInt(self: *Context, bits: u32) !*const Type {
        if (bits == 0 or bits > @as(u32, types.max_int_bits)) return error.InvalidType;
        return self.internType(.{ .kind = .int, .bits = @intCast(bits) });
    }

    pub fn typeFloat(self: *Context, bits: u16) !*const Type {
        return self.internType(.{ .kind = .float, .bits = bits });
    }

    pub fn typeBf16(self: *Context) !*const Type {
        return self.internType(.{ .kind = .bf16, .bits = 16 });
    }

    pub fn typeX87(self: *Context) !*const Type {
        return self.internType(.{ .kind = .x87, .bits = 80 });
    }

    pub fn typePtr(self: *Context, address_space: u32) !*const Type {
        return self.internType(.{ .kind = .ptr, .address_space = address_space });
    }

    pub fn typeRef(self: *Context) !*const Type {
        return self.internType(.{ .kind = .ref });
    }

    pub fn typeVector(self: *Context, lanes: u32, elem: *const Type, scalable: bool) !*const Type {
        if (lanes == 0) return error.InvalidType;
        if (elem.kind == .void or elem.kind == .vector or elem.kind == .tuple or elem.kind == .x87) {
            return error.InvalidType;
        }
        return self.internType(.{
            .kind = .vector,
            .lanes = lanes,
            .scalable = scalable,
            .elem = elem,
        });
    }

    pub fn typeTuple(self: *Context, elems: []const *const Type) !*const Type {
        if (elems.len == 0) return error.InvalidType;
        for (elems) |elem| {
            if (elem.kind == .void or elem.kind == .tuple) return error.InvalidType;
        }
        for (self.tuple_types.items) |existing| {
            if (existing.elems.len != elems.len) continue;
            var same = true;
            for (existing.elems, elems) |a, b| {
                if (a != b) {
                    same = false;
                    break;
                }
            }
            if (same) return existing;
        }
        const owned = try self.alloc.dupe(*const Type, elems);
        const p = try self.alloc.create(Type);
        p.* = .{
            .kind = .tuple,
            .elems = owned,
        };
        try self.tuple_types.append(self.alloc, p);
        return p;
    }

    pub fn createModule(self: *Context, name: []const u8) !*Module {
        const alloc = self.alloc;
        const m = try alloc.create(Module);
        m.* = .{
            .ctx = self,
            .name = try alloc.dupe(u8, name),
            .func_map = std.StringHashMap(*Function).init(alloc),
            .global_map = std.StringHashMap(*Global).init(alloc),
            .callconv_map = std.StringHashMap(*CallConvDesc).init(alloc),
            .alias_map = std.StringHashMap(u32).init(alloc),
            .source_file_map = std.StringHashMap(u32).init(alloc),
        };
        try m.alias_names.append(alloc, "");
        try m.alias_parents.append(alloc, 0);
        try m.alias_map.put("", 0);
        try self.modules.append(alloc, m);
        return m;
    }
};
