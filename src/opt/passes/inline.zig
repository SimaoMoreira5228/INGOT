const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const ir_clone = @import("../../ir/clone.zig");
const remarks = @import("../../diagnostics/mod.zig");
const inline_remarks = @import("inline_remarks.zig");
const mem2reg = @import("../mem/mem2reg.zig");
const sroa = @import("../mem/sroa.zig");
const cfg = @import("cfg.zig");
const const_fold = @import("const_fold.zig");
const dce = @import("dce.zig");

const Allocator = std.mem.Allocator;
const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const Module = ir.Module;

const InlineLimits = struct {
    callee_cost_limit: u64,
    caller_growth_limit: u64,
    caller_growth_factor: u64,
};

const max_callee_blocks: usize = 128;
const max_callee_values: usize = 1024;
const single_site_multiplier: u64 = 2;

pub const FunctionStats = struct {
    cost: u64,
    blocks: usize,
    values: usize,
};

const CallGraph = struct {
    module_features: ir.TargetFeatures = .{},
    func_index: std.AutoHashMap(*Function, u32),
    sccs: []const []u32,
    scc_of: []u32,
    call_counts: []u32,
    callee_allowed: []bool,
    recursive: []const bool,
};

const Tarjan = struct {
    temp: Allocator,
    edges: []const std.ArrayList(u32),
    index: []u32,
    lowlink: []u32,
    on_stack: []bool,
    stack: std.ArrayList(u32) = .empty,
    next_index: u32 = 0,
    scc_of: []u32,
    sccs: std.ArrayList([]u32) = .empty,

    fn strongConnect(self: *Tarjan, v: u32) !void {
        self.index[v] = self.next_index;
        self.lowlink[v] = self.next_index;
        self.next_index += 1;
        try self.stack.append(self.temp, v);
        self.on_stack[v] = true;

        for (self.edges[v].items) |w| {
            if (self.index[w] == unvisited) {
                try self.strongConnect(w);
                self.lowlink[v] = @min(self.lowlink[v], self.lowlink[w]);
            } else if (self.on_stack[w]) {
                self.lowlink[v] = @min(self.lowlink[v], self.index[w]);
            }
        }

        if (self.lowlink[v] != self.index[v]) return;

        var members: std.ArrayList(u32) = .empty;
        while (true) {
            const w = self.stack.pop().?;
            self.on_stack[w] = false;
            self.scc_of[w] = @intCast(self.sccs.items.len);
            try members.append(self.temp, w);
            if (w == v) break;
        }
        try self.sccs.append(self.temp, try members.toOwnedSlice(self.temp));
    }
};

const unvisited: u32 = std.math.maxInt(u32);

pub fn inlineModule(gpa: Allocator, module: *Module, opt_level: u8) !bool {
    return inlineModuleWithRemarks(gpa, module, opt_level, null, .{});
}

pub fn inlineModuleWithRemarks(
    gpa: Allocator,
    module: *Module,
    opt_level: u8,
    recorder: ?*remarks.Recorder,
    module_features: ir.TargetFeatures,
) !bool {
    if (opt_level == 0) return false;
    if (module.functions.items.len == 0) return false;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    bindSymbolCalls(module);
    const limits = limitsFor(opt_level);
    var graph = try buildCallGraph(temp, module);
    graph.module_features = module_features;

    var run = Run{
        .temp = temp,
        .module = module,
        .graph = &graph,
        .limits = limits,
        .recorder = recorder,
        .visited = try temp.alloc(bool, module.functions.items.len),
    };
    @memset(run.visited, false);
    for (graph.sccs) |scc| {
        for (scc) |func_index| try run.visit(func_index);
    }
    return run.changed;
}

fn ErrorSet(comptime function: anytype) type {
    return @typeInfo(@typeInfo(@TypeOf(function)).@"fn".return_type.?).error_union.error_set;
}

