const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const types = @import("../../../../src/ir/types.zig");
const builder_mod = @import("../../../../src/ir/builder.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const binary = @import("../../../../src/ir/binary/mod.zig");
const format = @import("../../../../src/ir/binary/format.zig");

const alloc = std.testing.allocator;

const all_ops_source =
    \\module @all {
    \\  extern @ext_fn: i64
    \\  global @g: i64 = zeroinitializer
    \\  global @h: i32 = 42, align 8
    \\  const global @k: i8 = 1
    \\  global @gf: f64 = 1.5
    \\  global @gp: ptr = null
    \\
    \\  func @intops(%a: i64, %b: i64) -> i64 {
    \\    entry:
    \\      %c0 = const.i64 0
    \\      %cneg = const.i64 -5
    \\      %cbig = const.i128 170141183460469231731687303715884105727
    \\      %add = add.i64 %a, %b, nsw, nuw
    \\      %sub = sub.i64 %a, %b, nsw
    \\      %mul = mul.i64 %a, %b, nuw
    \\      %ud = udiv.i64 %a, %b, exact
    \\      %sd = sdiv.i64 %a, %b, exact
    \\      %ur = urem.i64 %a, %b
    \\      %sr = srem.i64 %a, %b
    \\      %an = and.i64 %a, %b
    \\      %or = or.i64 %a, %b
    \\      %xo = xor.i64 %a, %b
    \\      %sl = shl.i64 %a, %b, nsw, nuw
    \\      %ls = lshr.i64 %a, %b, exact
    \\      %as = ashr.i64 %a, %b, exact
    \\      %t32 = trunc.i32 %a
    \\      %s64 = sext.i64 %t32
    \\      %z64 = zext.i32.i64 %t32
    \\      %cmp = icmp.sge.i64 %s64, %c0
    \\      %sel = select %cmp, %s64, %z64
    \\      %fr = freeze %sel
    \\      ret %fr
    \\  }
    \\
    \\  func @floatops(%x: f64, %y: f64) -> i1 {
    \\    entry:
    \\      %p = const.f64 1.5
    \\      %n = const.f64 0x3ff0000000000000
    \\      %f32 = const.f32 0x3fc00000
    \\      %f16 = const.f16 0x3c00
    \\      %sum = fadd.f64 %x, %y, nnan, ninf, nsz, reassoc, contract, arcp
    \\      %diff = fsub.f64 %x, %y
    \\      %neg = fneg.f64 %sum
    \\      %abs = fabs.f64 %neg
    \\      %mul = fmul.f64 %abs, %p, contract
    \\      %div = fdiv.f64 %mul, %n, arcp
    \\      %cmp = fcmp.olt.f64 %div, %y
    \\      %narrow = fptrunc.f32 %div
    \\      %wide = fpext.f64 %narrow
    \\      %toint = fptosi.i32 %wide
    \\      %touint = fptoui.i64 %wide
    \\      %fromint = sitofp.f64 %toint
    \\      %fromuint = uitofp.f64 %touint
    \\      %eq = fcmp.oeq.f64 %fromint, %fromuint
    \\      %bit = bitcast.i64 %x
    \\      ret %cmp
    \\  }
    \\
    \\  func @mem(%p: ptr, %n: i64) -> i64 {
    \\    entry:
    \\      %slot = alloca.i64, align 8
    \\      %arr = alloca.i32 %n, align 4
    \\      %null = const.null ptr
    \\      %off = const.i64 8
    \\      %q = ptradd %p, %off, inbounds
    \\      %gaddr = global.addr @g
    \\      store.i64 %q, %n, align 8, volatile, class @int64, scope 2
    \\      %v = load.i64 %q, align 8, volatile, class @int64, scope 2
    \\      store.i64 %slot, %n, align 8
    \\      %a32 = load.i32 %arr, align 4
    \\      %ext = sext.i64 %a32
    \\      %total = add.i64 %v, %ext
    \\      ret %total
    \\  }
    \\
    \\  func @vec(%i1: i1, %a: v4xf32, %b: v4xf32, %m: vs4xi32, %p: ptr.address_space1, %off: i64) -> v4xf32 {
    \\    entry:
    \\      %self = select %i1, %a, %b
    \\      %frz = freeze %self
    \\      %null = const.null ptr.address_space1
    \\      %q = ptradd %p, %off
    \\      ret %frz
    \\  }
    \\
    \\  func @callee(%a: i64, %b: ptr) -> i64 {
    \\    entry:
    \\      ret %a
    \\  }
    \\
    \\  func @caller(%a: i64, %p: ptr, %fn: ptr) -> i64 {
    \\    entry:
    \\      %r = call.i64 @callee(%a, %p)
    \\      call.void @void_callee(%a)
    \\      %s = call.i64 fast @unknown_symbol(%a)
    \\      %t = call.i64 preserve_none @callee(%a, %p)
    \\      %c = call.i64 cold @callee(%a, %p)
    \\      %pm = call.i64 preserve_most @callee(%a, %p)
    \\      %ind = call.i64 %fn(%r, %a)
    \\      ret %r
    \\  }
    \\
    \\  func fast @void_callee(%x: i64) -> void {
    \\    entry:
    \\      ret
    \\  }
    \\
    \\  func @branch(%c: i1, %n: i64) -> i64 {
    \\    entry:
    \\      brif %c, later(%n), other
    \\    later(%x: i64):
    \\      br second(%x)
    \\    second(%y: i64):
    \\      ret %y
    \\    other:
    \\      br dead
    \\    dead:
    \\      unreachable
    \\  }
    \\
    \\  func @preds(%a: i64, %b: i64, %x: f64, %y: f64) -> i1 {
    \\    entry:
    \\      %i0 = icmp.eq.i64 %a, %b
    \\      %i1 = icmp.ne.i64 %a, %b
    \\      %i2 = icmp.ult.i64 %a, %b
    \\      %i3 = icmp.ule.i64 %a, %b
    \\      %i4 = icmp.ugt.i64 %a, %b
    \\      %i5 = icmp.uge.i64 %a, %b
    \\      %i6 = icmp.slt.i64 %a, %b
    \\      %i7 = icmp.sle.i64 %a, %b
    \\      %i8 = icmp.sgt.i64 %a, %b
    \\      %i9 = icmp.sge.i64 %a, %b
    \\      %f0 = fcmp.oeq.f64 %x, %y
    \\      %f1 = fcmp.one.f64 %x, %y
    \\      %f2 = fcmp.olt.f64 %x, %y
    \\      %f3 = fcmp.ole.f64 %x, %y
    \\      %f4 = fcmp.ogt.f64 %x, %y
    \\      %f5 = fcmp.oge.f64 %x, %y
    \\      %f6 = fcmp.ord.f64 %x, %y
    \\      %f7 = fcmp.uno.f64 %x, %y
    \\      ret %f7
    \\  }
    \\
    \\  func @rec(%n: i64) -> i64 {
    \\    entry:
    \\      %z = const.i64 0
    \\      %c = icmp.sgt.i64 %n, %z
    \\      brif %c, yes, no
    \\    yes:
    \\      %one = const.i64 1
    \\      %m = sub.i64 %n, %one
    \\      %r = call.i64 @rec(%m)
    \\      ret %r
    \\    no:
    \\      ret %z
    \\  }
    \\}
;

fn expectRoundTrip(ctx: *ir.Context, module: *ir.Module) !void {
    const bytes = try binary.encodeModule(alloc, module);
    defer alloc.free(bytes);

    const decoded = try binary.decodeModule(alloc, ctx, bytes);
    try verifier.verifyModule(alloc, decoded);

    const reencoded = try binary.encodeModule(alloc, decoded);
    defer alloc.free(reencoded);
    try std.testing.expectEqualSlices(u8, bytes, reencoded);
}

test "binary round-trip empty module" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    const module = try text.parseModule(alloc, &ctx, "module @empty {\n}\n");
    try expectRoundTrip(&ctx, module);

    const bytes = try binary.encodeModule(alloc, module);
    defer alloc.free(bytes);
    try std.testing.expect(bytes.len > 12);
    try std.testing.expectEqualSlices(u8, bytes[0..4], &format.magic);
    try std.testing.expectEqual(@as(u8, 14), bytes[4]);
    try std.testing.expectEqual(@as(u8, 0), bytes[5]);
    try std.testing.expectEqual(@as(u8, 0), bytes[6]);
    try std.testing.expectEqual(@as(u8, 0), bytes[7]);

    const decoded = try binary.decodeModule(alloc, &ctx, bytes);
    try std.testing.expectEqualStrings("empty", decoded.name);
    try std.testing.expectEqual(@as(usize, 0), decoded.functions.items.len);
    try std.testing.expectEqual(@as(usize, 0), decoded.globals.items.len);
    try std.testing.expectEqual(@as(usize, 1), decoded.alias_names.items.len);
    try std.testing.expectEqualStrings("", decoded.alias_names.items[0]);
}

