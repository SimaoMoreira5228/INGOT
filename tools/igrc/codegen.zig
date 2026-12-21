const std = @import("std");
const ast = @import("ast.zig");
const analyze = @import("analyze.zig");

pub const GenError = error{
    OutOfMemory,
    InvalidRule,
};

const Codegen = struct {
    alloc: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    analysis: *const analyze.Analysis,
    rule_index: usize = 0,
    local_counter: usize = 0,

    fn print(self: *Codegen, comptime fmt: []const u8, args: anytype) GenError!void {
        try self.out.print(self.alloc, fmt, args);
    }

    fn fresh(self: *Codegen, prefix: []const u8) GenError![]const u8 {
        const name = try std.fmt.allocPrint(self.alloc, "{s}{d}", .{ prefix, self.local_counter });
        self.local_counter += 1;
        return name;
    }
};

pub fn generate(alloc: std.mem.Allocator, rules: []const ast.Rule, analyses: []const analyze.Analysis) GenError![]const u8 {
    var dummy: analyze.Analysis = .{
        .value_vars = &.{},
        .const_vars = &.{},
        .domain = .poly,
        .root_role = .data,
    };
    var gen: Codegen = .{ .alloc = alloc, .analysis = if (analyses.len != 0) &analyses[0] else &dummy };
    var max_values: usize = 1;
    var max_consts: usize = 1;
    for (analyses) |analysis| {
        max_values = @max(max_values, analysis.value_vars.len);
        max_consts = @max(max_consts, analysis.const_vars.len);
    }

    try emitPrelude(&gen, max_values, max_consts);
    var index: usize = 0;
    while (index < rules.len) : (index += 1) {
        gen.analysis = &analyses[index];
        gen.rule_index = index;
        gen.local_counter = 0;
        try emitMatcher(&gen, &rules[index]);
    }
    try emitDispatch(&gen, rules.len);
    try emitRules(&gen, rules, analyses);
    return gen.out.toOwnedSlice(alloc);
}