const Run = struct {
    temp: Allocator,
    module: *Module,
    graph: *const CallGraph,
    limits: InlineLimits,
    recorder: ?*remarks.Recorder,
    visited: []bool,
    changed: bool = false,

    // NOTE: named, since a function that calls itself cannot have its error set inferred.
    const Error = ErrorSet(inlineFunctionCalls) || ErrorSet(sroa.splitAggregates) || ErrorSet(mem2reg.promoteScalarAllocas) ||
        ErrorSet(const_fold.foldConstants) || ErrorSet(cfg.removeUnreachable) || ErrorSet(dce.deadCodeElimination);

    fn visit(self: *Run, func_index: u32) Error!void {
        if (self.visited[func_index]) return;
        self.visited[func_index] = true;
        const caller = self.module.functions.items[func_index];
        // NOTE: a callee reached through a pointer is visited out of the graph's order.
        for (caller.blocks.items) |block| {
            var cur = block.first;
            while (cur) |v| : (cur = v.next) {
                if (v.op != .call or v.extra != .call or v.extra.call.callee != .function) continue;
                const callee = self.graph.func_index.get(v.extra.call.callee.function) orelse continue;
                // NOTE: a forced callee must be finished before the rest of its cycle copies it.
                if (self.graph.scc_of[callee] == self.graph.scc_of[func_index] and !self.forced(callee)) continue;
                try self.visit(callee);
            }
        }
        try self.inlineInto(caller, func_index);

        // NOTE: a pointer passed into inlined code names its function only afterwards.
        var found: std.ArrayList(*Function) = .empty;
        for (0..max_devirtualization_rounds) |_| {
            found.clearRetainingCapacity();
            try devirtualize(self.temp, caller, &found);
            if (found.items.len == 0) break;
            for (found.items) |callee| try self.visit(self.graph.func_index.get(callee).?);
            try self.inlineInto(caller, func_index);
            self.changed = true;
        }
        try self.tidy(caller);
    }

    // NOTE: callers price this function by its instructions, so dead ones must not count.
    fn tidy(self: *Run, func: *Function) !void {
        if (func.entry == null) return;
        _ = try sroa.splitAggregates(self.temp, func);
        _ = try mem2reg.promoteScalarAllocas(self.temp, func);
        _ = try const_fold.foldConstants(self.temp, func);
        _ = try cfg.removeUnreachable(self.temp, func);
        _ = try dce.deadCodeElimination(self.temp, func);
    }

    fn forced(self: *const Run, func_index: u32) bool {
        return self.module.functions.items[func_index].inlining == .always and self.graph.callee_allowed[func_index];
    }

    fn inlineInto(self: *Run, caller: *Function, func_index: u32) Error!void {
        const inlined = try inlineFunctionCalls(self.temp, caller, func_index, self.graph, self.limits, self.recorder);
        self.changed = self.changed or inlined;
    }
};

const max_devirtualization_rounds = 4;

fn devirtualize(temp: Allocator, func: *Function, found: *std.ArrayList(*Function)) !void {
    if (!hasIndirectCall(func)) return;
    _ = try mem2reg.promoteScalarAllocas(temp, func);

    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            if (v.op != .call or v.extra != .call or v.extra.call.callee != .indirect) continue;
            const target = v.operands[0];
            if (target.op != .global_addr or target.extra != .global) continue;
            const callee = func.module.findFunction(target.extra.global.name) orelse continue;
            if (!callee.cc.eql(v.extra.call.cc) or !matchesSignature(v.ty, v.operands[1..], callee)) continue;
            v.operands = v.operands[1..];
            v.extra.call.callee = .{ .function = callee };
            try found.append(temp, callee);
        }
    }
}

fn hasIndirectCall(func: *const Function) bool {
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            if (v.op == .call and v.extra == .call and v.extra.call.callee == .indirect) return true;
        }
    }
    return false;
}