test "binary round-trip all operations and module state" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    const module = try text.parseModule(alloc, &ctx, all_ops_source);
    try verifier.verifyModule(alloc, module);
    try expectRoundTrip(&ctx, module);

    const original_text = try text.printModule(alloc, module);
    defer alloc.free(original_text);

    const bytes = try binary.encodeModule(alloc, module);
    defer alloc.free(bytes);

    const decoded = try binary.decodeModule(alloc, &ctx, bytes);
    try verifier.verifyModule(alloc, decoded);

    const decoded_text = try text.printModule(alloc, decoded);
    defer alloc.free(decoded_text);
    try std.testing.expectEqualStrings(original_text, decoded_text);

    try std.testing.expectEqual(@as(usize, 2), decoded.alias_names.items.len);
    try std.testing.expectEqualStrings("int64", decoded.alias_names.items[1]);

    const mem_func = decoded.findFunction("mem").?;
    var saw_alias_class = false;
    for (mem_func.values.items) |value| {
        switch (value.extra) {
            .memory => |info| {
                if (info.alias_class == 1 and info.scope == 2 and info.volatile_ and info.alignment == 8) {
                    saw_alias_class = true;
                }
            },
            else => {},
        }
    }
    try std.testing.expect(saw_alias_class);

    const zero_init = decoded.global_map.get("g").?;
    try std.testing.expectEqual(@as(?[]const u8, null), zero_init.init);
    const int_init = decoded.global_map.get("h").?;
    try std.testing.expectEqual(@as(usize, 4), int_init.init.?.len);
    try std.testing.expectEqual(@as(u8, 42), int_init.init.?[0]);
    try std.testing.expectEqual(@as(u32, 8), int_init.alignment);
    const float_init = decoded.global_map.get("gf").?;
    try std.testing.expectEqual(@as(usize, 8), float_init.init.?.len);
    try std.testing.expectEqual(@as(u8, 0x3f), float_init.init.?[7]);
    try std.testing.expectEqual(@as(u8, 0xf8), float_init.init.?[6]);
    const ptr_init = decoded.global_map.get("gp").?;
    try std.testing.expectEqual(@as(usize, 8), ptr_init.init.?.len);
    const const_global = decoded.global_map.get("k").?;
    try std.testing.expect(const_global.is_const);
    const extern_global = decoded.global_map.get("ext_fn").?;
    try std.testing.expect(extern_global.is_extern);

    const caller = decoded.findFunction("caller").?;
    const callee_func = decoded.findFunction("callee").?;
    const void_callee_func = decoded.findFunction("void_callee").?;
    var saw_callee = false;
    var saw_void_callee = false;
    var saw_symbol_callee = false;
    var saw_indirect_callee = false;
    for (caller.values.items) |value| {
        if (value.op != .call) continue;
        switch (value.extra.call.callee) {
            .function => |callee| {
                if (callee == callee_func) saw_callee = true;
                if (callee == void_callee_func) saw_void_callee = true;
            },
            .symbol => |name| {
                saw_symbol_callee = true;
                try std.testing.expectEqualStrings("unknown_symbol", name);
            },
            .indirect => saw_indirect_callee = true,
        }
    }
    try std.testing.expect(saw_callee);
    try std.testing.expect(saw_void_callee);
    try std.testing.expect(saw_symbol_callee);
    try std.testing.expect(saw_indirect_callee);

    const branch = decoded.findFunction("branch").?;
    const later = branch.findBlock("later").?;
    try std.testing.expectEqual(@as(usize, 1), later.params.items.len);
    try std.testing.expectEqual(@as(usize, 1), later.preds.items.len);
    try std.testing.expectEqual(ir.EdgeKind.then_, later.preds.items[0].edge);

    const rec = decoded.findFunction("rec").?;
    var saw_recursion = false;
    for (rec.values.items) |value| {
        if (value.op != .call) continue;
        switch (value.extra.call.callee) {
            .function => |callee| {
                if (callee == rec) saw_recursion = true;
            },
            else => {},
        }
    }
    try std.testing.expect(saw_recursion);
}