fn emitPrelude(gen: *Codegen, max_values: usize, max_consts: usize) GenError!void {
    try gen.print(
        \\const std = @import("std");
        \\
        \\pub const Flags = struct {{
        \\    nsw: bool = false,
        \\    nuw: bool = false,
        \\    exact: bool = false,
        \\    inbounds: bool = false,
        \\    nnan: bool = false,
        \\    ninf: bool = false,
        \\    nsz: bool = false,
        \\    reassoc: bool = false,
        \\    contract: bool = false,
        \\    arcp: bool = false,
        \\    volatile_: bool = false,
        \\}};
        \\
        \\pub const Bindings = struct {{
        \\
    , .{});
    try gen.print("    values: [{d}]?*anyopaque = .{{ ", .{max_values});
    for (0..max_values) |i| {
        if (i != 0) try gen.print(", ", .{});
        try gen.print("null", .{});
    }
    try gen.print(" }},\n", .{});
    try gen.print("    consts: [{d}]?*anyopaque = .{{ ", .{max_consts});
    for (0..max_consts) |i| {
        if (i != 0) try gen.print(", ", .{});
        try gen.print("null", .{});
    }
    try gen.print(" }},\n", .{});
    try gen.print(
        \\}};
        \\
        \\pub const OpTag = enum {{
        \\    add,
        \\    sub,
        \\    mul,
        \\    and_,
        \\    or_,
        \\    xor,
        \\    shl,
        \\    lshr,
        \\    ashr,
        \\    fadd,
        \\    fsub,
        \\    fmul,
        \\    fdiv,
        \\    fneg,
        \\    fabs,
        \\    select,
        \\    icmp_eq,
        \\    icmp_ne,
        \\    icmp_ult,
        \\    icmp_ule,
        \\    icmp_ugt,
        \\    icmp_uge,
        \\    icmp_slt,
        \\    icmp_sle,
        \\    icmp_sgt,
        \\    icmp_sge,
        \\}};
        \\
        \\pub const Rhs = union(enum) {{
        \\    value: u8,
        \\    const_lit: i128,
        \\    const_var: u8,
        \\    op: RhsOp,
        \\}};
        \\
        \\pub const RhsOp = struct {{
        \\    op: OpTag,
        \\    flags: Flags,
        \\    args: []const Rhs,
        \\}};
        \\
        \\pub const Rule = struct {{
        \\    name: []const u8,
        \\    rhs: Rhs,
        \\}};
        \\
        \\fn loadValue(comptime V: type, raw: ?*anyopaque) V {{
        \\    return @ptrCast(@alignCast(raw.?));
        \\}}
        \\
        \\fn bindValuePtr(raw: *anyopaque, slot: *?*anyopaque) bool {{
        \\    if (slot.* == null) {{
        \\        slot.* = raw;
        \\        return true;
        \\    }}
        \\    return slot.*.? == raw;
        \\}}
        \\
        \\fn intConstEquals(v: anytype, comptime lit: i128) bool {{
        \\    if (v.op != .const_int) return false;
        \\    const bytes = switch (v.extra) {{
        \\        .int_const => |b| b,
        \\        else => return false,
        \\    }};
        \\    if (bytes.len == 0) return false;
        \\    const raw: u128 = @bitCast(lit);
        \\    for (bytes, 0..) |byte, i| {{
        \\        const shift: u32 = @intCast(i * 8);
        \\        var expected: u8 = undefined;
        \\        if (shift < 128) {{
        \\            expected = @truncate(raw >> @intCast(shift));
        \\        }} else {{
        \\            expected = if (lit < 0) 0xff else 0;
        \\        }}
        \\        if (i + 1 == bytes.len) {{
        \\            const used: u32 = v.ty.bits % 8;
        \\            if (used != 0) {{
        \\                expected &= (@as(u8, 1) << @intCast(used)) - 1;
        \\            }}
        \\        }}
        \\        if (byte != expected) return false;
        \\    }}
        \\    return true;
        \\}}
        \\
        \\fn constBytes(v: anytype) ?[]const u8 {{
        \\    if (v.op != .const_int) return null;
        \\    return switch (v.extra) {{
        \\        .int_const => |b| b,
        \\        else => null,
        \\    }};
        \\}}
        \\
        \\fn constEqual(a: anytype, b: anytype) bool {{
        \\    const ab = constBytes(a) orelse return false;
        \\    const bb = constBytes(b) orelse return false;
        \\    return std.mem.eql(u8, ab, bb);
        \\}}
        \\
        \\fn constNonzero(v: anytype) bool {{
        \\    const bytes = constBytes(v) orelse return false;
        \\    for (bytes) |byte| {{
        \\        if (byte != 0) return true;
        \\    }}
        \\    return false;
        \\}}
        \\
        \\fn constPow2(v: anytype) bool {{
        \\    const bytes = constBytes(v) orelse return false;
        \\    var found = false;
        \\    for (bytes) |byte| {{
        \\        if (byte == 0) continue;
        \\        if ((byte & (byte - 1)) != 0) return false;
        \\        if (found) return false;
        \\        found = true;
        \\    }}
        \\    return found;
        \\}}
        \\
        \\
    , .{});
}

fn emitMatcher(gen: *Codegen, rule: *const ast.Rule) GenError!void {
    try gen.print("fn match_{d}(v: anytype, b: *Bindings) bool {{\n", .{gen.rule_index});
    switch (gen.analysis.domain) {
        .int => try gen.print("    if (!v.ty.isInt()) return false;\n", .{}),
        .float => try gen.print("    if (v.ty.kind != .float or (v.ty.bits != 16 and v.ty.bits != 32 and v.ty.bits != 64)) return false;\n", .{}),
        .poly => try gen.print("    if (!v.ty.isInt() and !(v.ty.kind == .float and (v.ty.bits == 16 or v.ty.bits == 32 or v.ty.bits == 64))) return false;\n", .{}),
    }
    const root = try gen.fresh("n");
    try gen.print("    const {s} = v;\n", .{root});
    try emitNodeMatch(gen, &rule.lhs, root);
    try emitGuards(gen, rule.guards);
    try gen.print("    return true;\n}}\n\n", .{});
}

