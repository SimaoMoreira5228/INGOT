const std = @import("std");
const ssa_finish = @import("ssa_finish.zig");
const edit = @import("edit.zig");
const ir = @import("mod.zig");
const types = @import("types.zig");
const vector_op = @import("vector_op.zig");

pub const Type = types.Type;
pub const Value = ir.Value;
pub const Block = ir.Block;
pub const Function = ir.Function;
pub const Op = ir.Op;
pub const Flags = ir.Flags;
pub const Extra = ir.Extra;
pub const CmpPred = ir.CmpPred;
pub const CallingConvention = ir.CallingConvention;
pub const MemoryInfo = ir.MemoryInfo;
pub const SourceLoc = ir.SourceLoc;

pub const Var = struct {
    id: u32,
    ty: *const Type,
    name: ?[]const u8 = null,
};

const DefKey = struct {
    block_id: u32,
    var_id: u32,
};

const IncompletePhi = struct {
    var_: *Var,
    phi: *Value,
};

pub const BuildError = error{
    OutOfMemory,
    InvalidParamIndex,
    UndefinedVariable,
    MissingTerminator,
    InvalidEdge,
    BlockTerminated,
    TooManyBlockArgs,
    MissingCallee,
    InvalidType,
    InvalidIndex,
};

pub const UninitializedPolicy = enum {
    reject,
    zero,
};