test "binary round-trip builder module" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    const module = try ctx.createModule("built");
    const i64_ty = try ctx.typeInt(64);
    const param_types = [_]*const types.Type{i64_ty};
    const func = try module.createFunction("loop_sum", .fast, &param_types, i64_ty);

    var build = try builder_mod.FunctionBuilder.init(func);
    const n = try build.paramVar(0, "n");
    const acc = try build.newVar(i64_ty, "acc");
    const zero = try build.constInt(i64_ty, 0);
    try build.def(acc, zero);

    const head = try build.newBlock("head");
    const body = try build.newBlock("body");
    const done = try build.newBlock("done");
    _ = try build.br(head);

    build.at(head);
    const cond = try build.icmp(.sgt, try build.use(n), zero);
    _ = try build.brif(cond, body, done);

    build.at(body);
    const sum = try build.binary(.add, try build.use(acc), try build.use(n), .{});
    try build.def(acc, sum);
    const one = try build.constInt(i64_ty, 1);
    const next = try build.binary(.sub, try build.use(n), one, .{});
    try build.def(n, next);
    _ = try build.br(head);

    build.at(done);
    _ = try build.ret(try build.use(acc));

    try build.seal(head);
    try build.seal(body);
    try build.seal(done);
    try verifier.verifyModule(alloc, module);

    try expectRoundTrip(&ctx, module);

    const bytes = try binary.encodeModule(alloc, module);
    defer alloc.free(bytes);
    const decoded = try binary.decodeModule(alloc, &ctx, bytes);
    const decoded_func = decoded.findFunction("loop_sum").?;
    try std.testing.expectEqual(ir.CallingConvention.fast, decoded_func.cc);
    try std.testing.expectEqual(func.blocks.items.len, decoded_func.blocks.items.len);
    try std.testing.expectEqual(func.values.items.len, decoded_func.values.items.len);
    try std.testing.expectEqualStrings("entry", decoded_func.blocks.items[0].name.?);
    try std.testing.expectEqualStrings("head", decoded_func.blocks.items[1].name.?);
    try std.testing.expect(decoded_func.entry == decoded_func.blocks.items[0]);
}

