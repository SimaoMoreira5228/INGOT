const std = @import("std");
const ir = @import("../ir/mod.zig");
const x86 = @import("x86_64_gen");
const aarch64 = @import("aarch64_gen");
const riscv64 = @import("riscv64_gen");

fn patternName(op: ir.Op, bits: u16, pred: ?ir.CmpPred, buf: []u8) ?[]const u8 {
    return switch (op) {
        .add => std.fmt.bufPrint(buf, "add.i{d}", .{bits}) catch null,
        .sub => std.fmt.bufPrint(buf, "sub.i{d}", .{bits}) catch null,
        .mul => std.fmt.bufPrint(buf, "mul.i{d}", .{bits}) catch null,
        .udiv, .udiv_safe => std.fmt.bufPrint(buf, "udiv.i{d}", .{bits}) catch null,
        .sdiv, .sdiv_safe => std.fmt.bufPrint(buf, "sdiv.i{d}", .{bits}) catch null,
        .urem, .urem_safe => std.fmt.bufPrint(buf, "urem.i{d}", .{bits}) catch null,
        .srem, .srem_safe => std.fmt.bufPrint(buf, "srem.i{d}", .{bits}) catch null,
        .and_ => std.fmt.bufPrint(buf, "and.i{d}", .{bits}) catch null,
        .or_ => std.fmt.bufPrint(buf, "or.i{d}", .{bits}) catch null,
        .xor => std.fmt.bufPrint(buf, "xor.i{d}", .{bits}) catch null,
        .shl => std.fmt.bufPrint(buf, "shl.i{d}", .{bits}) catch null,
        .lshr => std.fmt.bufPrint(buf, "lshr.i{d}", .{bits}) catch null,
        .ashr => std.fmt.bufPrint(buf, "ashr.i{d}", .{bits}) catch null,
        .fadd => std.fmt.bufPrint(buf, "fadd.f{d}", .{bits}) catch null,
        .fsub => std.fmt.bufPrint(buf, "fsub.f{d}", .{bits}) catch null,
        .fmul => std.fmt.bufPrint(buf, "fmul.f{d}", .{bits}) catch null,
        .fdiv => std.fmt.bufPrint(buf, "fdiv.f{d}", .{bits}) catch null,
        .fneg => std.fmt.bufPrint(buf, "fneg.f{d}", .{bits}) catch null,
        .fabs => std.fmt.bufPrint(buf, "fabs.f{d}", .{bits}) catch null,
        .sitofp => std.fmt.bufPrint(buf, "sitofp.f{d}", .{bits}) catch null,
        .uitofp => std.fmt.bufPrint(buf, "uitofp.f{d}", .{bits}) catch null,
        .fptosi => std.fmt.bufPrint(buf, "fptosi.f{d}", .{bits}) catch null,
        .fptoui => std.fmt.bufPrint(buf, "fptoui.f{d}", .{bits}) catch null,
        .fpext => std.fmt.bufPrint(buf, "fpext.f{d}", .{bits}) catch null,
        .fptrunc => std.fmt.bufPrint(buf, "fptrunc.f{d}", .{bits}) catch null,
        .icmp => blk: {
            const cmp = pred orelse break :blk null;
            break :blk std.fmt.bufPrint(buf, "icmp.{s}.i{d}", .{ @tagName(cmp), bits }) catch null;
        },
        .fcmp => blk: {
            const cmp = pred orelse break :blk std.fmt.bufPrint(buf, "fcmp.f{d}", .{bits}) catch null;
            break :blk std.fmt.bufPrint(buf, "fcmp.{s}.f{d}", .{ @tagName(cmp), bits }) catch null;
        },
        .load => std.fmt.bufPrint(buf, "load.i{d}", .{bits}) catch null,
        .store => std.fmt.bufPrint(buf, "store.i{d}", .{bits}) catch null,
        .select => std.fmt.bufPrint(buf, "select.i{d}", .{bits}) catch null,
        .call => "call",
        .br => "br",
        .brif => "brif",
        .ret => "ret",
        .ptradd => std.fmt.bufPrint(buf, "ptradd.i{d}", .{bits}) catch null,
        .global_addr => "global_addr",
        .const_int => std.fmt.bufPrint(buf, "const.i{d}", .{bits}) catch null,
        else => null,
    };
}

