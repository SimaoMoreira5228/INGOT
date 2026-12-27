pub const Kernel = struct {
    name: []const u8,
    source: []const u8,
    n: u64,
    expected: u64,
    opt_level: u8 = 2,
};

pub const kernels = [_]Kernel{
    .{
        .name = "sum",
        .source = @embedFile("kernels/sum.c"),
        .n = 20_000_000,
        .expected = 1012815857821147869,
    },
    .{
        .name = "fib",
        .source = @embedFile("kernels/fib.c"),
        .n = 33,
        .expected = 3524578,
    },
    .{
        .name = "crc32",
        .source = @embedFile("kernels/crc32.c"),
        .n = 1_000_000,
        .expected = 3467130726,
    },
    .{
        .name = "sort",
        .source = @embedFile("kernels/sort.c"),
        .n = 8192,
        .expected = 3662344287826130912,
    },
    .{
        .name = "bitmix",
        .source = @embedFile("kernels/bitmix.c"),
        .n = 10_000_000,
        .expected = 17445178151591525298,
    },
    .{
        .name = "dot",
        .source = @embedFile("kernels/dot.c"),
        .n = 5_000_000,
        .expected = 85095767552,
        .opt_level = 3,
    },
    .{
        .name = "vecadd",
        .source = @embedFile("kernels/vecadd.c"),
        .n = 65536,
        .expected = 2038300686950878551,
        .opt_level = 3,
    },
    .{
        .name = "sha256",
        .source = @embedFile("kernels/sha256.c"),
        .n = 4_000_000,
        .expected = 163362527164752030,
    },
    .{
        .name = "chacha20",
        .source = @embedFile("kernels/chacha20.c"),
        .n = 200_000,
        .expected = 15372139775308952254,
    },
    .{
        .name = "interp",
        .source = @embedFile("kernels/interp.c"),
        .n = 15_000_000,
        .expected = 9709890204310750965,
    },
    .{
        .name = "pressure",
        .source = @embedFile("kernels/pressure.c"),
        .n = 5_000_000,
        .expected = 18120449040853460513,
    },
    .{
        .name = "matmul",
        .source = @embedFile("kernels/matmul.c"),
        .n = 200,
        .expected = 7481136835434396976,
        .opt_level = 3,
    },
    .{
        .name = "utf8",
        .source = @embedFile("kernels/utf8.c"),
        .n = 200,
        .expected = 7405008759162710501,
    },
    .{
        .name = "particles",
        .source = @embedFile("kernels/particles.c"),
        .n = 4000,
        .expected = 16557264094009961163,
    },
};
