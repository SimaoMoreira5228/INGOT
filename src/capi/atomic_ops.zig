const ir = @import("../ir/mod.zig");
const convert = @import("convert.zig");

const Builder = @import("mod.zig").Builder;
const Value = ir.Value;
const Type = ir.Type;

pub const Ordering = enum(c_int) {
    relaxed = 0,
    acquire = 1,
    release = 2,
    acq_rel = 3,
    seq_cst = 4,
    _,

    fn toIr(self: Ordering) ?ir.MemoryOrdering {
        return switch (self) {
            .relaxed => .relaxed,
            .acquire => .acquire,
            .release => .release,
            .acq_rel => .acq_rel,
            .seq_cst => .seq_cst,
            _ => null,
        };
    }
};

pub const RmwOp = enum(c_int) {
    xchg = 0,
    add = 1,
    sub = 2,
    and_ = 3,
    or_ = 4,
    xor = 5,
    _,

    fn toIr(self: RmwOp) ?ir.AtomicRmwOp {
        return switch (self) {
            .xchg => .xchg,
            .add => .add,
            .sub => .sub,
            .and_ => .and_,
            .or_ => .or_,
            .xor => .xor,
            _ => null,
        };
    }
};

fn accessInfo(ty: *const Type, ordering: Ordering, alignment: u32) ?ir.AtomicInfo {
    return .{
        .ordering = ordering.toIr() orelse return null,
        .memory = .{ .alignment = if (alignment == 0) convert.naturalAlign(ty) else alignment },
    };
}

pub export fn ig_atomic_load(
    builder: ?*Builder,
    ty: ?*const Type,
    ptr: ?*Value,
    ordering: Ordering,
    alignment: u32,
) ?*Value {
    const b = builder orelse return null;
    const t = ty orelse return null;
    const p = ptr orelse return null;
    const info = accessInfo(t, ordering, alignment) orelse return null;
    return b.fb.atomicLoad(t, p, info) catch null;
}

pub export fn ig_atomic_store(
    builder: ?*Builder,
    ptr: ?*Value,
    value: ?*Value,
    ordering: Ordering,
    alignment: u32,
) ?*Value {
    const b = builder orelse return null;
    const p = ptr orelse return null;
    const v = value orelse return null;
    const info = accessInfo(v.ty, ordering, alignment) orelse return null;
    return b.fb.atomicStore(p, v, info) catch null;
}

pub export fn ig_atomic_rmw(
    builder: ?*Builder,
    op: RmwOp,
    ptr: ?*Value,
    value: ?*Value,
    ordering: Ordering,
    alignment: u32,
) ?*Value {
    const b = builder orelse return null;
    const p = ptr orelse return null;
    const v = value orelse return null;
    var info = accessInfo(v.ty, ordering, alignment) orelse return null;
    info.rmw_op = op.toIr() orelse return null;
    return b.fb.atomicRmw(p, v, info) catch null;
}

pub export fn ig_atomic_cmpxchg(
    builder: ?*Builder,
    ptr: ?*Value,
    expected: ?*Value,
    desired: ?*Value,
    ordering: Ordering,
    failure_ordering: Ordering,
    alignment: u32,
) ?*Value {
    const b = builder orelse return null;
    const p = ptr orelse return null;
    const old = expected orelse return null;
    const new = desired orelse return null;
    var info = accessInfo(old.ty, ordering, alignment) orelse return null;
    info.failure_ordering = failure_ordering.toIr() orelse return null;
    return b.fb.atomicCmpxchg(p, old, new, info) catch null;
}

pub export fn ig_fence(builder: ?*Builder, ordering: Ordering) ?*Value {
    const b = builder orelse return null;
    return b.fb.fence(ordering.toIr() orelse return null) catch null;
}