test "binary preserves floating value without block" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    const module = try ctx.createModule("floating");
    const i64_ty = try ctx.typeInt(64);
    const void_ty = try ctx.typeVoid();
    const func = try module.createFunction("f", .c, &.{}, void_ty);
    const entry = try func.createBlock("entry");

    const floating = try func.newValue(.const_int, i64_ty, &.{}, .{}, .{ .int_const = &[_]u8{ 7, 0, 0, 0, 0, 0, 0, 0 } });
    floating.name = try ctx.alloc.dupe(u8, "floating");
    const ret = try func.newValue(.ret, void_ty, &.{}, .{}, .none);
    try func.appendInst(entry, ret);
    try verifier.verifyModule(alloc, module);

    try expectRoundTrip(&ctx, module);

    const bytes = try binary.encodeModule(alloc, module);
    defer alloc.free(bytes);
    const decoded = try binary.decodeModule(alloc, &ctx, bytes);
    const decoded_func = decoded.findFunction("f").?;
    const decoded_floating = decoded_func.values.items[0];
    try std.testing.expectEqual(@as(?*ir.Block, null), decoded_floating.block);
    try std.testing.expectEqualStrings("floating", decoded_floating.name.?);
    try std.testing.expectEqual(@as(u32, 0), decoded_floating.id);
}

