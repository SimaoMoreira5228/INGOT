const std = @import("std");
const ast = @import("ast.zig");

pub const AnalyzeError = error{
    InvalidRule,
    DuplicateVariable,
    UnknownVariable,
    TypeConflict,
    UnsupportedGuard,
    OutOfMemory,
};

pub const Role = enum {
    data,
    one,
};

pub const Kind = enum {
    unconstrained,
    int,
    float,
};

pub const Shape = struct {
    kind: Kind = .unconstrained,
    role: Role = .data,
};

pub const Domain = enum {
    int,
    float,
    poly,
};

pub const VarInfo = struct {
    name: []const u8,
    slot: u8,
    shape: Shape,
};

pub const Analysis = struct {
    value_vars: []VarInfo,
    const_vars: []VarInfo,
    domain: Domain,
    root_role: Role,

    pub fn findValue(self: *const Analysis, name: []const u8) ?*const VarInfo {
        for (self.value_vars) |*info| {
            if (std.mem.eql(u8, info.name, name)) return info;
        }
        return null;
    }

    pub fn findConst(self: *const Analysis, name: []const u8) ?*const VarInfo {
        for (self.const_vars) |*info| {
            if (std.mem.eql(u8, info.name, name)) return info;
        }
        return null;
    }
};

const Checker = struct {
    alloc: std.mem.Allocator,
    values: std.ArrayList(VarInfo) = .empty,
    consts: std.ArrayList(VarInfo) = .empty,

    fn findValueMut(self: *Checker, name: []const u8) ?*VarInfo {
        for (self.values.items) |*info| {
            if (std.mem.eql(u8, info.name, name)) return info;
        }
        return null;
    }

    fn findConstMut(self: *Checker, name: []const u8) ?*VarInfo {
        for (self.consts.items) |*info| {
            if (std.mem.eql(u8, info.name, name)) return info;
        }
        return null;
    }

    fn bindValue(self: *Checker, name: []const u8, expected: ?Shape, allow_new: bool) AnalyzeError!Shape {
        if (self.findConstMut(name) != null) return error.DuplicateVariable;
        if (self.findValueMut(name)) |info| {
            if (self.findConstMut(name) != null) return error.DuplicateVariable;
            if (expected) |e| try unify(&info.shape, e);
            return info.shape;
        }
        if (!allow_new) return error.UnknownVariable;
        const shape: Shape = expected orelse .{ .role = .data };
        if (self.values.items.len >= 255) return error.InvalidRule;
        try self.values.append(self.alloc, .{
            .name = name,
            .slot = @intCast(self.values.items.len),
            .shape = shape,
        });
        return shape;
    }

    fn bindConst(self: *Checker, name: []const u8, expected: ?Shape, allow_new: bool) AnalyzeError!Shape {
        if (self.findValueMut(name) != null) return error.DuplicateVariable;
        if (self.findConstMut(name)) |info| {
            if (expected) |e| try unify(&info.shape, e);
            try unify(&info.shape, .{ .kind = .int, .role = info.shape.role });
            return info.shape;
        }
        if (!allow_new) return error.UnknownVariable;
        const base: Shape = expected orelse return error.InvalidRule;
        var shape = base;
        try unify(&shape, .{ .kind = .int, .role = base.role });
        if (self.consts.items.len >= 255) return error.InvalidRule;
        try self.consts.append(self.alloc, .{
            .name = name,
            .slot = @intCast(self.consts.items.len),
            .shape = shape,
        });
        return shape;
    }

    fn checkNode(self: *Checker, node: *const ast.Node, expected: ?Shape, allow_new: bool) AnalyzeError!Shape {
        switch (node.*) {
            .var_ => |name| return self.bindValue(name, expected, allow_new),
            .const_var => |name| return self.bindConst(name, expected, allow_new),
            .const_lit => {
                const base = expected orelse return error.InvalidRule;
                var shape = base;
                try unify(&shape, .{ .kind = .int, .role = base.role });
                return shape;
            },
            .operation => |op| {
                var result: Shape = undefined;
                if (op.op.isIntBinary()) {
                    result = .{ .kind = .int, .role = .data };
                    const operand_shape = Shape{ .kind = .int, .role = .data };
                    for (op.operands) |*operand| {
                        _ = try self.checkNode(operand, operand_shape, allow_new);
                    }
                } else if (op.op.isFloatBinary()) {
                    result = .{ .kind = .float, .role = .data };
                    const operand_shape = Shape{ .kind = .float, .role = .data };
                    for (op.operands) |*operand| {
                        _ = try self.checkNode(operand, operand_shape, allow_new);
                    }
                } else if (op.op.isFloatUnary()) {
                    result = .{ .kind = .float, .role = .data };
                    const operand_shape = Shape{ .kind = .float, .role = .data };
                    _ = try self.checkNode(&op.operands[0], operand_shape, allow_new);
                } else if (op.op.isIcmp()) {
                    result = .{ .kind = .int, .role = .one };
                    const operand_shape = Shape{ .kind = .int, .role = .data };
                    for (op.operands) |*operand| {
                        _ = try self.checkNode(operand, operand_shape, allow_new);
                    }
                } else if (op.op.isSelect()) {
                    _ = try self.checkNode(&op.operands[0], .{ .kind = .int, .role = .one }, allow_new);
                    const seeded = expected orelse Shape{ .role = .data };
                    const first = try self.checkNode(&op.operands[1], seeded, allow_new);
                    var merged = first;
                    if (expected) |e| try unify(&merged, e);
                    const second = try self.checkNode(&op.operands[2], merged, allow_new);
                    try unify(&merged, second);
                    result = merged;
                } else {
                    return error.InvalidRule;
                }
                if (expected) |e| try unify(&result, e);
                return result;
            },
        }
    }

    fn checkGuards(self: *Checker, guards: []const ast.Guard) AnalyzeError!Kind {
        var forced: Kind = .unconstrained;
        for (guards) |guard| {
            switch (guard) {
                .is_int => |name| {
                    const info = self.findValueMut(name) orelse return error.UnknownVariable;
                    try unify(&info.shape, .{ .kind = .int, .role = info.shape.role });
                    forced = try mergeKinds(forced, .int);
                },
                .is_float => |name| {
                    const info = self.findValueMut(name) orelse return error.UnknownVariable;
                    try unify(&info.shape, .{ .kind = .float, .role = .data });
                    forced = try mergeKinds(forced, .float);
                },
                .same_type => |st| {
                    const a = self.findValueMut(st.a) orelse return error.UnknownVariable;
                    const b = self.findValueMut(st.b) orelse return error.UnknownVariable;
                    if (a.shape.role == b.shape.role) {
                        try unify(&a.shape, b.shape);
                    }
                },
                .width => |w| {
                    _ = self.findValueMut(w.name) orelse return error.UnknownVariable;
                },
                .pow2 => |name| {
                    const info = self.findConstMut(name) orelse return error.UnknownVariable;
                    try unify(&info.shape, .{ .kind = .int, .role = info.shape.role });
                    forced = try mergeKinds(forced, .int);
                },
                .nonzero => |name| {
                    const info = self.findConstMut(name) orelse return error.UnknownVariable;
                    try unify(&info.shape, .{ .kind = .int, .role = info.shape.role });
                    forced = try mergeKinds(forced, .int);
                },
                .one => |name| {
                    const info = self.findConstMut(name) orelse return error.UnknownVariable;
                    try unify(&info.shape, .{ .kind = .int, .role = info.shape.role });
                    forced = try mergeKinds(forced, .int);
                },
            }
        }
        return forced;
    }
};

