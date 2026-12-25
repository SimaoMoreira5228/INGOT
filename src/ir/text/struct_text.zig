const ir = @import("../mod.zig");
const Printer = @import("printer.zig").Printer;

pub fn writeArgAbi(printer: *Printer, abi: ir.ArgAbi) !void {
    if (abi.layout) |layout| try printer.print(" byval @{s}", .{layout.name});
    if (abi.on_stack) try printer.write(" onstack");
}

pub fn writeLayout(printer: *Printer, layout: *const ir.StructLayout, indent: usize) !void {
    try printer.writeSpaces(indent);
    try printer.print("struct @{s} size {d} align {d} {{ ", .{ layout.name, layout.size, layout.alignment });
    for (layout.fields, 0..) |field, i| {
        if (i > 0) try printer.write(", ");
        try printer.writeType(field.ty);
        try printer.print(" {d}", .{field.offset});
    }
    try printer.write(" }\n");
}
