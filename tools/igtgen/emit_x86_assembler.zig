const std = @import("std");
const analyze = @import("analyze.zig");
const out_mod = @import("out.zig");

const Out = out_mod.Out;
const EmitError = out_mod.EmitError;

const conditions = [_]struct { []const u8, []const u8 }{
    .{ "o", "o" },   .{ "no", "no" }, .{ "b", "b" },   .{ "c", "b" },   .{ "nae", "b" },
    .{ "ae", "ae" }, .{ "nb", "ae" }, .{ "nc", "ae" }, .{ "e", "e" },   .{ "z", "e" },
    .{ "ne", "ne" }, .{ "nz", "ne" }, .{ "be", "be" }, .{ "na", "be" }, .{ "a", "a" },
    .{ "nbe", "a" }, .{ "s", "s" },   .{ "ns", "ns" }, .{ "p", "p" },   .{ "pe", "p" },
    .{ "np", "np" }, .{ "po", "np" }, .{ "l", "l" },   .{ "nge", "l" }, .{ "ge", "ge" },
    .{ "nl", "ge" }, .{ "le", "le" }, .{ "ng", "le" }, .{ "g", "g" },   .{ "nle", "g" },
};

// NOTE: where the AT&T template puts an operand, or what stands for it there.
const Source = union(enum) { at: usize, cl, implicit, condition };

const Form = struct {
    info: *const analyze.InstInfo,
    mnemonic: []const u8,
    lock: bool,
    sources: [8]Source = undefined,
    written: [8]usize = undefined,
    count: usize = 0,
    width: u8 = 0,
    short: bool = false,
};

fn regBits(program: *const analyze.Program, class_id: u8) ?u8 {
    const name = program.spec.regclasses[class_id].name;
    if (!std.mem.startsWith(u8, name, "gpr")) return null;
    return std.fmt.parseInt(u8, name[3..], 10) catch null;
}

fn suffixBits(mnemonic: []const u8) u8 {
    return switch (mnemonic[mnemonic.len - 1]) {
        'b' => 8,
        'w' => 16,
        'l' => 32,
        else => 64,
    };
}

// NOTE: what multiplying and dividing read from `rax`, which the template does not name.
fn isImplicit(name: []const u8) bool {
    return std.mem.eql(u8, name, "multiplicand") or std.mem.eql(u8, name, "dividend");
}

// NOTE: null for a template the assembler does not read, such as a vector or an indirect form.
fn formOf(program: *const analyze.Program, info: *const analyze.InstInfo) ?Form {
    var text = info.ast_inst.asm_text orelse return null;
    const lock = std.mem.startsWith(u8, text, "lock ");
    if (lock) text = text["lock ".len..];
    const space = std.mem.findScalar(u8, text, ' ') orelse text.len;
    var form = Form{ .info = info, .mnemonic = text[0..space], .lock = lock };
    if (info.operands.len > form.sources.len) return null;

    var placed: [8]bool = @splat(false);
    var operands = std.mem.tokenizeSequence(u8, text[space..], ", ");
    while (operands.next()) |token| {
        var word = std.mem.trim(u8, token, " ");
        if (std.mem.eql(u8, word, "%cl")) {
            form.written[form.count] = info.operands.len;
            form.count += 1;
            continue;
        }
        if (std.mem.startsWith(u8, word, "$")) word = word[1..];
        if (word.len < 3 or word[0] != '{' or word[word.len - 1] != '}') return null;
        const name = word[1 .. word.len - 1];
        const index = for (info.operands, 0..) |operand, i| {
            if (std.mem.eql(u8, operand.name, name)) break i;
            if (operand.tied_alias) |alias| if (std.mem.eql(u8, alias, name)) break i;
        } else return null;
        if (placed[index]) return null;
        placed[index] = true;
        form.sources[index] = .{ .at = form.count };
        form.written[form.count] = index;
        form.count += 1;
    }

    for (info.operands, 0..) |operand, i| {
        switch (operand.ty.kind) {
            .cond => {
                if (std.mem.find(u8, form.mnemonic, "{cc}") == null) return null;
                form.sources[i] = .condition;
            },
            .reg => {
                const bits = regBits(program, operand.ty.class_id) orelse return null;
                if (placed[i]) {
                    form.width = @max(form.width, bits);
                } else if (isImplicit(operand.name)) {
                    form.sources[i] = .implicit;
                } else {
                    if (bits != 8) return null;
                    form.sources[i] = .cl;
                }
            },
            .mem => if (!placed[i]) return null,
            .imm => {
                if (!placed[i]) return null;
                if (info.x86.?.roles[i].imm_width == 8) form.short = true;
            },
        }
    }
    if (form.width == 0 and form.mnemonic.len != 0) form.width = suffixBits(form.mnemonic);
    return form;
}

