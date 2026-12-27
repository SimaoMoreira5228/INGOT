const std = @import("std");
const ir = @import("mod.zig");
const callconv_mod = @import("callconv.zig");
const types = @import("types.zig");
const vector_verify = @import("vector_verify.zig");
const dominance_verify_mod = @import("dominance_verify.zig");
const call_verify_mod = @import("call_verify.zig");
const verifyStructArgs = call_verify_mod.verifyStructArgs;
const verifyWin64Function = call_verify_mod.verifyWin64Function;
const verifyWin64Call = call_verify_mod.verifyWin64Call;
const verifyDominance = dominance_verify_mod.verifyDominance;

const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const Module = ir.Module;
const Type = types.Type;

pub const Error = error{
    DuplicateSymbol,
    InvalidSymbolAlias,
    MissingEntry,
    MissingTerminator,
    InstructionAfterTerminator,
    InvalidParam,
    InvalidOperand,
    InvalidOperandCount,
    TypeMismatch,
    InvalidPredicate,
    InvalidExtra,
    InvalidIntConst,
    InvalidEdge,
    DuplicateCase,
    MissingEdgeArg,
    EdgeArgCountMismatch,
    MissingPredecessor,
    DuplicatePredecessor,
    UnreachableBlock,
    UseNotDominated,
    InvalidAlloca,
    InvalidLoadStore,
    InvalidCall,
    InvalidTerminator,
    InvalidFunctionType,
    InvalidGlobalType,
    DuplicateFunction,
    DuplicateGlobal,
    DuplicateCallConv,
    InvalidCallConv,
    UndefinedCallConv,
    InvalidSourceLoc,
    InvalidVector,
    InvalidSafepoint,
    UndefinedGcStrategy,
    InvalidLinkage,
    InvalidSection,
    InvalidLazy,
    InvalidBarrier,
    InvalidAliasClass,
    OutOfMemory,
};

pub const DefInfo = struct {
    block: ?*Block,
    order: u32,
};

pub fn verifyModule(gpa: std.mem.Allocator, module: *Module) Error!void {
    try verifyThreadLocals(module);
    if (module.alias_names.items.len == 0) return error.InvalidAliasClass;
    if (module.alias_names.items[0].len != 0) return error.InvalidAliasClass;
    if (module.alias_parents.items.len != module.alias_names.items.len) return error.InvalidAliasClass;
    if (module.alias_parents.items[0] != 0) return error.InvalidAliasClass;
    for (module.alias_parents.items[1..], 1..) |parent, id| {
        if (parent >= id) return error.InvalidAliasClass;
    }
    callconv_mod.verifyModuleCallConvs(module) catch |err| switch (err) {
        error.DuplicateCallConv => return error.DuplicateCallConv,
        error.InvalidCallConv => return error.InvalidCallConv,
    };

    var seen_funcs = std.StringHashMap(void).init(gpa);
    defer seen_funcs.deinit();
    for (module.functions.items) |f| {
        if (seen_funcs.contains(f.name)) return error.DuplicateFunction;
        try seen_funcs.put(f.name, {});
    }

    try ir.symbol_alias.verify(module);

    var seen_globals = std.StringHashMap(void).init(gpa);
    defer seen_globals.deinit();
    for (module.globals.items) |g| {
        if (seen_globals.contains(g.name)) return error.DuplicateGlobal;
        try seen_globals.put(g.name, {});
        if (g.ty.isVoid() or g.ty.isTuple()) return error.InvalidGlobalType;
        if (g.alignment == 0 or !std.math.isPowerOfTwo(g.alignment)) return error.InvalidGlobalType;
        if (g.is_extern and (g.linkage == .local or g.linkage == .available or g.visibility != .default)) {
            return error.InvalidLinkage;
        }
        if (g.linkage == .available or (g.linkage == .local and g.visibility != .default)) return error.InvalidLinkage;
        if (g.section) |section| {
            if (g.is_extern or g.thread_local) return error.InvalidSection;
            if (!ir.Global.acceptsSection(section)) return error.InvalidSection;
            const size = g.ty.sizeBytes();
            if (ir.Global.isArraySection(section) and (size == 0 or size % 8 != 0)) return error.InvalidSection;
        }
        try verifyGlobalRelocs(g);
        if (g.init) |init| {
            if (init.len > g.ty.sizeBytes()) return error.InvalidGlobalType;
        }
    }

    for (module.functions.items) |f| {
        try verifyFunction(gpa, f);
    }
}

