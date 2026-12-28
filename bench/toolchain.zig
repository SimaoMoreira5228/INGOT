const std = @import("std");
const process = @import("process.zig");
const object_size = @import("object_size.zig");

const Io = std.Io;

pub const harness_object = "harness.o";

pub const Compiler = enum {
    ingot,
    gcc,
    clang,
};

pub const compilers = std.enums.values(Compiler);

pub const Frontend = union(enum) {
    crucible: []const u8,
    cproc: []const u8,
};

pub const Status = enum {
    ok,
    missing,
    compile_failed,
    link_failed,
    crashed,
    wrong_result,
    timeout,
};

pub const Cost = struct {
    wall_ns: u64 = 0,
    cpu_ns: u64 = 0,
    peak_rss: u64 = 0,

    fn add(self: Cost, other: Cost) Cost {
        return .{
            .wall_ns = self.wall_ns + other.wall_ns,
            .cpu_ns = self.cpu_ns + other.cpu_ns,
            .peak_rss = @max(self.peak_rss, other.peak_rss),
        };
    }

    fn best(self: Cost, other: Cost) Cost {
        return .{
            .wall_ns = @min(self.wall_ns, other.wall_ns),
            .cpu_ns = @min(self.cpu_ns, other.cpu_ns),
            .peak_rss = @max(self.peak_rss, other.peak_rss),
        };
    }
};

pub const Compiled = struct {
    status: Status = .ok,
    frontend: Cost = .{},
    backend: Cost = .{},
    total: Cost = .{},
    text_size: u64 = 0,
};

pub const Limits = struct {
    repeats: u32,
    guarded: bool,
};

const guard = [_][]const u8{ "timeout", "300", "prlimit", "--as=4294967296", "--" };
const slow_ns = std.time.ns_per_s;

const Stage = struct {
    status: Status,
    cost: Cost,
};

pub const Toolchain = struct {
    ingot: []const u8,
    frontend: Frontend,
    avx2: bool = false,
    gcc: []const u8,
    clang: ?[]const u8,

    pub fn compile(
        self: Toolchain,
        io: Io,
        dir: Io.Dir,
        compiler: Compiler,
        source: []const u8,
        opt_level: u8,
        limits: Limits,
    ) !Compiled {
        var result: Compiled = .{};
        var index: u32 = 0;
        while (index < limits.repeats) : (index += 1) {
            const current = try self.compileOnce(io, dir, compiler, source, opt_level, limits.guarded);
            if (current.status != .ok) return current;

            if (index == 0) {
                result = current;
            } else {
                result.frontend = result.frontend.best(current.frontend);
                result.backend = result.backend.best(current.backend);
                result.total = result.total.best(current.total);
            }
            if (result.total.wall_ns > slow_ns) break;
        }

        if (compiler != .ingot) {
            result.backend = .{
                .wall_ns = result.total.wall_ns -| result.frontend.wall_ns,
                .cpu_ns = result.total.cpu_ns -| result.frontend.cpu_ns,
                .peak_rss = result.total.peak_rss,
            };
        }
        result.text_size = try object_size.textSize(io, dir, objectName(compiler));
        return result;
    }

    pub fn link(self: Toolchain, io: Io, dir: Io.Dir, compiler: Compiler) !Status {
        const usage = try process.run(io, dir, &.{ self.gcc, harness_object, objectName(compiler), "-o", executableName(compiler) });
        if (!usage.term.success()) return .link_failed;
        return .ok;
    }

    fn compileOnce(
        self: Toolchain,
        io: Io,
        dir: Io.Dir,
        compiler: Compiler,
        source: []const u8,
        opt_level: u8,
        guarded: bool,
    ) !Compiled {
        var opt_buffer: [4]u8 = undefined;
        const opt = try std.fmt.bufPrint(&opt_buffer, "-O{d}", .{opt_level});
        const object = objectName(compiler);

        if (compiler != .ingot) {
            const path = if (compiler == .gcc) self.gcc else self.clang orelse return .{ .status = .missing };
            const syntax = try stage(io, dir, guarded, &.{ path, opt, "-fsyntax-only", source });
            if (syntax.status != .ok) return .{ .status = syntax.status };

            const argv = [_][]const u8{ path, opt, "-c", source, "-o", object, "-mavx2" };
            const full = try stage(io, dir, guarded, argv[0 .. argv.len - @intFromBool(!self.avx2)]);
            return .{
                .status = full.status,
                .frontend = syntax.cost,
                .total = full.cost,
            };
        }

        var frontend: Cost = .{};
        switch (self.frontend) {
            .crucible => |path| {
                const emitted = try stage(io, dir, guarded, &.{ path, "--emit-ir", opt, source, "-o", "unit.ig" });
                if (emitted.status != .ok) return .{ .status = emitted.status };
                frontend = emitted.cost;
            },
            .cproc => |path| {
                const emitted = try stage(io, dir, guarded, &.{ path, "-emit-qbe", "-o", "unit.qbe", source });
                if (emitted.status != .ok) return .{ .status = emitted.status };
                const imported = try stage(io, dir, guarded, &.{ self.ingot, "from-qbe", "unit.qbe", "-o", "unit.ig" });
                if (imported.status != .ok) return .{ .status = imported.status };
                frontend = emitted.cost.add(imported.cost);
            },
        }

        // NOTE: hardening is off because gcc and clang add none by default.
        const argv = [_][]const u8{ self.ingot, "compile", opt, "--no-hardening", "unit.ig", "-o", object, "--features=avx2" };
        const backend = try stage(io, dir, guarded, argv[0 .. argv.len - @intFromBool(!self.avx2)]);
        return .{
            .status = backend.status,
            .frontend = frontend,
            .backend = backend.cost,
            .total = frontend.add(backend.cost),
        };
    }
};

pub fn objectName(compiler: Compiler) []const u8 {
    return switch (compiler) {
        .ingot => "ingot.o",
        .gcc => "gcc.o",
        .clang => "clang.o",
    };
}

pub fn executableName(compiler: Compiler) []const u8 {
    return switch (compiler) {
        .ingot => "./ingot.bin",
        .gcc => "./gcc.bin",
        .clang => "./clang.bin",
    };
}

fn stage(io: Io, dir: Io.Dir, guarded: bool, argv: []const []const u8) !Stage {
    var buffer: [24][]const u8 = undefined;
    var count: usize = 0;
    if (guarded) {
        @memcpy(buffer[0..guard.len], &guard);
        count = guard.len;
    }
    @memcpy(buffer[count..][0..argv.len], argv);
    count += argv.len;

    const usage = try process.run(io, dir, buffer[0..count]);
    var status: Status = .ok;
    if (usage.timedOut()) {
        status = .timeout;
    } else if (!usage.term.success()) {
        status = .compile_failed;
        var message: [4096]u8 = undefined;
        const text = process.output(io, dir, &message) catch "(diagnostics too long)";
        std.debug.print("bench: {s} failed: {s}\n", .{ argv[0], text });
    }

    return .{
        .status = status,
        .cost = .{
            .wall_ns = usage.wall_ns,
            .cpu_ns = usage.cpu_ns,
            .peak_rss = usage.peak_rss,
        },
    };
}
