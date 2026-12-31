const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");

const alloc = std.testing.allocator;

// NOTE: the loop of CoreMark's `crcu8`, which feeds one data bit into the state on each round.
const data_bit_source =
    \\func @crc(%data: i32, %state: i32) -> i32 {
    \\entry:
    \\  %zero = const.i32 0
    \\  %one = const.i32 1
    \\  %eight = const.i32 8
    \\  %poly = const.i32 16386
    \\  %top = const.i32 32768
    \\  %low = const.i32 32767
    \\  %byte = const.i32 255
    \\  %half = const.i32 65535
    \\  %d = and.i32 %data, %byte
    \\  %c = and.i32 %state, %half
    \\  br loop(%zero, %d, %c)
    \\loop(%k: i32, %x: i32, %s: i32):
    \\  %more = icmp.ult.i32 %k, %eight
    \\  brif %more, body, exit(%s)
    \\body:
    \\  %mixed = xor.i32 %x, %s
    \\  %bit = and.i32 %mixed, %one
    \\  %next_x = lshr.i32 %x, %one
    \\  %set = icmp.eq.i32 %bit, %one
    \\  brif %set, taken, skipped
    \\taken:
    \\  %fed = xor.i32 %s, %poly
    \\  br join(%fed, %one)
    \\skipped:
    \\  br join(%s, %zero)
    \\join(%t: i32, %carry: i32):
    \\  %shifted = lshr.i32 %t, %one
    \\  %carried = icmp.ne.i32 %carry, %zero
    \\  %with = or.i32 %shifted, %top
    \\  %without = and.i32 %shifted, %low
    \\  %next = select %carried, %with, %without
    \\  %next_k = add.i32 %k, %one
    \\  br loop(%next_k, %next_x, %next)
    \\exit(%r: i32):
    \\  ret %r
    \\}
;

const msb_source =
    \\func @crc(%data: i32, %state: i32) -> i32 {
    \\entry:
    \\  %zero = const.i32 0
    \\  %one = const.i32 1
    \\  %seven = const.i32 7
    \\  %fifteen = const.i32 15
    \\  %poly = const.i32 32773
    \\  %half = const.i32 65535
    \\  %c = and.i32 %state, %half
    \\  br loop(%seven, %c)
    \\loop(%k: i32, %s: i32):
    \\  %shifted_data = lshr.i32 %data, %k
    \\  %high = lshr.i32 %s, %fifteen
    \\  %mixed = xor.i32 %shifted_data, %high
    \\  %bit = and.i32 %mixed, %one
    \\  %all = sub.i32 %zero, %bit
    \\  %delta = and.i32 %all, %poly
    \\  %doubled = shl.i32 %s, %one
    \\  %kept = and.i32 %doubled, %half
    \\  %next = xor.i32 %kept, %delta
    \\  %next_k = sub.i32 %k, %one
    \\  %more = icmp.sge.i32 %next_k, %zero
    \\  brif %more, loop(%next_k, %next), exit(%next)
    \\exit(%r: i32):
    \\  ret %r
    \\}
;

fn parseValid(ctx: *ir.Context, source: []const u8) !*ir.Module {
    const module = try text.parseModule(alloc, ctx, source);
    try verifier.verifyModule(alloc, module);
    return module;
}

fn expectTables(module: *ir.Module, expected: bool) !void {
    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    try std.testing.expectEqual(expected, std.mem.indexOf(u8, printed, "__ingot_table_") != null);
}

const Compiled = struct {
    ctx: ir.Context,
    jit: jit_mod.Jit,

    fn init(self: *Compiled, source: []const u8, level: u8) !*anyopaque {
        self.ctx = try ir.Context.init(alloc);
        self.jit = jit_mod.Jit.init(alloc);
        const module = try parseValid(&self.ctx, source);
        if (level != 0) {
            try optimize.optimizeModule(alloc, module, level);
            try verifier.verifyModule(alloc, module);
            try expectTables(module, true);
        }
        try self.jit.addModule(module, .{ .opt_level = level });
        return self.jit.lookup("crc") orelse error.MissingFunction;
    }

    fn deinit(self: *Compiled) void {
        self.jit.deinit();
        self.ctx.deinit();
    }
};