fn opArity(op: ir.Op) usize {
    return switch (op) {
        .ret => 0,
        .load,
        .sitofp,
        .uitofp,
        .fptosi,
        .fptoui,
        .fpext,
        .fptrunc,
        .fneg,
        .fabs,
        .call,
        .br,
        .ptradd,
        .global_addr,
        .sext,
        .zext,
        .trunc,
        .bitcast,
        .const_int,
        => 1,
        .select => 3,
        else => 2,
    };
}

fn x86FallbackName(op: ir.Op, bits: u16, pred: ?ir.CmpPred, buf: []u8) ?[]const u8 {
    return switch (op) {
        .urem, .urem_safe => std.fmt.bufPrint(buf, "udiv.i{d}", .{bits}) catch null,
        .srem, .srem_safe => std.fmt.bufPrint(buf, "sdiv.i{d}", .{bits}) catch null,
        .uitofp => std.fmt.bufPrint(buf, "sitofp.f{d}", .{bits}) catch null,
        .fptoui => std.fmt.bufPrint(buf, "fptosi.f{d}", .{bits}) catch null,
        .icmp => std.fmt.bufPrint(buf, "icmp.eq.i{d}", .{bits}) catch null,
        .fcmp => blk: {
            if (pred == null) break :blk null;
            break :blk std.fmt.bufPrint(buf, "fcmp.f{d}", .{bits}) catch null;
        },
        else => null,
    };
}

pub fn selectX86(op: ir.Op, bits: u16, pred: ?ir.CmpPred, out: []x86.Match) []x86.Match {
    var buf: [64]u8 = undefined;
    const name = patternName(op, bits, pred, &buf) orelse return out[0..0];
    var count = x86.matchOp(out, name, opArity(op));
    if (count > 0) return out[0..count];
    var alt_buf: [64]u8 = undefined;
    const alt = x86FallbackName(op, bits, pred, &alt_buf) orelse return out[0..0];
    count = x86.matchOp(out, alt, opArity(op));
    return out[0..count];
}

pub fn selectX86Cast(op: ir.Op, src_bits: u16, dst_bits: u16, out: []x86.Match) []x86.Match {
    var buf: [64]u8 = undefined;
    const name = switch (op) {
        .sext => std.fmt.bufPrint(&buf, "sext.i{d}.i{d}", .{ src_bits, dst_bits }) catch return out[0..0],
        .zext => std.fmt.bufPrint(&buf, "zext.i{d}.i{d}", .{ src_bits, dst_bits }) catch return out[0..0],
        .trunc => std.fmt.bufPrint(&buf, "trunc.i{d}.i{d}", .{ src_bits, dst_bits }) catch return out[0..0],
        else => return out[0..0],
    };
    const count = x86.matchOp(out, name, 1);
    return out[0..count];
}

pub fn selectX86Bitcast(dst_is_float: bool, bits: u16, out: []x86.Match) []x86.Match {
    var buf: [32]u8 = undefined;
    const kind: []const u8 = if (dst_is_float) "f" else "i";
    const name = std.fmt.bufPrint(&buf, "bitcast.{s}{d}", .{ kind, bits }) catch return out[0..0];
    const count = x86.matchOp(out, name, 1);
    return out[0..count];
}

pub fn selectAArch64(op: ir.Op, bits: u16, pred: ?ir.CmpPred, out: []aarch64.Match) []aarch64.Match {
    var buf: [64]u8 = undefined;
    const name = patternName(op, bits, pred, &buf) orelse return out[0..0];
    const count = aarch64.matchOp(out, name, opArity(op));
    return out[0..count];
}

pub fn selectRiscv64(op: ir.Op, bits: u16, pred: ?ir.CmpPred, out: []riscv64.Match) []riscv64.Match {
    var buf: [64]u8 = undefined;
    const name = patternName(op, bits, pred, &buf) orelse return out[0..0];
    const count = riscv64.matchOp(out, name, opArity(op));
    return out[0..count];
}

