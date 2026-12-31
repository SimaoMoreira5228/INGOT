const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const mir_config = @import("config.zig");
const mir_memory = @import("memory.zig");
const ops = @import("ops.zig");

pub const Role = union(enum) {
    normal,
    // NOTE: emitted as part of a later instruction.
    absorbed,
    // NOTE: reads the load at this index of the block straight from memory.
    reads: u32,
    // NOTE: a store that applies an operation to memory in place.
    updates: Update,
    tests: Test,
};

// NOTE: a compare with zero of the `and` at `mask`, which tests the byte `load` reads if there is one.
pub const Test = struct {
    mask: u32,
    load: ?u32 = null,
};

pub const Update = struct {
    operation: u32,
    // NOTE: null when the operation takes an immediate.
    source: ?mir.VReg,
};

const Address = struct {
    base: ?u16 = null,
    index: ?u16 = null,

    fn isWrittenBy(self: Address, ctx: anytype, inst: mir.Inst) !bool {
        const dst = inst.dst orelse return false;
        const location = try ctx.locationOf(dst);
        if (location != .gpr) return false;
        return location.gpr == self.base or location.gpr == self.index;
    }
};

fn accessBits(ty: mir.MirType) ?u16 {
    if (ty.isPointer()) return 64;
    if (ty.kind != .int) return null;
    return switch (ty.bits) {
        8, 16, 32, 64 => ty.bits,
        else => null,
    };
}

// NOTE: null when the address needs a scratch register, which the user of the load may want too.
pub fn addressOf(ctx: anytype, load: mir.Inst) !?Address {
    var address: Address = .{};
    if (load.baseOperand()) |base| {
        const location = try ctx.locationOf(base);
        if (location != .gpr) return null;
        address.base = location.gpr;
    }
    if (load.addr_index) |index| {
        const location = try ctx.locationOf(index);
        if (location != .gpr) return null;
        address.index = location.gpr;
    }
    return address;
}

fn keepsMemory(func: *const mir.Function, inst: mir.Inst) bool {
    if (inst.ty.isWide() or mir_config.clobbers(func, inst) != 0) return false;
    return switch (inst.op) {
        .const_int, .const_null, .add, .sub, .mul, .and_, .or_, .xor => true,
        .zext, .sext, .trunc, .bitcast, .mov, .freeze, .ptradd, .load => true,
        .global_addr => inst.isCheapToRebuild(),
        else => false,
    };
}

fn isUpdateOp(op: mir.Op) bool {
    return switch (op) {
        .add, .sub, .and_, .or_, .xor => true,
        else => false,
    };
}

fn isCommutative(op: mir.Op) bool {
    return switch (op) {
        .add, .mul, .and_, .or_, .xor => true,
        else => false,
    };
}

fn reads(inst: mir.Inst, vreg: mir.VReg) bool {
    if (inst.addr_index == vreg) return true;
    return std.mem.findScalar(mir.VReg, inst.operands, vreg) != null;
}

fn holdsInRegisterOrSlot(ctx: anytype, vreg: mir.VReg) !bool {
    const location = try ctx.locationOf(vreg);
    return location == .gpr or location == .slot;
}

fn canCompare(ctx: anytype, compare: mir.Inst, loaded: mir.VReg, bits: u16) !bool {
    if (compare.imm_operand == .rhs) return bits != 16 and compare.operands[0] == loaded;
    if (bits != 32 and bits != 64) return false;
    const lhs = compare.operands[0];
    const rhs = compare.operands[1];
    if (lhs == rhs) return false;
    const other = if (lhs == loaded) rhs else lhs;
    return holdsInRegisterOrSlot(ctx, other);
}

fn canOperate(ctx: anytype, user: mir.Inst, loaded: mir.VReg, bits: u16, address: Address) !bool {
    if (!isUpdateOp(user.op) and user.op != .mul) return false;
    if (user.imm_operand == .rhs or user.operands.len != 2 or accessBits(user.ty) != bits) return false;
    if (bits != 32 and bits != 64) return false;
    const lhs = user.operands[0];
    const rhs = user.operands[1];
    if (lhs == rhs) return false;
    if (lhs == loaded and !isCommutative(user.op)) return false;
    const other = if (lhs == loaded) rhs else lhs;
    if (!try holdsInRegisterOrSlot(ctx, other)) return false;
    return !try address.isWrittenBy(ctx, user);
}

fn sameAccess(load: mir.Inst, store: mir.Inst) bool {
    if (load.addr_alloca != store.addr_alloca or load.addr_index != store.addr_index) return false;
    if (load.addr_scale != store.addr_scale or load.addr_disp != store.addr_disp) return false;
    if (load.baseOperand() != store.baseOperand()) return false;
    if (load.extra != .symbol) return true;
    return store.extra == .symbol and std.mem.eql(u8, load.extra.symbol, store.extra.symbol);
}

