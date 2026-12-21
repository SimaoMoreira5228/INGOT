const std = @import("std");
const encode = @import("aarch64_gen");

pub fn emit(enc: *encode.Encoder, rd: encode.Reg, value: u64) encode.Error!void {
    if (value == 0) {
        try encode.encode_MOVZ64(enc, rd, 0, 0);
        return;
    }

    var chunks: [4]u16 = undefined;
    var inverted: [4]u16 = undefined;
    var count: usize = 0;
    var inv_count: usize = 0;
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        const shift: u6 = @intCast(i * 16);
        const chunk: u16 = @truncate(value >> shift);
        chunks[i] = chunk;
        inverted[i] = ~chunk;
        if (chunk != 0) count += 1;
        if (inverted[i] != 0) inv_count += 1;
    }

    if (inv_count < count) {
        if (inv_count == 0) {
            try encode.encode_MOVN64(enc, rd, 0, 0);
            return;
        }
        var first: usize = 0;
        while (inverted[first] == 0) : (first += 1) {}
        try encode.encode_MOVN64(enc, rd, inverted[first], @intCast(first * 16));
        i = first + 1;
        while (i < 4) : (i += 1) {
            if (inverted[i] == 0) continue;
            try encode.encode_MOVK64(enc, rd, chunks[i], @intCast(i * 16));
        }
        return;
    }

    var first: usize = 0;
    while (chunks[first] == 0) : (first += 1) {}
    try encode.encode_MOVZ64(enc, rd, chunks[first], @intCast(first * 16));
    i = first + 1;
    while (i < 4) : (i += 1) {
        if (chunks[i] == 0) continue;
        try encode.encode_MOVK64(enc, rd, chunks[i], @intCast(i * 16));
    }
}
