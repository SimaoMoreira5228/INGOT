const std = @import("std");
const ir = @import("../ir/mod.zig");
const x86_codegen = @import("../backend/x86_64/mod.zig");
const emit = @import("mod.zig");

const max_operands = 16;

pub const Problem = struct {
    function: []const u8,
    loc: ir.SourceLoc,
    buffer: [160]u8 = undefined,
    length: usize = 0,

    pub fn message(self: *const Problem) []const u8 {
        return self.buffer[0..self.length];
    }

    fn describe(self: *Problem, comptime format: []const u8, args: anytype) void {
        var writer = std.Io.Writer.fixed(&self.buffer);
        // NOTE: a long template line is cut off.
        writer.print(format, args) catch {};
        self.length = writer.buffered().len;
    }
};

// NOTE: the first `asm` statement that the backend for `arch` would refuse, so that a front end can name it.
pub fn check(gpa: std.mem.Allocator, module: *const ir.Module, arch: emit.Arch) !?Problem {
    for (module.functions.items) |func| {
        for (func.blocks.items) |block| {
            var current = block.first;
            while (current) |value| : (current = value.next) {
                if (value.op != .asm_ or value.extra.asm_.isBlank()) continue;
                var problem = Problem{ .function = func.name, .loc = value.source_loc orelse .{} };
                if (try refuse(gpa, value, arch, &problem)) return problem;
            }
        }
    }
    return null;
}

fn refuse(gpa: std.mem.Allocator, value: *const ir.Value, arch: emit.Arch, problem: *Problem) !bool {
    if (arch != .x86_64) {
        problem.describe("inline asm with instructions is only supported on x86-64", .{});
        return true;
    }

    const info = value.extra.asm_;
    var wide: [max_operands]bool = @splat(false);
    const count = info.outputs.len + info.inputs.len;
    if (count > max_operands) {
        problem.describe("inline asm takes at most {d} operands", .{max_operands});
        return true;
    }
    for (0..info.outputs.len) |index| {
        const ty = if (value.ty.isTuple()) value.ty.elems[index] else value.ty;
        if (!fitsRegister(ty)) return refuseType(problem);
        wide[index] = ty.isPointer() or ty.bits == 64;
    }
    for (value.operands, info.outputs.len..) |input, index| {
        if (!fitsRegister(input.ty)) return refuseType(problem);
        wide[index] = input.ty.isPointer() or input.ty.bits == 64;
    }

    const rejection = try x86_codegen.inline_asm.rejected(gpa, info, wide[0..count]) orelse return false;
    if (rejection.text.len == 0) {
        problem.describe("unsupported inline asm {s}", .{rejection.what});
    } else {
        problem.describe("unsupported inline asm {s} \"{s}\"", .{ rejection.what, rejection.text });
    }
    return true;
}

fn fitsRegister(ty: *const ir.Type) bool {
    return ty.isPointer() or (ty.isInt() and ty.bits <= 64);
}

fn refuseType(problem: *Problem) bool {
    problem.describe("inline asm operands must be integers or pointers of at most 64 bits", .{});
    return true;
}