// NOTE: the store that writes the result of `operation` back where its operand was loaded from.
fn updatingStore(
    ctx: anytype,
    insts: []const mir.Inst,
    operation: u32,
    load: mir.Inst,
    address: Address,
) !?struct { u32, ?mir.VReg } {
    const user = insts[operation];
    const loaded = load.dst.?;
    const bits = accessBits(ctx.func.vregs[loaded].ty).?;
    if (!isUpdateOp(user.op) or accessBits(user.ty) != bits or (bits != 32 and bits != 64)) return null;

    const result = user.dst orelse return null;
    if (ctx.use_counts[result] != 1) return null;

    var source: ?mir.VReg = null;
    if (user.imm_operand != .rhs) {
        const lhs = user.operands[0];
        const rhs = user.operands[1];
        if (lhs == rhs or (rhs == loaded and !isCommutative(user.op))) return null;
        source = if (lhs == loaded) rhs else lhs;
        if (try ctx.locationOf(source.?) != .gpr) return null;
    }

    for (insts[operation + 1 ..], operation + 1..) |inst, position| {
        if (inst.isCheapToRebuild()) {
            if (try address.isWrittenBy(ctx, inst)) return null;
            if (source) |vreg| {
                const written = try ctx.locationOf(inst.dst.?);
                if (std.meta.eql(written, try ctx.locationOf(vreg))) return null;
            }
            continue;
        }
        if (inst.op != .store or !sameAccess(load, inst)) return null;
        if (inst.storedValue() != result) return null;
        return .{ @intCast(position), source };
    }
    return null;
}

fn absorb(ctx: anytype, insts: []const mir.Inst, roles: []Role, index: u32, limit: usize) !void {
    const load = insts[index];
    const loaded = load.dst orelse return;
    const bits = accessBits(ctx.func.vregs[loaded].ty) orelse return;
    if (ctx.use_counts[loaded] != 1) return;
    const address = try addressOf(ctx, load) orelse return;

    for (insts[index + 1 .. limit], index + 1..) |inst, position| {
        if (!reads(inst, loaded)) {
            if (!keepsMemory(ctx.func, inst) or roles[position] != .normal) return;
            if (try address.isWrittenBy(ctx, inst)) return;
            continue;
        }
        if (roles[position] != .normal or inst.addr_index == loaded) return;
        if (inst.op == .icmp) {
            if (!try canCompare(ctx, inst, loaded, bits)) return;
        } else if (try updatingStore(ctx, insts, @intCast(position), load, address)) |store| {
            roles[index] = .absorbed;
            roles[position] = .absorbed;
            roles[store[0]] = .{ .updates = .{ .operation = @intCast(position), .source = store[1] } };
            return;
        } else if (!try canOperate(ctx, inst, loaded, bits, address)) {
            return;
        }
        roles[index] = .absorbed;
        roles[position] = .{ .reads = index };
        return;
    }
}

// NOTE: `limit` excludes the instructions another emitter writes as one, such as a jump table.
pub fn plan(ctx: anytype, insts: []const mir.Inst, limit: usize) ![]Role {
    const roles = try ctx.arena.alloc(Role, insts.len);
    @memset(roles, .normal);
    if (ctx.func.gc_strategy != null) return roles;
    for (insts[0..limit], 0..) |inst, index| {
        if (inst.op == .load and roles[index] == .normal) try absorb(ctx, insts, roles, @intCast(index), limit);
    }
    return roles;
}

pub fn memoryOf(ctx: anytype, load: mir.Inst) !encode.AddrMode {
    return mir_memory.resolveAddress(ctx, load, load.baseOperand());
}

fn conditionOf(predicate: mir.CmpPred) !encode.Condition {
    return switch (predicate) {
        .eq => .e,
        .ne => .ne,
        .ult => .b,
        .ule => .be,
        .ugt => .a,
        .uge => .ae,
        .slt => .l,
        .sle => .le,
        .sgt => .g,
        .sge => .ge,
        else => error.Unsupported,
    };
}

fn mirrored(condition: encode.Condition) encode.Condition {
    return switch (condition) {
        .b => .a,
        .a => .b,
        .be => .ae,
        .ae => .be,
        .l => .g,
        .g => .l,
        .le => .ge,
        .ge => .le,
        else => condition,
    };
}

