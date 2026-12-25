const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const types = @import("../../../src/ir/types.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const builder_mod = @import("../../../src/ir/builder.zig");
const text = @import("../../../src/ir/text/mod.zig");
const binary = @import("../../../src/ir/binary/mod.zig");

const alloc = std.testing.allocator;

fn parseValid(ctx: *ir.Context, source: []const u8) !*ir.Module {
    const module = try text.parseModule(alloc, ctx, source);
    try verifier.verifyModule(alloc, module);
    return module;
}

fn expectParseError(ctx: *ir.Context, expected: anyerror, source: []const u8) !void {
    try std.testing.expectError(expected, text.parseModule(alloc, ctx, source));
}

const vector_source =
    \\func @ops(%x: i32, %y: i32, %a: v4xi32, %b: v4xi32, %p: ptr) -> v4xi32 {
    \\  entry:
    \\    %splat = splat.v4xi32 %x
    \\    %literal = splat.v4xi32 7
    \\    %lane = extract.2 %a
    \\    %inserted = insert.1.v4xi32 %a, %y
    \\    %insert_literal = insert.3.v4xi32 %b, -1
    \\    %shuffled = shuffle.v4xi32 %a, %b, [0, 4, 1, 5]
    \\    %sliced = shuffle.v2xi32 %a, %b, [4, 0]
    \\    %sum = add.v4xi32 %a, %b, nsw, nuw
    \\    %diff = sub.v4xi32 %sum, %splat
    \\    %prod = mul.v4xi32 %diff, %inserted
    \\    %quot = udiv.v4xi32 %prod, %insert_literal
    \\    %rem = srem.v4xi32 %quot, %b
    \\    %bits = and.v4xi32 %rem, %a
    \\    %bits2 = or.v4xi32 %bits, %b
    \\    %bits3 = xor.v4xi32 %bits2, %shuffled
    \\    %shifted = shl.v4xi32 %bits3, %a
    \\    %logical = lshr.v4xi32 %shifted, %b
    \\    %arith = ashr.v4xi32 %logical, %inserted
    \\    %scalar_cmp = icmp.slt.i32 %x, %y
    \\    %picked = select %scalar_cmp, %arith, %a
    \\    %vector_cmp = icmp.slt.v4xi32 %picked, %b
    \\    %vector_pick = select %vector_cmp, %picked, %b
    \\    %loaded = load.v4xi32 %p, align 4
    \\    store.v4xi32 %p, %vector_pick, align 4
    \\    %combined = add.v4xi32 %vector_pick, %loaded
    \\    %frozen = freeze %combined
    \\    ret %frozen
    \\}
    \\
    \\func @fops(%a: v4xf32, %b: v4xf32, %c: v4xf32) -> v4xi1 {
    \\  entry:
    \\    %add = fadd.v4xf32 %a, %b
    \\    %sub = fsub.v4xf32 %add, %c
    \\    %mul = fmul.v4xf32 %sub, %a
    \\    %div = fdiv.v4xf32 %mul, %b
    \\    %neg = fneg.v4xf32 %div
    \\    %abs = fabs.v4xf32 %neg
    \\    %cmp = fcmp.olt.v4xf32 %abs, %c
    \\    %pick = select %cmp, %a, %b
    \\    ret %cmp
    \\}
    \\
    \\func @scalable_param(%m: vs4xi32) -> void {
    \\  entry:
    \\    ret
    \\}
    \\
;

test "vector ops text round-trip" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    const module = try parseValid(&ctx, vector_source);
    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);

    try std.testing.expect(std.mem.indexOf(u8, printed, "splat.v4xi32 %x") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "extract.2 %a") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "insert.1.v4xi32 %a, %y") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "shuffle.v4xi32 %a, %b, [0, 4, 1, 5]") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "shuffle.v2xi32 %a, %b, [4, 0]") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "add.v4xi32 %a, %b, nsw, nuw") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "icmp.slt.v4xi32 %picked, %b") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "fcmp.olt.v4xf32 %abs, %c") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "load.v4xi32 %p, align 4") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "store.v4xi32 %p, %vector_pick, align 4") != null);

    const reparsed = try parseValid(&ctx, printed);
    const printed_again = try text.printModule(alloc, reparsed);
    defer alloc.free(printed_again);
    try std.testing.expectEqualStrings(printed, printed_again);
}