pub const FunctionBuilder = struct {
    func: *Function,
    alloc: std.mem.Allocator,
    current: *Block,
    defs: std.AutoHashMap(DefKey, *Value),
    incomplete: std.AutoHashMap(u32, std.ArrayList(IncompletePhi)),
    forwards: ir.Forwarding = .{},
    phis: std.ArrayList(*Value) = .empty,
    next_var_id: u32 = 0,
    source_loc: ?SourceLoc = null,
    debug_scope: u32 = 0,
    prologue: bool = false,
    uninitialized_policy: UninitializedPolicy = .reject,

    pub fn init(func: *Function) !FunctionBuilder {
        const alloc = func.module.ctx.alloc;
        const entry = if (func.entry) |e| e else try func.createBlock("entry");
        entry.sealed = true;
        return .{
            .func = func,
            .alloc = alloc,
            .current = entry,
            .defs = std.AutoHashMap(DefKey, *Value).init(alloc),
            .incomplete = std.AutoHashMap(u32, std.ArrayList(IncompletePhi)).init(alloc),
        };
    }

    pub fn newBlock(self: *FunctionBuilder, name: ?[]const u8) !*Block {
        return self.func.createBlock(name);
    }

    pub fn at(self: *FunctionBuilder, block: *Block) void {
        self.current = block;
    }

    pub fn setSourceLoc(self: *FunctionBuilder, loc: ?SourceLoc) void {
        self.source_loc = loc;
    }

    pub fn setDebugScope(self: *FunctionBuilder, scope: u32) void {
        self.debug_scope = scope;
    }

    fn currentLoc(self: *const FunctionBuilder) ?SourceLoc {
        if (self.prologue) {
            if (self.func.debug) |described| {
                var loc = described.loc;
                loc.prologue = true;
                return loc;
            }
        }
        var loc = self.source_loc orelse return null;
        loc.scope = self.debug_scope;
        return loc;
    }

    pub fn setUninitializedPolicy(self: *FunctionBuilder, policy: UninitializedPolicy) void {
        self.uninitialized_policy = policy;
    }

    pub fn newVar(self: *FunctionBuilder, ty: *const Type, name: ?[]const u8) !*Var {
        const v = try self.alloc.create(Var);
        v.* = .{
            .id = self.next_var_id,
            .ty = ty,
            .name = if (name) |n| try self.alloc.dupe(u8, n) else null,
        };
        self.next_var_id += 1;
        return v;
    }

    pub fn paramVar(self: *FunctionBuilder, index: u32, name: ?[]const u8) !*Var {
        if (index >= self.func.params.items.len) return error.InvalidParamIndex;
        const param = self.func.params.items[index];
        const v = try self.newVar(param.ty, name);
        const entry = self.func.entry.?;
        try self.defs.put(.{ .block_id = entry.id, .var_id = v.id }, param);
        return v;
    }

    pub fn def(self: *FunctionBuilder, v: *Var, value: *Value) !void {
        try self.defs.put(.{ .block_id = self.current.id, .var_id = v.id }, value);
    }

    pub fn use(self: *FunctionBuilder, v: *Var) !*Value {
        return self.readVariable(v, self.current);
    }

    pub fn seal(self: *FunctionBuilder, block: *Block) !void {
        block.sealed = true;
        if (self.incomplete.get(block.id)) |phis| {
            for (phis.items) |entry| {
                _ = try self.addPhiOperands(entry.var_, block, entry.phi);
            }
            _ = self.incomplete.remove(block.id);
        }
        if (self.incomplete.count() == 0) self.flush();
    }

    pub fn flush(self: *FunctionBuilder) void {
        if (self.forwards.count == 0) return;
        self.forwards.apply(self.func);
        self.forwards.clear();
    }

    pub const finish = ssa_finish.finish;

    fn readVariable(self: *FunctionBuilder, v: *Var, block: *Block) BuildError!*Value {
        const key = DefKey{ .block_id = block.id, .var_id = v.id };
        if (self.defs.get(key)) |val| return self.forwards.resolve(val);
        return self.readVariableRecursive(v, block);
    }

    fn readVariableRecursive(self: *FunctionBuilder, v: *Var, block: *Block) BuildError!*Value {
        const key = DefKey{ .block_id = block.id, .var_id = v.id };
        if (!block.sealed) {
            const phi = try block.addParam(v.ty, null);
            try self.phis.append(self.alloc, phi);
            try self.defs.put(key, phi);
            const gop = try self.incomplete.getOrPut(block.id);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(self.alloc, .{ .var_ = v, .phi = phi });
            return phi;
        }

        if (block.preds.items.len == 1) {
            const pred = block.preds.items[0];
            const val = try self.readVariable(v, pred.block);
            try self.defs.put(key, val);
            return val;
        }

        if (block.preds.items.len == 0) {
            if (self.uninitialized_policy == .reject) return error.UndefinedVariable;
            const zero = try self.zeroAtStart(v.ty, block);
            try self.defs.put(key, zero);
            return zero;
        }

        const phi = try block.addParam(v.ty, null);
        try self.phis.append(self.alloc, phi);
        try self.defs.put(key, phi);
        return self.addPhiOperands(v, block, phi);
    }

    fn zeroAtStart(self: *FunctionBuilder, ty: *const Type, block: *Block) BuildError!*Value {
        if (ty.isX87()) return self.x87ZeroAtStart(ty, block);

        const extra: Extra = switch (ty.kind) {
            .int => .{ .int_const = try ir.intConstFromI128(self.alloc, ty, 0) },
            .float, .bf16 => .{ .float_const = 0 },
            .ptr, .ref => .none,
            else => return error.UndefinedVariable,
        };
        const op: Op = switch (ty.kind) {
            .int => .const_int,
            .float, .bf16 => .const_float,
            else => .const_null,
        };
        const value = try self.func.newValue(op, ty, &.{}, .{}, extra);
        if (block.first) |first| {
            edit.insertBefore(block, first, value);
        } else {
            try self.func.appendInst(block, value);
        }
        return value;
    }

    fn x87ZeroAtStart(self: *FunctionBuilder, ty: *const Type, block: *Block) BuildError!*Value {
        const bits = try self.zeroAtStart(try self.func.module.ctx.typeInt(80), block);
        const value = try self.func.newValue(.bitcast, ty, &.{bits}, .{}, .none);
        if (bits.next) |next| {
            edit.insertBefore(block, next, value);
        } else {
            try self.func.appendInst(block, value);
        }
        return value;
    }

    fn addPhiOperands(self: *FunctionBuilder, v: *Var, block: *Block, phi: *Value) BuildError!*Value {
        for (block.preds.items) |pred| {
            const val = try self.readVariable(v, pred.block);
            const term = pred.block.last orelse return error.MissingTerminator;
            const edge = self.func.edgePtr(term, pred.edge) orelse return error.MissingTerminator;
            if (phi.param_index >= edge.args.len) return error.InvalidEdge;
            edge.args[phi.param_index] = val;
        }
        return self.tryRemoveTrivialPhi(phi);
    }

    fn tryRemoveTrivialPhi(self: *FunctionBuilder, phi: *Value) !*Value {
        const block = phi.block orelse return phi;
        var same: ?*Value = null;

        for (block.preds.items) |pred| {
            const term = pred.block.last orelse continue;
            const edge = self.func.edgePtr(term, pred.edge) orelse continue;
            if (phi.param_index >= edge.args.len) continue;
            const arg = self.forwards.resolve(edge.args[phi.param_index] orelse continue);
            if (arg == phi) continue;
            if (same == null) {
                same = arg;
            } else if (same.? != arg) {
                return phi;
            }
        }

        if (same) |val| {
            if (self.incomplete.count() == 0 and self.forwards.count == 0) {
                self.func.replaceAllUses(phi, val);
            } else {
                try self.forwards.put(self.alloc, phi, val);
            }
            return val;
        }

        return phi;
    }

    fn emit(
        self: *FunctionBuilder,
        op: Op,
        ty: *const Type,
        operands: []const *Value,
        flags: Flags,
        extra: Extra,
    ) !*Value {
        if (self.current.last) |last| {
            if (last.isTerminator()) return error.BlockTerminated;
        }
        const v = try self.func.newValue(op, ty, operands, flags, extra);
        v.source_loc = self.currentLoc();
        try self.func.appendInst(self.current, v);
        return v;
    }

    pub fn constInt(self: *FunctionBuilder, ty: *const Type, value: i128) !*Value {
        const bytes = try ir.intConstFromI128(self.alloc, ty, value);
        return self.emit(.const_int, ty, &.{}, .{}, .{ .int_const = bytes });
    }

    pub fn constIntBytes(self: *FunctionBuilder, ty: *const Type, bytes: []const u8) !*Value {
        const owned = try ir.canonicalIntConst(self.alloc, ty, bytes);
        return self.emit(.const_int, ty, &.{}, .{}, .{ .int_const = owned });
    }

    pub fn constFloat(self: *FunctionBuilder, ty: *const Type, bits: u64) !*Value {
        return self.emit(.const_float, ty, &.{}, .{}, .{ .float_const = bits });
    }

    pub fn constNull(self: *FunctionBuilder, ty: *const Type) !*Value {
        return self.emit(.const_null, ty, &.{}, .{}, .none);
    }

    pub fn binary(
        self: *FunctionBuilder,
        op: Op,
        lhs: *Value,
        rhs: *Value,
        flags: Flags,
    ) !*Value {
        const ops = [_]*Value{ lhs, rhs };
        return self.emit(op, lhs.ty, &ops, flags, .none);
    }

    pub fn unary(self: *FunctionBuilder, op: Op, x: *Value, flags: Flags) !*Value {
        const ops = [_]*Value{x};
        return self.emit(op, x.ty, &ops, flags, .none);
    }

    pub fn icmp(self: *FunctionBuilder, pred: CmpPred, lhs: *Value, rhs: *Value) !*Value {
        const result_ty = try self.cmpResultType(lhs.ty);
        const ops = [_]*Value{ lhs, rhs };
        return self.emit(.icmp, result_ty, &ops, .{}, .{ .cmp = pred });
    }

    pub fn fcmp(self: *FunctionBuilder, pred: CmpPred, lhs: *Value, rhs: *Value) !*Value {
        const result_ty = try self.cmpResultType(lhs.ty);
        const ops = [_]*Value{ lhs, rhs };
        return self.emit(.fcmp, result_ty, &ops, .{}, .{ .cmp = pred });
    }

    fn cmpResultType(self: *FunctionBuilder, operand_ty: *const Type) !*const Type {
        const i1_ty = try self.func.module.ctx.typeInt(1);
        if (!operand_ty.isVector()) return i1_ty;
        return self.func.module.ctx.typeVector(operand_ty.lanes, i1_ty, operand_ty.scalable) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidType,
        };
    }

    pub fn convert(self: *FunctionBuilder, op: Op, x: *Value, to: *const Type) !*Value {
        const ops = [_]*Value{x};
        return self.emit(op, to, &ops, .{}, .none);
    }

    pub fn select(self: *FunctionBuilder, cond: *Value, if_true: *Value, if_false: *Value) !*Value {
        const ops = [_]*Value{ cond, if_true, if_false };
        return self.emit(.select, if_true.ty, &ops, .{}, .none);
    }

    pub fn freeze(self: *FunctionBuilder, x: *Value) !*Value {
        return self.unary(.freeze, x, .{});
    }

    pub fn safepointPoll(self: *FunctionBuilder) !*Value {
        const void_ty = try self.func.module.ctx.typeVoid();
        return self.emit(.safepoint_poll, void_ty, &.{}, .{}, .none);
    }

    pub fn ptradd(self: *FunctionBuilder, base: *Value, offset: *Value, inbounds: bool) !*Value {
        const ops = [_]*Value{ base, offset };
        return self.emit(.ptradd, base.ty, &ops, .{ .inbounds = inbounds }, .none);
    }

    pub fn refDerive(self: *FunctionBuilder, base: *Value, offset: *Value) !*Value {
        const ops = [_]*Value{ base, offset };
        return self.emit(.ref_derive, base.ty, &ops, .{}, .none);
    }

    pub fn gcLoadRef(self: *FunctionBuilder, ptr: *Value) !*Value {
        const ref_ty = try self.func.module.ctx.typeRef();
        const ops = [_]*Value{ptr};
        return self.emit(.gc_load_ref, ref_ty, &ops, .{}, .none);
    }

    pub fn gcStoreRef(self: *FunctionBuilder, ptr: *Value, value: *Value) !*Value {
        const void_ty = try self.func.module.ctx.typeVoid();
        const ops = [_]*Value{ ptr, value };
        return self.emit(.gc_store_ref, void_ty, &ops, .{}, .none);
    }

    pub fn load(self: *FunctionBuilder, ty: *const Type, ptr: *Value, mem: MemoryInfo) !*Value {
        const ops = [_]*Value{ptr};
        return self.emit(.load, ty, &ops, .{}, .{ .memory = mem });
    }

    pub fn store(self: *FunctionBuilder, ptr: *Value, val: *Value, mem: MemoryInfo) !*Value {
        const void_ty = try self.func.module.ctx.typeVoid();
        const ops = [_]*Value{ ptr, val };
        return self.emit(.store, void_ty, &ops, .{}, .{ .memory = mem });
    }

    pub fn atomicLoad(self: *FunctionBuilder, ty: *const Type, ptr: *Value, info: ir.AtomicInfo) !*Value {
        return self.emit(.atomic_load, ty, &.{ptr}, .{}, .{ .atomic = info });
    }

    pub fn atomicStore(self: *FunctionBuilder, ptr: *Value, val: *Value, info: ir.AtomicInfo) !*Value {
        const void_ty = try self.func.module.ctx.typeVoid();
        return self.emit(.atomic_store, void_ty, &.{ ptr, val }, .{}, .{ .atomic = info });
    }

    pub fn atomicRmw(self: *FunctionBuilder, ptr: *Value, val: *Value, info: ir.AtomicInfo) !*Value {
        return self.emit(.atomic_rmw, val.ty, &.{ ptr, val }, .{}, .{ .atomic = info });
    }

    pub fn atomicCmpxchg(
        self: *FunctionBuilder,
        ptr: *Value,
        expected: *Value,
        desired: *Value,
        info: ir.AtomicInfo,
    ) !*Value {
        if (!expected.ty.eql(desired.ty)) return error.InvalidType;
        return self.emit(.atomic_cmpxchg, expected.ty, &.{ ptr, expected, desired }, .{}, .{ .atomic = info });
    }

    pub fn fence(self: *FunctionBuilder, ordering: ir.MemoryOrdering) !*Value {
        const void_ty = try self.func.module.ctx.typeVoid();
        return self.emit(.fence, void_ty, &.{}, .{}, .{ .fence = ordering });
    }

    pub fn alloca(
        self: *FunctionBuilder,
        elem_ty: *const Type,
        count: ?*Value,
        alignment: u32,
    ) !*Value {
        const ptr_ty = try self.func.module.ctx.typePtr(0);
        const extra: Extra = .{ .alloca = .{ .elem_ty = elem_ty, .alignment = alignment } };
        if (count) |c| {
            const ops = [_]*Value{c};
            return self.emit(.alloca, ptr_ty, &ops, .{}, extra);
        }
        return self.emit(.alloca, ptr_ty, &.{}, .{}, extra);
    }

    pub fn globalAddr(self: *FunctionBuilder, global: *ir.Global) !*Value {
        const ptr_ty = try self.func.module.ctx.typePtr(0);
        return self.emit(.global_addr, ptr_ty, &.{}, .{}, .{ .global = global });
    }

    pub fn call(
        self: *FunctionBuilder,
        callee: ir.Callee,
        args: []const *Value,
        ret_ty: *const Type,
        cc: CallingConvention,
    ) !*Value {
        return self.callWithTail(callee, args, ret_ty, cc, false);
    }

    pub fn callWithTail(
        self: *FunctionBuilder,
        callee: ir.Callee,
        args: []const *Value,
        ret_ty: *const Type,
        cc: CallingConvention,
        tail: bool,
    ) !*Value {
        const extra: Extra = .{ .call = .{ .cc = cc, .callee = callee, .tail = tail } };
        if (callee == .indirect) {
            if (args.len == 0) return error.MissingCallee;
            return self.emit(.call, ret_ty, args, .{}, extra);
        }
        return self.emit(.call, ret_ty, args, .{}, extra);
    }

    pub fn setNoGc(_: *FunctionBuilder, call_value: *Value) !void {
        switch (call_value.extra) {
            .call => |*info| info.nogc = true,
            else => return error.InvalidCall,
        }
    }

    pub fn stackSave(self: *FunctionBuilder) !*Value {
        const ptr_ty = try self.func.module.ctx.typePtr(0);
        return self.emit(.stack_save, ptr_ty, &.{}, .{}, .none);
    }

    // NOTE: the value the frame pointer holds in this function, or in the one it was inlined into.
    pub fn frameAddress(self: *FunctionBuilder) !*Value {
        const ptr_ty = try self.func.module.ctx.typePtr(0);
        return self.emit(.frame_address, ptr_ty, &.{}, .{}, .none);
    }

    pub fn stackRestore(self: *FunctionBuilder, saved: *Value) !*Value {
        const void_ty = try self.func.module.ctx.typeVoid();
        return self.emit(.stack_restore, void_ty, &.{saved}, .{}, .none);
    }

    pub fn prefetch(self: *FunctionBuilder, ptr: *Value, info: ir.PrefetchInfo) !*Value {
        const void_ty = try self.func.module.ctx.typeVoid();
        return self.emit(.prefetch, void_ty, &.{ptr}, .{}, .{ .prefetch = info });
    }

    pub fn inlineAsm(
        self: *FunctionBuilder,
        info: ir.AsmInfo,
        output_types: []const *const Type,
        inputs: []const *Value,
    ) !*Value {
        const ctx = self.func.module.ctx;
        const ty = switch (output_types.len) {
            0 => try ctx.typeVoid(),
            1 => output_types[0],
            else => try ctx.typeTuple(output_types),
        };
        return self.emit(.asm_, ty, inputs, .{}, .{ .asm_ = try info.dupe(ctx.alloc) });
    }

    pub fn vaStart(self: *FunctionBuilder, list: *Value) !*Value {
        const void_ty = try self.func.module.ctx.typeVoid();
        return self.emit(.va_start, void_ty, &.{list}, .{}, .none);
    }

    pub fn vaArg(self: *FunctionBuilder, ty: *const Type, list: *Value) !*Value {
        return self.emit(.va_arg, ty, &.{list}, .{}, .none);
    }

    pub fn callIndirect(
        self: *FunctionBuilder,
        callee: *Value,
        args: []const *Value,
        ret_ty: *const Type,
        cc: CallingConvention,
    ) !*Value {
        return self.callIndirectWithTail(callee, args, ret_ty, cc, false);
    }

    pub fn callIndirectWithTail(
        self: *FunctionBuilder,
        callee: *Value,
        args: []const *Value,
        ret_ty: *const Type,
        cc: CallingConvention,
        tail: bool,
    ) !*Value {
        const ops = try self.alloc.alloc(*Value, args.len + 1);
        ops[0] = callee;
        @memcpy(ops[1..], args);
        const extra: Extra = .{ .call = .{ .cc = cc, .callee = .indirect, .tail = tail } };
        return self.emit(.call, ret_ty, ops, .{}, extra);
    }

    pub fn ovfBinary(
        self: *FunctionBuilder,
        op: Op,
        lhs: *Value,
        rhs: *Value,
    ) !*Value {
        switch (op) {
            .add_ovf_s, .add_ovf_u, .sub_ovf_s, .sub_ovf_u, .mul_ovf_s, .mul_ovf_u => {},
            else => return error.InvalidType,
        }
        const i1_ty = try self.func.module.ctx.typeInt(1);
        const elems = [_]*const Type{ lhs.ty, i1_ty };
        const tuple_ty = try self.func.module.ctx.typeTuple(&elems);
        const ops = [_]*Value{ lhs, rhs };
        return self.emit(op, tuple_ty, &ops, .{}, .none);
    }

    pub fn trapBinary(
        self: *FunctionBuilder,
        op: Op,
        lhs: *Value,
        rhs: *Value,
        trap_code: u16,
    ) !*Value {
        switch (op) {
            .add_trap_s, .add_trap_u, .sub_trap_s, .sub_trap_u, .mul_trap_s, .mul_trap_u => {},
            else => return error.InvalidType,
        }
        const ops = [_]*Value{ lhs, rhs };
        const v = try self.emit(op, lhs.ty, &ops, .{}, .none);
        v.trap_code = trap_code;
        return v;
    }

    pub fn checkBounds(self: *FunctionBuilder, index: *Value, len: *Value, trap_code: u16) !*Value {
        const void_ty = try self.func.module.ctx.typeVoid();
        const ops = [_]*Value{ index, len };
        const v = try self.emit(.check_bounds, void_ty, &ops, .{}, .none);
        v.trap_code = trap_code;
        return v;
    }

    pub fn checkNull(self: *FunctionBuilder, ptr: *Value, trap_code: u16) !*Value {
        const void_ty = try self.func.module.ctx.typeVoid();
        const ops = [_]*Value{ptr};
        const v = try self.emit(.check_null, void_ty, &ops, .{}, .none);
        v.trap_code = trap_code;
        return v;
    }

    pub fn trap(self: *FunctionBuilder, trap_code: u16) !*Value {
        if (self.current.last) |last| {
            if (last.isTerminator()) return error.BlockTerminated;
        }
        const void_ty = try self.func.module.ctx.typeVoid();
        const term = try self.func.newValue(.trap, void_ty, &.{}, .{}, .none);
        term.trap_code = trap_code;
        term.source_loc = self.currentLoc();
        try self.func.appendInst(self.current, term);
        return term;
    }

    pub fn extract(self: *FunctionBuilder, source: *Value, index: u32) !*Value {
        if (source.ty.isTuple()) {
            if (index >= source.ty.elems.len) return error.InvalidIndex;
            const elem_ty = source.ty.elems[index];
            const ops = [_]*Value{source};
            return self.emit(.extract, elem_ty, &ops, .{}, .{ .extract_index = index });
        }
        if (source.ty.isVector()) {
            if (source.ty.scalable) return error.InvalidType;
            if (index >= source.ty.lanes) return error.InvalidIndex;
            const elem_ty = source.ty.elem orelse return error.InvalidType;
            const ops = [_]*Value{source};
            return self.emit(.extract, elem_ty, &ops, .{}, .{ .extract_index = index });
        }
        return error.InvalidType;
    }

    pub fn splat(self: *FunctionBuilder, x: *Value, vec_ty: *const Type) !*Value {
        if (!vec_ty.isVector() or vec_ty.scalable) return error.InvalidType;
        const elem_ty = vec_ty.elem orelse return error.InvalidType;
        if (!x.ty.eql(elem_ty)) return error.InvalidType;
        const ops = [_]*Value{x};
        return self.emit(.splat, vec_ty, &ops, .{}, .none);
    }

    pub fn insert(self: *FunctionBuilder, vec: *Value, x: *Value, lane: u32) !*Value {
        if (!vec.ty.isVector() or vec.ty.scalable) return error.InvalidType;
        const elem_ty = vec.ty.elem orelse return error.InvalidType;
        if (lane >= vec.ty.lanes) return error.InvalidIndex;
        if (!x.ty.eql(elem_ty)) return error.InvalidType;
        const ops = [_]*Value{ vec, x };
        return self.emit(.insert, vec.ty, &ops, .{}, .{ .insert_lane = lane });
    }

    pub fn vectorOp(
        self: *FunctionBuilder,
        op: ir.VectorOp,
        imm: u8,
        x: *Value,
        y: ?*Value,
        result_ty: *const Type,
    ) !*Value {
        try vector_op.verify(op, imm, result_ty, x.ty, if (y) |second| second.ty else null);
        const ops = [_]*Value{ x, y orelse x };
        const extra: ir.Extra = .{ .vector = .{ .op = op, .imm = imm } };
        return self.emit(.vector_op, result_ty, ops[0..op.operandCount()], .{}, extra);
    }

    pub fn shuffle(
        self: *FunctionBuilder,
        lhs: *Value,
        rhs: *Value,
        result_ty: *const Type,
        mask: []const u32,
    ) !*Value {
        if (!lhs.ty.isVector() or lhs.ty.scalable) return error.InvalidType;
        if (!rhs.ty.eql(lhs.ty)) return error.InvalidType;
        if (!result_ty.isVector() or result_ty.scalable) return error.InvalidType;
        const source_elem = lhs.ty.elem orelse return error.InvalidType;
        const result_elem = result_ty.elem orelse return error.InvalidType;
        if (!source_elem.eql(result_elem)) return error.InvalidType;
        if (mask.len != result_ty.lanes) return error.InvalidIndex;
        const source_lanes = @as(u64, lhs.ty.lanes) * 2;
        for (mask) |lane| {
            if (lane >= source_lanes) return error.InvalidIndex;
        }
        const stored = try self.alloc.dupe(u32, mask);
        const ops = [_]*Value{ lhs, rhs };
        return self.emit(.shuffle, result_ty, &ops, .{}, .{ .shuffle = stored });
    }

    pub fn markSecret(self: *FunctionBuilder, v: *Value) void {
        _ = self;
        v.secret = true;
    }

    pub fn setFrameState(self: *FunctionBuilder, v: *Value, values: []const *Value) !void {
        if (values.len == 0) {
            v.frame_state = &.{};
            return;
        }
        const owned = try self.alloc.dupe(*Value, values);
        v.frame_state = owned;
    }

    pub fn br(self: *FunctionBuilder, target: *Block) !*Value {
        return self.brArgs(target, &.{});
    }

    pub fn brArgs(self: *FunctionBuilder, target: *Block, args: []const *Value) !*Value {
        if (self.current.last) |last| {
            if (last.isTerminator()) return error.BlockTerminated;
        }
        if (args.len > target.params.items.len) return error.TooManyBlockArgs;

        const edge_args = try self.func.initEdgeArgs(target);
        for (args, 0..) |arg, i| edge_args[i] = arg;

        const v = try self.func.newValue(.br, try self.func.module.ctx.typeVoid(), &.{}, .{}, .{ .br = .{ .block = target, .args = edge_args } });
        v.source_loc = self.currentLoc();
        try self.func.appendInst(self.current, v);
        try self.func.addPred(target, self.current, .br);
        return v;
    }

    pub fn brif(self: *FunctionBuilder, cond: *Value, then_block: *Block, else_block: *Block) !*Value {
        return self.brifArgs(cond, then_block, &.{}, else_block, &.{});
    }

    pub fn brifArgs(
        self: *FunctionBuilder,
        cond: *Value,
        then_block: *Block,
        then_args: []const *Value,
        else_block: *Block,
        else_args: []const *Value,
    ) !*Value {
        if (self.current.last) |last| {
            if (last.isTerminator()) return error.BlockTerminated;
        }
        if (then_args.len > then_block.params.items.len) return error.TooManyBlockArgs;
        if (else_args.len > else_block.params.items.len) return error.TooManyBlockArgs;

        const then_edge_args = try self.func.initEdgeArgs(then_block);
        for (then_args, 0..) |arg, i| then_edge_args[i] = arg;
        const else_edge_args = try self.func.initEdgeArgs(else_block);
        for (else_args, 0..) |arg, i| else_edge_args[i] = arg;

        const ops = [_]*Value{cond};
        const v = try self.func.newValue(
            .brif,
            try self.func.module.ctx.typeVoid(),
            &ops,
            .{},
            .{ .brif = .{
                .then_edge = .{ .block = then_block, .args = then_edge_args },
                .else_edge = .{ .block = else_block, .args = else_edge_args },
            } },
        );
        v.source_loc = self.currentLoc();
        try self.func.appendInst(self.current, v);
        try self.func.addPred(then_block, self.current, .then_);
        try self.func.addPred(else_block, self.current, .else_);
        return v;
    }

    pub fn switchOn(
        self: *FunctionBuilder,
        selector: *Value,
        default_block: *Block,
        values: []const u64,
        targets: []const *Block,
    ) !*Value {
        if (self.current.last) |last| {
            if (last.isTerminator()) return error.BlockTerminated;
        }
        if (values.len != targets.len) return error.TooManyBlockArgs;

        const alloc = self.func.module.ctx.alloc;
        const cases = try alloc.alloc(ir.SwitchCase, values.len);
        for (cases, values, targets) |*case, number, target| {
            case.* = .{ .value = number, .edge = .{ .block = target, .args = try self.func.initEdgeArgs(target) } };
        }
        const default_args = try self.func.initEdgeArgs(default_block);

        const v = try self.func.newValue(.switch_, try self.func.module.ctx.typeVoid(), &.{selector}, .{}, .{
            .switch_ = .{ .default_edge = .{ .block = default_block, .args = default_args }, .cases = cases },
        });
        v.source_loc = self.currentLoc();
        try self.func.appendInst(self.current, v);

        var edges = v.edges();
        while (edges.next()) |edge| {
            try self.func.addPred(edge.block, self.current, v.edgeKind(edges.index - 1));
        }
        return v;
    }

    pub fn ret(self: *FunctionBuilder, value: ?*Value) !*Value {
        if (self.current.last) |last| {
            if (last.isTerminator()) return error.BlockTerminated;
        }
        const void_ty = try self.func.module.ctx.typeVoid();
        var ops: [1]*Value = undefined;
        var count: usize = 0;
        if (value) |v| {
            ops[0] = v;
            count = 1;
        }
        const term = try self.func.newValue(.ret, void_ty, ops[0..count], .{}, .none);
        term.source_loc = self.currentLoc();
        try self.func.appendInst(self.current, term);
        return term;
    }

    pub fn retMulti(self: *FunctionBuilder, values: []const *Value) !*Value {
        if (self.current.last) |last| {
            if (last.isTerminator()) return error.BlockTerminated;
        }
        const void_ty = try self.func.module.ctx.typeVoid();
        const term = try self.func.newValue(.ret, void_ty, values, .{}, .none);
        term.source_loc = self.currentLoc();
        try self.func.appendInst(self.current, term);
        return term;
    }

    pub fn unreachable_(self: *FunctionBuilder) !*Value {
        if (self.current.last) |last| {
            if (last.isTerminator()) return error.BlockTerminated;
        }
        const void_ty = try self.func.module.ctx.typeVoid();
        const term = try self.func.newValue(.unreachable_, void_ty, &.{}, .{}, .none);
        term.source_loc = self.currentLoc();
        try self.func.appendInst(self.current, term);
        return term;
    }
};
