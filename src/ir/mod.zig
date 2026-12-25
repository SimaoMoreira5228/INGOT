const std = @import("std");
const types = @import("types.zig");
const callconv_mod = @import("callconv.zig");

pub const Type = types.Type;
pub const TypeKey = types.TypeKey;
pub const TargetArch = callconv_mod.TargetArch;
pub const CallingConvention = callconv_mod.CallingConvention;
pub const CallConvDesc = callconv_mod.CallConvDesc;
pub const gc = @import("gc.zig");

pub const Flags = packed struct(u16) {
    nsw: bool = false,
    nuw: bool = false,
    exact: bool = false,
    inbounds: bool = false,
    nnan: bool = false,
    ninf: bool = false,
    nsz: bool = false,
    reassoc: bool = false,
    contract: bool = false,
    arcp: bool = false,
    volatile_: bool = false,
    _: u5 = 0,
};

pub const Op = enum {
    param,
    const_int,
    const_float,
    const_null,

    add,
    sub,
    mul,
    udiv,
    sdiv,
    urem,
    srem,
    and_,
    or_,
    xor,
    shl,
    lshr,
    ashr,
    popcount,
    byteswap,

    fadd,
    fsub,
    fmul,
    fdiv,
    fneg,
    fabs,

    icmp,
    fcmp,

    sext,
    zext,
    trunc,
    bitcast,
    sitofp,
    uitofp,
    fptosi,
    fptoui,
    fpext,
    fptrunc,

    select,
    freeze,
    ptradd,

    alloca,
    load,
    store,
    call,
    global_addr,

    br,
    brif,
    ret,
    unreachable_,

    add_ovf_s,
    add_ovf_u,
    sub_ovf_s,
    sub_ovf_u,
    mul_ovf_s,
    mul_ovf_u,

    add_trap_s,
    add_trap_u,
    sub_trap_s,
    sub_trap_u,
    mul_trap_s,
    mul_trap_u,

    check_bounds,
    check_null,
    trap,

    udiv_safe,
    sdiv_safe,
    urem_safe,
    srem_safe,

    extract,
    splat,
    insert,
    shuffle,
    safepoint_poll,
    ref_derive,
    gc_load_ref,
    gc_store_ref,

    atomic_load,
    atomic_store,
    atomic_rmw,
    atomic_cmpxchg,
    fence,

    pub fn isTerminator(self: Op) bool {
        return switch (self) {
            .br, .brif, .ret, .unreachable_, .trap => true,
            else => false,
        };
    }

    pub fn isPure(self: Op) bool {
        return switch (self) {
            .param,
            .alloca,
            .load,
            .store,
            .call,
            .br,
            .brif,
            .ret,
            .unreachable_,
            .add_trap_s,
            .add_trap_u,
            .sub_trap_s,
            .sub_trap_u,
            .mul_trap_s,
            .mul_trap_u,
            .check_bounds,
            .check_null,
            .trap,
            .safepoint_poll,
            .gc_load_ref,
            .gc_store_ref,
            .atomic_load,
            .atomic_store,
            .atomic_rmw,
            .atomic_cmpxchg,
            .fence,
            => false,
            else => true,
        };
    }

    pub fn isBinaryInt(self: Op) bool {
        return switch (self) {
            .add,
            .sub,
            .mul,
            .udiv,
            .sdiv,
            .urem,
            .srem,
            .and_,
            .or_,
            .xor,
            .shl,
            .lshr,
            .ashr,
            .udiv_safe,
            .sdiv_safe,
            .urem_safe,
            .srem_safe,
            .add_ovf_s,
            .add_ovf_u,
            .sub_ovf_s,
            .sub_ovf_u,
            .mul_ovf_s,
            .mul_ovf_u,
            .add_trap_s,
            .add_trap_u,
            .sub_trap_s,
            .sub_trap_u,
            .mul_trap_s,
            .mul_trap_u,
            => true,
            else => false,
        };
    }

    pub fn isBinaryFloat(self: Op) bool {
        return switch (self) {
            .fadd, .fsub, .fmul, .fdiv => true,
            else => false,
        };
    }
};

pub const CmpPred = enum {
    eq,
    ne,
    ult,
    ule,
    ugt,
    uge,
    slt,
    sle,
    sgt,
    sge,
    oeq,
    one,
    olt,
    ole,
    ogt,
    oge,
    ord,
    uno,
};

pub const ScopeKind = enum(u8) {
    none,
    alias,
    no_alias,
};

pub const MemoryInfo = struct {
    alignment: u32 = 1,
    volatile_: bool = false,
    alias_class: u32 = 0,
    scope: u32 = 0,
    scope_kind: ScopeKind = .none,
};

pub const AllocaInfo = struct {
    elem_ty: *const Type,
    alignment: u32 = 1,
};

pub const MemoryOrdering = enum(u8) {
    relaxed,
    acquire,
    release,
    acq_rel,
    seq_cst,
};

pub const AtomicRmwOp = enum(u8) {
    xchg,
    add,
    sub,
    and_,
    or_,
    xor,
};

pub const AtomicInfo = struct {
    ordering: MemoryOrdering = .seq_cst,
    failure_ordering: MemoryOrdering = .relaxed,
    rmw_op: AtomicRmwOp = .xchg,
    memory: MemoryInfo = .{},
};

pub const Edge = struct {
    block: *Block,
    args: []?*Value = &.{},
};

pub const EdgeKind = enum {
    br,
    then_,
    else_,
};

pub const Pred = struct {
    block: *Block,
    edge: EdgeKind,
};

