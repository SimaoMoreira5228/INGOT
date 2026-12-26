const std = @import("std");
const mir = @import("../../mir/mod.zig");
const ssa_cfg = @import("cfg.zig");

const Successors = ssa_cfg.Successors;

pub const Bits = struct {
    words: []u64,
    bit_count: usize,

    pub fn init(arena: std.mem.Allocator, bit_count: usize) !Bits {
        const word_count = (bit_count + 63) / 64;
        const words = try arena.alloc(u64, word_count);
        @memset(words, 0);
        return .{
            .words = words,
            .bit_count = bit_count,
        };
    }

    pub fn wrap(words: []u64, bit_count: usize) Bits {
        return .{
            .words = words,
            .bit_count = bit_count,
        };
    }

    pub fn set(self: Bits, index: usize) void {
        if (index >= self.bit_count) return;
        self.words[index / 64] |= @as(u64, 1) << @intCast(index % 64);
    }

    pub fn clear(self: Bits, index: usize) void {
        if (index >= self.bit_count) return;
        self.words[index / 64] &= ~(@as(u64, 1) << @intCast(index % 64));
    }

    pub fn has(self: Bits, index: usize) bool {
        if (index >= self.bit_count) return false;
        return (self.words[index / 64] & (@as(u64, 1) << @intCast(index % 64))) != 0;
    }

    pub const Iterator = struct {
        words: []const u64,
        index: usize = 0,
        current: u64 = 0,

        // NOTE: the set bits in ascending order.
        pub fn next(self: *Iterator) ?usize {
            while (self.current == 0) {
                if (self.index == self.words.len) return null;
                self.current = self.words[self.index];
                self.index += 1;
            }
            const bit = @ctz(self.current);
            self.current &= self.current - 1;
            return (self.index - 1) * 64 + bit;
        }
    };

    pub fn iterator(self: Bits) Iterator {
        return .{ .words = self.words };
    }

    pub fn expand(self: Bits, flags: []bool) void {
        @memset(flags, false);
        var set_bits = self.iterator();
        while (set_bits.next()) |index| {
            flags[index] = true;
        }
    }

    pub fn clearAll(self: Bits) void {
        @memset(self.words, 0);
    }

    pub fn copyFrom(self: Bits, other: Bits) void {
        @memcpy(self.words, other.words);
    }

    pub fn unionWith(self: Bits, other: Bits) void {
        for (self.words, other.words) |*word, addend| {
            word.* |= addend;
        }
    }

    pub fn equals(self: Bits, other: Bits) bool {
        return std.mem.eql(u64, self.words, other.words);
    }
};

pub const LiveSpan = struct {
    start: usize,
    len: usize,
};

pub const LiveSet = struct {
    words: []const u64 = &.{},
    sparse: []const u32 = &.{},
    bit_count: usize = 0,

    pub fn has(self: LiveSet, index: usize) bool {
        if (index >= self.bit_count) return false;
        if (self.words.len != 0) {
            return (self.words[index / 64] & (@as(u64, 1) << @intCast(index % 64))) != 0;
        }
        var low: usize = 0;
        var high: usize = self.sparse.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.sparse[middle] < index) {
                low = middle + 1;
            } else {
                high = middle;
            }
        }
        return low < self.sparse.len and self.sparse[low] == index;
    }

    pub const Iterator = struct {
        words: []const u64 = &.{},
        sparse: []const u32 = &.{},
        word_index: usize = 0,
        current: u64 = 0,
        sparse_index: usize = 0,

        pub fn next(self: *Iterator) ?usize {
            if (self.words.len != 0) {
                while (self.current == 0) {
                    if (self.word_index == self.words.len) return null;
                    self.current = self.words[self.word_index];
                    self.word_index += 1;
                }
                const bit = @ctz(self.current);
                self.current &= self.current - 1;
                return (self.word_index - 1) * 64 + bit;
            }
            if (self.sparse_index == self.sparse.len) return null;
            const result = self.sparse[self.sparse_index];
            self.sparse_index += 1;
            return result;
        }
    };

    pub fn iterator(self: LiveSet) Iterator {
        return .{
            .words = self.words,
            .sparse = self.sparse,
        };
    }
};