test "vector ops binary version 14 round-trip" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    const module = try parseValid(&ctx, vector_source);
    const bytes = try binary.encodeModule(alloc, module);
    defer alloc.free(bytes);
    try std.testing.expectEqual(@as(u8, 14), bytes[4]);

    const decoded = try binary.decodeModule(alloc, &ctx, bytes);
    try verifier.verifyModule(alloc, decoded);

    const reencoded = try binary.encodeModule(alloc, decoded);
    defer alloc.free(reencoded);
    try std.testing.expectEqualSlices(u8, bytes, reencoded);

    const ops = decoded.findFunction("ops").?;
    var saw_shuffle = false;
    var saw_insert = false;
    for (ops.values.items) |value| {
        switch (value.op) {
            .shuffle => {
                saw_shuffle = true;
                if (value.extra.shuffle.len == 4) {
                    try std.testing.expectEqualSlices(u32, &[_]u32{ 0, 4, 1, 5 }, value.extra.shuffle);
                }
            },
            .insert => {
                saw_insert = true;
                if (value.extra.insert_lane == 1) {
                    try std.testing.expectEqual(@as(u32, 1), value.extra.insert_lane);
                }
            },
            else => {},
        }
    }
    try std.testing.expect(saw_shuffle);
    try std.testing.expect(saw_insert);
}

test "vector binary decode validates shuffle mask" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    const source =
        \\func @sh(%a: v4xi32, %b: v4xi32) -> v4xi32 {
        \\  entry:
        \\    %r = shuffle.v4xi32 %a, %b, [0, 1, 2, 3]
        \\    ret %r
        \\}
    ;
    const module = try parseValid(&ctx, source);
    const bytes = try binary.encodeModule(alloc, module);
    defer alloc.free(bytes);

    const needle = [_]u8{ 12, 4, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0 };
    const at = std.mem.indexOf(u8, bytes, &needle) orelse return error.TestUnexpectedResult;

    const bad_index = try alloc.dupe(u8, bytes);
    defer alloc.free(bad_index);
    bad_index[at + needle.len - 4] = 9;
    try std.testing.expectError(error.InvalidOperand, binary.decodeModule(alloc, &ctx, bad_index));

    const bad_length = try alloc.dupe(u8, bytes);
    defer alloc.free(bad_length);
    bad_length[at + 1] = 2;
    try std.testing.expectError(error.InvalidShuffleMask, binary.decodeModule(alloc, &ctx, bad_length));
}

test "vector verifier rejects malformed operations" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    try expectParseError(&ctx, error.InvalidOperand,
        \\func @f(%a: v4xi32) -> i32 {
        \\  entry:
        \\    %x = extract.4 %a
        \\    ret %x
        \\}
    );
    try expectParseError(&ctx, error.InvalidOperand,
        \\func @f(%a: v4xi32, %x: i32) -> v4xi32 {
        \\  entry:
        \\    %r = insert.4.v4xi32 %a, %x
        \\    ret %r
        \\}
    );
    try expectParseError(&ctx, error.InvalidOperand,
        \\func @f(%a: v4xi32, %b: v4xi32) -> v4xi32 {
        \\  entry:
        \\    %r = shuffle.v4xi32 %a, %b, [0, 1]
        \\    ret %r
        \\}
    );
    try expectParseError(&ctx, error.InvalidOperand,
        \\func @f(%a: v4xi32, %b: v4xi32) -> v4xi32 {
        \\  entry:
        \\    %r = shuffle.v4xi32 %a, %b, [0, 1, 2, 8]
        \\    ret %r
        \\}
    );
    try expectParseError(&ctx, error.TypeMismatch,
        \\func @f(%a: v4xi32, %b: v2xi32) -> v4xi32 {
        \\  entry:
        \\    %r = add.v4xi32 %a, %b
        \\    ret %r
        \\}
    );
    try expectParseError(&ctx, error.TypeMismatch,
        \\func @f(%a: v4xi32, %x: i32) -> v4xi32 {
        \\  entry:
        \\    %r = add.v4xi32 %a, %x
        \\    ret %r
        \\}
    );
    try expectParseError(&ctx, error.TypeMismatch,
        \\func @f(%a: v4xi32) -> v4xi32 {
        \\  entry:
        \\    %r = splat.v4xi32 %a
        \\    ret %r
        \\}
    );
    try expectParseError(&ctx, error.TypeMismatch,
        \\func @f(%a: v4xi32) -> v4xi32 {
        \\  entry:
        \\    %r = insert.0.v4xi32 %a, %a
        \\    ret %r
        \\}
    );
    try expectParseError(&ctx, error.TypeMismatch,
        \\func @f(%a: v4xi32, %b: v4xi32, %c: v2xi1) -> v4xi32 {
        \\  entry:
        \\    %r = select %c, %a, %b
        \\    ret %r
        \\}
    );
    try expectParseError(&ctx, error.InvalidVector,
        \\func @f(%x: i32) -> void {
        \\  entry:
        \\    %r = splat.vs4xi32 %x
        \\    ret
        \\}
    );
    try expectParseError(&ctx, error.InvalidVector,
        \\func @f(%p: ptr) -> void {
        \\  entry:
        \\    %r = load.vs4xi32 %p, align 4
        \\    ret
        \\}
    );
    try expectParseError(&ctx, error.InvalidVector,
        \\func @f(%a: v4xi32) -> i128 {
        \\  entry:
        \\    %r = bitcast.i128 %a
        \\    ret %r
        \\}
    );
    try expectParseError(&ctx, error.TypeMismatch,
        \\func @f(%a: v4xi32) -> v4xi64 {
        \\  entry:
        \\    %r = sext.v4xi64 %a
        \\    ret %r
        \\}
    );
    try expectParseError(&ctx, error.InvalidFlag,
        \\func @f(%a: v4xi32, %b: v4xi32) -> v4xi32 {
        \\  entry:
        \\    %r = add.v4xi32 %a, %b, bogus
        \\    ret %r
        \\}
    );
}