fn emitThunk(out: *Out, form: Form, name: []const u8, condition: []const u8) EmitError!void {
    try out.print("fn {s}(enc: *Encoder, a: []const AsmArg) Error!void {{\n", .{name});
    if (form.count == 0) try out.print("    _ = a;\n", .{});
    try out.print("    try encode_{s}(enc", .{form.info.ast_inst.name});
    for (form.info.operands, 0..) |operand, i| {
        switch (form.sources[i]) {
            .cl => try out.print(", .rcx", .{}),
            .implicit => try out.print(", .rax", .{}),
            .condition => try out.print(", .{s}", .{condition}),
            .at => |at| switch (operand.ty.kind) {
                .reg => try out.print(", a[{d}].reg", .{at}),
                .mem => try out.print(", a[{d}].mem", .{at}),
                .imm => try out.print(", try asmImm({c}{d}, a[{d}].imm, {d})", .{
                    @as(u8, if (operand.ty.signed) 'i' else 'u'), operand.ty.bits, at, form.width,
                }),
                .cond => unreachable,
            },
        }
    }
    try out.print(");\n}}\n\n", .{});
}

fn emitEntry(out: *Out, program: *const analyze.Program, form: Form, mnemonic: []const u8, thunk: []const u8) EmitError!void {
    try out.print("    .{{ .mnemonic = \"{s}\", .lock = {}, .shapes = &.{{", .{ mnemonic, form.lock });
    for (form.written[0..form.count]) |index| {
        if (index == form.info.operands.len) {
            try out.print(" .cl,", .{});
            continue;
        }
        const operand = form.info.operands[index];
        switch (operand.ty.kind) {
            .reg => try out.print(" .{{ .reg = {d} }},", .{regBits(program, operand.ty.class_id).?}),
            .mem => try out.print(" .mem,", .{}),
            .imm => try out.print(" .imm,", .{}),
            .cond => unreachable,
        }
    }
    try out.print(" }}, .encode = {s} }},\n", .{thunk});
}

fn conditionMnemonic(out: *Out, mnemonic: []const u8, name: []const u8) EmitError![]const u8 {
    return std.mem.replaceOwned(u8, out.alloc, mnemonic, "{cc}", name);
}

pub fn emit(out: *Out, program: *const analyze.Program) EmitError!void {
    try out.print(
        \\pub const AsmShape = union(enum) {{ reg: u8, mem, imm, cl }};
        \\pub const AsmArg = union(enum) {{ reg: Reg, mem: AddrMode, imm: i64 }};
        \\pub const AsmForm = struct {{
        \\    mnemonic: []const u8,
        \\    lock: bool,
        \\    shapes: []const AsmShape,
        \\    encode: *const fn (*Encoder, []const AsmArg) Error!void,
        \\}};
        \\
        \\// NOTE: as gas has it, an immediate may be signed or unsigned at the width of the operation.
        \\fn asmImm(comptime T: type, value: i64, width: u8) Error!T {{
        \\    var bits = value;
        \\    if (width < 64) {{
        \\        const limit = @as(i64, 1) << @intCast(width);
        \\        if (value < -(limit >> 1) or value >= limit) return error.InvalidImmediate;
        \\        bits = value & (limit - 1);
        \\        if (@typeInfo(T).int.signedness == .signed and bits >= limit >> 1) bits -= limit;
        \\    }} else if (T == u64) return @bitCast(value);
        \\    return std.math.cast(T, bits) orelse error.InvalidImmediate;
        \\}}
        \\
        \\
    , .{});

    var forms: std.ArrayList(Form) = .empty;
    for (program.insts) |*info| {
        if (formOf(program, info)) |form| try forms.append(out.alloc, form);
    }

    for (forms.items) |form| {
        if (std.mem.find(u8, form.mnemonic, "{cc}") == null) {
            const name = try std.fmt.allocPrint(out.alloc, "asm_{s}", .{form.info.ast_inst.name});
            try emitThunk(out, form, name, "");
            continue;
        }
        for (conditions) |condition| {
            if (!std.mem.eql(u8, condition[0], condition[1])) continue;
            const name = try std.fmt.allocPrint(out.alloc, "asm_{s}_{s}", .{ form.info.ast_inst.name, condition[0] });
            try emitThunk(out, form, name, condition[1]);
        }
    }

    try out.print("pub const asm_forms = [_]AsmForm{{\n", .{});
    // NOTE: the forms with a byte immediate come first, being the shortest.
    for ([_]bool{ true, false }) |short| {
        for (forms.items) |form| {
            if (form.short != short) continue;
            const inst = form.info.ast_inst.name;
            if (std.mem.find(u8, form.mnemonic, "{cc}") == null) {
                const thunk = try std.fmt.allocPrint(out.alloc, "asm_{s}", .{inst});
                try emitEntry(out, program, form, form.mnemonic, thunk);
                continue;
            }
            for (conditions) |condition| {
                const mnemonic = try conditionMnemonic(out, form.mnemonic, condition[0]);
                const thunk = try std.fmt.allocPrint(out.alloc, "asm_{s}_{s}", .{ inst, condition[1] });
                try emitEntry(out, program, form, mnemonic, thunk);
            }
        }
    }
    try out.print("}};\n\n", .{});
}