fn emitNodeMatch(gen: *Codegen, node: *const ast.Node, name: []const u8) GenError!void {
    switch (node.*) {
        .var_ => |var_name| {
            const info = gen.analysis.findValue(var_name) orelse return error.InvalidRule;
            try gen.print("    if (!bindValuePtr(@ptrCast({s}), &b.values[{d}])) return false;\n", .{ name, info.slot });
        },
        .const_var => |var_name| {
            const info = gen.analysis.findConst(var_name) orelse return error.InvalidRule;
            try gen.print("    if ({s}.op != .const_int) return false;\n", .{name});
            try gen.print("    if (b.consts[{d}] == null) {{\n", .{info.slot});
            try gen.print("        b.consts[{d}] = @ptrCast({s});\n", .{ info.slot, name });
            try gen.print("    }} else {{\n", .{});
            const local = try gen.fresh("c");
            try gen.print("        const {s} = loadValue(@TypeOf(v), b.consts[{d}]);\n", .{ local, info.slot });
            try gen.print("        if (!constEqual({s}, {s})) return false;\n", .{ local, name });
            try gen.print("    }}\n", .{});
        },
        .const_lit => |lit| {
            try gen.print("    if (!intConstEquals({s}, {d})) return false;\n", .{ name, lit });
        },
        .operation => |op| {
            try emitOpMatch(gen, name, op.op);
            if (!op.flags.any) try emitFlagsMatch(gen, name, op.flags);
            try gen.print("    if ({s}.operands.len != {d}) return false;\n", .{ name, op.operands.len });
            for (op.operands, 0..) |*operand, index| {
                const child = try gen.fresh("n");
                try gen.print("    const {s} = {s}.operands[{d}];\n", .{ child, name, index });
                try emitNodeMatch(gen, operand, child);
            }
        },
    }
}

fn emitOpMatch(gen: *Codegen, name: []const u8, op: ast.Op) GenError!void {
    if (op.isIcmp()) {
        try gen.print("    if ({s}.op != .icmp) return false;\n", .{name});
        const pred = icmpPredName(op);
        try gen.print("    switch ({s}.extra) {{\n", .{name});
        try gen.print("        .cmp => |pred| if (pred != .{s}) return false,\n", .{pred});
        try gen.print("        else => return false,\n", .{});
        try gen.print("    }}\n", .{});
        return;
    }
    try gen.print("    if ({s}.op != .{s}) return false;\n", .{ name, opZigName(op) });
}

fn emitFlagsMatch(gen: *Codegen, name: []const u8, flags: ast.Flags) GenError!void {
    const fields = [_]struct { []const u8, bool }{
        .{ "nsw", flags.nsw },
        .{ "nuw", flags.nuw },
        .{ "exact", flags.exact },
        .{ "inbounds", flags.inbounds },
        .{ "nnan", flags.nnan },
        .{ "ninf", flags.ninf },
        .{ "nsz", flags.nsz },
        .{ "reassoc", flags.reassoc },
        .{ "contract", flags.contract },
        .{ "arcp", flags.arcp },
        .{ "volatile_", flags.volatile_ },
    };
    for (fields) |field| {
        if (field[1]) {
            try gen.print("    if (!{s}.flags.{s}) return false;\n", .{ name, field[0] });
        } else {
            try gen.print("    if ({s}.flags.{s}) return false;\n", .{ name, field[0] });
        }
    }
}