fn bindSymbolCalls(module: *Module) void {
    for (module.functions.items) |func| {
        for (func.values.items) |v| {
            if (v.op != .call or v.extra != .call) continue;
            const name = switch (v.extra.call.callee) {
                .symbol => |symbol| symbol,
                else => continue,
            };
            const callee = module.findFunction(name) orelse continue;
            if (matchesSignature(v.ty, v.operands, callee)) v.extra.call.callee = .{ .function = callee };
        }
    }
}

fn matchesSignature(result: *const ir.Type, arguments: []const *Value, callee: *const Function) bool {
    if (callee.variadic or !result.eql(callee.ret_type)) return false;
    if (arguments.len != callee.params.items.len) return false;
    for (arguments, callee.params.items) |arg, param| {
        if (!arg.ty.eql(param.ty)) return false;
    }
    return true;
}

fn limitsFor(opt_level: u8) InlineLimits {
    if (opt_level <= 1) {
        return .{ .callee_cost_limit = 35, .caller_growth_limit = 256, .caller_growth_factor = 2 };
    }
    if (opt_level == 2) {
        return .{ .callee_cost_limit = 80, .caller_growth_limit = 1024, .caller_growth_factor = 4 };
    }
    // NOTE: a function already past the limit, an interpreter loop say, gets slower if it grows further.
    return .{ .callee_cost_limit = 480, .caller_growth_limit = 4096, .caller_growth_factor = 1 };
}

fn buildCallGraph(temp: Allocator, module: *Module) !CallGraph {
    const functions = module.functions.items;
    const count = functions.len;

    var func_index = std.AutoHashMap(*Function, u32).init(temp);
    for (functions, 0..) |func, i| {
        try func_index.put(func, @intCast(i));
    }

    const edges = try temp.alloc(std.ArrayList(u32), count);
    for (edges) |*list| {
        list.* = .empty;
    }

    const call_counts = try temp.alloc(u32, count);
    @memset(call_counts, 0);

    for (functions, 0..) |func, i| {
        for (func.values.items) |v| {
            if (v.block == null) continue;
            if (v.op != .call) continue;
            if (v.extra != .call) continue;
            const info = v.extra.call;
            const callee = switch (info.callee) {
                .function => |f| f,
                else => continue,
            };
            const callee_index = func_index.get(callee) orelse continue;
            try edges[i].append(temp, callee_index);
            call_counts[callee_index] = saturatingAdd(u32, call_counts[callee_index], 1);
        }
    }

    const index = try temp.alloc(u32, count);
    const lowlink = try temp.alloc(u32, count);
    const on_stack = try temp.alloc(bool, count);
    const scc_of = try temp.alloc(u32, count);
    @memset(index, unvisited);
    @memset(lowlink, 0);
    @memset(on_stack, false);
    @memset(scc_of, 0);

    var tarjan = Tarjan{
        .temp = temp,
        .edges = edges,
        .index = index,
        .lowlink = lowlink,
        .on_stack = on_stack,
        .scc_of = scc_of,
    };
    for (0..count) |i| {
        if (tarjan.index[i] == unvisited) {
            try tarjan.strongConnect(@intCast(i));
        }
    }

    const sccs = try tarjan.sccs.toOwnedSlice(temp);
    const recursive = try temp.alloc(bool, count);
    @memset(recursive, false);
    for (sccs) |scc| {
        if (scc.len > 1) {
            for (scc) |member| {
                recursive[member] = true;
            }
            continue;
        }
        const member = scc[0];
        for (edges[member].items) |target| {
            if (target == member) {
                recursive[member] = true;
                break;
            }
        }
    }

    const callee_allowed = try temp.alloc(bool, count);
    for (functions, 0..) |func, i| {
        callee_allowed[i] = calleeAllowed(func) and
            (!recursive[i] or (func.inlining == .always and !try expandsForever(temp, functions, edges, @intCast(i))));
    }

    return .{
        .func_index = func_index,
        .sccs = sccs,
        .scc_of = scc_of,
        .call_counts = call_counts,
        .callee_allowed = callee_allowed,
        .recursive = recursive,
    };
}