const RawValue = struct {
    id: u32 = 0,
    op_tag: u8 = @backingInt(ir.Op.ret),
    extra_tag: u8 = 0,
    extra_payload: []const u8 = &.{},
    type_raw: ?[]const u8 = null,
    name: ?[]const u8 = null,
    flags: u16 = 0,
    block_tag: u8 = 1,
    block_id: u32 = 0,
    param_index: u32 = 0,
    operands: []const u32 = &.{},
    operand_count_override: ?u32 = null,
};

const RawBlock = struct {
    id: u32 = 0,
    name: ?[]const u8 = "entry",
    sealed: bool = true,
    param_ids: []const u32 = &.{},
    inst_ids: []const u32 = &.{0},
};

const RawModule = struct {
    name: []const u8 = "m",
    alias_names: []const []const u8 = &.{""},
    alias_count_override: ?u32 = null,
    entry_tag: u8 = 1,
    entry_block_id: u32 = 0,
    next_value_id: u32 = 1,
    next_block_id: u32 = 1,
    blocks: []const RawBlock = &.{.{}},
    block_count_override: ?u32 = null,
    values: []const RawValue = &.{.{}},
    value_count_override: ?u32 = null,
};

fn writeRawVoidType(writer: *format.Writer) !void {
    try writer.writeU8(@backingInt(types.Type.Kind.void));
    try writer.writeU16(0);
    try writer.writeU32(1);
    try writer.writeBool(false);
    try writer.writeU32(0);
}

fn buildRawModule(gpa: std.mem.Allocator, spec: RawModule) ![]u8 {
    var writer = format.Writer.init(gpa);
    errdefer writer.deinit();

    try writer.writeBytes(&format.magic);
    try writer.writeU32(format.version);
    const body_pos = try writer.beginSection();
    try writer.writeString(spec.name);

    const files_pos = try writer.beginSection();
    try writer.writeU32(0);
    try writer.endSection(files_pos);

    const callconv_pos = try writer.beginSection();
    try writer.writeU32(0);
    try writer.endSection(callconv_pos);

    const strategy_pos = try writer.beginSection();
    try writer.writeU32(0);
    try writer.endSection(strategy_pos);

    const alias_pos = try writer.beginSection();
    const alias_count = spec.alias_count_override orelse @as(u32, @intCast(spec.alias_names.len));
    try writer.writeU32(alias_count);
    if (spec.alias_count_override == null) {
        for (spec.alias_names) |alias| {
            try writer.writeString(alias);
            try writer.writeU32(0);
        }
    }
    try writer.endSection(alias_pos);

    const globals_pos = try writer.beginSection();
    try writer.writeU32(0);
    try writer.endSection(globals_pos);

    const functions_pos = try writer.beginSection();
    try writer.writeU32(1);
    const func_pos = try writer.beginSection();
    try writer.writeU32(0);
    try writer.writeString("f");
    try writer.writeU8(0);
    try writeRawVoidType(&writer);
    try writer.writeOptionalString(null);
    try writer.writeU8(0);
    try writer.writeU8(spec.entry_tag);
    if (spec.entry_tag == 1) {
        try writer.writeU32(spec.entry_block_id);
    }
    try writer.writeU32(spec.next_value_id);
    try writer.writeU32(spec.next_block_id);
    try writer.writeU32(0);

    const block_count = spec.block_count_override orelse @as(u32, @intCast(spec.blocks.len));
    try writer.writeU32(block_count);
    if (spec.block_count_override == null) {
        for (spec.blocks) |block| {
            try writer.writeU32(block.id);
            try writer.writeOptionalString(block.name);
            try writer.writeBool(block.sealed);
            try writer.writeCount(block.param_ids.len);
            for (block.param_ids) |param_id| {
                try writer.writeU32(param_id);
            }
            try writer.writeCount(block.inst_ids.len);
            for (block.inst_ids) |value_id| {
                try writer.writeU32(value_id);
            }
        }
    }

    const value_count = spec.value_count_override orelse @as(u32, @intCast(spec.values.len));
    try writer.writeU32(value_count);
    if (spec.value_count_override == null) {
        for (spec.values) |value| {
            try writer.writeU32(value.id);
            if (value.type_raw) |raw| {
                try writer.writeBytes(raw);
            } else {
                try writeRawVoidType(&writer);
            }
            try writer.writeU8(value.op_tag);
            try writer.writeOptionalString(value.name);
            try writer.writeU16(value.flags);
            try writer.writeU16(0);
            try writer.writeBool(false);
            try writer.writeU8(0);
            try writer.writeU8(value.block_tag);
            if (value.block_tag == 1) {
                try writer.writeU32(value.block_id);
            }
            try writer.writeU32(value.param_index);
            try writer.writeU32(value.operand_count_override orelse @as(u32, @intCast(value.operands.len)));
            if (value.operand_count_override == null) {
                for (value.operands) |operand_id| {
                    try writer.writeU32(operand_id);
                }
            }
            try writer.writeU32(0);
            try writer.writeU8(value.extra_tag);
            try writer.writeBytes(value.extra_payload);
        }
    }

    try writer.endSection(func_pos);
    try writer.endSection(functions_pos);
    try writer.endSection(body_pos);
    return writer.toOwnedSlice();
}

