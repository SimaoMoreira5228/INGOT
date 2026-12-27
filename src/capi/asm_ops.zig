const std = @import("std");
const ir = @import("../ir/mod.zig");
const types = @import("../ir/types.zig");
const capi = @import("mod.zig");
const compile = @import("compile.zig");
const object = @import("../emit/mod.zig");

const max_entries = 64;

pub const Problem = extern struct {
    file: ?[*]const u8 = null,
    file_len: usize = 0,
    function: ?[*]const u8 = null,
    function_len: usize = 0,
    line: u32 = 0,
    column: u32 = 0,
    message: [161]u8 = @splat(0),
};

pub export fn ig_module_check_asm(module: ?*ir.Module, target: ?*compile.Target, out: ?*Problem) capi.Status {
    const m = module orelse return .invalid_argument;
    const t = target orelse return .invalid_argument;
    const result = out orelse return .invalid_argument;
    result.* = .{};

    const found = object.inline_asm_check.check(m.ctx.gpa, m, t.arch) catch |err| return capi.statusFromError(err);
    const problem = found orelse return .ok;
    if (problem.loc.file < m.source_files.items.len) {
        const file = m.source_files.items[problem.loc.file];
        result.file = file.ptr;
        result.file_len = file.len;
    }
    result.function = problem.function.ptr;
    result.function_len = problem.function.len;
    result.line = problem.loc.line;
    result.column = problem.loc.column;
    @memcpy(result.message[0..problem.length], problem.message());
    return .unsupported;
}

fn strings(out: [][]const u8, given: ?[*]const ?[*:0]const u8, count: usize) ?[]const []const u8 {
    if (count == 0) return out[0..0];
    const list = given orelse return null;
    if (count > out.len) return null;
    for (out[0..count], list[0..count]) |*string, entry| {
        string.* = std.mem.span(entry orelse return null);
    }
    return out[0..count];
}

pub export fn ig_asm(
    builder: ?*capi.Builder,
    text: ?[*:0]const u8,
    outputs: ?[*]const ?[*:0]const u8,
    output_types: ?[*]const ?*const types.Type,
    output_count: usize,
    inputs: ?[*]const ?[*:0]const u8,
    input_values: ?[*]const ?*ir.Value,
    input_count: usize,
    clobbers: ?[*]const ?[*:0]const u8,
    clobber_count: usize,
) ?*ir.Value {
    const b = builder orelse return null;
    var output_strings: [max_entries][]const u8 = undefined;
    var input_strings: [max_entries][]const u8 = undefined;
    var clobber_strings: [max_entries][]const u8 = undefined;
    const info = ir.AsmInfo{
        .template = std.mem.span(text orelse return null),
        .outputs = strings(&output_strings, outputs, output_count) orelse return null,
        .inputs = strings(&input_strings, inputs, input_count) orelse return null,
        .clobbers = strings(&clobber_strings, clobbers, clobber_count) orelse return null,
    };

    var result_types: [max_entries]*const types.Type = undefined;
    var operands: [max_entries]*ir.Value = undefined;
    for (result_types[0..output_count], 0..) |*ty, index| {
        ty.* = (output_types orelse return null)[index] orelse return null;
    }
    for (operands[0..input_count], 0..) |*operand, index| {
        operand.* = (input_values orelse return null)[index] orelse return null;
    }
    return b.fb.inlineAsm(info, result_types[0..output_count], operands[0..input_count]) catch null;
}