fn verifyAsm(v: *Value) Error!void {
    if (v.extra != .asm_) return error.InvalidExtra;
    const info = v.extra.asm_;
    try expectOperands(v, info.inputs.len);

    const outputs: usize = if (v.ty.isVoid()) 0 else if (v.ty.isTuple()) v.ty.elems.len else 1;
    if (outputs != info.outputs.len) return error.TypeMismatch;
    if (v.ty.isTuple()) try validateTupleType(v.ty);

    for (v.operands, 0..) |input, index| {
        const output = info.tiedOutput(index) orelse continue;
        const ty = if (v.ty.isTuple()) v.ty.elems[output] else v.ty;
        if (!input.ty.eql(ty)) return error.TypeMismatch;
    }
}

pub fn verifyCallConv(desc: *const ir.CallConvDesc) Error!void {
    callconv_mod.verifyCallConv(desc) catch |err| switch (err) {
        error.DuplicateCallConv => return error.DuplicateCallConv,
        error.InvalidCallConv => return error.InvalidCallConv,
    };
}

fn verifyCallingConvention(module: *Module, cc: ir.CallingConvention) Error!void {
    switch (cc) {
        .custom => |name| {
            if (name.len == 0 or !module.hasCallConvNamed(name)) {
                return error.UndefinedCallConv;
            }
        },
        else => {},
    }
}

// NOTE: a static initializer cannot name a per-thread address, and `.tdata` takes no relocations here.
fn verifyThreadLocals(module: *const ir.Module) Error!void {
    for (module.globals.items) |global| {
        if (global.thread_local and global.relocs.len != 0) return error.InvalidGlobalType;
        for (global.relocs) |reloc| {
            const target = module.global_map.get(reloc.symbol) orelse continue;
            if (target.thread_local) return error.InvalidGlobalType;
        }
    }
}

fn verifyGlobalRelocs(global: *const ir.Global) Error!void {
    var next_free: u64 = 0;
    for (global.relocs) |reloc| {
        if (global.is_extern or reloc.symbol.len == 0) return error.InvalidGlobalType;
        if (reloc.offset < next_free) return error.InvalidGlobalType;
        next_free = @as(u64, reloc.offset) + 8;
        if (next_free > global.ty.sizeBytes()) return error.InvalidGlobalType;
    }
}

pub fn verifyFunction(gpa: std.mem.Allocator, func: *Function) Error!void {
    if (func.linkage == .local and func.visibility != .default) return error.InvalidLinkage;
    if (func.section) |section| {
        if (!ir.Global.acceptsCodeSection(section)) return error.InvalidSection;
    }
    try verifyStructArgs(func);
    try verifyCallingConvention(func.module, func.cc);
    try verifyWin64Function(func);
    if (func.gc_strategy) |name| {
        if (func.module.findGcStrategy(name) == null) return error.UndefinedGcStrategy;
    }
    if (func.ret_type.isVector() and func.ret_type.scalable) return error.InvalidFunctionType;
    if (func.ret_type.isTuple()) try validateTupleType(func.ret_type);

    for (func.params.items, 0..) |p, i| {
        if (!p.isParam() or p.block != null) return error.InvalidParam;
        if (p.param_index != i) return error.InvalidParam;
        if (p.ty.isVoid() or p.ty.isTuple()) return error.InvalidFunctionType;
        try verifySourceLoc(func.module, p);
    }

    if (func.lazy) {
        if (func.blocks.items.len != 0 or func.entry != null) return error.InvalidLazy;
        return;
    }

    for (func.blocks.items) |block| {
        try verifyBlock(func, block);
    }

    const entry = func.entry orelse return error.MissingEntry;
    if (entry.func != func) return error.MissingEntry;

    try verifyDominance(gpa, func, entry);
}

fn verifyBlock(func: *Function, block: *Block) Error!void {
    if (block.func != func) return error.InvalidParam;

    for (block.params.items, 0..) |p, i| {
        if (!p.isParam()) return error.InvalidParam;
        if (p.block != block) return error.InvalidParam;
        if (p.param_index != i) return error.InvalidParam;
        if (p.ty.isVoid() or p.ty.isTuple()) return error.TypeMismatch;
        try verifySourceLoc(func.module, p);
    }

    var count: usize = 0;
    var cur = block.first;
    var saw_terminator = false;
    while (cur) |v| {
        if (saw_terminator) return error.InstructionAfterTerminator;
        if (v.block != block) return error.InvalidOperand;
        try verifyValue(func, v);
        if (v.isTerminator()) saw_terminator = true;
        count += 1;
        cur = v.next;
    }
    if (!saw_terminator) return error.MissingTerminator;

    if (block.last == null) return error.MissingTerminator;
    if (block.last.?.isTerminator() == false) return error.MissingTerminator;

    for (block.preds.items, 0..) |pred, i| {
        const term = pred.block.last orelse return error.MissingPredecessor;
        const edge = func.edgePtr(term, pred.edge) orelse return error.MissingPredecessor;
        if (edge.block != block) return error.MissingPredecessor;
        for (block.preds.items[0..i]) |other| {
            if (other.block == pred.block and std.meta.eql(other.edge, pred.edge)) return error.DuplicatePredecessor;
        }
    }

    const terminator = block.last.?;
    if (terminator.extra == .switch_) try verifySwitch(terminator);

    var edges = terminator.edges();
    while (edges.next()) |edge| {
        try verifyEdge(func, block, edge.*);
    }
}