pub const BrIfInfo = struct {
    then_edge: Edge,
    else_edge: Edge,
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
    extract_index: u32,
    insert_lane: u32,
    shuffle: []const u32,
    atomic: AtomicInfo,
    fence: MemoryOrdering,
};

pub const SourceLoc = struct {
    file: u32 = 0,
    line: u32 = 0,
    column: u32 = 0,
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

pub const Function = struct {
    id: u32,
    module: *Module,
    name: []const u8,
    cc: CallingConvention = .c,
    linkage: Linkage = .exported,
    gc_strategy: ?[]const u8 = null,
    ret_type: *const Type,
    params: std.ArrayList(*Value) = .empty,
    blocks: std.ArrayList(*Block) = .empty,
    values: std.ArrayList(*Value) = .empty,
    entry: ?*Block = null,
    next_value_id: u32 = 0,
    next_block_id: u32 = 0,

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
        return switch (term.extra) {
            .br => |*e| if (kind == .br) e else null,
            .brif => |*b| switch (kind) {
                .then_ => &b.then_edge,
                .else_ => &b.else_edge,
                .br => null,
            },
            else => null,
        };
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
            switch (v.extra) {
                .br => |*e| replaceInArgs(e.args, old, new),
                .brif => |*b| {
                    replaceInArgs(b.then_edge.args, old, new);
                    replaceInArgs(b.else_edge.args, old, new);
                },
                else => {},
            }
        }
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

pub const Linkage = enum(u8) {
    exported,
    local,
    weak,
};

// NOTE: each relocation fills one pointer sized field of the initializer with a symbol's address.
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
    linkage: Linkage = .exported,
    alignment: u32 = 1,
    init: ?[]const u8 = null,
    relocs: []const GlobalReloc = &.{},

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
    gc_strategies: std.ArrayList(*gc.Strategy) = .empty,
    func_map: std.StringHashMap(*Function),
    global_map: std.StringHashMap(*Global),
    callconv_map: std.StringHashMap(*CallConvDesc),
    alias_names: std.ArrayList([]const u8) = .empty,
    alias_parents: std.ArrayList(u32) = .empty,
    alias_map: std.StringHashMap(u32),
    source_files: std.ArrayList([]const u8) = .empty,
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

    pub fn typePtr(self: *Context, address_space: u32) !*const Type {
        return self.internType(.{ .kind = .ptr, .address_space = address_space });
    }

    pub fn typeRef(self: *Context) !*const Type {
        return self.internType(.{ .kind = .ref });
    }

    pub fn typeVector(self: *Context, lanes: u32, elem: *const Type, scalable: bool) !*const Type {
        if (lanes == 0) return error.InvalidType;
        if (elem.kind == .void or elem.kind == .vector or elem.kind == .tuple) return error.InvalidType;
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

pub fn flagsFromBits(bits: u32) Flags {
    return @bitCast(@as(u16, @truncate(bits)));
}

pub fn flagsToBits(flags: Flags) u32 {
    return @as(u16, @bitCast(flags));
}

pub fn intConstIsCanonical(ty: *const Type, bytes: []const u8) bool {
    if (!ty.isInt()) return false;
    if (ty.bits == 0 or ty.bits > types.max_int_bits) return false;
    if (bytes.len != ty.sizeBytes()) return false;
    const used = ty.bits % 8;
    if (used == 0) return true;
    const mask: u8 = (@as(u8, 1) << @intCast(used)) - 1;
    return (bytes[bytes.len - 1] & ~mask) == 0;
}

pub fn maskIntConstBytes(ty: *const Type, bytes: []u8) void {
    if (!ty.isInt()) return;
    if (bytes.len == 0) return;
    const used = ty.bits % 8;
    if (used == 0) return;
    const mask: u8 = (@as(u8, 1) << @intCast(used)) - 1;
    bytes[bytes.len - 1] &= mask;
}

pub fn canonicalIntConst(alloc: std.mem.Allocator, ty: *const Type, input: []const u8) ![]u8 {
    if (!ty.isInt()) return error.InvalidType;
    if (ty.bits == 0 or ty.bits > types.max_int_bits) return error.InvalidType;
    const size: usize = ty.sizeBytes();
    if (input.len > size) {
        for (input[size..]) |byte| {
            if (byte != 0) return error.InvalidConstant;
        }
    }
    const out = try alloc.alloc(u8, size);
    @memset(out, 0);
    const count = @min(input.len, size);
    @memcpy(out[0..count], input[0..count]);
    maskIntConstBytes(ty, out);
    return out;
}

pub fn intConstFromI128(alloc: std.mem.Allocator, ty: *const Type, value: i128) ![]u8 {
    if (!ty.isInt()) return error.InvalidType;
    if (ty.bits == 0 or ty.bits > types.max_int_bits) return error.InvalidType;
    const size: usize = ty.sizeBytes();
    const out = try alloc.alloc(u8, size);
    @memset(out, if (value < 0) 0xff else 0);
    const raw: u128 = @bitCast(value);
    var i: usize = 0;
    while (i < size and i < 16) : (i += 1) {
        const shift: u7 = @intCast(i * 8);
        out[i] = @truncate(raw >> shift);
    }
    maskIntConstBytes(ty, out);
    return out;
}

pub fn intConstToU64(bytes: []const u8) ?u64 {
    if (bytes.len > 8) return null;
    var raw: u64 = 0;
    for (bytes, 0..) |byte, i| {
        const shift: u6 = @intCast(i * 8);
        raw |= @as(u64, byte) << shift;
    }
    return raw;
}
