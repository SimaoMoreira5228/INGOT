const ir = @import("../mod.zig");
const struct_text = @import("struct_text.zig");
const origin = @import("printer.zig");
const Printer = origin.Printer;

pub fn writeCall(self: *Printer, value: *ir.Value) !void {
    try self.write("call.");
    try self.writeType(value.ty);

    const info = value.extra.call;
    try struct_text.writeArgAbi(self, .{ .layout = info.result_layout });
    try self.writeCallingConvention(info.cc);
    if (info.tail) try self.write(" tail");
    if (info.nogc) try self.write(" nogc");
    try self.write(" ");

    var first_arg: usize = 0;
    switch (info.callee) {
        .function => |func| try self.print("@{s}", .{func.name}),
        .symbol => |name| try self.print("@{s}", .{name}),
        .indirect => {
            if (value.operands.len == 0) return;
            try self.writeOperand(value.operands[0]);
            first_arg = 1;
        },
    }

    try self.write("(");
    const args = if (first_arg <= value.operands.len) value.operands[first_arg..] else value.operands[0..0];
    for (args, 0..) |arg, i| {
        if (i > 0) try self.write(", ");
        if (info.named_args != null and info.named_args.? == i) try self.write("..., ");
        try self.writeOperand(arg);
        if (i < info.args_abi.len) try struct_text.writeArgAbi(self, info.args_abi[i]);
    }
    if (info.named_args != null and info.named_args.? == args.len) try self.write(if (args.len == 0) "..." else ", ...");
    try self.write(")");
}