// NOTE: recursion through a function that is not forced inline stops at that function, so only a
// cycle of forced ones would expand without end.
fn expandsForever(
    temp: Allocator,
    functions: []const *Function,
    edges: []const std.ArrayList(u32),
    start: u32,
) !bool {
    const seen = try temp.alloc(bool, functions.len);
    @memset(seen, false);
    var pending: std.ArrayList(u32) = .empty;
    try pending.append(temp, start);
    while (pending.pop()) |from| {
        for (edges[from].items) |target| {
            if (target == start) return true;
            if (seen[target] or functions[target].inlining != .always) continue;
            seen[target] = true;
            try pending.append(temp, target);
        }
    }
    return false;
}

const CalleeReject = enum {
    calling_convention,
    entry_shape,
    secret,
    frame_state,
    tail_call,
};

fn calleeRejectReason(func: *const Function) ?CalleeReject {
    if (!func.cc.isC()) return .calling_convention;
    const entry = func.entry orelse return .entry_shape;
    if (func.blocks.items.len == 0) return .entry_shape;
    if (entry.params.items.len != 0) return .entry_shape;

    for (func.params.items) |param| {
        if (param.secret) return .secret;
        if (param.frame_state.len != 0) return .frame_state;
    }
    for (func.values.items) |v| {
        if (v.secret) return .secret;
        if (v.frame_state.len != 0) return .frame_state;
        if (v.op == .call and v.extra == .call) {
            if (v.extra.call.tail) return .tail_call;
        }
    }
    return null;
}

pub fn calleeAllowed(func: *const Function) bool {
    if (func.gc_strategy != null) return false;
    if (func.linkage == .weak or func.variadic or func.inlining == .never) return false;
    if (!func.cc.isC()) return false;
    const entry = func.entry orelse return false;
    if (func.blocks.items.len == 0) return false;
    if (entry.params.items.len != 0) return false;

    for (func.params.items) |param| {
        if (param.secret) return false;
        if (param.frame_state.len != 0) return false;
    }
    // SECURITY: skip secret, frame_state and tail callees to preserve security, GC and tail guarantees.
    for (func.values.items) |v| {
        if (v.secret) return false;
        if (v.frame_state.len != 0) return false;
        // NOTE: a callee's stack allocations are freed on return, which inlining would put off.
        if (v.op == .stack_restore) return false;
        if (v.op == .alloca and v.operands.len == 1 and v.operands[0].op != .const_int) return false;
        if (v.op == .call and v.extra == .call) {
            if (v.extra.call.tail) return false;
        }
    }
    return true;
}

fn inlineFunctionCalls(
    temp: Allocator,
    caller: *Function,
    caller_index: u32,
    graph: *const CallGraph,
    limits: InlineLimits,
    recorder: ?*remarks.Recorder,
) !bool {
    if (caller.gc_strategy != null) return false;
    if (caller.entry == null) return false;
    if (caller.blocks.items.len == 0) return false;

    var sites: std.ArrayList(*Value) = .empty;
    defer sites.deinit(temp);
    for (caller.blocks.items) |block| {
        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            if (v.op == .call) {
                try sites.append(temp, v);
            }
        }
    }
    if (sites.items.len == 0) return false;

    const reporter = inline_remarks.Reporter.init(temp, caller, recorder);
    var caller_cost = analyzeFunction(caller).cost;
    var caller_limits = limits;
    caller_limits.caller_growth_limit = @max(limits.caller_growth_limit, caller_cost *| limits.caller_growth_factor);
    var changed = false;
    var results: Results = .{};
    for (sites.items) |call| {
        if (call.block == null) continue;
        if (!try maybeInlineCall(
            temp,
            caller,
            call,
            caller_index,
            graph,
            caller_limits,
            &caller_cost,
            &reporter,
            &results,
        )) continue;
        changed = true;
    }

    if (!changed) return false;
    try results.apply(temp, caller);
    return true;
}

