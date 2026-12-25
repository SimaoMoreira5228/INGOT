const std = @import("std");
const ir = @import("../../ir/mod.zig");
const dominators_mod = @import("../../analysis/dominators.zig");
const edit = @import("../../ir/edit.zig");
const memory_ssa = @import("memory_ssa.zig");

const Value = ir.Value;
const Block = ir.Block;
const Dominators = dominators_mod.Dominators;
const Access = memory_ssa.Access;

const Site = struct {
    value: *Value,
    block: *Block,
    access: Access,
    active: bool = true,
};

// NOTE: loads with equal keys read the same bytes as the same type.
const Key = struct {
    alias_class: u32,
    scope: u32,
    scope_kind: ir.ScopeKind,
    root_kind: memory_ssa.RootKind,
    root_id: u64,
    offset: i128,
    size: u32,
    ty: *const ir.Type,

    fn of(site: Site) Key {
        return .{
            .alias_class = site.access.mem.alias_class,
            .scope = site.access.mem.scope,
            .scope_kind = site.access.mem.scope_kind,
            .root_kind = site.access.root.kind,
            .root_id = site.access.root.id,
            .offset = site.access.offset.?,
            .size = site.access.size.?,
            .ty = site.value.ty,
        };
    }
};

// NOTE: a farther dominating load has nothing to offer over the nearest, since every path from it to the
// target goes through the nearest one. So each load is queried against one other.
fn nearestSource(sites: []const Site, group: []const usize, dom: *const Dominators, target: usize) ?usize {
    var best: ?usize = null;
    for (group) |index| {
        const candidate = sites[index];
        if (index == target or !candidate.active or candidate.block == sites[target].block) continue;
        if (!dom.dominates(candidate.block, sites[target].block)) continue;
        if (best == null or dom.dominates(sites[best.?].block, candidate.block)) best = index;
    }
    return best;
}

fn valueDominates(dom: *const Dominators, value: *const Value, block: *const Block) bool {
    if (value.block) |definition_block| {
        if (definition_block == block) return true;
        return dom.dominates(definition_block, block);
    }
    return value.op == .param;
}

fn commonDominator(
    temp: std.mem.Allocator,
    func: *const ir.Function,
    dom: *const Dominators,
    blocks: []const *Block,
) !?*Block {
    if (blocks.len == 0) return null;
    const blocks_by_id = try temp.alloc(?*Block, func.next_block_id);
    defer temp.free(blocks_by_id);
    @memset(blocks_by_id, null);
    for (func.blocks.items) |block| {
        if (block.id < blocks_by_id.len) blocks_by_id[block.id] = block;
    }

    var candidate = blocks[0];
    while (true) {
        var covers_all = true;
        for (blocks) |block| {
            if (!dom.dominates(candidate, block)) {
                covers_all = false;
                break;
            }
        }
        if (covers_all) return candidate;
        if (candidate.id >= dom.idom.len) return null;
        const parent = dom.idom[candidate.id];
        if (parent == Dominators.none or parent == candidate.id) return null;
        if (parent >= blocks_by_id.len) return null;
        candidate = blocks_by_id[parent] orelse return null;
    }
}

pub fn hoistLoads(temp: std.mem.Allocator, func: *ir.Function) !bool {
    if (func.entry == null) return false;
    try edit.rebuildPreds(func);

    var dom = Dominators.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return false,
    };
    defer dom.deinit();

    var sites: std.ArrayList(Site) = .empty;
    defer sites.deinit(temp);
    var removed: std.ArrayList(*Value) = .empty;
    defer removed.deinit(temp);

    for (func.blocks.items) |block| {
        if (!dom.isReachable(block)) continue;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op != .load) continue;
            if (memory_ssa.isVolatile(value)) continue;
            if (value.secret or value.frame_state.len != 0) continue;
            if (value.operands.len != 1) continue;
            const access = memory_ssa.accessOfLoad(value) orelse continue;
            if (access.offset == null or access.size == null) continue;
            try sites.append(temp, .{
                .value = value,
                .block = block,
                .access = access,
            });
        }
    }
    if (sites.items.len < 2) return false;

    var groups: std.AutoArrayHashMapUnmanaged(Key, std.ArrayList(usize)) = .empty;
    defer {
        for (groups.values()) |*group| group.deinit(temp);
        groups.deinit(temp);
    }
    for (sites.items, 0..) |site, index| {
        const entry = try groups.getOrPut(temp, Key.of(site));
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(temp, index);
    }

    var changed = false;

    var paths = memory_ssa.Paths{ .gpa = temp };
    for (groups.values()) |group| {
        for (group.items) |index| {
            const target = &sites.items[index];
            const found = nearestSource(sites.items, group.items, &dom, index) orelse continue;
            const source = sites.items[found];
            const clobbered = try paths.hasClobber(
                func,
                source.block,
                source.value,
                target.block,
                target.value,
                target.access,
            );
            if (clobbered) continue;
            func.replaceAllUses(target.value, source.value);
            try removed.append(temp, target.value);
            target.active = false;
            changed = true;
        }
    }

    for (groups.values()) |*all| {
        var group: std.ArrayList(usize) = .empty;
        defer group.deinit(temp);
        for (all.items) |index| {
            if (sites.items[index].active) try group.append(temp, index);
        }
        if (group.items.len < 2) continue;

        var site_blocks: std.ArrayList(*Block) = .empty;
        defer site_blocks.deinit(temp);
        for (group.items) |index| {
            try site_blocks.append(temp, sites.items[index].block);
        }
        const common = (try commonDominator(temp, func, &dom, site_blocks.items)) orelse continue;
        var common_is_site = false;
        for (group.items) |index| {
            if (sites.items[index].block == common) {
                common_is_site = true;
                break;
            }
        }
        if (common_is_site) continue;

        var chosen_index: ?usize = null;
        for (group.items) |index| {
            const site = sites.items[index];
            if (!memory_ssa.safeAccessBounds(site.access)) continue;
            const pointer = site.value.operands[0];
            if (!valueDominates(&dom, pointer, common)) continue;
            chosen_index = index;
            break;
        }
        const chosen_idx = chosen_index orelse continue;
        const chosen = &sites.items[chosen_idx];

        var blocked = false;
        for (group.items) |index| {
            const site = sites.items[index];
            const clobbered = try paths.hasClobber(
                func,
                common,
                null,
                site.block,
                site.value,
                site.access,
            );
            if (clobbered) {
                blocked = true;
                break;
            }
        }
        if (blocked) continue;
        const terminator = common.last orelse continue;

        const old_block = chosen.block;
        edit.unlinkInstruction(old_block, chosen.value);
        edit.insertBefore(common, terminator, chosen.value);
        chosen.block = common;
        changed = true;

        for (group.items) |index| {
            if (index == chosen_idx) continue;
            const site = &sites.items[index];
            if (!site.active) continue;
            func.replaceAllUses(site.value, chosen.value);
            try removed.append(temp, site.value);
            site.active = false;
        }
    }

    if (!changed) return false;
    for (removed.items) |value| {
        const block = value.block orelse continue;
        edit.removeInstruction(block, value);
    }
    edit.compactValues(func);
    return true;
}