fn expectRawError(expected: anyerror, spec: RawModule) !void {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    const bytes = try buildRawModule(alloc, spec);
    defer alloc.free(bytes);
    try std.testing.expectError(expected, binary.decodeModule(alloc, &ctx, bytes));
}

test "binary corrupt header and truncation" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    const bytes = try buildRawModule(alloc, .{});
    defer alloc.free(bytes);

    try std.testing.expectError(error.UnexpectedEof, binary.decodeModule(alloc, &ctx, ""));
    try std.testing.expectError(error.UnexpectedEof, binary.decodeModule(alloc, &ctx, "IGB"));
    try std.testing.expectError(error.UnexpectedEof, binary.decodeModule(alloc, &ctx, "IGB\x00"));
    try std.testing.expectError(error.UnexpectedEof, binary.decodeModule(alloc, &ctx, bytes[0..7]));

    var cut: usize = 0;
    while (cut < bytes.len) : (cut += 1) {
        try std.testing.expectError(error.UnexpectedEof, binary.decodeModule(alloc, &ctx, bytes[0..cut]));
    }

    const bad_magic = try alloc.dupe(u8, bytes);
    defer alloc.free(bad_magic);
    bad_magic[0] = 'X';
    try std.testing.expectError(error.InvalidMagic, binary.decodeModule(alloc, &ctx, bad_magic));

    const bad_version = try alloc.dupe(u8, bytes);
    defer alloc.free(bad_version);
    bad_version[4] = 3;
    try std.testing.expectError(error.UnsupportedVersion, binary.decodeModule(alloc, &ctx, bad_version));

    const trailing = try alloc.alloc(u8, bytes.len + 1);
    defer alloc.free(trailing);
    @memcpy(trailing[0..bytes.len], bytes);
    trailing[bytes.len] = 0;
    try std.testing.expectError(error.TrailingData, binary.decodeModule(alloc, &ctx, trailing));
}