fn firstX86(matches: []const x86.Match) []const u8 {
    return x86.instDesc(matches[0].inst).name;
}

fn firstAArch64(matches: []const aarch64.Match) []const u8 {
    return aarch64.instDesc(matches[0].inst).name;
}

fn firstRiscv64(matches: []const riscv64.Match) []const u8 {
    return riscv64.instDesc(matches[0].inst).name;
}

test "isel pattern tables select instructions for Mid IR operations" {
    var x86_matches: [32]x86.Match = undefined;
    const x86_add = selectX86(.add, 64, null, &x86_matches);
    try std.testing.expect(x86_add.len > 0);
    try std.testing.expectEqualStrings("ADD64rr", firstX86(x86_add));

    var x86_a64_matches: [32]x86.Match = undefined;
    const x86_load = selectX86(.load, 64, null, &x86_a64_matches);
    try std.testing.expect(x86_load.len > 0);
    try std.testing.expectEqualStrings("MOV64rm", firstX86(x86_load));

    const x86_store_m = selectX86(.store, 64, null, &x86_matches);
    try std.testing.expect(x86_store_m.len > 0);
    try std.testing.expectEqualStrings("MOV64mr", firstX86(x86_store_m));

    const x86_fadd = selectX86(.fadd, 32, null, &x86_matches);
    try std.testing.expect(x86_fadd.len > 0);
    try std.testing.expectEqualStrings("ADDSSrr", firstX86(x86_fadd));

    const x86_cmp = selectX86(.icmp, 64, .eq, &x86_matches);
    try std.testing.expect(x86_cmp.len > 0);
    try std.testing.expectEqualStrings("CMP64rr", firstX86(x86_cmp));

    const x86_ret = selectX86(.ret, 0, null, &x86_matches);
    try std.testing.expect(x86_ret.len > 0);
    try std.testing.expectEqualStrings("RET64", firstX86(x86_ret));

    const x86_div = selectX86(.udiv, 64, null, &x86_matches);
    try std.testing.expect(x86_div.len > 0);
    try std.testing.expectEqualStrings("DIV64r", firstX86(x86_div));

    const x86_rem = selectX86(.srem, 32, null, &x86_matches);
    try std.testing.expect(x86_rem.len > 0);
    try std.testing.expectEqualStrings("IDIV32r", firstX86(x86_rem));

    const x86_shift = selectX86(.shl, 64, null, &x86_matches);
    try std.testing.expect(x86_shift.len > 0);
    try std.testing.expectEqualStrings("SHL64ri8", firstX86(x86_shift));

    const x86_select32 = selectX86(.select, 32, null, &x86_matches);
    try std.testing.expect(x86_select32.len > 0);
    try std.testing.expectEqualStrings("CMOV32rr", firstX86(x86_select32));

    const x86_fcmp_pred = selectX86(.fcmp, 64, .olt, &x86_matches);
    try std.testing.expect(x86_fcmp_pred.len > 0);
    try std.testing.expectEqualStrings("UCOMISDrr", firstX86(x86_fcmp_pred));

    const x86_icmp_pred = selectX86(.icmp, 64, .slt, &x86_matches);
    try std.testing.expect(x86_icmp_pred.len > 0);
    try std.testing.expectEqualStrings("CMP64rr", firstX86(x86_icmp_pred));

    const x86_ptradd = selectX86(.ptradd, 64, null, &x86_matches);
    try std.testing.expect(x86_ptradd.len > 0);
    try std.testing.expectEqualStrings("LEA64rm", firstX86(x86_ptradd));

    const x86_const = selectX86(.const_int, 64, null, &x86_matches);
    try std.testing.expect(x86_const.len > 0);
    try std.testing.expectEqualStrings("MOV64ri", firstX86(x86_const));

    const x86_sext = selectX86Cast(.sext, 8, 64, &x86_matches);
    try std.testing.expect(x86_sext.len > 0);
    try std.testing.expectEqualStrings("MOVSX64r8", firstX86(x86_sext));

    const x86_bitcast = selectX86Bitcast(true, 32, &x86_matches);
    try std.testing.expect(x86_bitcast.len > 0);
    try std.testing.expectEqualStrings("MOVDGprXmm32", firstX86(x86_bitcast));

    var a64_matches: [32]aarch64.Match = undefined;
    const a64_add = selectAArch64(.add, 64, null, &a64_matches);
    try std.testing.expect(a64_add.len > 0);
    try std.testing.expectEqualStrings("ADD64rr", firstAArch64(a64_add));

    const a64_load = selectAArch64(.load, 64, null, &a64_matches);
    try std.testing.expect(a64_load.len > 0);
    try std.testing.expectEqualStrings("LDR64rt", firstAArch64(a64_load));

    const a64_store = selectAArch64(.store, 64, null, &a64_matches);
    try std.testing.expect(a64_store.len > 0);
    try std.testing.expectEqualStrings("STR64rt", firstAArch64(a64_store));

    const a64_fadd = selectAArch64(.fadd, 64, null, &a64_matches);
    try std.testing.expect(a64_fadd.len > 0);
    try std.testing.expectEqualStrings("FADD64rr", firstAArch64(a64_fadd));

    const a64_select = selectAArch64(.select, 64, null, &a64_matches);
    try std.testing.expect(a64_select.len > 0);
    try std.testing.expectEqualStrings("CSEL64rr", firstAArch64(a64_select));

    const a64_ret = selectAArch64(.ret, 0, null, &a64_matches);
    try std.testing.expect(a64_ret.len > 0);
    try std.testing.expectEqualStrings("RET", firstAArch64(a64_ret));

    var rv_matches: [32]riscv64.Match = undefined;
    const rv_add = selectRiscv64(.add, 64, null, &rv_matches);
    try std.testing.expect(rv_add.len > 0);
    try std.testing.expectEqualStrings("ADD", firstRiscv64(rv_add));

    const rv_add32 = selectRiscv64(.add, 32, null, &rv_matches);
    try std.testing.expect(rv_add32.len > 0);
    try std.testing.expectEqualStrings("ADDW", firstRiscv64(rv_add32));

    const rv_load = selectRiscv64(.load, 64, null, &rv_matches);
    try std.testing.expect(rv_load.len > 0);
    try std.testing.expectEqualStrings("LD", firstRiscv64(rv_load));

    const rv_store = selectRiscv64(.store, 64, null, &rv_matches);
    try std.testing.expect(rv_store.len > 0);
    try std.testing.expectEqualStrings("SD", firstRiscv64(rv_store));

    const rv_fadd = selectRiscv64(.fadd, 64, null, &rv_matches);
    try std.testing.expect(rv_fadd.len > 0);
    try std.testing.expectEqualStrings("FADD64", firstRiscv64(rv_fadd));

    const rv_ret = selectRiscv64(.ret, 0, null, &rv_matches);
    try std.testing.expect(rv_ret.len > 0);
    try std.testing.expectEqualStrings("RET", firstRiscv64(rv_ret));
}

test "generated pattern tree matcher and register class tables" {
    const leaf = x86.Query{ .int = 1 };
    const args = [_]x86.Query{ leaf, leaf };
    const tree = x86.Query{ .op = .{ .name = "add.i64", .args = &args } };
    var matches: [16]x86.Match = undefined;
    const count = x86.matchTree(&matches, &tree);
    try std.testing.expect(count > 0);
    try std.testing.expectEqualStrings("ADD64rr", firstX86(matches[0..count]));

    try std.testing.expectEqualStrings("gpr64", x86.regclasses[0].name);
    try std.testing.expectEqual(@as(u8, 15), @backingInt(x86.Reg.r15));
    try std.testing.expect(x86.regclasses[0].caller.len > 0);
    try std.testing.expect(x86.regclasses[0].callee.len > 0);

    try std.testing.expectEqual(@as(u5, 31), aarch64.Regs.sp);
    try std.testing.expectEqual(@as(u5, 31), aarch64.Regs.xzr);
    var found_alias = false;
    for (aarch64.aliases) |alias| {
        if (std.mem.eql(u8, alias.name, "xzr") and std.mem.eql(u8, alias.target, "sp")) found_alias = true;
    }
    try std.testing.expect(found_alias);
}
