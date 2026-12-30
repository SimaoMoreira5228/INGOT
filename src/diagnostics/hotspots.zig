const std = @import("std");
const callgrind = @import("callgrind.zig");

const top_causes = 24;
const top_calls = 20;
const top_functions = 12;
const top_sites = 40;
const remarks_per_function = 3;

const Site = struct {
    offset: u64,
    kind: []const u8,
    detail: []const u8,
    count: u64,
};

const Remark = struct {
    pass: []const u8,
    action: []const u8,
    subject: []const u8,
    message: []const u8,
};

const Function = struct {
    size: u64 = 0,
    // NOTE: two functions of different sizes share the name, so a profile cannot tell them apart.
    ambiguous: bool = false,
    sites: std.ArrayList(Site) = .empty,
    remarks: std.ArrayList(Remark) = .empty,
    profile: ?*const callgrind.Function = null,
    executed: u64 = 0,
    stack: u64 = 0,
    copies: u64 = 0,

    fn hotter(functions: []const Function, a: usize, b: usize) bool {
        return functions[a].executed > functions[b].executed;
    }
};

const Functions = std.StringArrayHashMapUnmanaged(Function);

const Totals = std.StringArrayHashMapUnmanaged(u64);

const Call = struct {
    executed: u64 = 0,
    sites: u64 = 0,
    caller: []const u8 = "",
    caller_executed: u64 = 0,
};

const Calls = std.StringArrayHashMapUnmanaged(Call);

// NOTE: ranks what a code generation report lists, by how often it ran when a profile is given and by
// how often it was emitted otherwise. Every allocation goes to `arena`.
pub fn format(
    arena: std.mem.Allocator,
    report: []const u8,
    profile: ?[]const u8,
    selected: ?[]const u8,
) ![]const u8 {
    var functions = try parseReport(arena, report);
    if (profile) |text| try attach(&functions, try callgrind.parse(arena, text));

    var causes: Totals = .empty;
    var calls: Calls = .empty;
    var executed: u64 = 0;
    for (functions.keys(), functions.values()) |name, *function| {
        if (selected) |wanted| if (!std.mem.eql(u8, wanted, name)) continue;
        if (profile != null and function.profile == null) continue;
        executed += function.executed;
        for (function.sites.items) |site| try weigh(arena, name, function, site, &causes, &calls);
    }

    var out: std.ArrayList(u8) = .empty;
    const unit: []const u8 = if (profile == null) "emitted" else "executed";
    if (profile != null) try out.print(arena, "{d} instructions executed in the reported functions\n", .{executed});
    try writeCauses(arena, &out, &causes, unit);
    try writeCalls(arena, &out, &calls, &functions, unit);
    if (selected) |name| {
        try writeSites(arena, &out, functions.getPtr(name) orelse return error.FunctionNotFound, unit);
    } else {
        try writeFunctions(arena, &out, &functions);
    }
    return out.items;
}

fn parseReport(arena: std.mem.Allocator, report: []const u8) !Functions {
    var functions: Functions = .empty;
    var current: ?usize = null;
    var lines = std.mem.splitScalar(u8, report, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const tag = fields.first();
        if (std.mem.eql(u8, tag, "F")) {
            const entry = try functions.getOrPutValue(arena, try field(&fields), .{});
            const size = try std.fmt.parseInt(u64, try field(&fields), 10);
            const function = entry.value_ptr;
            function.ambiguous = function.ambiguous or (entry.found_existing and function.size != size);
            function.size = size;
            function.sites.clearRetainingCapacity();
            current = entry.index;
        } else if (std.mem.eql(u8, tag, "S")) {
            const function = &functions.values()[current orelse return error.InvalidReport];
            try function.sites.append(arena, .{
                .offset = try std.fmt.parseInt(u64, try field(&fields), 10),
                .kind = try field(&fields),
                .detail = try field(&fields),
                .count = try std.fmt.parseInt(u64, try field(&fields), 10),
            });
        } else if (std.mem.eql(u8, tag, "R")) {
            const entry = try functions.getOrPutValue(arena, try field(&fields), .{});
            try entry.value_ptr.remarks.append(arena, .{
                .pass = try field(&fields),
                .action = try field(&fields),
                .subject = try field(&fields),
                .message = try field(&fields),
            });
        }
    }
    return functions;
}

fn field(fields: *std.mem.SplitIterator(u8, .scalar)) ![]const u8 {
    return fields.next() orelse error.InvalidReport;
}

fn attach(functions: *Functions, profile: []const callgrind.Function) !void {
    for (profile) |*measured| {
        const function = functions.getPtr(measured.name) orelse continue;
        if (function.ambiguous or measured.executed.count() == 0) continue;

        // NOTE: a library function of the same name is told apart by its size.
        const start = measured.start();
        const fits = for (measured.executed.keys()) |address| {
            if (address - start >= function.size) break false;
        } else true;
        if (!fits) continue;

        function.profile = measured;
        function.executed = measured.total();
    }
}