fn emitGuards(gen: *Codegen, guards: []const ast.Guard) GenError!void {
    for (guards) |guard| {
        switch (guard) {
            .is_int => |var_name| {
                const info = gen.analysis.findValue(var_name) orelse return error.InvalidRule;
                const local = try gen.fresh("g");
                try gen.print("    const {s} = loadValue(@TypeOf(v), b.values[{d}]);\n", .{ local, info.slot });
                try gen.print("    if (!{s}.ty.isInt()) return false;\n", .{local});
            },
            .is_float => |var_name| {
                const info = gen.analysis.findValue(var_name) orelse return error.InvalidRule;
                const local = try gen.fresh("g");
                try gen.print("    const {s} = loadValue(@TypeOf(v), b.values[{d}]);\n", .{ local, info.slot });
                try gen.print("    if ({s}.ty.kind != .float or ({s}.ty.bits != 16 and {s}.ty.bits != 32 and {s}.ty.bits != 64)) return false;\n", .{ local, local, local, local });
            },
            .same_type => |st| {
                const a = gen.analysis.findValue(st.a) orelse return error.InvalidRule;
                const b = gen.analysis.findValue(st.b) orelse return error.InvalidRule;
                const la = try gen.fresh("g");
                const lb = try gen.fresh("g");
                try gen.print("    const {s} = loadValue(@TypeOf(v), b.values[{d}]);\n", .{ la, a.slot });
                try gen.print("    const {s} = loadValue(@TypeOf(v), b.values[{d}]);\n", .{ lb, b.slot });
                try gen.print("    if (!{s}.ty.eql({s}.ty)) return false;\n", .{ la, lb });
            },
            .width => |w| {
                const info = gen.analysis.findValue(w.name) orelse return error.InvalidRule;
                const local = try gen.fresh("g");
                try gen.print("    const {s} = loadValue(@TypeOf(v), b.values[{d}]);\n", .{ local, info.slot });
                try gen.print("    if ({s}.ty.bits != {d}) return false;\n", .{ local, w.bits });
            },
            .pow2 => |var_name| {
                const info = gen.analysis.findConst(var_name) orelse return error.InvalidRule;
                const local = try gen.fresh("g");
                try gen.print("    const {s} = loadValue(@TypeOf(v), b.consts[{d}]);\n", .{ local, info.slot });
                try gen.print("    if (!constPow2({s})) return false;\n", .{local});
            },
            .nonzero => |var_name| {
                const info = gen.analysis.findConst(var_name) orelse return error.InvalidRule;
                const local = try gen.fresh("g");
                try gen.print("    const {s} = loadValue(@TypeOf(v), b.consts[{d}]);\n", .{ local, info.slot });
                try gen.print("    if (!constNonzero({s})) return false;\n", .{local});
            },
            .one => |var_name| {
                const info = gen.analysis.findConst(var_name) orelse return error.InvalidRule;
                const local = try gen.fresh("g");
                try gen.print("    const {s} = loadValue(@TypeOf(v), b.consts[{d}]);\n", .{ local, info.slot });
                try gen.print("    if (!intConstEquals({s}, 1)) return false;\n", .{local});
            },
        }
    }
}

fn emitDispatch(gen: *Codegen, count: usize) GenError!void {
    try gen.print("pub fn match(index: usize, v: anytype, b: *Bindings) bool {{\n", .{});
    try gen.print("    return switch (index) {{\n", .{});
    for (0..count) |index| {
        try gen.print("        {d} => match_{d}(v, b),\n", .{ index, index });
    }
    try gen.print("        else => false,\n", .{});
    try gen.print("    }};\n", .{});
    try gen.print("}}\n\n", .{});
}

fn emitRules(gen: *Codegen, rules: []const ast.Rule, analyses: []const analyze.Analysis) GenError!void {
    try gen.print("pub const rules = [_]Rule{{\n", .{});
    var index: usize = 0;
    while (index < rules.len) : (index += 1) {
        gen.analysis = &analyses[index];
        try gen.print("    .{{ .name = \"{s}\", .rhs = ", .{rules[index].name});
        try emitRhs(gen, &rules[index].rhs);
        try gen.print(" }},\n", .{});
    }
    try gen.print("}};\n", .{});
}

