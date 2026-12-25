const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const entry_symbol = "igfuzz_entry";

const harness_source =
    \\#include <stdio.h>
    \\extern long long igfuzz_entry(void);
    \\int main(void) {
    \\    printf("%lld\n", igfuzz_entry());
    \\    return 0;
    \\}
    \\
;

pub const Target = enum {
    aarch64,
    riscv64,

    fn triple(self: Target) []const u8 {
        return switch (self) {
            .aarch64 => "aarch64-linux",
            .riscv64 => "riscv64-linux",
        };
    }

    fn linkerTriple(self: Target) []const u8 {
        return switch (self) {
            .aarch64 => "aarch64-linux-musl",
            .riscv64 => "riscv64-linux-musl",
        };
    }

    fn emulator(self: Target) []const u8 {
        return switch (self) {
            .aarch64 => "qemu-aarch64",
            .riscv64 => "qemu-riscv64",
        };
    }
};

pub const Outcome = struct {
    success: bool,
    stdout: []u8,
    stderr: []u8,
};

pub const Cross = struct {
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    root: []const u8,
    ingot: []const u8,
    target: Target,

    pub fn setUp(self: Cross) !void {
        try self.dir.writeFile(self.io, .{ .sub_path = "harness.c", .data = harness_source });
    }

    fn path(self: Cross, arena: Allocator, name: []const u8) ![]const u8 {
        return std.fs.path.join(arena, &.{ self.root, name });
    }

    fn run(self: Cross, arena: Allocator, argv: []const []const u8) !std.process.RunResult {
        return std.process.run(arena, self.io, .{ .argv = argv });
    }

    fn failure(self: Cross, comptime format: []const u8, args: anytype) !Outcome {
        return .{
            .success = false,
            .stdout = try self.gpa.alloc(u8, 0),
            .stderr = try std.fmt.allocPrint(self.gpa, format, args),
        };
    }

    // NOTE: the interpreter is the reference, and the mismatch line matches the one `ingot diff` prints.
    pub fn diff(self: Cross, text: []const u8, level: u8) !Outcome {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // NOTE: C already owns the name `main`.
        const renamed = try std.mem.replaceOwned(u8, arena, text, "@main(", "@" ++ entry_symbol ++ "(");
        try self.dir.writeFile(self.io, .{ .sub_path = "cross.ig", .data = renamed });

        const source = try self.path(arena, "cross.ig");
        const object = try self.path(arena, "cross.o");
        const binary = try self.path(arena, "cross");
        const harness = try self.path(arena, "harness.c");
        const flag = try std.fmt.allocPrint(arena, "-O{d}", .{level});

        const expected = try self.run(arena, &.{ self.ingot, "interp", "--func", entry_symbol, source });
        if (!expected.term.success()) return self.failure("interp failed: {s}", .{expected.stderr});

        const compiled = try self.run(arena, &.{
            self.ingot, "compile", flag, "--target", self.target.triple(), source, "-o", object,
        });
        if (!compiled.term.success()) return self.failure("compile failed: {s}", .{compiled.stderr});

        const linked = try self.run(arena, &.{
            "zig", "cc", "-target", self.target.linkerTriple(), "-static", harness, object, "-o", binary,
        });
        if (!linked.term.success()) return self.failure("link failed: {s}", .{linked.stderr});

        const actual = try self.run(arena, &.{ self.target.emulator(), binary });
        if (!actual.term.success()) return self.failure("mismatch: interp poison=false, target crashed\n", .{});
        if (!std.mem.eql(u8, expected.stdout, actual.stdout)) {
            return self.failure("mismatch: interp poison=false result={s}target result={s}", .{
                expected.stdout,
                actual.stdout,
            });
        }
        return .{ .success = true, .stdout = try self.gpa.alloc(u8, 0), .stderr = try self.gpa.alloc(u8, 0) };
    }
};