test "binary rejects unknown tags and invalid types" {
    const unknown_op = @as(u8, @intCast(@backingInt(ir.Op.fence) + 1));
    try expectRawError(error.InvalidOpTag, .{ .values = &.{.{ .op_tag = unknown_op }} });
    try expectRawError(error.InvalidExtraTag, .{ .values = &.{.{ .extra_tag = 200 }} });

    const bad_kind = [_]u8{ 9, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 };
    try expectRawError(error.InvalidTypeTag, .{ .values = &.{.{ .type_raw = &bad_kind }} });

    const zero_bits = [_]u8{ 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 };
    try expectRawError(error.InvalidType, .{ .values = &.{.{ .type_raw = &zero_bits }} });

    const zero_lanes = [_]u8{ 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try expectRawError(error.InvalidType, .{ .values = &.{.{ .type_raw = &zero_lanes }} });

    const vector_of_void = [_]u8{
        4, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0,
    };
    try expectRawError(error.InvalidType, .{ .values = &.{.{ .type_raw = &vector_of_void }} });

    const bad_cc = [_]u8{200};
    try expectRawError(error.InvalidCallingConvention, .{ .values = &.{.{ .op_tag = @backingInt(ir.Op.call), .extra_tag = 6, .extra_payload = &bad_cc }} });

    const bad_pred = [_]u8{200};
    try expectRawError(error.InvalidCmpPred, .{ .values = &.{.{ .extra_tag = 3, .extra_payload = &bad_pred }} });

    const bad_callee = [_]u8{ 0, 0, 0, 200 };
    try expectRawError(error.InvalidCalleeTag, .{ .values = &.{.{ .op_tag = @backingInt(ir.Op.call), .extra_tag = 6, .extra_payload = &bad_callee }} });

    var type_writer = format.Writer.init(alloc);
    defer type_writer.deinit();
    var depth: usize = 0;
    while (depth < 100) : (depth += 1) {
        try type_writer.writeU8(4);
        try type_writer.writeU16(0);
        try type_writer.writeU32(1);
        try type_writer.writeBool(false);
        try type_writer.writeU32(0);
    }
    try type_writer.writeU8(1);
    try type_writer.writeU16(8);
    try type_writer.writeU32(1);
    try type_writer.writeBool(false);
    try type_writer.writeU32(0);
    const deep_type = try type_writer.toOwnedSlice();
    defer alloc.free(deep_type);
    try expectRawError(error.TypeTooDeep, .{ .values = &.{.{ .type_raw = deep_type }} });
}

test "binary rejects huge counts and invalid ids" {
    try expectRawError(error.CountExceedsInput, .{ .alias_count_override = std.math.maxInt(u32) });
    try expectRawError(error.CountExceedsInput, .{ .block_count_override = std.math.maxInt(u32) });
    try expectRawError(error.CountExceedsInput, .{ .value_count_override = std.math.maxInt(u32) });
    try expectRawError(error.CountExceedsInput, .{ .values = &.{.{ .operand_count_override = std.math.maxInt(u32) }} });

    try expectRawError(error.ValueIdOutOfRange, .{ .next_value_id = 0 });
    try expectRawError(error.BlockIdOutOfRange, .{ .blocks = &.{.{ .id = 1 }}, .next_block_id = 1 });
    try expectRawError(error.DuplicateValueId, .{ .values = &.{ .{}, .{} } });
    try expectRawError(error.DuplicateBlockId, .{ .blocks = &.{ .{}, .{} }, .next_block_id = 2 });
    try expectRawError(error.UnknownBlockId, .{ .entry_block_id = 9 });
    try expectRawError(error.UnknownBlockId, .{ .values = &.{.{ .block_id = 9 }} });
    try expectRawError(error.UnknownValueId, .{ .values = &.{.{ .operands = &.{9} }} });
    try expectRawError(error.UnknownValueId, .{ .blocks = &.{.{ .inst_ids = &.{9} }} });
}

test "binary rejects invalid edges" {
    const missing_arg = [_]u8{ 0, 0, 0, 0, 1, 0, 0, 0, 0 };
    try expectRawError(error.MissingEdgeArg, .{ .values = &.{.{ .op_tag = @backingInt(ir.Op.br), .extra_tag = 8, .extra_payload = &missing_arg }} });

    const unknown_block = [_]u8{ 99, 0, 0, 0, 0, 0, 0, 0 };
    try expectRawError(error.UnknownBlockId, .{ .values = &.{.{ .op_tag = @backingInt(ir.Op.br), .extra_tag = 8, .extra_payload = &unknown_block }} });

    const unknown_value = [_]u8{ 0, 0, 0, 0, 1, 0, 0, 0, 1, 55, 0, 0, 0 };
    try expectRawError(error.UnknownValueId, .{ .values = &.{.{ .op_tag = @backingInt(ir.Op.br), .extra_tag = 8, .extra_payload = &unknown_value }} });

    const bad_arg_tag = [_]u8{ 0, 0, 0, 0, 1, 0, 0, 0, 7 };
    try expectRawError(error.InvalidEdgeArgTag, .{ .values = &.{.{ .op_tag = @backingInt(ir.Op.br), .extra_tag = 8, .extra_payload = &bad_arg_tag }} });
}

test "binary rejects inconsistent block lists" {
    try expectRawError(error.InvalidBlockLink, .{ .blocks = &.{.{ .inst_ids = &.{0} }}, .values = &.{.{ .block_tag = 0 }} });
    try expectRawError(error.DuplicateInstructionReference, .{ .blocks = &.{.{ .inst_ids = &.{ 0, 0 } }}, .values = &.{.{ .operands = &.{} }} });
    try expectRawError(error.UnreferencedInstruction, .{ .blocks = &.{.{ .inst_ids = &.{} }} });
    try expectRawError(error.InvalidBlockInstruction, .{ .values = &.{.{ .op_tag = @backingInt(ir.Op.param), .name = "p" }} });
}

test "binary round-trip wide constants" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(alloc);
    try source.appendSlice(alloc,
        \\func @c24() -> i24 {
        \\  entry:
        \\    %v = const.i24 0x123456
        \\    ret %v
        \\}
        \\func @c128() -> i128 {
        \\  entry:
        \\    %v = const.i128 -170141183460469231731687303715884105728
        \\    ret %v
        \\}
        \\func @c256() -> i256 {
        \\  entry:
        \\    %v = const.i256 -1
        \\    ret %v
        \\}
        \\func @c1024() -> i1024 {
        \\  entry:
        \\    %v = const.i1024 0x0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
        \\    ret %v
        \\}
        \\func @maxwide() -> i65535 {
        \\  entry:
        \\    %v = const.i65535 0x7
    );
    for (0..16383) |_| try source.append(alloc, 'f');
    try source.appendSlice(alloc,
        \\
        \\    ret %v
        \\}
        \\
    );

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source.items);
    try expectRoundTrip(&ctx, module);

    const bytes = try binary.encodeModule(alloc, module);
    defer alloc.free(bytes);
    const decoded = try binary.decodeModule(alloc, &ctx, bytes);
    const max_func = decoded.findFunction("maxwide").?;
    const value = max_func.values.items[0];
    try std.testing.expectEqual(@as(usize, 8192), value.extra.int_const.len);
    try std.testing.expectEqual(@as(u8, 0x7f), value.extra.int_const[8191]);
    const c24 = decoded.findFunction("c24").?;
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 0x56, 0x34, 0x12 },
        c24.values.items[0].extra.int_const,
    );
}