fn maybeInlineCall(
    temp: Allocator,
    caller: *Function,
    call: *Value,
    caller_index: u32,
    graph: *const CallGraph,
    limits: InlineLimits,
    caller_cost: *u64,
    reporter: *const inline_remarks.Reporter,
    results: *Results,
) !bool {
    if (call.block == null) return false;
    if (call.next == null) return false;
    if (call.extra != .call) return false;
    const info = call.extra.call;
    const label = if (reporter.rec != null) try calleeLabel(temp, info.callee) else "";
    const loc = call.source_loc;

    if (info.tail) {
        try reporter.missedTail(label, loc);
        return false;
    }
    if (!info.cc.isC()) {
        try reporter.missedCallingConvention(label, inline_remarks.callingConventionName(info.cc), loc);
        return false;
    }
    if (call.secret) {
        try reporter.missedSecretSite(label, loc);
        return false;
    }
    if (call.frame_state.len != 0) {
        try reporter.missedFrameStateSite(label, loc);
        return false;
    }
    for (call.operands) |arg| {
        if (arg.secret) {
            try reporter.missedSecretArg(label, loc);
            return false;
        }
    }

    const callee = switch (info.callee) {
        .function => |f| f,
        .symbol => {
            try reporter.missedSymbol(label, loc);
            return false;
        },
        .indirect => {
            try reporter.missedIndirect(loc);
            return false;
        },
    };
    if (callee.gc_strategy != null) return false;
    const callee_index = graph.func_index.get(callee) orelse {
        try reporter.missedCalleeNotDefined(label, loc);
        return false;
    };
    if (callee_index == caller_index or callee == caller) {
        try reporter.missedRecursionSelf(label, loc);
        return false;
    }
    const same_cycle = graph.scc_of[callee_index] == graph.scc_of[caller_index];
    if (same_cycle and !(callee.inlining == .always and graph.callee_allowed[callee_index])) {
        try reporter.missedRecursionMutual(label, loc);
        return false;
    }
    if (callee.inlining == .never) {
        try reporter.missedNeverInline(label, loc);
        return false;
    }
    // NOTE: inlined code would run without the check that guards the call.
    const available: ir.TargetFeatures = @bitCast(caller.features.bits() | graph.module_features.bits());
    if (!available.contains(callee.features)) {
        try reporter.missedTargetFeatures(label, loc);
        return false;
    }
    if (!graph.callee_allowed[callee_index]) {
        if (reporter.rec != null) {
            if (graph.recursive[callee_index]) {
                const scc_index = graph.scc_of[callee_index];
                if (graph.sccs[scc_index].len > 1) {
                    try reporter.missedCalleeRecursionMutual(label, loc);
                } else {
                    try reporter.missedCalleeRecursionSelf(label, loc);
                }
                return false;
            }
            const reason = calleeRejectReason(callee) orelse .entry_shape;
            switch (reason) {
                .calling_convention => try reporter.missedCallingConvention(
                    label,
                    inline_remarks.callingConventionName(callee.cc),
                    loc,
                ),
                .entry_shape => try reporter.missedEntryShape(label, loc),
                .secret => try reporter.missedSecretCallee(label, loc),
                .frame_state => try reporter.missedFrameStateCallee(label, loc),
                .tail_call => try reporter.missedTailCallee(label, loc),
            }
        }
        return false;
    }
    if (!call.ty.eql(callee.ret_type)) {
        try reporter.missedSignature(label, loc);
        return false;
    }
    if (call.operands.len != callee.params.items.len) {
        try reporter.missedSignature(label, loc);
        return false;
    }
    for (call.operands, callee.params.items) |arg, param| {
        if (!arg.ty.eql(param.ty)) {
            try reporter.missedSignature(label, loc);
            return false;
        }
    }

    const stats = analyzeFunction(callee);
    if (stats.blocks == 0) {
        try reporter.missedEntryShape(label, loc);
        return false;
    }
    if (callee.inlining != .always and !try withinLimits(call, stats, graph.call_counts[callee_index], limits, caller_cost.*, label, reporter)) {
        return false;
    }

    try performInline(temp, caller, call, callee, results);
    try reporter.applied(label, stats.cost, stats.blocks, stats.values, loc);
    caller_cost.* = saturatingAdd(u64, caller_cost.*, stats.cost);
    return true;
}

