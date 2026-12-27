const std = @import("std");
const ir = @import("../ir/mod.zig");

const Value = ir.Value;
const Function = ir.Function;
const Error = std.mem.Allocator.Error;

pub const Rule = enum {
    branch,
    address,
    division,
    trap,
    argument,

    pub fn message(self: Rule) []const u8 {
        return switch (self) {
            .branch => "a secret value decides a branch",
            .address => "a secret value is used as an address, a length or a call target",
            .division => "a secret value is divided or is a divisor",
            .trap => "a secret value decides a trap",
            .argument => "a secret value is passed to a parameter that is not secret",
        };
    }
};

pub const Violation = struct {
    function: *const Function,
    rule: Rule,
    loc: ?ir.SourceLoc,
};

// NOTE: secrecy follows operands, block arguments, returns and the contents of `alloca`s. It is lost
// through any other memory, so a front end marks the loads that read a secret back.
const Taint = struct {
    gpa: std.mem.Allocator,
    module: *const ir.Module,
    values: std.AutoHashMapUnmanaged(*const Value, void) = .empty,
    buffers: std.AutoHashMapUnmanaged(*const Value, void) = .empty,
    returns: std.AutoHashMapUnmanaged(*const Function, void) = .empty,
    changed: bool = false,

    fn deinit(self: *Taint) void {
        self.values.deinit(self.gpa);
        self.buffers.deinit(self.gpa);
        self.returns.deinit(self.gpa);
    }

    fn is(self: *const Taint, value: *const Value) bool {
        return value.secret or self.values.contains(value);
    }

    fn mark(self: *Taint, set: anytype, key: anytype) Error!void {
        const entry = try set.getOrPut(self.gpa, key);
        if (!entry.found_existing) self.changed = true;
    }

    fn follow(self: *Taint, edge: ir.Edge) Error!void {
        for (edge.args, 0..) |argument, index| {
            const value = argument orelse continue;
            if (index < edge.block.params.items.len and self.is(value)) {
                try self.mark(&self.values, edge.block.params.items[index]);
            }
        }
    }

    fn visit(self: *Taint, func: *const Function, v: *Value) Error!void {
        var tainted = false;
        for (v.operands) |operand| tainted = tainted or self.is(operand);

        switch (v.op) {
            .store, .atomic_store, .atomic_rmw, .atomic_cmpxchg => {
                for (v.operands[1..]) |stored| {
                    if (!self.is(stored)) continue;
                    if (localBuffer(v.operands[0])) |buffer| try self.mark(&self.buffers, buffer);
                }
            },
            .load => {
                if (localBuffer(v.operands[0])) |buffer| tainted = tainted or self.buffers.contains(buffer);
            },
            .call => switch (v.extra.call.callee) {
                .function => |callee| tainted = self.returns.contains(callee),
                .symbol => |name| if (isMemoryCopy(name)) {
                    const source = localBuffer(v.operands[1]);
                    if (source != null and self.buffers.contains(source.?)) {
                        if (localBuffer(v.operands[0])) |target| try self.mark(&self.buffers, target);
                    }
                },
                .indirect => {},
            },
            .ret => if (tainted) try self.mark(&self.returns, func),
            else => {},
        }

        switch (v.extra) {
            .br => |edge| try self.follow(edge),
            .brif => |info| {
                try self.follow(info.then_edge);
                try self.follow(info.else_edge);
            },
            .switch_ => |info| {
                try self.follow(info.default_edge);
                for (info.cases) |case| try self.follow(case.edge);
            },
            else => {},
        }

        if (tainted and !v.ty.isVoid()) try self.mark(&self.values, v);
    }

    fn breaks(self: *const Taint, v: *const Value) ?Rule {
        switch (v.op) {
            .brif, .switch_ => if (self.is(v.operands[0])) return .branch,
            .load, .store, .atomic_load, .atomic_store, .atomic_rmw, .atomic_cmpxchg, .prefetch => {
                if (self.is(v.operands[0])) return .address;
            },
            .alloca => if (self.anyOperand(v)) return .address,
            .udiv, .sdiv, .urem, .srem, .udiv_safe, .sdiv_safe, .urem_safe, .srem_safe, .fdiv => {
                if (self.anyOperand(v)) return .division;
            },
            .check_bounds, .check_null => if (self.anyOperand(v)) return .trap,
            .add_trap_s, .add_trap_u, .sub_trap_s, .sub_trap_u, .mul_trap_s, .mul_trap_u => {
                if (self.anyOperand(v)) return .trap;
            },
            .call => return self.brokenCall(v),
            else => {},
        }
        return null;
    }

    fn brokenFunctionCall(self: *const Taint, v: *const Value, callee: *const Function) ?Rule {
        for (v.operands, 0..) |argument, index| {
            const declared = index < callee.params.items.len and callee.params.items[index].secret;
            if (self.is(argument) and !declared) return .argument;
        }
        return null;
    }

    fn brokenCall(self: *const Taint, v: *const Value) ?Rule {
        switch (v.extra.call.callee) {
            .indirect => {
                if (self.is(v.operands[0])) return .address;
                for (v.operands[1..]) |argument| {
                    if (self.is(argument)) return .argument;
                }
            },
            .function => |callee| return self.brokenFunctionCall(v, callee),
            .symbol => |name| {
                // NOTE: filling memory with a secret byte takes the same time whatever the byte is.
                if (std.mem.eql(u8, name, "memset") and v.operands.len == 3) {
                    return if (self.is(v.operands[0]) or self.is(v.operands[2])) .address else null;
                }
                if (isMemoryCopy(name)) return if (self.anyOperand(v)) .address else null;
                for (self.module.functions.items) |callee| {
                    if (std.mem.eql(u8, callee.name, name)) return self.brokenFunctionCall(v, callee);
                }
                if (self.anyOperand(v)) return .argument;
            },
        }
        return null;
    }

    fn anyOperand(self: *const Taint, v: *const Value) bool {
        for (v.operands) |operand| {
            if (self.is(operand)) return true;
        }
        return false;
    }
};