pub fn emitCompare(ctx: anytype, compare: mir.Inst, load: mir.Inst) !encode.Condition {
    const condition = try conditionOf(compare.extra.cmp);
    const bits = accessBits(ctx.func.vregs[load.dst.?].ty).?;
    const memory = try memoryOf(ctx, load);

    if (compare.imm_operand == .rhs) {
        const imm = ops.imm32Of(compare.imm);
        const short = std.math.cast(i8, imm) != null;
        switch (bits) {
            8 => try encode.encode_CMP8mi(ctx.enc, memory, @as(i8, @truncate(imm))),
            32 => if (short)
                try encode.encode_CMP32mi8(ctx.enc, memory, imm)
            else
                try encode.encode_CMP32mi(ctx.enc, memory, imm),
            64 => if (short)
                try encode.encode_CMP64mi8(ctx.enc, memory, imm)
            else
                try encode.encode_CMP64mi(ctx.enc, memory, imm),
            else => return error.Unsupported,
        }
        const trailing: u8 = if (bits == 8 or short) 1 else 4;
        try mir_memory.relocateAddress(ctx, load, trailing);
        return condition;
    }

    const loaded_first = compare.operands[0] == load.dst.?;
    const other = compare.operands[if (loaded_first) 1 else 0];
    const reg = (try ctx.gprLocation(other)) orelse .rax;
    if (try ctx.gprLocation(other) == null) try ctx.loadRaw(other, .rax);
    if (bits == 32) {
        try encode.encode_CMP32rm(ctx.enc, reg, memory);
    } else {
        try encode.encode_CMP64rm(ctx.enc, reg, memory);
    }
    try mir_memory.relocateAddress(ctx, load, 0);
    return if (loaded_first) mirrored(condition) else condition;
}

pub fn emitOperation(ctx: anytype, user: mir.Inst, load: mir.Inst) !void {
    const dst = user.dst orelse return error.MissingSlot;
    const other = user.operands[if (user.operands[0] == load.dst.?) 1 else 0];
    const held = try ctx.gprLocation(dst);
    const out = held orelse .rax;
    const memory = try memoryOf(ctx, load);
    if (try ctx.gprLocation(other) != out) try ctx.loadRaw(other, out);

    const wide = user.ty.bits != 32;
    switch (user.op) {
        .add => if (wide) try encode.encode_ADD64rm(ctx.enc, out, memory) else try encode.encode_ADD32rm(ctx.enc, out, memory),
        .sub => if (wide) try encode.encode_SUB64rm(ctx.enc, out, memory) else try encode.encode_SUB32rm(ctx.enc, out, memory),
        .and_ => if (wide) try encode.encode_AND64rm(ctx.enc, out, memory) else try encode.encode_AND32rm(ctx.enc, out, memory),
        .or_ => if (wide) try encode.encode_OR64rm(ctx.enc, out, memory) else try encode.encode_OR32rm(ctx.enc, out, memory),
        .xor => if (wide) try encode.encode_XOR64rm(ctx.enc, out, memory) else try encode.encode_XOR32rm(ctx.enc, out, memory),
        .mul => if (wide) try encode.encode_IMUL64rm(ctx.enc, out, memory) else try encode.encode_IMUL32rm(ctx.enc, out, memory),
        else => return error.Unsupported,
    }
    try mir_memory.relocateAddress(ctx, load, 0);
    if (held == null) try ctx.storeRaw(dst, .rax);
}

pub fn emitUpdate(ctx: anytype, store: mir.Inst, operation: mir.Inst, source_vreg: ?mir.VReg) !void {
    const memory = try memoryOf(ctx, store);
    const wide = operation.ty.bits != 32;

    if (operation.imm_operand == .rhs) {
        const imm = ops.imm32Of(operation.imm);
        const short = std.math.cast(i8, imm) != null;
        switch (operation.op) {
            inline .add, .sub, .and_, .or_, .xor => |op| {
                const name = switch (op) {
                    .add => "ADD",
                    .sub => "SUB",
                    .and_ => "AND",
                    .or_ => "OR",
                    else => "XOR",
                };
                if (wide) {
                    if (short) {
                        try @field(encode, "encode_" ++ name ++ "64mi8")(ctx.enc, memory, imm);
                    } else {
                        try @field(encode, "encode_" ++ name ++ "64mi")(ctx.enc, memory, imm);
                    }
                } else if (short) {
                    try @field(encode, "encode_" ++ name ++ "32mi8")(ctx.enc, memory, imm);
                } else {
                    try @field(encode, "encode_" ++ name ++ "32mi")(ctx.enc, memory, imm);
                }
            },
            else => return error.Unsupported,
        }
        const trailing: u8 = if (short) 1 else 4;
        return mir_memory.relocateAddress(ctx, store, trailing);
    }

    const source = (try ctx.gprLocation(source_vreg.?)) orelse return error.MissingSlot;
    switch (operation.op) {
        .add => if (wide) try encode.encode_ADD64mr(ctx.enc, source, memory) else try encode.encode_ADD32mr(ctx.enc, source, memory),
        .sub => if (wide) try encode.encode_SUB64mr(ctx.enc, source, memory) else try encode.encode_SUB32mr(ctx.enc, source, memory),
        .and_ => if (wide) try encode.encode_AND64mr(ctx.enc, source, memory) else try encode.encode_AND32mr(ctx.enc, source, memory),
        .or_ => if (wide) try encode.encode_OR64mr(ctx.enc, source, memory) else try encode.encode_OR32mr(ctx.enc, source, memory),
        .xor => if (wide) try encode.encode_XOR64mr(ctx.enc, source, memory) else try encode.encode_XOR32mr(ctx.enc, source, memory),
        else => return error.Unsupported,
    }
    try mir_memory.relocateAddress(ctx, store, 0);
}