pub const Interference = struct {
    rows: []std.ArrayList(u32),
    seen: std.AutoHashMapUnmanaged(u64, void) = .empty,

    pub fn init(arena: std.mem.Allocator, count: usize) !Interference {
        const rows = try arena.alloc(std.ArrayList(u32), count);
        for (rows) |*entries| entries.* = .empty;
        return .{ .rows = rows };
    }

    pub fn add(self: *Interference, arena: std.mem.Allocator, a: usize, b: usize) !void {
        if (a == b or a >= self.rows.len or b >= self.rows.len) return;
        const low: u32 = @intCast(@min(a, b));
        const high: u32 = @intCast(@max(a, b));
        const key: u64 = (@as(u64, low) << 32) | high;
        const entry = try self.seen.getOrPut(arena, key);
        if (entry.found_existing) return;
        try self.rows[a].append(arena, @intCast(b));
        try self.rows[b].append(arena, @intCast(a));
    }

    pub fn finalize(self: *Interference) void {
        for (self.rows) |*entries| {
            std.mem.sort(u32, entries.items, {}, std.sort.asc(u32));
        }
    }

    pub fn has(self: *const Interference, a: usize, b: usize) bool {
        if (a == b or a >= self.rows.len) return false;
        const entries = self.rows[a].items;
        var low: usize = 0;
        var high: usize = entries.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (entries[middle] < b) {
                low = middle + 1;
            } else {
                high = middle;
            }
        }
        return low < entries.len and entries[low] == b;
    }

    pub fn row(self: *const Interference, a: usize) []const u32 {
        return self.rows[a].items;
    }
};

fn addEdgeLiveUses(edge: mir.Edge, ignored: []const bool, live: Bits) void {
    for (edge.args) |arg| {
        if (arg < live.bit_count and !ignored[arg]) live.set(arg);
    }
}

pub fn addInstLiveUses(inst: mir.Inst, ignored: []const bool, live: Bits) void {
    for (inst.operands) |operand| {
        if (operand < live.bit_count and !ignored[operand]) live.set(operand);
    }
    if (inst.addr_index) |index| {
        if (index < live.bit_count and !ignored[index]) live.set(index);
    }
    switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| {
                if (callee < live.bit_count and !ignored[callee]) live.set(callee);
            },
            .symbol => {},
        },
        .edge => |edge| addEdgeLiveUses(edge, ignored, live),
        .brif => |info| {
            addEdgeLiveUses(info.then_edge, ignored, live);
            addEdgeLiveUses(info.else_edge, ignored, live);
        },
        else => {},
    }
}

pub fn addCliqueInterference(
    arena: std.mem.Allocator,
    interference: *Interference,
    members: Bits,
    ignored: []const bool,
) !void {
    const word_count = members.words.len;
    for (0..word_count) |word_index| {
        var word = members.words[word_index];
        while (word != 0) {
            const bit: usize = @intCast(@ctz(word));
            word &= word - 1;
            const a = word_index * 64 + bit;
            if (a >= members.bit_count or ignored[a]) continue;

            if (bit < 63) {
                const mask = ~((@as(u64, 1) << @intCast(bit + 1)) - 1);
                var same = members.words[word_index] & mask;
                while (same != 0) {
                    const other_bit: usize = @intCast(@ctz(same));
                    same &= same - 1;
                    const b = word_index * 64 + other_bit;
                    if (b < members.bit_count and !ignored[b]) {
                        try interference.add(arena, a, b);
                    }
                }
            }

            for (word_index + 1..word_count) |later_index| {
                var later = members.words[later_index];
                while (later != 0) {
                    const other_bit: usize = @intCast(@ctz(later));
                    later &= later - 1;
                    const b = later_index * 64 + other_bit;
                    if (b < members.bit_count and !ignored[b]) {
                        try interference.add(arena, a, b);
                    }
                }
            }
        }
    }
}