fn emitRhs(gen: *Codegen, node: *const ast.Node) GenError!void {
    switch (node.*) {
        .var_ => |var_name| {
            const info = gen.analysis.findValue(var_name) orelse return error.InvalidRule;
            try gen.print(".{{ .value = {d} }}", .{info.slot});
        },
        .const_var => |var_name| {
            const info = gen.analysis.findConst(var_name) orelse return error.InvalidRule;
            try gen.print(".{{ .const_var = {d} }}", .{info.slot});
        },
        .const_lit => |lit| {
            try gen.print(".{{ .const_lit = {d} }}", .{lit});
        },
        .operation => |op| {
            try gen.print(".{{ .op = .{{ .op = .{s}, .flags = ", .{opTagName(op.op)});
            try emitRhsFlags(gen, op.flags);
            try gen.print(", .args = &[_]Rhs{{ ", .{});
            for (op.operands, 0..) |*operand, index| {
                if (index != 0) try gen.print(", ", .{});
                try emitRhs(gen, operand);
            }
            try gen.print(" }} }} }}", .{});
        },
    }
}

fn emitRhsFlags(gen: *Codegen, flags: ast.Flags) GenError!void {
    var first = true;
    try gen.print(".{{ ", .{});
    const fields = [_]struct { []const u8, bool }{
        .{ "nsw", flags.nsw },
        .{ "nuw", flags.nuw },
        .{ "exact", flags.exact },
        .{ "inbounds", flags.inbounds },
        .{ "nnan", flags.nnan },
        .{ "ninf", flags.ninf },
        .{ "nsz", flags.nsz },
        .{ "reassoc", flags.reassoc },
        .{ "contract", flags.contract },
        .{ "arcp", flags.arcp },
        .{ "volatile_", flags.volatile_ },
    };
    for (fields) |field| {
        if (!field[1]) continue;
        if (!first) try gen.print(", ", .{});
        try gen.print(".{s} = true", .{field[0]});
        first = false;
    }
    try gen.print(" }}", .{});
}

pub fn opZigName(op: ast.Op) []const u8 {
    return switch (op) {
        .add => "add",
        .sub => "sub",
        .mul => "mul",
        .and_ => "and_",
        .or_ => "or_",
        .xor => "xor",
        .shl => "shl",
        .lshr => "lshr",
        .ashr => "ashr",
        .fadd => "fadd",
        .fsub => "fsub",
        .fmul => "fmul",
        .fdiv => "fdiv",
        .fneg => "fneg",
        .fabs => "fabs",
        .select => "select",
        .icmp_eq => "icmp",
        .icmp_ne => "icmp",
        .icmp_ult => "icmp",
        .icmp_ule => "icmp",
        .icmp_ugt => "icmp",
        .icmp_uge => "icmp",
        .icmp_slt => "icmp",
        .icmp_sle => "icmp",
        .icmp_sgt => "icmp",
        .icmp_sge => "icmp",
    };
}

pub fn icmpPredName(op: ast.Op) []const u8 {
    return switch (op) {
        .icmp_eq => "eq",
        .icmp_ne => "ne",
        .icmp_ult => "ult",
        .icmp_ule => "ule",
        .icmp_ugt => "ugt",
        .icmp_uge => "uge",
        .icmp_slt => "slt",
        .icmp_sle => "sle",
        .icmp_sgt => "sgt",
        .icmp_sge => "sge",
        else => unreachable,
    };
}

pub fn opTagName(op: ast.Op) []const u8 {
    return switch (op) {
        .add => "add",
        .sub => "sub",
        .mul => "mul",
        .and_ => "and_",
        .or_ => "or_",
        .xor => "xor",
        .shl => "shl",
        .lshr => "lshr",
        .ashr => "ashr",
        .fadd => "fadd",
        .fsub => "fsub",
        .fmul => "fmul",
        .fdiv => "fdiv",
        .fneg => "fneg",
        .fabs => "fabs",
        .select => "select",
        .icmp_eq => "icmp_eq",
        .icmp_ne => "icmp_ne",
        .icmp_ult => "icmp_ult",
        .icmp_ule => "icmp_ule",
        .icmp_ugt => "icmp_ugt",
        .icmp_uge => "icmp_uge",
        .icmp_slt => "icmp_slt",
        .icmp_sle => "icmp_sle",
        .icmp_sgt => "icmp_sgt",
        .icmp_sge => "icmp_sge",
    };
}