fn verifySwitch(terminator: *ir.Value) Error!void {
    if (terminator.operands.len != 1) return error.TypeMismatch;
    const ty = terminator.operands[0].ty;
    if (!ty.isInt() or ty.bits > 64) return error.TypeMismatch;

    const limit: u64 = if (ty.bits >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(ty.bits)) - 1;
    const cases = terminator.extra.switch_.cases;
    for (cases, 0..) |case, index| {
        if (case.value > limit) return error.TypeMismatch;
        for (cases[0..index]) |earlier| {
            if (earlier.value == case.value) return error.DuplicateCase;
        }
    }
}

fn verifyEdge(func: *Function, pred: *Block, edge: ir.Edge) Error!void {
    if (edge.block.func != func) return error.InvalidEdge;
    if (edge.args.len != edge.block.params.items.len) return error.EdgeArgCountMismatch;

    for (edge.args, 0..) |arg, i| {
        const value = arg orelse return error.MissingEdgeArg;
        if (!value.ty.eql(edge.block.params.items[i].ty)) return error.TypeMismatch;
    }

    var found = false;
    for (edge.block.preds.items) |p| {
        if (p.block != pred) continue;
        if (edgeKindOfBlock(pred, p.edge, edge.block)) found = true;
    }
    if (!found) return error.MissingPredecessor;
}

fn edgeKindOfBlock(pred: *Block, kind: ir.EdgeKind, target: *Block) bool {
    const term = pred.last orelse return false;
    const edge = pred.func.edgePtr(term, kind) orelse return false;
    return edge.block == target;
}

fn validateFixedVector(ty: *const Type) Error!void {
    return vector_verify.validateFixedVector(ty);
}

fn validateTupleType(ty: *const Type) Error!void {
    if (!ty.isTuple()) return error.InvalidFunctionType;
    if (ty.elems.len == 0) return error.InvalidFunctionType;
    for (ty.elems) |elem| {
        if (elem.isVoid() or elem.isTuple()) return error.InvalidFunctionType;
    }
}

fn verifySourceLoc(module: *Module, v: *const Value) Error!void {
    const loc = v.source_loc orelse return;
    if (loc.file >= module.source_files.items.len) return error.InvalidSourceLoc;
}

