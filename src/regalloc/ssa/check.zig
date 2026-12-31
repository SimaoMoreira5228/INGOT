const std = @import("std");
const mir = @import("../../mir/mod.zig");
const target = @import("../../mir/target.zig");
const aliasing = @import("aliasing.zig");
const ssa_alloc = @import("alloc.zig");
const ssa_cfg = @import("cfg.zig");
const ssa_spill = @import("spill.zig");

const Alloc = ssa_alloc.Alloc;

const nothing: mir.VReg = std.math.maxInt(mir.VReg);

const fpr_keys: u32 = 256;
const slot_keys: u32 = 512;

// NOTE: walks every path keeping what each register and slot holds, and fails on a read of anything
// but the value read. It trusts that the operands themselves name the right values.
const Checker = struct {
    arena: std.mem.Allocator,
    func: *const mir.Function,
    config: *const target.Config,
    alloc: *const Alloc,
    // NOTE: a copy holds the value of its source.
    value: []mir.VReg,
    places: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,

    fn placeKey(self: *const Checker, vreg: mir.VReg) ?u32 {
        return switch (self.alloc.locations[vreg]) {
            .gpr => |reg| reg,
            .fpr => |reg| fpr_keys + reg,
            .slot => slot_keys + self.alloc.representative[vreg],
            .unused => null,
        };
    }

    fn placeOf(self: *const Checker, vreg: mir.VReg) ?usize {
        const key = self.placeKey(vreg) orelse return null;
        return self.places.getIndex(key);
    }

    fn collectPlaces(self: *Checker) !void {
        for (0..self.func.vregs.len) |vreg| {
            const key = self.placeKey(@intCast(vreg)) orelse continue;
            try self.places.put(self.arena, key, {});
        }
    }

    fn resolveCopies(self: *Checker, order: []const u32) void {
        for (self.value, 0..) |*value, vreg| value.* = @intCast(vreg);
        for (order) |block| {
            for (self.func.blocks[block].insts) |inst| {
                const source = aliasing.copiedSource(self.func.vregs, &inst) orelse continue;
                self.value[inst.dst.?] = self.value[source];
            }
        }
    }

    fn define(self: *const Checker, held: []mir.VReg, vreg: mir.VReg) void {
        const place = self.placeOf(vreg) orelse return;
        held[place] = self.value[vreg];
    }

    fn clobber(self: *const Checker, held: []mir.VReg, inst: mir.Inst) void {
        const taken = ssa_spill.clobbered(self.func, self.config, inst);
        const is_call = inst.op.isCallLike();
        for (self.places.keys(), held) |key, *value| {
            if (key >= slot_keys) continue;
            const is_fpr = key >= fpr_keys;
            const reg: u8 = @intCast(key % fpr_keys);
            const callee = if (is_fpr) self.config.callee_fprs else self.config.callee_gprs;
            const lost = is_call and std.mem.findScalar(u8, callee, reg) == null;
            const overwritten = !is_fpr and reg < 32 and taken & ssa_spill.regBit(reg) != 0;
            if (lost or overwritten) value.* = nothing;
        }
    }

    fn require(self: *const Checker, held: []const mir.VReg, vreg: mir.VReg, block: u32, index: usize) void {
        const place = self.placeOf(vreg) orelse return;
        if (held[place] == self.value[vreg]) return;
        const found: i64 = if (held[place] == nothing) -1 else held[place];
        const op = self.func.blocks[block].insts[index].op;
        std.debug.panic("register allocation of '{s}': block {d} instruction {d} ({t}) reads %{d} from {any}, which holds %{d}", .{
            self.func.name, block, index, op, vreg, self.alloc.locations[vreg], found,
        });
    }

    fn requireUses(self: *const Checker, held: []const mir.VReg, inst: mir.Inst, block: u32, index: usize) void {
        for (inst.operands) |operand| self.require(held, operand, block, index);
        if (inst.addr_index) |operand| self.require(held, operand, block, index);
        switch (inst.extra) {
            .call => |callee| switch (callee) {
                .indirect => |operand| self.require(held, operand, block, index),
                .symbol => {},
            },
            .edge => |edge| for (edge.args) |operand| self.require(held, operand, block, index),
            .brif => |info| {
                for (info.then_edge.args) |operand| self.require(held, operand, block, index);
                for (info.else_edge.args) |operand| self.require(held, operand, block, index);
            },
            else => {},
        }
    }

    fn walk(self: *const Checker, held: []mir.VReg, block: u32, report: bool) void {
        for (self.func.blocks[block].insts, 0..) |inst, index| {
            if (report) self.requireUses(held, inst, block, index);
            self.clobber(held, inst);
            if (inst.dst) |dst| self.define(held, dst);
        }
    }

    // NOTE: the copies of an edge happen at once, so every argument is judged before any parameter is set.
    fn enter(self: *const Checker, held: []mir.VReg, edge: mir.Edge, before: []const mir.VReg) void {
        const params = self.func.blocks[edge.target].params;
        for (params, edge.args) |param, arg| {
            const place = self.placeOf(param) orelse continue;
            const source = self.placeOf(arg);
            const arrives = source == null or before[source.?] == self.value[arg];
            held[place] = if (arrives) self.value[param] else nothing;
        }
    }
};

pub fn run(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    config: *const target.Config,
    alloc: *const Alloc,
) !void {
    if (func.blocks.len == 0) return;

    var checker = Checker{
        .arena = arena,
        .func = func,
        .config = config,
        .alloc = alloc,
        .value = try arena.alloc(mir.VReg, func.vregs.len),
    };
    const successors = try arena.alloc(ssa_cfg.Successors, func.blocks.len);
    for (func.blocks, successors) |*block, *out| out.* = ssa_cfg.successorsOf(block);
    const order = (try ssa_cfg.collectRpo(arena, func.blocks.len, func.entry, successors)).order;
    checker.resolveCopies(order);
    try checker.collectPlaces();

    const places = checker.places.count();
    const entered = try arena.alloc(?[]mir.VReg, func.blocks.len);
    @memset(entered, null);
    const start = try arena.alloc(mir.VReg, places);
    @memset(start, nothing);
    for (func.params) |param| checker.define(start, param);
    entered[func.entry] = start;

    const leaving = try arena.alloc(mir.VReg, places);
    const arriving = try arena.alloc(mir.VReg, places);
    var changed = true;
    while (changed) {
        changed = false;
        for (order) |block| {
            const known = entered[block] orelse continue;
            @memcpy(leaving, known);
            checker.walk(leaving, block, false);

            const insts = func.blocks[block].insts;
            const edges: [2]?mir.Edge = switch (insts[insts.len - 1].extra) {
                .edge => |edge| .{ edge, null },
                .brif => |info| .{ info.then_edge, info.else_edge },
                else => .{ null, null },
            };
            for (edges) |found| {
                const edge = found orelse continue;
                @memcpy(arriving, leaving);
                checker.enter(arriving, edge, leaving);
                const into = entered[edge.target] orelse {
                    entered[edge.target] = try arena.dupe(mir.VReg, arriving);
                    changed = true;
                    continue;
                };
                for (into, arriving) |*held, other| {
                    if (held.* == other or held.* == nothing) continue;
                    held.* = nothing;
                    changed = true;
                }
            }
        }
    }

    for (order) |block| {
        const known = entered[block] orelse continue;
        @memcpy(leaving, known);
        checker.walk(leaving, block, true);
    }
}
