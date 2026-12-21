const std = @import("std");
const mir = @import("../../mir/mir.zig");
const encode = @import("encode.zig");

pub const pool_gprs = [_]encode.Reg{ .r10, .r11, .rbx, .r12, .r13, .r14, .r15 };
pub const pool_xmms = [_]u8{ 8, 9, 10, 11, 12, 13, 14, 15 };
pub const callee_gprs = [_]encode.Reg{ .rbx, .r12, .r13, .r14, .r15 };
pub const no_local: u32 = std.math.maxInt(u32);

pub const Location = union(enum) {
    gpr: encode.Reg,
    xmm: u8,
    slot,
};

pub const EntryKind = enum {
    imported,
    block_param,
    defined,
};

pub const LocalEntry = struct {
    vreg: mir.VReg,
    start: u32,
    end: u32,
    kind: EntryKind,
    location: Location = .slot,
    needs_store: bool = false,
};

pub const BlockAlloc = struct {
    entries: []LocalEntry,
    local_of_vreg: []u32,
};

pub const Alloc = struct {
    blocks: []BlockAlloc,
    callee_used: [callee_gprs.len]bool,
};

fn markExternalUse(v: mir.VReg, block_index: u32, func: *const mir.Function, external: []bool) void {
    if (v >= func.vregs.len) return;
    const def = func.vregs[v].def_block orelse return;
    if (def != block_index) {
        external[v] = true;
    }
}

fn markExternalUses(block: *const mir.Block, block_index: u32, func: *const mir.Function, external: []bool) void {
    for (block.insts) |inst| {
        for (inst.operands) |v| {
            markExternalUse(v, block_index, func, external);
        }
        switch (inst.extra) {
            .call => |target| switch (target) {
                .indirect => |v| markExternalUse(v, block_index, func, external),
                .symbol => {},
            },
            .edge => |edge| {
                for (edge.args) |v| {
                    markExternalUse(v, block_index, func, external);
                }
            },
            .brif => |info| {
                for (info.then_edge.args) |v| {
                    markExternalUse(v, block_index, func, external);
                }
                for (info.else_edge.args) |v| {
                    markExternalUse(v, block_index, func, external);
                }
            },
            else => {},
        }
    }
}

fn markUse(v: mir.VReg, pos: u32, used: []bool, last_use: []u32) void {
    if (v >= used.len) return;
    used[v] = true;
    if (pos > last_use[v]) {
        last_use[v] = pos;
    }
}

fn collectBlockUses(block: *const mir.Block, used: []bool, last_use: []u32) void {
    for (block.insts, 0..) |inst, i| {
        const pos: u32 = @intCast(i + 1);
        for (inst.operands) |v| {
            markUse(v, pos, used, last_use);
        }
        switch (inst.extra) {
            .call => |target| switch (target) {
                .indirect => |v| markUse(v, pos, used, last_use),
                .symbol => {},
            },
            .edge => |edge| {
                for (edge.args) |v| {
                    markUse(v, pos, used, last_use);
                }
            },
            .brif => |info| {
                for (info.then_edge.args) |v| {
                    markUse(v, pos, used, last_use);
                }
                for (info.else_edge.args) |v| {
                    markUse(v, pos, used, last_use);
                }
            },
            else => {},
        }
    }
}

fn entryLess(a: LocalEntry, b: LocalEntry) bool {
    if (a.start != b.start) return a.start < b.start;
    if (a.end != b.end) return a.end < b.end;
    return a.vreg < b.vreg;
}

fn sortEntries(entries: []LocalEntry) void {
    var i: usize = 1;
    while (i < entries.len) : (i += 1) {
        var j = i;
        while (j > 0 and entryLess(entries[j], entries[j - 1])) : (j -= 1) {
            const tmp = entries[j];
            entries[j] = entries[j - 1];
            entries[j - 1] = tmp;
        }
    }
}

fn gprPoolIndex(reg: encode.Reg) usize {
    for (pool_gprs, 0..) |candidate, i| {
        if (candidate == reg) return i;
    }
    return 0;
}

