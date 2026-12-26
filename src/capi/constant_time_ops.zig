const std = @import("std");
const ir = @import("../ir/mod.zig");
const constant_time = @import("../analysis/constant_time.zig");
const capi = @import("mod.zig");

pub const Violation = extern struct {
    file: ?[*]const u8 = null,
    file_len: usize = 0,
    function: ?[*]const u8 = null,
    function_len: usize = 0,
    rule: ?[*]const u8 = null,
    line: u32 = 0,
    column: u32 = 0,
};

pub export fn ig_module_check_constant_time(module: ?*ir.Module, out: ?*Violation) capi.Status {
    const m = module orelse return .invalid_argument;
    const result = out orelse return .invalid_argument;
    result.* = .{};
    var violations: std.ArrayList(constant_time.Violation) = .empty;
    defer violations.deinit(m.ctx.gpa);
    constant_time.check(m.ctx.gpa, m, &violations) catch |err| return capi.statusFromError(err);
    if (violations.items.len == 0) return .ok;
    const first = violations.items[0];
    const loc = first.loc orelse ir.SourceLoc{};
    if (loc.file < m.source_files.items.len) {
        const file = m.source_files.items[loc.file];
        result.file = file.ptr;
        result.file_len = file.len;
    }
    result.function = first.function.name.ptr;
    result.function_len = first.function.name.len;
    const rule = first.rule.message();
    result.rule = rule.ptr;
    result.line = loc.line;
    result.column = loc.column;
    return .undefined_behavior;
}