test "binary rejects invalid wide constant encoding" {
    const i8_type = [_]u8{ 1, 8, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 };
    const i7_type = [_]u8{ 1, 7, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 };

    const zero_len = [_]u8{ 0, 0, 0, 0 };
    try expectRawError(error.InvalidIntConstLength, .{
        .values = &.{.{ .type_raw = &i8_type, .extra_tag = 1, .extra_payload = &zero_len }},
    });

    const long_len = [_]u8{ 2, 0, 0, 0, 0, 0 };
    try expectRawError(error.InvalidIntConstLength, .{
        .values = &.{.{ .type_raw = &i8_type, .extra_tag = 1, .extra_payload = &long_len }},
    });

    const noncanonical = [_]u8{ 1, 0, 0, 0, 0x80 };
    try expectRawError(error.InvalidIntConst, .{
        .values = &.{.{ .type_raw = &i7_type, .extra_tag = 1, .extra_payload = &noncanonical }},
    });

    const on_void = [_]u8{ 1, 0, 0, 0, 0 };
    try expectRawError(error.InvalidIntConst, .{
        .values = &.{.{ .extra_tag = 1, .extra_payload = &on_void }},
    });

    const truncated = [_]u8{ 1, 0, 0, 0 };
    try expectRawError(error.UnexpectedEof, .{
        .values = &.{.{ .type_raw = &i8_type, .extra_tag = 1, .extra_payload = &truncated }},
    });
}