fn allocateClass(
    entries: []LocalEntry,
    scratch: []usize,
    func: *const mir.Function,
    call_positions: []const u32,
    comptime is_float: bool,
) void {
    const pool_len = if (is_float) pool_xmms.len else pool_gprs.len;
    var used: [pool_len]bool = @splat(false);
    var active_len: usize = 0;

    for (entries, 0..) |*entry, entry_index| {
        if (func.vregs[entry.vreg].ty.isFloat() != is_float) continue;

        var j: usize = 0;
        while (j < active_len) {
            const active_index = scratch[j];
            if (entries[active_index].end < entry.start) {
                switch (entries[active_index].location) {
                    .gpr => |reg| if (!is_float) {
                        used[gprPoolIndex(reg)] = false;
                    },
                    .xmm => |xmm| if (is_float) {
                        used[xmm - 8] = false;
                    },
                    .slot => {},
                }
                scratch[j] = scratch[active_len - 1];
                active_len -= 1;
            } else {
                j += 1;
            }
        }

        var crosses_call = false;
        for (call_positions) |call_pos| {
            if (call_pos <= entry.start) continue;
            if (call_pos >= entry.end) break;
            crosses_call = true;
            break;
        }
        if (crosses_call) {
            entry.location = .slot;
            continue;
        }

        var free_index: ?usize = null;
        for (0..pool_len) |pool_index| {
            if (!used[pool_index]) {
                free_index = pool_index;
                break;
            }
        }

        if (free_index) |pool_index| {
            if (is_float) {
                entry.location = .{ .xmm = pool_xmms[pool_index] };
            } else {
                entry.location = .{ .gpr = pool_gprs[pool_index] };
            }
            used[pool_index] = true;
            scratch[active_len] = entry_index;
            active_len += 1;
            continue;
        }

        var candidate_slot: ?usize = null;
        var candidate_end: u32 = 0;
        for (scratch[0..active_len], 0..) |active_index, slot| {
            const candidate = &entries[active_index];
            if (candidate_slot == null or candidate.end > candidate_end or
                (candidate.end == candidate_end and candidate.vreg < entries[scratch[candidate_slot.?]].vreg))
            {
                candidate_slot = slot;
                candidate_end = candidate.end;
            }
        }

        const slot = candidate_slot orelse {
            entry.location = .slot;
            continue;
        };
        const candidate_index = scratch[slot];
        const candidate = &entries[candidate_index];

        if (entry.end >= candidate.end) {
            entry.location = .slot;
            continue;
        }

        const freed = candidate.location;
        switch (freed) {
            .gpr => |reg| if (!is_float) {
                used[gprPoolIndex(reg)] = false;
            },
            .xmm => |xmm| if (is_float) {
                used[xmm - 8] = false;
            },
            .slot => {},
        }
        candidate.location = .slot;
        scratch[slot] = scratch[active_len - 1];
        active_len -= 1;

        entry.location = freed;
        switch (freed) {
            .gpr => |reg| if (!is_float) {
                used[gprPoolIndex(reg)] = true;
            },
            .xmm => |xmm| if (is_float) {
                used[xmm - 8] = true;
            },
            .slot => {},
        }
        scratch[active_len] = entry_index;
        active_len += 1;
    }
}

fn allocateBlock(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    block: *const mir.Block,
    block_index: u32,
    external_use: []const bool,
) !BlockAlloc {
    const vcount = func.vregs.len;
    const used = try arena.alloc(bool, vcount);
    @memset(used, false);
    const last_use = try arena.alloc(u32, vcount);
    @memset(last_use, 0);
    collectBlockUses(block, used, last_use);

    const block_len: u32 = @intCast(block.insts.len);

    var call_positions: std.ArrayList(u32) = .empty;
    for (block.insts, 0..) |inst, i| {
        if (inst.op == .call) {
            try call_positions.append(arena, @intCast(i + 1));
        }
    }

    var entries_list: std.ArrayList(LocalEntry) = .empty;

    for (block.insts, 0..) |inst, i| {
        const dst = inst.dst orelse continue;
        const start: u32 = @intCast(i + 1);
        var end = last_use[dst];
        if (end < start) end = start;
        if (external_use[dst] and block_len > end) end = block_len;
        try entries_list.append(arena, .{
            .vreg = dst,
            .start = start,
            .end = end,
            .kind = .defined,
        });
    }

    for (block.params) |param| {
        if (!used[param]) continue;
        var end = last_use[param];
        if (external_use[param] and block_len > end) end = block_len;
        try entries_list.append(arena, .{
            .vreg = param,
            .start = 0,
            .end = end,
            .kind = .block_param,
        });
    }

    for (used, 0..) |is_used, v| {
        if (!is_used) continue;
        const info = func.vregs[v];
        if (info.def_block) |def| {
            if (def == block_index) continue;
        }
        try entries_list.append(arena, .{
            .vreg = @intCast(v),
            .start = 0,
            .end = last_use[v],
            .kind = .imported,
        });
    }

    const entries = try arena.dupe(LocalEntry, entries_list.items);
    sortEntries(entries);

    const scratch = try arena.alloc(usize, entries.len);
    allocateClass(entries, scratch, func, call_positions.items, true);
    allocateClass(entries, scratch, func, call_positions.items, false);

    const local_of_vreg = try arena.alloc(u32, vcount);
    @memset(local_of_vreg, no_local);
    for (entries, 0..) |*entry, entry_index| {
        local_of_vreg[entry.vreg] = @intCast(entry_index);
        if (entry.kind == .defined and external_use[entry.vreg]) {
            entry.needs_store = switch (entry.location) {
                .gpr, .xmm => true,
                .slot => false,
            };
        }
    }

    return .{
        .entries = entries,
        .local_of_vreg = local_of_vreg,
    };
}

pub fn allocate(arena: std.mem.Allocator, func: *const mir.Function) !Alloc {
    const vcount = func.vregs.len;
    const external_use = try arena.alloc(bool, vcount);
    @memset(external_use, false);

    for (func.blocks, 0..) |block, i| {
        markExternalUses(&block, @intCast(i), func, external_use);
    }

    const blocks = try arena.alloc(BlockAlloc, func.blocks.len);
    for (func.blocks, 0..) |block, i| {
        blocks[i] = try allocateBlock(arena, func, &block, @intCast(i), external_use);
    }

    var result = Alloc{
        .blocks = blocks,
        .callee_used = @splat(false),
    };
    for (blocks) |block_alloc| {
        for (block_alloc.entries) |entry| {
            switch (entry.location) {
                .gpr => |reg| {
                    for (callee_gprs, 0..) |callee, callee_index| {
                        if (reg == callee) {
                            result.callee_used[callee_index] = true;
                        }
                    }
                },
                else => {},
            }
        }
    }
    return result;
}
