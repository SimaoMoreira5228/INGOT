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

fn sameSiteKey(a: Access, b: Access) bool {
    if (a.mem.alias_class != b.mem.alias_class) return false;
    if (a.mem.scope != b.mem.scope) return false;
    if (a.mem.scope_kind != b.mem.scope_kind) return false;
    if (a.root.kind != b.root.kind) return false;
    if (a.root.id != b.root.id) return false;
    if (a.offset == null or b.offset == null) return false;
    if (a.offset.? != b.offset.?) return false;
    if (a.size == null or b.size == null) return false;
    return a.size.? == b.size.?;
}

fn sameSiteType(a: *const Value, b: *const Value) bool {
    return a.ty.eql(b.ty);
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

    var changed = false;

    var forwarding_progress = true;
    while (forwarding_progress) {
        forwarding_progress = false;
        for (sites.items, 0..) |*source, i| {
            if (!source.active) continue;
            for (sites.items, 0..) |*target, j| {
                if (i == j or !target.active) continue;
                if (source.block == target.block) continue;
                if (!sameSiteKey(source.access, target.access)) continue;
                if (!sameSiteType(source.value, target.value)) continue;
                if (!dom.dominates(source.block, target.block)) continue;
                const clobbered = try memory_ssa.pathHasClobber(
                    temp,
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
                forwarding_progress = true;
                changed = true;
            }
        }
    }

    const group_visited = try temp.alloc(bool, sites.items.len);
    defer temp.free(group_visited);
    @memset(group_visited, false);

    for (sites.items, 0..) |*first, i| {
        if (!first.active or group_visited[i]) continue;
        var group: std.ArrayList(usize) = .empty;
        defer group.deinit(temp);
        try group.append(temp, i);
        for (sites.items[i + 1 ..], i + 1..) |*other, j| {
            if (!other.active) continue;
            if (!sameSiteKey(first.access, other.access)) continue;
            if (!sameSiteType(first.value, other.value)) continue;
            try group.append(temp, j);
        }
        if (group.items.len < 2) {
            group_visited[i] = true;
            continue;
        }
        for (group.items) |index| group_visited[index] = true;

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
            const clobbered = try memory_ssa.pathHasClobber(
                temp,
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