fn withinLimits(
    call: *const Value,
    stats: FunctionStats,
    call_count: u32,
    limits: InlineLimits,
    caller_cost: u64,
    label: []const u8,
    reporter: *const inline_remarks.Reporter,
) !bool {
    const loc = call.source_loc;
    if (stats.blocks > max_callee_blocks) {
        try reporter.missedBlocks(label, stats.blocks, max_callee_blocks, loc);
        return false;
    }
    if (stats.values > max_callee_values) {
        try reporter.missedValues(label, stats.values, max_callee_values, loc);
        return false;
    }
    if (stats.cost == 0) {
        try reporter.missedZeroCost(label, loc);
        return false;
    }
    if (stats.cost <= instructionWeight(call) + call.operands.len + 1) return true;

    var callee_limit = limits.callee_cost_limit;
    if (call_count == 1) {
        callee_limit = callee_limit *| single_site_multiplier;
    }
    if (stats.cost > callee_limit) {
        try reporter.missedCostLimit(label, stats.cost, callee_limit, loc);
        return false;
    }
    if (stats.cost > limits.caller_growth_limit -| caller_cost) {
        try reporter.missedGrowth(label, caller_cost, stats.cost, limits.caller_growth_limit, loc);
        return false;
    }
    return true;
}

fn calleeLabel(temp: Allocator, callee: ir.Callee) ![]const u8 {
    return switch (callee) {
        .function => |func| try std.fmt.allocPrint(temp, "@{s}", .{func.name}),
        .symbol => |name| try std.fmt.allocPrint(temp, "@{s}", .{name}),
        .indirect => "indirect",
    };
}

pub const Results = struct {
    forwards: ir.Forwarding = .{},
    // NOTE: a call returning several values is only ever read field by field.
    fields: std.AutoHashMapUnmanaged(*Value, []const *Value) = .empty,

    pub fn apply(self: *Results, temp: Allocator, func: *Function) !void {
        if (self.fields.count() > 0) {
            for (func.blocks.items) |block| {
                var next = block.first;
                while (next) |value| {
                    next = value.next;
                    if (value.op != .extract) continue;
                    const fields = self.fields.get(value.operands[0]) orelse continue;
                    try self.forwards.put(temp, value, fields[value.extra.extract_index]);
                    edit.removeInstruction(block, value);
                }
            }
        }
        self.forwards.apply(func);
        try edit.rebuildPreds(func);
        edit.compactValues(func);
    }
};

