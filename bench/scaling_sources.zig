const std = @import("std");

const Writer = std.Io.Writer;

pub const Shape = struct {
    name: []const u8,
    base: u32,
    emit: *const fn (*Writer, u32) Writer.Error!void,
};

pub const shapes = [_]Shape{
    .{ .name = "straight", .base = 1000, .emit = straight },
    .{ .name = "diamonds", .base = 500, .emit = diamonds },
    .{ .name = "live", .base = 250, .emit = live },
    .{ .name = "functions", .base = 250, .emit = functions },
    .{ .name = "switch", .base = 500, .emit = switches },
    .{ .name = "memory", .base = 500, .emit = memory },
    .{ .name = "loops", .base = 100, .emit = loops },
};

const prelude = "#include <stdint.h>\n\n";

fn straight(writer: *Writer, count: u32) Writer.Error!void {
    try writer.writeAll(prelude ++ "uint64_t bench_kernel(uint64_t n) {\n    uint64_t a = n;\n    uint64_t b = n * 3 + 1;\n    uint64_t c = n * 5 + 2;\n");
    for (0..count) |i| {
        try writer.print("    a = (a ^ (b >> {d})) * {d}u + c;\n", .{ i % 31 + 1, i * 2 + 3 });
        try writer.print("    b += a ^ {d}u;\n    c = (c << 1) ^ b;\n", .{i});
    }
    try writer.writeAll("    return a ^ b ^ c;\n}\n");
}

fn diamonds(writer: *Writer, count: u32) Writer.Error!void {
    try writer.writeAll(prelude ++ "uint64_t bench_kernel(uint64_t n) {\n    uint64_t x = n * 0x9e3779b97f4a7c15ull;\n    uint64_t y = n;\n");
    for (0..count) |i| {
        try writer.print("    if (x & (1ull << {d})) {{\n        x = x * 3 + {d}u;\n    }} else {{\n        y ^= x + {d}u;\n        x >>= 1;\n    }}\n", .{ i % 17, i, i });
    }
    try writer.writeAll("    return x ^ y;\n}\n");
}

fn live(writer: *Writer, count: u32) Writer.Error!void {
    try writer.writeAll(prelude ++ "uint64_t bench_kernel(uint64_t n) {\n");
    for (0..count) |i| {
        try writer.print("    uint64_t v{d} = n * {d}u + {d}u;\n", .{ i, i * 2 + 1, i });
    }
    try writer.writeAll("    for (uint64_t step = 0; step < n; step++) {\n");
    for (0..count) |i| {
        try writer.print("        v{d} += v{d} ^ step;\n", .{ i, (i + 1) % count });
    }
    try writer.writeAll("    }\n    uint64_t acc = 0;\n");
    for (0..count) |i| {
        try writer.print("    acc = acc * 31 + v{d};\n", .{i});
    }
    try writer.writeAll("    return acc;\n}\n");
}

fn functions(writer: *Writer, count: u32) Writer.Error!void {
    try writer.writeAll(prelude);
    for (0..count) |i| {
        try writer.print(
            "uint64_t f{d}(uint64_t x) {{\n    uint64_t acc = {d}u;\n    for (uint64_t i = 0; i < (x & 7); i++) {{\n        if (i & 1) {{\n            acc += x * i;\n        }} else {{\n            acc ^= x + {d}u;\n        }}\n    }}\n    return acc + x;\n}}\n\n",
            .{ i, i, i },
        );
    }
    try writer.writeAll("uint64_t bench_kernel(uint64_t n) {\n    uint64_t x = n;\n");
    for (0..count) |i| {
        try writer.print("    x += f{d}(x);\n", .{i});
    }
    try writer.writeAll("    return x;\n}\n");
}

fn switches(writer: *Writer, count: u32) Writer.Error!void {
    try writer.writeAll(prelude ++ "uint64_t bench_kernel(uint64_t n) {\n    uint64_t x = n;\n    for (uint64_t step = 0; step < 1000; step++) {\n");
    try writer.print("        switch ((x + step) % {d}u) {{\n", .{count});
    for (0..count) |i| {
        try writer.print("        case {d}:\n            x = x * {d}u + (step >> {d});\n            break;\n", .{ i, i * 2 + 3, i % 13 });
    }
    try writer.writeAll("        default:\n            break;\n        }\n    }\n    return x;\n}\n");
}

fn memory(writer: *Writer, count: u32) Writer.Error!void {
    try writer.writeAll(prelude ++ "void mix(uint64_t *p, uint64_t *q) {\n");
    for (0..count) |i| {
        try writer.print("    p[{d}] += q[{d}] * {d}u;\n", .{ i % 64, (i * 7 + 1) % 64, i + 1 });
        try writer.print("    q[{d}] ^= p[{d}];\n", .{ (i * 5 + 3) % 64, (i * 11 + 2) % 64 });
    }
    try writer.writeAll("}\n\nuint64_t bench_kernel(uint64_t n) {\n    uint64_t data[96];\n    for (uint32_t i = 0; i < 96; i++) {\n        data[i] = n + i;\n    }\n    mix(data, data + (n & 31));\n");
    try writer.writeAll("    uint64_t acc = 0;\n    for (uint32_t i = 0; i < 96; i++) {\n        acc = acc * 31 + data[i];\n    }\n    return acc;\n}\n");
}

fn loops(writer: *Writer, count: u32) Writer.Error!void {
    try writer.writeAll(prelude ++ "uint64_t bench_kernel(uint64_t n) {\n    uint32_t data[64];\n    for (uint32_t i = 0; i < 64; i++) {\n        data[i] = (uint32_t)n + i;\n    }\n    uint64_t acc = n;\n");
    for (0..count) |i| {
        try writer.print("    for (uint64_t i = 0; i < n + {d}u; i++) {{\n        data[i & 63] += (uint32_t)acc + {d}u;\n        acc += data[(i + {d}u) & 63];\n    }}\n", .{ i % 5, i, i });
    }
    try writer.writeAll("    return acc;\n}\n");
}