test "vector builder operations and tuple extract compatibility" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const mod = try ctx.createModule("builder_vector");
    const i32_ty = try ctx.typeInt(32);
    const i1_ty = try ctx.typeInt(1);
    const ptr_ty = try ctx.typePtr(0);
    const v4i32 = try ctx.typeVector(4, i32_ty, false);
    const v2i32 = try ctx.typeVector(2, i32_ty, false);
    const v4i1 = try ctx.typeVector(4, i1_ty, false);

    const params = [_]*const types.Type{ v4i32, i32_ty, v4i32, ptr_ty };
    const func = try mod.createFunction("bvec", .c, &params, v4i32);
    var b = try builder_mod.FunctionBuilder.init(func);
    const a = func.params.items[0];
    const x = func.params.items[1];
    const other = func.params.items[2];
    const ptr = func.params.items[3];
    const splatted = try b.splat(x, v4i32);
    const lane = try b.extract(splatted, 2);
    const inserted = try b.insert(a, lane, 1);
    const shuffled = try b.shuffle(inserted, other, v4i32, &[_]u32{ 0, 4, 2, 6 });
    const sliced = try b.shuffle(inserted, other, v2i32, &[_]u32{ 7, 0 });
    const sliced_lane = try b.extract(sliced, 0);
    const inserted_again = try b.insert(shuffled, sliced_lane, 3);
    const sum = try b.binary(.add, inserted_again, other, .{ .nsw = true });
    const cmp = try b.icmp(.slt, sum, a);
    try std.testing.expect(cmp.ty.eql(v4i1));
    const picked = try b.select(cmp, sum, other);
    const scalar_cmp = try b.icmp(.eq, x, x);
    const broadcast = try b.select(scalar_cmp, picked, other);
    const loaded = try b.load(v4i32, ptr, .{ .alignment = 4 });
    const total = try b.binary(.add, broadcast, loaded, .{});
    _ = try b.store(ptr, total, .{ .alignment = 4 });
    _ = try b.ret(total);

    const pair_params = [_]*const types.Type{ i32_ty, i32_ty };
    const pair = try mod.createFunction("pair", .c, &pair_params, i32_ty);
    var pb = try builder_mod.FunctionBuilder.init(pair);
    const ovf = try pb.ovfBinary(.add_ovf_s, pair.params.items[0], pair.params.items[1]);
    const extracted = try pb.extract(ovf, 0);
    _ = try pb.ret(extracted);

    const ret_func = try mod.createFunction("retvec", .c, &.{v4i32}, v4i32);
    var rb = try builder_mod.FunctionBuilder.init(ret_func);
    _ = try rb.ret(try rb.splat(try rb.constInt(i32_ty, 5), v4i32));

    try verifier.verifyModule(alloc, mod);
    const printed = try text.printModule(alloc, mod);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "shuffle.v4xi32 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "[0, 4, 2, 6]") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "extract.0") != null);
    const reparsed = try parseValid(&ctx, printed);
    try verifier.verifyModule(alloc, reparsed);

    try std.testing.expectError(error.InvalidIndex, b.insert(a, x, 4));
}