// NOTE: the caller must `apply` the results once it has inlined every site.
pub fn performInline(
    temp: Allocator,
    caller: *Function,
    call: *Value,
    callee: *Function,
    results: *Results,
) !void {
    const module_alloc = caller.module.ctx.alloc;
    const call_block = call.block.?;
    const callee_entry = callee.entry.?;
    const site = call.id;

    const cont_name = try continuationName(temp, site, callee.name);
    const cont = try caller.createBlock(cont_name);
    const result_types: []const *const ir.Type = if (callee.ret_type.isTuple())
        callee.ret_type.elems
    else if (callee.ret_type.isVoid())
        &.{}
    else
        &.{callee.ret_type};
    const result_params = try temp.alloc(*Value, result_types.len);
    for (result_types, result_params, 0..) |ty, *param, index| {
        const param_name = try std.fmt.allocPrint(temp, "inline{d}.ret{d}", .{ site, index });
        param.* = try cont.addParam(ty, param_name);
    }

    var block_map = std.AutoHashMap(*Block, *Block).init(temp);
    defer block_map.deinit();
    var value_map = std.AutoHashMap(*Value, *Value).init(temp);
    defer value_map.deinit();

    for (callee.params.items, call.operands) |param, arg| {
        try value_map.put(param, arg);
    }

    for (callee.blocks.items) |old_block| {
        const name = try blockCloneName(temp, site, callee.name, old_block);
        const new_block = try caller.createBlock(name);
        new_block.sealed = old_block.sealed;
        try block_map.put(old_block, new_block);
    }

    for (callee.blocks.items) |old_block| {
        const new_block = block_map.get(old_block).?;
        for (old_block.params.items, 0..) |old_param, i| {
            const new_param = try caller.newValue(.param, old_param.ty, &.{}, old_param.flags, .none);
            new_param.block = new_block;
            new_param.param_index = @intCast(i);
            new_param.name = try cloneValueName(module_alloc, site, old_param.name);
            new_param.source_loc = old_param.source_loc;
            new_param.secret = old_param.secret;
            try new_block.params.append(module_alloc, new_param);
            try value_map.put(old_param, new_param);
        }
    }

    for (callee.blocks.items) |old_block| {
        var cur = old_block.first;
        while (cur) |old_v| : (cur = old_v.next) {
            const new_v = try caller.newValue(old_v.op, old_v.ty, &.{}, old_v.flags, .none);
            new_v.name = try cloneValueName(module_alloc, site, old_v.name);
            new_v.source_loc = old_v.source_loc;
            new_v.trap_code = old_v.trap_code;
            new_v.secret = old_v.secret;
            try value_map.put(old_v, new_v);
        }
    }

    for (callee.blocks.items) |old_block| {
        const new_block = block_map.get(old_block).?;
        var cur = old_block.first;
        while (cur) |old_v| : (cur = old_v.next) {
            const new_v = value_map.get(old_v).?;
            if (old_v.op == .ret) {
                try convertReturnToBranch(module_alloc, new_v, old_v, &value_map, cont);
            } else {
                if (old_v.operands.len > 0) {
                    const ops = try module_alloc.alloc(*Value, old_v.operands.len);
                    for (old_v.operands, 0..) |operand, i| {
                        ops[i] = value_map.get(operand).?;
                    }
                    new_v.operands = ops;
                }
                new_v.extra = try ir_clone.remapExtra(module_alloc, old_v.extra, &value_map, &block_map);
                if (old_v.frame_state.len > 0) {
                    const frame_state = try module_alloc.alloc(*Value, old_v.frame_state.len);
                    for (old_v.frame_state, 0..) |operand, i| {
                        frame_state[i] = value_map.get(operand).?;
                    }
                    new_v.frame_state = frame_state;
                }
            }
            try caller.appendInst(new_block, new_v);
        }
    }

    // NOTE: the callee's scopes are not the caller's, so its code takes the scope of the call.
    const scope = if (call.source_loc) |loc| loc.scope else 0;
    for (callee.blocks.items) |old_block| {
        var cur = block_map.get(old_block).?.first;
        while (cur) |v| : (cur = v.next) {
            if (v.source_loc) |*loc| {
                loc.scope = scope;
                loc.prologue = false;
            }
        }
    }

    const cloned_entry = block_map.get(callee_entry).?;
    try hoistAllocas(caller, cloned_entry);
    const previous = call.prev;
    const next = call.next.?;
    const old_last = call_block.last.?;

    if (previous) |p| {
        p.next = null;
        call_block.last = p;
    } else {
        call_block.first = null;
        call_block.last = null;
    }

    next.prev = null;
    cont.first = next;
    cont.last = old_last;
    var cursor: ?*Value = next;
    while (cursor) |v| : (cursor = v.next) {
        v.block = cont;
    }

    call.prev = null;
    call.next = null;
    call.block = null;

    if (callee.ret_type.isTuple()) {
        try results.fields.put(temp, call, result_params);
    } else if (result_params.len == 1) {
        try results.forwards.put(temp, call, result_params[0]);
    }

    const branch = try caller.newValue(
        .br,
        old_last.ty,
        &.{},
        .{},
        .{ .br = .{ .block = cloned_entry, .args = &.{} } },
    );
    branch.source_loc = call.source_loc;
    try caller.appendInst(call_block, branch);
}