fn verifyValue(func: *Function, v: *Value) Error!void {
    try verifySourceLoc(func.module, v);
    for (v.frame_state) |fs| {
        if (!valueBelongsToFunction(func, fs)) return error.InvalidOperand;
    }

    switch (v.op) {
        .param => return error.InvalidParam,
        .const_int => {
            if (!v.ty.isInt()) return error.TypeMismatch;
            if (v.ty.bits == 0 or v.ty.bits > types.max_int_bits) return error.TypeMismatch;
            if (v.operands.len != 0) return error.InvalidOperandCount;
            if (v.extra != .int_const) return error.InvalidExtra;
            if (!ir.intConstIsCanonical(v.ty, v.extra.int_const)) return error.InvalidIntConst;
        },
        .const_float => {
            if (!v.ty.isFloat()) return error.TypeMismatch;
            if (v.ty.isBf16() and v.ty.bits != 16) return error.TypeMismatch;
            if (v.operands.len != 0) return error.InvalidOperandCount;
            if (v.extra != .float_const) return error.InvalidExtra;
        },
        .const_null => {
            if (!v.ty.isPointer()) return error.TypeMismatch;
            if (v.operands.len != 0) return error.InvalidOperandCount;
        },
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
        => try vector_verify.intBinary(v),
        .umulh => {
            try expectOperands(v, 2);
            if (!v.ty.isInt() or v.ty.bits != 64) return error.TypeMismatch;
            try expectOperandType(v, 0, v.ty);
            try expectOperandType(v, 1, v.ty);
        },
        .add_ovf_s,
        .add_ovf_u,
        .sub_ovf_s,
        .sub_ovf_u,
        .mul_ovf_s,
        .mul_ovf_u,
        => {
            try expectOperands(v, 2);
            if (!v.ty.isTuple()) return error.TypeMismatch;
            try validateTupleType(v.ty);
            if (v.ty.elems.len != 2) return error.TypeMismatch;
            const result_ty = v.ty.elems[0];
            const flag_ty = v.ty.elems[1];
            if (!result_ty.isInt()) return error.TypeMismatch;
            if (!flag_ty.isInt() or flag_ty.bits != 1) return error.TypeMismatch;
            try expectOperandType(v, 0, result_ty);
            try expectOperandType(v, 1, result_ty);
        },
        .add_trap_s,
        .add_trap_u,
        .sub_trap_s,
        .sub_trap_u,
        .mul_trap_s,
        .mul_trap_u,
        => {
            try expectOperands(v, 2);
            if (!v.ty.isInt()) return error.TypeMismatch;
            try expectOperandType(v, 0, v.ty);
            try expectOperandType(v, 1, v.ty);
        },
        .check_bounds => {
            try expectOperands(v, 2);
            if (!v.ty.isVoid()) return error.TypeMismatch;
            if (!v.operands[0].ty.isInt() or !v.operands[1].ty.isInt()) return error.TypeMismatch;
            if (!v.operands[0].ty.eql(v.operands[1].ty)) return error.TypeMismatch;
        },
        .check_null => {
            try expectOperands(v, 1);
            if (!v.ty.isVoid()) return error.TypeMismatch;
            if (!v.operands[0].ty.isPointer()) return error.TypeMismatch;
        },
        .trap => {
            if (v.operands.len != 0) return error.InvalidOperandCount;
            if (!v.ty.isVoid()) return error.TypeMismatch;
        },
        .safepoint_poll => {
            if (v.operands.len != 0) return error.InvalidOperandCount;
            if (!v.ty.isVoid()) return error.TypeMismatch;
            if (v.extra != .none) return error.InvalidExtra;
            const name = func.gc_strategy orelse return error.InvalidSafepoint;
            const strategy = func.module.findGcStrategy(name) orelse return error.UndefinedGcStrategy;
            if (strategy.poll == null) return error.InvalidSafepoint;
        },
        .extract => {
            try expectOperands(v, 1);
            if (v.extra != .extract_index) return error.InvalidExtra;
            const source_ty = v.operands[0].ty;
            if (source_ty.isVector()) {
                try vector_verify.extractVector(v, source_ty);
            } else if (source_ty.isTuple()) {
                try validateTupleType(source_ty);
                const index = v.extra.extract_index;
                if (index >= source_ty.elems.len) return error.InvalidOperand;
                if (!v.ty.eql(source_ty.elems[index])) return error.TypeMismatch;
            } else {
                return error.TypeMismatch;
            }
        },
        .splat => try vector_verify.splat(v),
        .insert => try vector_verify.insert(v),
        .shuffle => try vector_verify.shuffle(v),
        .fadd, .fsub, .fmul, .fdiv => try vector_verify.floatBinary(v),
        .fneg, .fabs => try vector_verify.floatUnary(v),
        .popcount, .byteswap, .ctz, .clz => {
            try expectOperands(v, 1);
            if (!v.ty.isInt() or !v.operands[0].ty.eql(v.ty)) return error.TypeMismatch;
            switch (v.ty.bits) {
                8, 16, 32, 64 => {},
                else => return error.TypeMismatch,
            }
            if (v.extra != .none) return error.InvalidExtra;
        },
        .icmp => {
            try expectOperands(v, 2);
            if (v.extra != .cmp) return error.InvalidExtra;
            const pred = v.extra.cmp;
            if (pred == .oeq or pred == .one or pred == .olt or pred == .ole or pred == .ogt or pred == .oge or pred == .ord or pred == .uno) return error.InvalidPredicate;
            if (!v.operands[0].ty.eql(v.operands[1].ty)) return error.TypeMismatch;
            if (v.ty.isVector()) {
                try vector_verify.icmpVector(v);
            } else {
                if (!v.ty.isInt() or v.ty.bits != 1) return error.TypeMismatch;
                if (!v.operands[0].ty.isInt() and !v.operands[0].ty.isPointer()) return error.TypeMismatch;
            }
        },
        .fcmp => {
            try expectOperands(v, 2);
            if (v.extra != .cmp) return error.InvalidExtra;
            const pred = v.extra.cmp;
            if (pred == .ult or pred == .ule or pred == .ugt or pred == .uge or pred == .slt or pred == .sle or pred == .sgt or pred == .sge) return error.InvalidPredicate;
            if (!v.operands[0].ty.eql(v.operands[1].ty)) return error.TypeMismatch;
            if (v.ty.isVector()) {
                try vector_verify.fcmpVector(v);
            } else {
                if (!v.ty.isInt() or v.ty.bits != 1) return error.TypeMismatch;
                const operand = v.operands[0].ty;
                if (!operand.isFloat() and !operand.isX87()) return error.TypeMismatch;
            }
        },
        .sext, .zext, .trunc => {
            try expectOperands(v, 1);
            const from = v.operands[0].ty;
            // NOTE: a vector of `i1` widens lane by lane into a vector of as many integers.
            if (v.op != .trunc and from.isVector() and v.ty.isVector()) {
                if (from.scalable or v.ty.scalable or from.lanes != v.ty.lanes) return error.InvalidVector;
                const bit = from.elem.?;
                if (!bit.isInt() or bit.bits != 1 or !v.ty.elem.?.isInt() or v.ty.elem.?.bits <= 1) return error.TypeMismatch;
                return;
            }
            if (!from.isInt() or !v.ty.isInt()) return error.TypeMismatch;
            switch (v.op) {
                .sext, .zext => if (v.ty.bits <= from.bits) return error.TypeMismatch,
                .trunc => if (v.ty.bits >= from.bits) return error.TypeMismatch,
                else => unreachable,
            }
        },
        .bitcast => {
            try expectOperands(v, 1);
            if (v.ty.isTuple() or v.operands[0].ty.isTuple()) return error.TypeMismatch;
            // NOTE: a vector casts only to a vector of its size, which keeps the bytes. A vector of `i1` also
            // casts to an integer with one bit for each lane, or to a byte when it has fewer than eight.
            const from = v.operands[0].ty;
            const gathers = from.isVector() and from.elem.?.isInt() and from.elem.?.bits == 1 and v.ty.isInt();
            if (v.ty.isVector() != from.isVector() and !gathers) return error.InvalidVector;
            if (v.ty.isVector() and (v.ty.scalable or from.scalable)) return error.InvalidVector;
            const padded = gathers and from.lanes < 8 and v.ty.bits == 8;
            if (from.totalBits() != v.ty.totalBits() and !padded) return error.TypeMismatch;
            // NOTE: the 80 bits of an `x87` value are only an integer's to any other type.
            if (from.isX87() and !v.ty.isInt() and !v.ty.isX87()) return error.TypeMismatch;
            if (v.ty.isX87() and !from.isInt() and !from.isX87()) return error.TypeMismatch;
        },
        .sitofp, .uitofp => {
            try expectOperands(v, 1);
            if (!v.operands[0].ty.isInt() or !(v.ty.isFloat() or v.ty.isX87())) return error.TypeMismatch;
            if (v.ty.isX87() and v.operands[0].ty.bits > 64) return error.TypeMismatch;
        },
        .fptosi, .fptoui => {
            try expectOperands(v, 1);
            const from = v.operands[0].ty;
            if (!(from.isFloat() or from.isX87()) or !v.ty.isInt()) return error.TypeMismatch;
            if (from.isX87() and v.ty.bits > 64) return error.TypeMismatch;
        },
        .fpext, .fptrunc => {
            try expectOperands(v, 1);
            const from = v.operands[0].ty;
            // NOTE: only `f32` and `f64` convert to and from `x87`, which is wider than both.
            if (from.isX87() or v.ty.isX87()) {
                const other = if (from.isX87()) v.ty else from;
                if (other.kind != .float or (other.bits != 32 and other.bits != 64)) return error.TypeMismatch;
                if (v.ty.isX87() != (v.op == .fpext)) return error.TypeMismatch;
                return;
            }
            if (!from.isFloat() or !v.ty.isFloat()) return error.TypeMismatch;
            switch (v.op) {
                .fpext => if (v.ty.bits <= from.bits) return error.TypeMismatch,
                .fptrunc => if (v.ty.bits >= from.bits) return error.TypeMismatch,
                else => unreachable,
            }
        },
        .select => try vector_verify.select(v),
        .freeze => try vector_verify.freeze(v),
        .ptradd => {
            try expectOperands(v, 2);
            if (!v.ty.isPointer() or !v.operands[0].ty.eql(v.ty)) return error.TypeMismatch;
            if (!v.operands[1].ty.isInt()) return error.TypeMismatch;
            if (v.extra != .none and (v.extra != .inrange or v.extra.inrange == 0)) return error.InvalidExtra;
        },
        .ref_derive => {
            try expectOperands(v, 2);
            if (!v.ty.isRef() or !v.operands[0].ty.eql(v.ty)) return error.TypeMismatch;
            if (!v.operands[1].ty.isInt()) return error.TypeMismatch;
            if (v.extra != .none) return error.InvalidExtra;
        },
        .gc_load_ref => {
            try expectOperands(v, 1);
            if (!v.ty.isRef()) return error.TypeMismatch;
            if (!v.operands[0].ty.isPointer()) return error.InvalidBarrier;
            if (v.extra != .none) return error.InvalidExtra;
            if (func.gc_strategy == null) return error.InvalidBarrier;
        },
        .gc_store_ref => {
            try expectOperands(v, 2);
            if (!v.ty.isVoid()) return error.TypeMismatch;
            if (!v.operands[0].ty.isPointer()) return error.InvalidBarrier;
            if (!v.operands[1].ty.isRef()) return error.InvalidBarrier;
            if (v.extra != .none) return error.InvalidExtra;
            if (func.gc_strategy == null) return error.InvalidBarrier;
        },
        .alloca => {
            if (!v.ty.isPtr()) return error.TypeMismatch;
            if (v.operands.len > 1) return error.InvalidOperandCount;
            if (v.extra != .alloca) return error.InvalidAlloca;
            const info = v.extra.alloca;
            if (info.elem_ty.isVoid() or info.elem_ty.isTuple()) return error.InvalidAlloca;
            if (info.elem_ty.isVector() and info.elem_ty.scalable) return error.InvalidVector;
            if (info.alignment == 0 or !std.math.isPowerOfTwo(info.alignment)) return error.InvalidAlloca;
            if (v.operands.len == 1 and !v.operands[0].ty.isInt()) return error.InvalidAlloca;
        },
        .load => {
            try expectOperands(v, 1);
            if (!v.operands[0].ty.isPointer()) return error.InvalidLoadStore;
            if (v.ty.isVoid() or v.ty.isTuple()) return error.InvalidLoadStore;
            if (v.ty.isVector()) try validateFixedVector(v.ty);
            if (v.extra != .memory) return error.InvalidExtra;
            if (v.extra.memory.alignment == 0 or !std.math.isPowerOfTwo(v.extra.memory.alignment)) return error.InvalidLoadStore;
            if (v.extra.memory.alias_class >= func.module.alias_names.items.len) return error.InvalidLoadStore;
            if ((v.extra.memory.scope == 0) != (v.extra.memory.scope_kind == .none)) return error.InvalidLoadStore;
        },
        .store => {
            try expectOperands(v, 2);
            if (!v.operands[0].ty.isPointer()) return error.InvalidLoadStore;
            if (!v.ty.isVoid()) return error.TypeMismatch;
            if (v.operands[1].ty.isTuple()) return error.InvalidLoadStore;
            if (v.operands[1].ty.isVector()) try validateFixedVector(v.operands[1].ty);
            if (v.extra != .memory) return error.InvalidExtra;
            if (v.extra.memory.alignment == 0 or !std.math.isPowerOfTwo(v.extra.memory.alignment)) return error.InvalidLoadStore;
            if (v.extra.memory.alias_class >= func.module.alias_names.items.len) return error.InvalidLoadStore;
            if ((v.extra.memory.scope == 0) != (v.extra.memory.scope_kind == .none)) return error.InvalidLoadStore;
        },
        .atomic_load => {
            try expectOperands(v, 1);
            if (!v.operands[0].ty.isPointer()) return error.InvalidLoadStore;
            if (!validAtomicType(v.ty)) return error.InvalidLoadStore;
            if (v.extra != .atomic) return error.InvalidExtra;
            try validateAtomicMemory(func, v.ty, v.extra.atomic.memory);
            switch (v.extra.atomic.ordering) {
                .relaxed, .acquire, .seq_cst => {},
                .release, .acq_rel => return error.InvalidLoadStore,
            }
        },
        .atomic_store => {
            try expectOperands(v, 2);
            if (!v.ty.isVoid()) return error.TypeMismatch;
            if (!v.operands[0].ty.isPointer()) return error.InvalidLoadStore;
            if (!validAtomicType(v.operands[1].ty)) return error.InvalidLoadStore;
            if (v.extra != .atomic) return error.InvalidExtra;
            try validateAtomicMemory(func, v.operands[1].ty, v.extra.atomic.memory);
            switch (v.extra.atomic.ordering) {
                .relaxed, .release, .seq_cst => {},
                .acquire, .acq_rel => return error.InvalidLoadStore,
            }
        },
        .atomic_rmw => {
            try expectOperands(v, 2);
            if (!v.operands[0].ty.isPointer()) return error.InvalidLoadStore;
            if (!validAtomicType(v.ty)) return error.InvalidLoadStore;
            try expectOperandType(v, 1, v.ty);
            if (v.extra != .atomic) return error.InvalidExtra;
            try validateAtomicMemory(func, v.ty, v.extra.atomic.memory);
            if (v.extra.atomic.rmw_op != .xchg and !v.ty.isInt()) return error.TypeMismatch;
        },
        .atomic_cmpxchg => {
            try expectOperands(v, 3);
            if (!v.operands[0].ty.isPointer()) return error.InvalidLoadStore;
            if (!validAtomicType(v.ty)) return error.InvalidLoadStore;
            try expectOperandType(v, 1, v.ty);
            try expectOperandType(v, 2, v.ty);
            if (v.extra != .atomic) return error.InvalidExtra;
            try validateAtomicMemory(func, v.ty, v.extra.atomic.memory);
            const success = v.extra.atomic.ordering;
            const failure = v.extra.atomic.failure_ordering;
            if (failure == .release or failure == .acq_rel) return error.InvalidLoadStore;
            const failure_ok = switch (success) {
                .relaxed => failure == .relaxed,
                .acquire => failure == .relaxed or failure == .acquire,
                .release => failure == .relaxed,
                .acq_rel => failure == .relaxed or failure == .acquire,
                .seq_cst => true,
            };
            if (!failure_ok) return error.InvalidLoadStore;
        },
        .fence => {
            if (v.operands.len != 0) return error.InvalidOperandCount;
            if (!v.ty.isVoid()) return error.TypeMismatch;
            if (v.extra != .fence) return error.InvalidExtra;
            if (v.extra.fence == .relaxed) return error.InvalidLoadStore;
        },
        .call => {
            if (v.extra != .call) return error.InvalidExtra;
            const info = v.extra.call;
            switch (info.callee) {
                .function => |callee| {
                    if (callee.module != func.module) return error.InvalidCall;
                    if (!callee.ret_type.eql(v.ty)) return error.TypeMismatch;
                    // NOTE: ABI lowering adds parameters to a variadic callee, so only the named ones correspond.
                    const count = if (callee.variadic) info.named_args orelse return error.InvalidCall else v.operands.len;
                    if (count > callee.params.items.len or count > v.operands.len) return error.InvalidOperandCount;
                    if (!callee.variadic and count != callee.params.items.len) return error.InvalidOperandCount;
                    for (v.operands[0..count], callee.params.items[0..count]) |arg, p| {
                        if (!arg.ty.eql(p.ty)) return error.TypeMismatch;
                    }
                },
                .symbol => {},
                .indirect => {
                    if (v.operands.len == 0) return error.InvalidCall;
                    if (!v.operands[0].ty.isPointer()) return error.InvalidCall;
                },
            }
            if (v.ty.isTuple()) try validateTupleType(v.ty);
            try verifyCallingConvention(func.module, info.cc);
            try verifyWin64Call(func, v);
            if (info.tail) {
                try verifyTailCall(v);
                switch (info.cc) {
                    .c => try verifyCTailSignature(func, v, info),
                    else => {},
                }
            }
        },
        .stack_save => {
            try expectOperands(v, 0);
            if (!v.ty.isPtr()) return error.InvalidOperand;
        },
        .prefetch => {
            try expectOperands(v, 1);
            if (!v.operands[0].ty.isPtr() or !v.ty.isVoid()) return error.TypeMismatch;
            if (v.extra != .prefetch) return error.InvalidExtra;
        },
        .asm_ => try verifyAsm(v),
        .stack_restore => {
            try expectOperands(v, 1);
            if (!v.operands[0].ty.isPtr() or !v.ty.isVoid()) return error.InvalidOperand;
        },
        .va_start => {
            try expectOperands(v, 1);
            if (!func.variadic or !v.operands[0].ty.isPtr() or !v.ty.isVoid()) return error.InvalidOperand;
        },
        .va_arg => {
            try expectOperands(v, 1);
            const scalar = (v.ty.isInt() and (v.ty.bits == 32 or v.ty.bits == 64)) or
                (v.ty.isFloat() and v.ty.bits == 64) or v.ty.isPtr() or v.ty.isX87();
            if (!v.operands[0].ty.isPtr() or !scalar) return error.TypeMismatch;
            if (v.extra == .param_abi and !v.ty.isPtr()) return error.TypeMismatch;
        },
        .va_area => {
            try expectOperands(v, 0);
            if (!func.variadic or !v.ty.isPtr()) return error.InvalidOperand;
        },
        .global_addr => {
            if (!v.ty.isPtr()) return error.TypeMismatch;
            if (v.operands.len != 0) return error.InvalidOperandCount;
            if (v.extra != .global) return error.InvalidExtra;
            if (v.extra.global.module != func.module) return error.InvalidExtra;
        },
        .br => {
            if (v.operands.len != 0) return error.InvalidOperandCount;
            if (v.extra != .br) return error.InvalidExtra;
            if (!v.ty.isVoid()) return error.TypeMismatch;
        },
        .switch_ => {
            if (v.extra != .switch_) return error.InvalidExtra;
            if (v.operands.len != 1) return error.InvalidOperandCount;
        },
        .brif => {
            try expectOperands(v, 1);
            if (!v.operands[0].ty.isInt() or v.operands[0].ty.bits != 1) return error.TypeMismatch;
            if (v.extra != .brif) return error.InvalidExtra;
            if (!v.ty.isVoid()) return error.TypeMismatch;
        },
        .ret => {
            if (!v.ty.isVoid()) return error.TypeMismatch;
            if (func.ret_type.isVoid()) {
                if (v.operands.len != 0) return error.InvalidOperandCount;
            } else if (func.ret_type.isTuple()) {
                try validateTupleType(func.ret_type);
                if (v.operands.len != func.ret_type.elems.len) return error.InvalidOperandCount;
                for (v.operands, func.ret_type.elems) |operand, elem_ty| {
                    if (!operand.ty.eql(elem_ty)) return error.TypeMismatch;
                }
            } else {
                try expectOperands(v, 1);
                try expectOperandType(v, 0, func.ret_type);
            }
        },
        .unreachable_ => {
            if (v.operands.len != 0) return error.InvalidOperandCount;
            if (!v.ty.isVoid()) return error.TypeMismatch;
        },
    }
}