fn mergeKinds(a: Kind, b: Kind) AnalyzeError!Kind {
    if (a == .unconstrained) return b;
    if (b == .unconstrained) return a;
    if (a != b) return error.TypeConflict;
    return a;
}

fn unify(shape: *Shape, other: Shape) AnalyzeError!void {
    if (shape.role != other.role) return error.TypeConflict;
    shape.kind = try mergeKinds(shape.kind, other.kind);
}

pub fn analyze(alloc: std.mem.Allocator, rule: *const ast.Rule) AnalyzeError!Analysis {
    if (rule.lhs != .operation) return error.InvalidRule;

    var checker: Checker = .{ .alloc = alloc };
    var root_shape = try checker.checkNode(&rule.lhs, null, true);
    const rhs_shape = try checker.checkNode(&rule.rhs, root_shape, false);
    try unify(&root_shape, rhs_shape);

    const forced = try checker.checkGuards(rule.guards);

    var kind = try mergeKinds(root_shape.kind, forced);
    for (checker.values.items) |info| {
        kind = try mergeKinds(kind, info.shape.kind);
    }
    for (checker.consts.items) |info| {
        kind = try mergeKinds(kind, info.shape.kind);
    }

    const domain: Domain = switch (kind) {
        .int => .int,
        .float => .float,
        .unconstrained => .poly,
    };

    for (checker.values.items) |*info| {
        if (domain == .int) info.shape.kind = .int;
        if (domain == .float) info.shape.kind = .float;
    }
    for (checker.consts.items) |*info| {
        if (domain == .int) info.shape.kind = .int;
    }

    const values = try checker.values.toOwnedSlice(alloc);
    const consts = try checker.consts.toOwnedSlice(alloc);
    for (consts) |info| {
        for (values) |other| {
            if (std.mem.eql(u8, info.name, other.name)) return error.DuplicateVariable;
        }
    }

    return .{
        .value_vars = values,
        .const_vars = consts,
        .domain = domain,
        .root_role = root_shape.role,
    };
}