fn hoistAllocas(caller: *Function, cloned_entry: *Block) !void {
    const entry = caller.entry.?;
    if (cloned_entry == entry) return;
    var cur = cloned_entry.first;
    while (cur) |v| {
        cur = v.next;
        if (v.op != .alloca) continue;
        const head = entry.first.?;
        if (v.operands.len == 1) {
            const count = v.operands[0];
            if (count.op != .const_int) continue;
            const copy = try caller.newValue(.const_int, count.ty, &.{}, count.flags, count.extra);
            copy.source_loc = count.source_loc;
            edit.insertBefore(entry, head, copy);
            v.operands[0] = copy;
        }
        edit.unlinkInstruction(cloned_entry, v);
        edit.insertBefore(entry, entry.first.?, v);
    }
}

fn convertReturnToBranch(
    alloc: Allocator,
    new_v: *Value,
    old_v: *Value,
    value_map: *std.AutoHashMap(*Value, *Value),
    cont: *Block,
) !void {
    const args = try alloc.alloc(?*Value, old_v.operands.len);
    for (old_v.operands, args) |operand, *arg| arg.* = value_map.get(operand).?;

    new_v.op = .br;
    new_v.operands = &.{};
    new_v.flags = .{};
    new_v.trap_code = 0;
    new_v.extra = .{ .br = .{ .block = cont, .args = args } };
}

pub fn analyzeFunction(func: *const Function) FunctionStats {
    var stats = FunctionStats{
        .cost = 0,
        .blocks = func.blocks.items.len,
        .values = func.params.items.len,
    };
    for (func.blocks.items) |block| {
        stats.values = saturatingAdd(usize, stats.values, block.params.items.len);
        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            stats.values = saturatingAdd(usize, stats.values, 1);
            stats.cost = saturatingAdd(u64, stats.cost, instructionWeight(v));
        }
    }
    return stats;
}

fn instructionWeight(v: *const Value) u64 {
    return switch (v.op) {
        .call => 8,
        .load, .store, .alloca => 3,
        .udiv, .sdiv, .urem, .srem, .udiv_safe, .sdiv_safe, .urem_safe, .srem_safe => 4,
        .add_ovf_s,
        .add_ovf_u,
        .sub_ovf_s,
        .sub_ovf_u,
        .mul_ovf_s,
        .mul_ovf_u,
        .add_trap_s,
        .add_trap_u,
        .sub_trap_s,
        .sub_trap_u,
        .mul_trap_s,
        .mul_trap_u,
        .check_bounds,
        .check_null,
        .trap,
        => 3,
        else => 1,
    };
}

fn saturatingAdd(comptime T: type, a: T, b: T) T {
    const max = std.math.maxInt(T);
    if (a > max - b) return max;
    return a + b;
}

fn continuationName(temp: Allocator, site: u32, callee_name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(temp, "inline{d}.{s}.cont", .{ site, callee_name });
}

fn blockCloneName(temp: Allocator, site: u32, callee_name: []const u8, block: *const Block) ![]const u8 {
    if (block.name) |name| {
        return std.fmt.allocPrint(temp, "inline{d}.{s}.{s}", .{ site, callee_name, name });
    }
    return std.fmt.allocPrint(temp, "inline{d}.{s}.bb{d}", .{ site, callee_name, block.id });
}

fn cloneValueName(alloc: Allocator, site: u32, name: ?[]const u8) !?[]const u8 {
    const original = name orelse return null;
    return try std.fmt.allocPrint(alloc, "inline{d}.{s}", .{ site, original });
}