fn valueBelongsToFunction(func: *Function, value: *const Value) bool {
    if (value.op == .param) {
        if (value.block) |block| {
            return block.func == func;
        }
        for (func.params.items) |param| {
            if (param == value) return true;
        }
        return false;
    }
    for (func.values.items) |candidate| {
        if (candidate == value) return true;
    }
    return false;
}

fn verifyTailCall(v: *Value) Error!void {
    if (v.ty.isTuple()) {
        var extracts: [16]*Value = undefined;
        var count: usize = 0;
        var cursor = v.next;
        while (cursor) |next| : (cursor = next.next) {
            if (next.op != .extract) break;
            if (next.operands.len != 1 or next.operands[0] != v) break;
            if (count >= extracts.len) return error.InvalidCall;
            extracts[count] = next;
            count += 1;
        }
        const ret = cursor orelse return error.InvalidCall;
        if (ret.op != .ret) return error.InvalidCall;
        if (count != v.ty.elems.len) return error.InvalidCall;
        if (ret.operands.len != count) return error.InvalidCall;
        for (ret.operands, extracts[0..count]) |operand, extract| {
            if (operand != extract) return error.InvalidCall;
        }
        return;
    }

    const ret = v.next orelse return error.InvalidCall;
    if (ret.op != .ret) return error.InvalidCall;
    if (v.ty.isVoid()) {
        if (ret.operands.len != 0) return error.InvalidCall;
        return;
    }
    if (ret.operands.len != 1) return error.InvalidCall;
    if (ret.operands[0] != v) return error.InvalidCall;
}