fn expectAllInputsEqual(source: []const u8) !void {
    const Crc = *const fn (u32, u32) callconv(.c) u32;
    var plain: Compiled = undefined;
    const reference: Crc = @ptrCast(@alignCast(try plain.init(source, 0)));
    defer plain.deinit();
    var optimized: Compiled = undefined;
    const table: Crc = @ptrCast(@alignCast(try optimized.init(source, 2)));
    defer optimized.deinit();

    for (0..256) |data| {
        for (0..65536) |state| {
            const expected = reference(@intCast(data), @intCast(state));
            const actual = table(@intCast(data), @intCast(state));
            if (expected != actual) return std.testing.expectEqual(expected, actual);
        }
    }
}

test "CRC loop fed one data bit a round matches on every input" {
    try expectAllInputsEqual(data_bit_source);
}

test "non-reflected CRC loop indexing its data matches on every input" {
    try expectAllInputsEqual(msb_source);
}

// NOTE: `step` computes `%next` from the state `%s`.
fn wordSource(comptime bits: []const u8, comptime rounds: []const u8, comptime step: []const u8) []const u8 {
    return "func @crc(%data: i" ++ bits ++ ", %state: i" ++ bits ++ ") -> i" ++ bits ++ " {\n" ++
        "entry:\n" ++
        "  %zero = const.i" ++ bits ++ " 0\n" ++
        "  %one = const.i" ++ bits ++ " 1\n" ++
        "  %rounds = const.i" ++ bits ++ " " ++ rounds ++ "\n" ++
        "  %start = xor.i" ++ bits ++ " %state, %data\n" ++
        "  br loop(%zero, %start)\n" ++
        "loop(%k: i" ++ bits ++ ", %s: i" ++ bits ++ "):\n" ++
        step ++
        "  %next_k = add.i" ++ bits ++ " %k, %one\n" ++
        "  %more = icmp.ult.i" ++ bits ++ " %next_k, %rounds\n" ++
        "  brif %more, loop(%next_k, %next), exit(%next)\n" ++
        "exit(%r: i" ++ bits ++ "):\n" ++
        "  ret %r\n" ++
        "}\n";
}

const reflected32 = wordSource("32", "32",
    \\  %poly = const.i32 -2097792136
    \\  %bit = and.i32 %s, %one
    \\  %delta = mul.i32 %bit, %poly
    \\  %shifted = lshr.i32 %s, %one
    \\  %next = xor.i32 %shifted, %delta
    \\
);

const straight64 = wordSource("64", "64",
    \\  %poly = const.i64 4823827439813736083
    \\  %negative = icmp.slt.i64 %s, %zero
    \\  %shifted = shl.i64 %s, %one
    \\  %fed = xor.i64 %shifted, %poly
    \\  %next = select %negative, %fed, %shifted
    \\
);

fn expectRandomInputsEqual(comptime Int: type, source: []const u8) !void {
    const Crc = *const fn (Int, Int) callconv(.c) Int;
    var plain: Compiled = undefined;
    const reference: Crc = @ptrCast(@alignCast(try plain.init(source, 0)));
    defer plain.deinit();
    var optimized: Compiled = undefined;
    const table: Crc = @ptrCast(@alignCast(try optimized.init(source, 2)));
    defer optimized.deinit();

    var prng = std.Random.DefaultPrng.init(0x1d0f);
    const random = prng.random();
    for (0..100_000) |_| {
        const data = random.int(Int);
        const state = random.int(Int);
        try std.testing.expectEqual(reference(data, state), table(data, state));
    }
}

test "CRC loops over whole words match on random inputs" {
    try expectRandomInputsEqual(u32, reflected32);
    try expectRandomInputsEqual(u64, straight64);
}

test "CRC loops are kept when optimizing for size" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseValid(&ctx, data_bit_source);
    try optimize.optimizeModuleWithOptions(alloc, module, 2, .{ .optimize_size = true });
    try verifier.verifyModule(alloc, module);
    try expectTables(module, false);
}

test "a loop with carries is not a table" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseValid(&ctx, wordSource("32", "8",
        \\  %halved = lshr.i32 %s, %one
        \\  %mixed = xor.i32 %s, %halved
        \\  %next = add.i32 %mixed, %s
        \\
    ));
    try optimize.optimizeModule(alloc, module, 2);
    try verifier.verifyModule(alloc, module);
    try expectTables(module, false);
}
