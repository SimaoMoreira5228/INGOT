const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const mir = @import("../../../mir/mod.zig");
const pattern_table = @import("../../../isel/mod.zig");
const encode = @import("aarch64_gen");

fn irOpFor(op: mir.Op) ?ir.Op {
    return switch (op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .udiv => .udiv,
        .sdiv => .sdiv,
        .and_ => .and_,
        .or_ => .or_,
        .xor => .xor,
        .shl => .shl,
        .lshr => .lshr,
        .ashr => .ashr,
        .fadd => .fadd,
        .fsub => .fsub,
        .fmul => .fmul,
        .fdiv => .fdiv,
        .fneg => .fneg,
        .fabs => .fabs,
        .icmp => .icmp,
        .fcmp => .fcmp,
        .sitofp => .sitofp,
        .uitofp => .uitofp,
        .fptosi => .fptosi,
        .fptoui => .fptoui,
        .fpext => .fpext,
        .fptrunc => .fptrunc,
        .select => .select,
        .load => .load,
        .store => .store,
        .ret => .ret,
        .br => .br,
        .brif => .brif,
        .call => .call,
        .global_addr => .global_addr,
        .ptradd => .ptradd,
        else => null,
    };
}

fn contains(matches: []const encode.Match, expected: []const encode.InstId) ?encode.InstId {
    for (expected) |want| {
        for (matches) |match| {
            if (match.inst == want) return want;
        }
    }
    return null;
}

pub fn requirePattern(
    op: mir.Op,
    bits: u16,
    pred: ?ir.CmpPred,
    expected: []const encode.InstId,
) !encode.InstId {
    const ir_op = irOpFor(op) orelse return error.Unsupported;
    var matches: [32]encode.Match = undefined;
    const found = pattern_table.selectAArch64(ir_op, bits, pred, &matches);
    if (found.len == 0) return error.Unsupported;
    return contains(found, expected) orelse error.Unsupported;
}

pub fn requireOpName(name: []const u8, arity: usize, expected: []const encode.InstId) !encode.InstId {
    var matches: [32]encode.Match = undefined;
    const count = encode.matchOp(&matches, name, arity);
    if (count == 0) return error.Unsupported;
    return contains(matches[0..count], expected) orelse error.Unsupported;
}

pub fn requireInst(id: encode.InstId) !encode.InstId {
    const desc = encode.instDesc(id);
    if (desc.name.len == 0) return error.Unsupported;
    return id;
}

pub fn patternName(buf: []u8, prefix: []const u8, kind: []const u8, bits: u16) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}.{s}{d}", .{ prefix, kind, bits }) catch return error.OutputTooLarge;
}