fn isMemoryCopy(name: []const u8) bool {
    return std.mem.eql(u8, name, "memcpy") or std.mem.eql(u8, name, "memmove");
}

fn localBuffer(pointer: *Value) ?*const Value {
    var current = pointer;
    while (current.op == .ptradd) current = current.operands[0];
    return if (current.op == .alloca) current else null;
}

fn hasSecrets(module: *const ir.Module) bool {
    for (module.functions.items) |func| {
        for (func.values.items) |value| {
            if (value.secret) return true;
        }
    }
    return false;
}

pub fn check(gpa: std.mem.Allocator, module: *const ir.Module, out: *std.ArrayList(Violation)) Error!void {
    if (!hasSecrets(module)) return;

    var taint = Taint{ .gpa = gpa, .module = module };
    defer taint.deinit();

    taint.changed = true;
    while (taint.changed) {
        taint.changed = false;
        for (module.functions.items) |func| {
            for (func.blocks.items) |block| {
                var current = block.first;
                while (current) |v| : (current = v.next) try taint.visit(func, v);
            }
        }
    }

    for (module.functions.items) |func| {
        for (func.blocks.items) |block| {
            var current = block.first;
            while (current) |v| : (current = v.next) {
                const rule = taint.breaks(v) orelse continue;
                try out.append(gpa, .{ .function = func, .rule = rule, .loc = v.source_loc });
            }
        }
    }
}

pub fn enforce(gpa: std.mem.Allocator, module: *const ir.Module) (Error || error{SecretLeak})!void {
    var violations: std.ArrayList(Violation) = .empty;
    defer violations.deinit(gpa);
    try check(gpa, module, &violations);
    if (violations.items.len != 0) return error.SecretLeak;
}
