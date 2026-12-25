const ir = @import("../mod.zig");
const format = @import("format.zig");

fn writeBarrier(writer: *format.Writer, barrier: ?ir.gc.Barrier) !void {
    try writer.writeOptionalString(if (barrier) |hooks| hooks.function else null);
    try writer.writeOptionalString(if (barrier) |hooks| hooks.flag else null);
}

fn readBarrier(reader: *format.Reader) !?ir.gc.Barrier {
    const function = try reader.readOptionalString();
    const flag = try reader.readOptionalString();
    if (function == null and flag == null) return null;
    return .{
        .function = function orelse return error.InvalidGcStrategy,
        .flag = flag orelse return error.InvalidGcStrategy,
    };
}

pub fn encodeStrategies(writer: *format.Writer, module: *ir.Module) !void {
    const section_pos = try writer.beginSection();
    try writer.writeCount(module.gc_strategies.items.len);
    for (module.gc_strategies.items) |strategy| {
        try writer.writeString(strategy.name);
        try writer.writeOptionalString(strategy.poll);
        try writeBarrier(writer, strategy.load);
        try writeBarrier(writer, strategy.store);
    }
    try writer.endSection(section_pos);
}

pub fn decodeStrategies(reader: *format.Reader, module: *ir.Module) !void {
    const count = try reader.readCount(9);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const name = try reader.readString();
        const poll = try reader.readOptionalString();
        const load = try readBarrier(reader);
        const store = try readBarrier(reader);
        _ = try module.addGcStrategy(.{ .name = name, .poll = poll, .load = load, .store = store });
    }
}
