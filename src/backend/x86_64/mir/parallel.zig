const encode = @import("x86_64_gen");

pub const Move = struct {
    dst: encode.Reg,
    src: encode.Reg,
};

pub fn copies(moves: []const Move) usize {
    var count: usize = 0;
    for (moves) |move| count += @intFromBool(move.dst != move.src);
    return count;
}

// NOTE: moves happen as if at once; `rax` breaks cycles, so it may not appear in a move.
pub fn emit(enc: *encode.Encoder, moves: []Move) !void {
    var pending = moves.len;
    while (pending > 0) {
        var progressed = false;
        var index: usize = 0;
        while (index < pending) {
            const move = moves[index];
            if (move.dst != move.src) {
                if (isRead(moves[0..pending], index, move.dst)) {
                    index += 1;
                    continue;
                }
                try encode.encode_MOV64rr(enc, move.dst, move.src);
            }
            pending -= 1;
            moves[index] = moves[pending];
            progressed = true;
        }
        if (progressed or pending == 0) continue;
        const blocked = moves[0].dst;
        try encode.encode_MOV64rr(enc, .rax, blocked);
        for (moves[0..pending]) |*move| {
            if (move.src == blocked) move.src = .rax;
        }
    }
}

fn isRead(moves: []const Move, skip: usize, reg: encode.Reg) bool {
    for (moves, 0..) |move, index| {
        if (index != skip and move.src == reg) return true;
    }
    return false;
}