pub fn verifyCTailSignature(func: *Function, v: *Value, info: ir.CallInfo) Error!void {
    if (func.ret_type.isTuple() or func.ret_type.isVector()) return error.InvalidCall;
    if (!v.ty.eql(func.ret_type)) return error.InvalidCall;
    if (!v.ty.isVoid() and !tailScalarSupported(v.ty)) return error.InvalidCall;

    const args = if (info.callee == .indirect) v.operands[1..] else v.operands;
    var int_count: usize = 0;
    var float_count: usize = 0;
    for (args) |arg| {
        switch (arg.ty.kind) {
            .int, .ptr, .ref => {
                if (!tailScalarSupported(arg.ty)) return error.InvalidCall;
                int_count += 1;
                if (int_count > 8) return error.InvalidCall;
            },
            .float => {
                if (!tailScalarSupported(arg.ty)) return error.InvalidCall;
                float_count += 1;
                if (float_count > 8) return error.InvalidCall;
            },
            else => return error.InvalidCall,
        }
    }
}

fn tailScalarSupported(ty: *const Type) bool {
    return switch (ty.kind) {
        .int => ty.bits == 1 or ty.bits == 8 or ty.bits == 16 or ty.bits == 32 or ty.bits == 64,
        .float => ty.bits == 32 or ty.bits == 64,
        .ptr, .ref => true,
        else => false,
    };
}

fn validAtomicType(ty: *const Type) bool {
    if (ty.isPointer()) return true;
    if (!ty.isInt()) return false;
    return ty.bits == 8 or ty.bits == 16 or ty.bits == 32 or ty.bits == 64;
}

fn validateAtomicMemory(func: *Function, ty: *const Type, mem: ir.MemoryInfo) Error!void {
    const natural: u32 = if (ty.isPointer()) 8 else ty.sizeBytes();
    if (mem.alignment < natural or !std.math.isPowerOfTwo(mem.alignment)) return error.InvalidLoadStore;
    if (mem.volatile_) return error.InvalidLoadStore;
    if (mem.alias_class >= func.module.alias_names.items.len) return error.InvalidLoadStore;
    if ((mem.scope == 0) != (mem.scope_kind == .none)) return error.InvalidLoadStore;
}

fn expectOperands(v: *Value, n: usize) Error!void {
    if (v.operands.len != n) return error.InvalidOperandCount;
}

fn expectOperandType(v: *Value, index: usize, ty: *const Type) Error!void {
    if (!v.operands[index].ty.eql(ty)) return error.TypeMismatch;
}
