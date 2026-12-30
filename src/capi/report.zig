const std = @import("std");
const object = @import("../emit/mod.zig");
const ir = @import("../ir/mod.zig");

const CodegenReport = object.CodegenReport;

// NOTE: emits the object, and appends what code generation did to the file at `path` when there is one,
// so the translation units of a build share it.
pub fn emitObject(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    options: object.CompileOptions,
    arch: object.Arch,
    format: object.ObjectFormat,
    path: ?[*:0]const u8,
) ![]u8 {
    const report_path = path orelse return object.emitObjectBytesForArchFormat(gpa, module, options, arch, format);

    var report = CodegenReport.init(gpa);
    defer report.deinit();
    var reporting = options;
    reporting.report = &report;
    const bytes = try object.emitObjectBytesForArchFormat(gpa, module, reporting, arch, format);
    errdefer gpa.free(bytes);
    try append(report_path, try report.serialize());
    return bytes;
}

// NOTE: one `write` to a descriptor in append mode, so that parallel builds do not interleave.
fn append(path: [*:0]const u8, text: []const u8) !void {
    if (text.len == 0) return;
    const flags = std.c.O{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true };
    const descriptor = std.c.open(path, flags, @as(std.c.mode_t, 0o644));
    if (descriptor < 0) return error.ReportNotWritten;
    const written = std.c.write(descriptor, text.ptr, text.len);
    if (std.c.close(descriptor) != 0 or written != text.len) return error.ReportNotWritten;
}
