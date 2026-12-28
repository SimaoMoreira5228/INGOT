const std = @import("std");
const ir = @import("../mod.zig");
const origin = @import("parser.zig");
const Error = origin.Error;
const Parser = origin.Parser;

pub fn parseArgAbi(self: *Parser) Error!ir.ArgAbi {
    var abi = ir.ArgAbi{};
    if (self.matchIdent("byval")) {
        const name = try self.expect(.global);
        abi.layout = self.module.findLayout(name.text) orelse return error.InvalidType;
    }
    if (self.matchIdent("onstack")) {
        abi.place = .stack;
    } else if (self.matchIdent("inresult")) {
        abi.place = .result_register;
    } else if (self.matchIdent("asinteger")) {
        abi.place = .integer;
    } else if (self.matchIdent("block")) {
        const bytes = try self.expect(.int);
        try self.expectWord("align");
        const alignment = try self.expect(.int);
        abi.place = .{ .block = .{
            .bytes = std.fmt.parseInt(u32, bytes.text, 10) catch return error.InvalidType,
            .alignment = std.fmt.parseInt(u32, alignment.text, 10) catch return error.InvalidType,
        } };
    }
    return abi;
}

pub fn parseLayout(self: *Parser) Error!void {
    try self.expectWord("struct");
    const name = try self.expect(.global);
    try self.expectWord("size");
    const size = try self.expect(.int);
    try self.expectWord("align");
    const alignment = try self.expect(.int);
    _ = try self.expect(.lbrace);

    var fields: std.ArrayList(ir.StructField) = .empty;
    defer fields.deinit(self.gpa);
    while (!self.check(.rbrace)) {
        const ty = try self.parseType();
        const offset = try self.expect(.int);
        try fields.append(self.gpa, .{
            .ty = ty,
            .offset = std.fmt.parseInt(u32, offset.text, 10) catch return error.InvalidType,
        });
        if (!self.match(.comma)) break;
    }
    _ = try self.expect(.rbrace);

    _ = self.module.addLayout(.{
        .name = name.text,
        .size = std.fmt.parseInt(u32, size.text, 10) catch return error.InvalidType,
        .alignment = std.fmt.parseInt(u32, alignment.text, 10) catch return error.InvalidType,
        .fields = fields.items,
    }) catch return error.InvalidType;
}