fn runs(function: *const Function, site: Site) u64 {
    const measured = function.profile orelse return site.count;
    const executions = measured.executed.get(measured.start() + site.offset) orelse 0;
    return executions * site.count;
}

fn weigh(
    arena: std.mem.Allocator,
    name: []const u8,
    function: *Function,
    site: Site,
    causes: *Totals,
    calls: *Calls,
) !void {
    const times = runs(function, site);
    if (std.mem.eql(u8, site.kind, "call")) {
        const call = (try calls.getOrPutValue(arena, site.detail, .{})).value_ptr;
        call.executed += times;
        call.sites += 1;
        if (times >= call.caller_executed) {
            call.caller = name;
            call.caller_executed = times;
        }
        return;
    }

    const key = try std.fmt.allocPrint(arena, "{s:<14} {s}", .{ site.kind, site.detail });
    (try causes.getOrPutValue(arena, key, 0)).value_ptr.* += times;
    if (std.mem.eql(u8, site.kind, "register_copy") or std.mem.eql(u8, site.kind, "extension")) {
        function.copies += times;
    } else {
        function.stack += times;
    }
}

fn writeCauses(arena: std.mem.Allocator, out: *std.ArrayList(u8), causes: *Totals, unit: []const u8) !void {
    const ByCount = struct {
        values: []const u64,

        pub fn lessThan(self: @This(), a: usize, b: usize) bool {
            return self.values[a] > self.values[b];
        }
    };
    causes.sort(ByCount{ .values = causes.values() });

    try out.print(arena, "\nstack accesses and copies, times {s}\n", .{unit});
    const shown = @min(top_causes, causes.count());
    for (causes.keys()[0..shown], causes.values()[0..shown]) |key, times| {
        try out.print(arena, "{d:>14}  {s}\n", .{ times, key });
    }
}

fn writeCalls(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    calls: *Calls,
    functions: *const Functions,
    unit: []const u8,
) !void {
    const ByCount = struct {
        values: []const Call,

        pub fn lessThan(self: @This(), a: usize, b: usize) bool {
            return self.values[a].executed > self.values[b].executed;
        }
    };
    calls.sort(ByCount{ .values = calls.values() });

    try out.print(arena, "\ncalls left in the code, times {s}\n", .{unit});
    const shown = @min(top_calls, calls.count());
    for (calls.keys()[0..shown], calls.values()[0..shown]) |callee, call| {
        try out.print(arena, "{d:>14}  {s} ({d} sites, mostly {s})", .{ call.executed, callee, call.sites, call.caller });
        if (whyNotInlined(functions.getPtr(call.caller).?, callee)) |message| {
            try out.print(arena, ": {s}", .{message});
        }
        try out.append(arena, '\n');
    }
}

fn whyNotInlined(caller: *const Function, callee: []const u8) ?[]const u8 {
    for (caller.remarks.items) |remark| {
        if (!std.mem.eql(u8, remark.pass, "inline") or !std.mem.eql(u8, remark.action, "missed")) continue;
        if (std.mem.endsWith(u8, remark.subject, callee)) return remark.message;
    }
    return null;
}

fn writeFunctions(arena: std.mem.Allocator, out: *std.ArrayList(u8), functions: *const Functions) !void {
    const order = try arena.alloc(usize, functions.count());
    for (order, 0..) |*index, position| index.* = position;
    std.mem.sort(usize, order, @as([]const Function, functions.values()), Function.hotter);

    try out.appendSlice(arena, "\nhottest functions: instructions, stack accesses, copies\n");
    for (order[0..@min(top_functions, order.len)]) |index| {
        const function = &functions.values()[index];
        if (function.executed == 0) break;
        try out.print(arena, "{d:>14} {d:>13} {d:>13}  {s}\n", .{
            function.executed,
            function.stack,
            function.copies,
            functions.keys()[index],
        });
        try writeMissed(arena, out, function);
    }
}

fn writeMissed(arena: std.mem.Allocator, out: *std.ArrayList(u8), function: *const Function) !void {
    var written: usize = 0;
    for (function.remarks.items) |remark| {
        if (written == remarks_per_function) break;
        if (!std.mem.startsWith(u8, remark.pass, "vectorize") or !std.mem.eql(u8, remark.action, "missed")) continue;
        try out.print(arena, "                  not vectorized, {s}: {s}\n", .{ remark.subject, remark.message });
        written += 1;
    }
}

fn writeSites(arena: std.mem.Allocator, out: *std.ArrayList(u8), function: *const Function, unit: []const u8) !void {
    const Hotter = struct {
        fn lessThan(owner: *const Function, a: Site, b: Site) bool {
            return runs(owner, a) > runs(owner, b);
        }
    };
    std.mem.sort(Site, function.sites.items, function, Hotter.lessThan);

    try out.print(arena, "\nsites by offset in the function, times {s}\n", .{unit});
    for (function.sites.items[0..@min(top_sites, function.sites.items.len)]) |site| {
        try out.print(arena, "{d:>14}  +0x{x:<6} {s:<14} {s}\n", .{
            runs(function, site),
            site.offset,
            site.kind,
            site.detail,
        });
    }
}
