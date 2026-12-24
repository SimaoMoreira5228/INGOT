const std = @import("std");
const ir = @import("../ir/mod.zig");

const Module = ir.Module;
const MemoryInfo = ir.MemoryInfo;

pub fn isAncestor(module: *const Module, ancestor: u32, descendant: u32) bool {
    if (ancestor >= module.alias_parents.items.len) return false;
    if (descendant >= module.alias_parents.items.len) return false;
    var current = descendant;
    while (true) {
        if (current == ancestor) return true;
        if (current == 0) return false;
        const parent = module.alias_parents.items[current];
        if (parent >= current or parent > module.alias_parents.items.len) return false;
        current = parent;
    }
}

pub fn classesDisjoint(module: *const Module, a: u32, b: u32) bool {
    if (a == b) return false;
    if (a >= module.alias_names.items.len or b >= module.alias_names.items.len) return false;
    if (a == 0 or b == 0) return false;
    if (isAncestor(module, a, b)) return false;
    if (isAncestor(module, b, a)) return false;
    return true;
}

pub fn scopesDisjoint(a_scope: u32, a_kind: ir.ScopeKind, b_scope: u32, b_kind: ir.ScopeKind) bool {
    if (a_scope == 0 or b_scope == 0) return false;
    if (a_scope != b_scope) return false;
    return (a_kind == .no_alias and b_kind == .alias) or
        (a_kind == .alias and b_kind == .no_alias);
}

pub fn memoryDisjoint(module: *const Module, a: MemoryInfo, b: MemoryInfo) bool {
    if (scopesDisjoint(a.scope, a.scope_kind, b.scope, b.scope_kind)) return true;
    return classesDisjoint(module, a.alias_class, b.alias_class);
}
