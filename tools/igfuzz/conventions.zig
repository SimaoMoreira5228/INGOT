const std = @import("std");
const Rng = @import("generator.zig").Rng;

const Allocator = std.mem.Allocator;

pub const clause = "callconv @fuzzed ";

const Arch = struct {
    name: []const u8,
    registers: []const []const u8,
    float_arguments: []const u8,
    result: []const u8,
};

const architectures = [_]Arch{
    .{
        .name = "x86_64",
        .registers = &.{ "rax", "rcx", "rdx", "rbx", "rsi", "rdi", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15" },
        .float_arguments = "xmm0 xmm1",
        .result = "rax",
    },
    .{
        .name = "aarch64",
        .registers = &.{ "x0", "x1", "x2", "x3", "x4", "x9", "x10", "x19", "x20", "x21", "x22", "x23", "x24", "x25" },
        .float_arguments = "d0 d1",
        .result = "x0",
    },
    .{
        .name = "riscv64",
        .registers = &.{ "a0", "a1", "a2", "a3", "a4", "a5", "s1", "s2", "s3", "s4", "s5", "t3", "t4", "t5" },
        .float_arguments = "fa0 fa1",
        .result = "a0",
    },
};

const argument_count = 5;
const max_registers = 14;
const stack_alignments = [_]u32{ 16, 32, 64, 256 };

// NOTE: arguments come from the front of a shuffled list, and preserved registers from the rest.
pub fn write(alloc: Allocator, out: *std.ArrayList(u8), rng: *Rng) !void {
    for (architectures) |arch| {
        var order: [max_registers][]const u8 = undefined;
        const registers = order[0..arch.registers.len];
        @memcpy(registers, arch.registers);
        for (0..registers.len - 1) |index| {
            const chosen = index + rng.below(registers.len - index);
            std.mem.swap([]const u8, &registers[index], &registers[chosen]);
        }

        try out.print(alloc, "callconv @fuzzed on {s} {{\n    args:", .{arch.name});
        for (registers[0..argument_count]) |register| {
            try out.print(alloc, " {s}", .{register});
        }
        try out.print(alloc, "\n    fp_args: {s}\n    returns: {s}\n    preserved:", .{ arch.float_arguments, arch.result });

        var preserved: usize = 0;
        for (registers[argument_count..]) |register| {
            if (std.mem.eql(u8, register, arch.result) or !rng.chance(1, 3)) continue;
            try out.print(alloc, " {s}", .{register});
            preserved += 1;
        }
        if (preserved == 0) try out.appendSlice(alloc, " none");
        const alignment = stack_alignments[rng.below(stack_alignments.len)];
        try out.print(alloc, "\n    stack: align {d}, no red zone\n}}\n", .{alignment});
    }
}
