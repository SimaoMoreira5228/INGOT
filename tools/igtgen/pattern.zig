const std = @import("std");
const ast = @import("ast.zig");
const operand_types = @import("operand.zig");

const Operand = operand_types.Operand;

pub const PatternError = error{
    UnknownPatternOp,
    UnknownPatternOperand,
    UnknownPatternField,
    InvalidPattern,
    OutOfMemory,
};

pub const PatKind = enum {
    op,
    leaf,
    int,
};

pub const PatternNode = struct {
    kind: PatKind,
    text: []const u8 = "",
    child_start: u16 = 0,
    child_count: u8 = 0,
    operand_index: u8 = 255,
    int_value: i64 = 0,
};

pub const PatternInfo = struct {
    inst_index: u16,
    root_node: u16,
};

pub const NodeList = std.ArrayList(PatternNode);
pub const ChildList = std.ArrayList(u16);

fn isValidPatternOp(name: []const u8) bool {
    const base = if (std.mem.indexOfScalar(u8, name, '.')) |dot| name[0..dot] else name;
    const known = [_][]const u8{
        "add",         "sub",         "mul",     "udiv",        "sdiv",    "urem",      "srem",
        "and",         "and_",        "or",      "or_",         "xor",     "shl",       "lshr",
        "ashr",        "fadd",        "fsub",    "fmul",        "fdiv",    "fneg",      "fabs",
        "icmp",        "fcmp",        "sext",    "zext",        "trunc",   "bitcast",   "sitofp",
        "uitofp",      "fptosi",      "fptoui",  "fpext",       "fptrunc", "select",    "freeze",
        "ptradd",      "load",        "store",   "call",        "param",   "const_int", "const",
        "const_float", "copy",        "alloca",  "global_addr", "br",      "brif",      "ret",
        "trap",        "unreachable", "extract", "splat",       "insert",  "shuffle",
    };
    for (known) |candidate| {
        if (std.mem.eql(u8, base, candidate)) return true;
    }
    return false;
}

fn compileNode(
    alloc: std.mem.Allocator,
    spec: *const ast.Spec,
    nodes: *NodeList,
    children: *ChildList,
    node: *const ast.PatNode,
    operands: []const Operand,
) PatternError!u16 {
    switch (node.*) {
        .int => |value| {
            const idx: u16 = @intCast(nodes.items.len);
            try nodes.append(alloc, .{
                .kind = .int,
                .int_value = value,
            });
            return idx;
        },
        .leaf => |leaf| {
            const idx = operand_types.findOperand(operands, if (std.mem.indexOfScalar(u8, leaf, '.')) |dot| leaf[0..dot] else leaf) orelse return error.UnknownPatternOperand;
            if (std.mem.indexOfScalar(u8, leaf, '.')) |dot| {
                const field_name = leaf[dot + 1 ..];
                const ty = operands[idx].ty;
                if (ty.kind != .mem) return error.UnknownPatternField;
                const addrmode = &spec.addrmodes[ty.addrmode_id];
                if (operand_types.addrmodeFieldIndex(addrmode, field_name) == null) return error.UnknownPatternField;
            }
            const node_idx: u16 = @intCast(nodes.items.len);
            try nodes.append(alloc, .{
                .kind = .leaf,
                .text = leaf,
                .operand_index = idx,
            });
            return node_idx;
        },
        .op => |op| {
            if (!isValidPatternOp(op.name)) return error.UnknownPatternOp;
            if (op.args.len > 8) return error.InvalidPattern;
            var child_indices: [8]u16 = undefined;
            for (op.args, 0..) |*arg, ai| {
                child_indices[ai] = try compileNode(alloc, spec, nodes, children, arg, operands);
            }
            const child_start: u16 = @intCast(children.items.len);
            for (child_indices[0..op.args.len]) |child_idx| {
                try children.append(alloc, child_idx);
            }
            const node_idx: u16 = @intCast(nodes.items.len);
            try nodes.append(alloc, .{
                .kind = .op,
                .text = op.name,
                .child_start = child_start,
                .child_count = @intCast(op.args.len),
            });
            return node_idx;
        },
    }
}

pub fn compilePattern(
    alloc: std.mem.Allocator,
    spec: *const ast.Spec,
    nodes: *NodeList,
    children: *ChildList,
    node: *const ast.PatNode,
    operands: []const Operand,
) PatternError!u16 {
    return compileNode(alloc, spec, nodes, children, node, operands);
}

pub fn validateExpr(node: *const ast.PatNode, operands: []const Operand) PatternError!void {
    switch (node.*) {
        .int => {},
        .leaf => |leaf| {
            if (operand_types.findOperand(operands, leaf) == null) return error.UnknownPatternOperand;
        },
        .op => |op| {
            if (!std.mem.eql(u8, op.name, "const")) {
                if (!isValidPatternOp(op.name)) return error.UnknownPatternOp;
            }
            for (op.args) |*arg| {
                try validateExpr(arg, operands);
            }
        },
    }
}
