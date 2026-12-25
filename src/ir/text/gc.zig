const ir = @import("../mod.zig");
const syntax = @import("syntax.zig");
const parser_mod = @import("parser.zig");

const Parser = parser_mod.Parser;
const Error = parser_mod.Error;

const eq = syntax.eq;

fn parseBarrier(p: *Parser) Error!ir.gc.Barrier {
    const function = try p.expect(.global);
    try p.expectWord("when");
    const flag = try p.expect(.global);
    return .{ .function = function.text, .flag = flag.text };
}

pub fn parseStrategy(p: *Parser) Error!void {
    try p.expectWord("gcstrategy");
    const name = try p.expect(.string);
    _ = try p.expect(.lbrace);

    var strategy = ir.gc.Strategy{ .name = name.text };
    while (!p.check(.rbrace)) {
        const key = try p.expect(.ident);
        _ = try p.expect(.colon);
        if (eq(key.text, "poll") and strategy.poll == null) {
            strategy.poll = (try p.expect(.global)).text;
        } else if (eq(key.text, "load") and strategy.load == null) {
            strategy.load = try parseBarrier(p);
        } else if (eq(key.text, "store") and strategy.store == null) {
            strategy.store = try parseBarrier(p);
        } else {
            return error.InvalidGcStrategy;
        }
    }
    _ = try p.expect(.rbrace);

    _ = try p.module.addGcStrategy(strategy);
}

pub fn writeStrategy(printer: anytype, strategy: *const ir.gc.Strategy, indent: usize) !void {
    try printer.writeSpaces(indent);
    try printer.print("gcstrategy \"{s}\" {{\n", .{strategy.name});
    if (strategy.poll) |symbol| {
        try printer.writeSpaces(indent + 2);
        try printer.print("poll: @{s}\n", .{symbol});
    }
    if (strategy.load) |hooks| {
        try printer.writeSpaces(indent + 2);
        try printer.print("load: @{s} when @{s}\n", .{ hooks.function, hooks.flag });
    }
    if (strategy.store) |hooks| {
        try printer.writeSpaces(indent + 2);
        try printer.print("store: @{s} when @{s}\n", .{ hooks.function, hooks.flag });
    }
    try printer.writeSpaces(indent);
    try printer.write("}\n");
}