pub fn fillEntryLive(
    out: Bits,
    live_in_words: []u64,
    block_index: usize,
    entry: usize,
    func: *const mir.Function,
    block: *const mir.Block,
    ignored: []const bool,
    vcount: usize,
    word_count: usize,
) void {
    const clean_in = Bits.wrap(live_in_words[block_index * word_count ..][0..word_count], vcount);
    out.copyFrom(clean_in);
    for (block.params) |param| {
        if (param < vcount and !ignored[param]) out.set(param);
    }
    if (block_index == entry) {
        for (func.params) |param| {
            if (param < vcount and !ignored[param]) out.set(param);
        }
    }
}

pub fn fillDenseLive(
    func: *const mir.Function,
    successors: []const Successors,
    live_in_words: []u64,
    ignored: []const bool,
    block_inst_base: []const u32,
    vcount: usize,
    word_count: usize,
    entry: usize,
    live: Bits,
    block_out: Bits,
    entry_scratch: Bits,
    live_before_words: []u64,
    entry_live_words: []u64,
) void {
    for (func.blocks, 0..) |block, block_index| {
        block_out.clearAll();
        for (successors[block_index].slice()) |target| {
            const target_in = Bits.wrap(live_in_words[target * word_count ..][0..word_count], vcount);
            block_out.unionWith(target_in);
        }
        live.copyFrom(block_out);

        var inst_index = block.insts.len;
        while (inst_index > 0) {
            inst_index -= 1;
            const inst = block.insts[inst_index];
            if (inst.dst) |dst| {
                if (dst < vcount and !ignored[dst]) live.clear(dst);
            }
            addInstLiveUses(inst, ignored, live);
            const flat_index = @as(usize, block_inst_base[block_index]) + inst_index;
            @memcpy(
                live_before_words[flat_index * word_count ..][0..word_count],
                live.words,
            );
        }

        const entry_live = Bits.wrap(entry_live_words[block_index * word_count ..][0..word_count], vcount);
        fillEntryLive(entry_scratch, live_in_words, block_index, entry, func, &block, ignored, vcount, word_count);
        entry_live.copyFrom(entry_scratch);
    }
}

pub fn fillSparseLive(
    func: *const mir.Function,
    successors: []const Successors,
    live_in_words: []u64,
    ignored: []const bool,
    block_inst_base: []const u32,
    vcount: usize,
    word_count: usize,
    entry: usize,
    live: Bits,
    block_out: Bits,
    entry_scratch: Bits,
    live_before_sparse: []u32,
    live_before_spans: []LiveSpan,
    entry_live_sparse: []u32,
    entry_live_spans: []LiveSpan,
) void {
    var live_cursor: usize = 0;
    var entry_cursor: usize = 0;
    for (func.blocks, 0..) |block, block_index| {
        block_out.clearAll();
        for (successors[block_index].slice()) |target| {
            const target_in = Bits.wrap(live_in_words[target * word_count ..][0..word_count], vcount);
            block_out.unionWith(target_in);
        }
        live.copyFrom(block_out);

        var inst_index = block.insts.len;
        while (inst_index > 0) {
            inst_index -= 1;
            const inst = block.insts[inst_index];
            if (inst.dst) |dst| {
                if (dst < vcount and !ignored[dst]) live.clear(dst);
            }
            addInstLiveUses(inst, ignored, live);
            const flat_index = @as(usize, block_inst_base[block_index]) + inst_index;
            const start = live_cursor;
            var set_bits = live.iterator();
            while (set_bits.next()) |vreg| {
                if (vreg >= vcount) continue;
                live_before_sparse[live_cursor] = @intCast(vreg);
                live_cursor += 1;
            }
            live_before_spans[flat_index] = .{ .start = start, .len = live_cursor - start };
        }

        fillEntryLive(entry_scratch, live_in_words, block_index, entry, func, &block, ignored, vcount, word_count);
        const start = entry_cursor;
        var set_bits = entry_scratch.iterator();
        while (set_bits.next()) |vreg| {
            if (vreg >= vcount) continue;
            entry_live_sparse[entry_cursor] = @intCast(vreg);
            entry_cursor += 1;
        }
        entry_live_spans[block_index] = .{ .start = start, .len = entry_cursor - start };
    }
}
