const std = @import("std");
const ir = @import("mod.zig");
const callconv_mod = @import("callconv.zig");
const types = @import("types.zig");
const vector_verify = @import("vector_verify.zig");

const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const Module = ir.Module;
const Type = types.Type;

pub const Error = error{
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
    InvalidBarrier,
    InvalidAliasClass,
    OutOfMemory,
};

const DefInfo = struct {
    block: ?*Block,
    order: u32,
};

pub fn verifyModule(gpa: std.mem.Allocator, module: *Module) Error!void {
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

    var seen_globals = std.StringHashMap(void).init(gpa);
    defer seen_globals.deinit();
    for (module.globals.items) |g| {
        if (seen_globals.contains(g.name)) return error.DuplicateGlobal;
        try seen_globals.put(g.name, {});
        if (g.ty.isVoid() or g.ty.isTuple()) return error.InvalidGlobalType;
        if (g.alignment == 0 or !std.math.isPowerOfTwo(g.alignment)) return error.InvalidGlobalType;
        if (g.is_extern and g.linkage != .exported) return error.InvalidLinkage;
        try verifyGlobalRelocs(g);
        if (g.init) |init| {
            if (init.len > g.ty.sizeBytes()) return error.InvalidGlobalType;
        }
    }

    for (module.functions.items) |f| {
        try verifyFunction(gpa, f);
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
    try verifyCallingConvention(func.module, func.cc);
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
            if (other.block == pred.block and other.edge == pred.edge) return error.DuplicatePredecessor;
        }
    }

    switch (block.last.?.extra) {
        .br => |edge| try verifyEdge(func, block, edge),
        .brif => |info| {
            try verifyEdge(func, block, info.then_edge);
            try verifyEdge(func, block, info.else_edge);
        },
        else => {},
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
        .popcount, .byteswap => {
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
                if (!v.operands[0].ty.isFloat()) return error.TypeMismatch;
            }
        },
        .sext, .zext, .trunc => {
            try expectOperands(v, 1);
            const from = v.operands[0].ty;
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
            if (v.ty.isVector() or v.operands[0].ty.isVector()) return error.InvalidVector;
            if (v.operands[0].ty.totalBits() != v.ty.totalBits()) return error.TypeMismatch;
        },
        .sitofp, .uitofp => {
            try expectOperands(v, 1);
            if (!v.operands[0].ty.isInt() or !v.ty.isFloat()) return error.TypeMismatch;
        },
        .fptosi, .fptoui => {
            try expectOperands(v, 1);
            if (!v.operands[0].ty.isFloat() or !v.ty.isInt()) return error.TypeMismatch;
        },
        .fpext, .fptrunc => {
            try expectOperands(v, 1);
            const from = v.operands[0].ty;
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
                    if (v.operands.len != callee.params.items.len) return error.InvalidOperandCount;
                    for (v.operands, callee.params.items) |arg, p| {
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
            if (info.tail) {
                try verifyTailCall(v);
                switch (info.cc) {
                    .c => try verifyCTailSignature(func, v, info),
                    else => {},
                }
            }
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

fn verifyDominance(gpa: std.mem.Allocator, func: *Function, entry: *Block) Error!void {
    const blocks = func.blocks.items;
    const n = blocks.len;
    if (n == 0) return error.MissingEntry;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const reachable = try alloc.alloc(bool, n);
    @memset(reachable, false);

    const dom = try alloc.alloc(bool, n * n);
    @memset(dom, false);

    var work = std.ArrayList(*Block).empty;
    try work.append(alloc, entry);
    while (work.pop()) |b| {
        const bi = blockIndex(blocks, b) orelse return error.InvalidEdge;
        if (reachable[bi]) continue;
        reachable[bi] = true;
        var it = successors(b);
        while (it.next()) |succ| {
            if (!reachable[blockIndex(blocks, succ) orelse return error.InvalidEdge]) {
                try work.append(alloc, succ);
            }
        }
    }

    const entry_idx = blockIndex(blocks, entry) orelse return error.MissingEntry;
    for (blocks, 0..) |b, i| {
        _ = b;
        if (!reachable[i]) continue;
        for (0..n) |j| dom[i * n + j] = true;
        dom[i * n + i] = true;
    }
    for (0..n) |j| dom[entry_idx * n + j] = j == entry_idx;

    const new_dom = try alloc.alloc(bool, n);
    var changed = true;
    while (changed) {
        changed = false;
        for (blocks, 0..) |b, i| {
            if (!reachable[i] or i == entry_idx) continue;
            var has_pred = false;
            @memset(new_dom, true);
            for (b.preds.items) |pred| {
                const pi = blockIndex(blocks, pred.block) orelse return error.InvalidEdge;
                if (!reachable[pi]) continue;
                has_pred = true;
                for (0..n) |j| new_dom[j] = new_dom[j] and dom[pi * n + j];
            }
            if (!has_pred) continue;
            new_dom[i] = true;
            for (0..n) |j| {
                if (dom[i * n + j] != new_dom[j]) {
                    dom[i * n + j] = new_dom[j];
                    changed = true;
                }
            }
        }
    }

    var defs = std.AutoHashMap(*Value, DefInfo).init(alloc);
    for (blocks) |b| {
        for (b.params.items) |p| {
            try defs.put(p, .{ .block = b, .order = 0 });
        }
        var order: u32 = 1;
        var cur = b.first;
        while (cur) |v| : (cur = v.next) {
            try defs.put(v, .{ .block = b, .order = order });
            order += 1;
        }
    }

    for (blocks, 0..) |b, bi| {
        if (!reachable[bi]) continue;
        var use_order: u32 = 1;
        var cur = b.first;
        while (cur) |v| : (cur = v.next) {
            for (v.operands) |operand| {
                try checkDominated(operand, b, use_order, blocks, dom, n, &defs, reachable);
            }
            for (v.frame_state) |operand| {
                try checkDominated(operand, b, use_order, blocks, dom, n, &defs, reachable);
            }
            if (v.isTerminator()) {
                switch (v.extra) {
                    .br => |e| try checkEdgeArgs(e, b, blocks, dom, n, &defs, reachable),
                    .brif => |info| {
                        try checkEdgeArgs(info.then_edge, b, blocks, dom, n, &defs, reachable);
                        try checkEdgeArgs(info.else_edge, b, blocks, dom, n, &defs, reachable);
                    },
                    else => {},
                }
            }
            use_order += 1;
        }
    }
}

fn checkEdgeArgs(
    edge: ir.Edge,
    use_block: *Block,
    blocks: []*Block,
    dom: []bool,
    n: usize,
    defs: *std.AutoHashMap(*Value, DefInfo),
    reachable: []bool,
) Error!void {
    for (edge.args) |maybe| {
        const arg = maybe orelse return error.MissingEdgeArg;
        const info = defs.get(arg) orelse continue;
        if (info.block == null) continue;
        try checkDefDominated(info, use_block, std.math.maxInt(u32), blocks, dom, n, reachable);
    }
}

fn checkDominated(
    operand: *Value,
    use_block: *Block,
    use_order: u32,
    blocks: []*Block,
    dom: []bool,
    n: usize,
    defs: *std.AutoHashMap(*Value, DefInfo),
    reachable: []bool,
) Error!void {
    const info = defs.get(operand) orelse return;
    if (info.block == null) return;
    try checkDefDominated(info, use_block, use_order, blocks, dom, n, reachable);
}

fn checkDefDominated(
    info: DefInfo,
    use_block: *Block,
    use_order: u32,
    blocks: []*Block,
    dom: []bool,
    n: usize,
    reachable: []bool,
) Error!void {
    const def_block = info.block.?;
    const di = blockIndex(blocks, def_block) orelse return error.InvalidEdge;
    const ui = blockIndex(blocks, use_block) orelse return error.InvalidEdge;
    if (!reachable[ui]) return;
    if (!dom[ui * n + di]) return error.UseNotDominated;
    if (di == ui and info.order >= use_order) return error.UseNotDominated;
}

fn blockIndex(blocks: []*Block, b: *Block) ?usize {
    for (blocks, 0..) |candidate, i| {
        if (candidate == b) return i;
    }
    return null;
}

const SuccessorIter = struct {
    block: *Block,
    index: u8 = 0,
    current: ?*Block = null,

    fn next(self: *SuccessorIter) ?*Block {
        while (self.index < 2) {
            const i = self.index;
            self.index += 1;
            const term = self.block.last orelse return null;
            switch (term.extra) {
                .br => |e| if (i == 0) return e.block,
                .brif => |info| return if (i == 0) info.then_edge.block else info.else_edge.block,
                else => return null,
            }
        }
        return null;
    }
};

fn successors(block: *Block) SuccessorIter {
    return .{ .block = block };
}
