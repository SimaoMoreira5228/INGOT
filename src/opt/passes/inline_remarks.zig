const std = @import("std");
const ir = @import("../../ir/mod.zig");
const remarks = @import("../../diagnostics/mod.zig");

const Allocator = std.mem.Allocator;
const Function = ir.Function;

pub fn callingConventionName(cc: ir.CallingConvention) []const u8 {
    return switch (cc) {
        .c => "c",
        .fast => "fast",
        .cold => "cold",
        .preserve_most => "preserve_most",
        .preserve_none => "preserve_none",
        .win64 => "win64",
        .custom => |name| name,
    };
}

pub const Reporter = struct {
    rec: ?*remarks.Recorder,
    temp: Allocator,
    caller: *const Function,

    pub fn init(temp: Allocator, caller: *const Function, rec: ?*remarks.Recorder) Reporter {
        return .{
            .rec = rec,
            .temp = temp,
            .caller = caller,
        };
    }

    pub fn missedTail(self: *const Reporter, label: []const u8, loc: ?ir.SourceLoc) !void {
        try self.missed(
            label,
            "legality: tail call sites are never inlined (tail call guarantee)",
            "remove tail if inlining is acceptable",
            loc,
        );
    }

    pub fn missedCallingConvention(
        self: *const Reporter,
        label: []const u8,
        cc_name: []const u8,
        loc: ?ir.SourceLoc,
    ) !void {
        try self.missedFmt(
            label,
            "legality: calling convention {s} is not c",
            .{cc_name},
            "use the c calling convention or inline the callee manually",
            loc,
        );
    }

    pub fn missedSecretSite(self: *const Reporter, label: []const u8, loc: ?ir.SourceLoc) !void {
        try self.missed(
            label,
            "legality: secret call site cannot be inlined",
            "secret operations preserve constant-time boundaries",
            loc,
        );
    }

    pub fn missedSecretArg(self: *const Reporter, label: []const u8, loc: ?ir.SourceLoc) !void {
        try self.missed(
            label,
            "legality: secret call argument cannot be inlined",
            "keep secret values out of inlined call sites",
            loc,
        );
    }

    pub fn missedFrameStateSite(self: *const Reporter, label: []const u8, loc: ?ir.SourceLoc) !void {
        try self.missed(
            label,
            "legality: call site carries frame_state",
            "frame_state operands prevent inlining",
            loc,
        );
    }

    pub fn missedIndirect(self: *const Reporter, loc: ?ir.SourceLoc) !void {
        try self.missed(
            "indirect",
            "legality: indirect call target is not a defined function",
            "devirtualize the call or define the callee in this module",
            loc,
        );
    }

    pub fn missedSymbol(self: *const Reporter, label: []const u8, loc: ?ir.SourceLoc) !void {
        try self.missedFmt(
            label,
            "legality: call targets external symbol {s}",
            .{label},
            "only functions defined in this module can be inlined",
            loc,
        );
    }

    pub fn missedCalleeNotDefined(self: *const Reporter, label: []const u8, loc: ?ir.SourceLoc) !void {
        try self.missedFmt(
            label,
            "legality: callee {s} is not defined in this module",
            .{label},
            "only functions defined in this module can be inlined",
            loc,
        );
    }

    pub fn missedNeverInline(self: *const Reporter, label: []const u8, loc: ?ir.SourceLoc) !void {
        try self.missed(label, "attribute: callee is never inlined", "drop the attribute to allow it", loc);
    }

    pub fn missedTargetFeatures(self: *const Reporter, label: []const u8, loc: ?ir.SourceLoc) !void {
        try self.missed(
            label,
            "legality: callee needs target features the caller lacks",
            "give the caller the same target features",
            loc,
        );
    }

    pub fn missedRecursionSelf(self: *const Reporter, label: []const u8, loc: ?ir.SourceLoc) !void {
        try self.missed(
            label,
            "legality: recursive call (self-recursion)",
            "recursion is not inlined without a cycle threshold",
            loc,
        );
    }

    pub fn missedRecursionMutual(self: *const Reporter, label: []const u8, loc: ?ir.SourceLoc) !void {
        try self.missed(
            label,
            "legality: recursive call (mutual recursion cycle)",
            "recursion is not inlined without a cycle threshold",
            loc,
        );
    }

    pub fn missedCalleeRecursionSelf(self: *const Reporter, label: []const u8, loc: ?ir.SourceLoc) !void {
        try self.missed(
            label,
            "legality: callee is recursive (self-recursion)",
            "recursive callees are not inlined",
            loc,
        );
    }

    pub fn missedCalleeRecursionMutual(self: *const Reporter, label: []const u8, loc: ?ir.SourceLoc) !void {
        try self.missed(
            label,
            "legality: callee is recursive (mutual recursion cycle)",
            "recursive callees are not inlined",
            loc,
        );
    }

    pub fn missedTupleReturn(self: *const Reporter, label: []const u8, loc: ?ir.SourceLoc) !void {
        try self.missed(
            label,
            "legality: tuple-return callees are not inlined",
            "return a single value or split the callee",
            loc,
        );
    }

    pub fn missedEntryShape(self: *const Reporter, label: []const u8, loc: ?ir.SourceLoc) !void {
        try self.missed(
            label,
            "legality: callee has no inlineable entry block",
            "give the callee a single entry block without entry parameters",
            loc,
        );
    }

    pub fn missedSecretCallee(self: *const Reporter, label: []const u8, loc: ?ir.SourceLoc) !void {
        try self.missed(
            label,
            "legality: callee uses secret values",
            "secret operations preserve constant-time boundaries",
            loc,
        );
    }

    pub fn missedFrameStateCallee(self: *const Reporter, label: []const u8, loc: ?ir.SourceLoc) !void {
        try self.missed(
            label,
            "legality: callee uses frame_state operands",
            "deoptimization frame state prevents inlining",
            loc,
        );
    }

    pub fn missedTailCallee(self: *const Reporter, label: []const u8, loc: ?ir.SourceLoc) !void {
        try self.missed(
            label,
            "legality: callee contains a tail call",
            "tail call guarantees prevent inlining the callee",
            loc,
        );
    }

    pub fn missedSignature(self: *const Reporter, label: []const u8, loc: ?ir.SourceLoc) !void {
        try self.missed(
            label,
            "legality: call signature does not match the callee",
            "fix the call types or argument count",
            loc,
        );
    }

    pub fn missedBlocks(
        self: *const Reporter,
        label: []const u8,
        blocks: usize,
        limit: usize,
        loc: ?ir.SourceLoc,
    ) !void {
        try self.missedFmt(
            label,
            "cost: callee has {d} blocks (limit {d})",
            .{ blocks, limit },
            "reduce the callee size or raise the optimization level",
            loc,
        );
    }

    pub fn missedValues(
        self: *const Reporter,
        label: []const u8,
        values: usize,
        limit: usize,
        loc: ?ir.SourceLoc,
    ) !void {
        try self.missedFmt(
            label,
            "cost: callee has {d} values (limit {d})",
            .{ values, limit },
            "reduce the callee size or raise the optimization level",
            loc,
        );
    }

    pub fn missedZeroCost(self: *const Reporter, label: []const u8, loc: ?ir.SourceLoc) !void {
        try self.missed(
            label,
            "cost: callee has zero cost",
            "define a non-empty callee before inlining",
            loc,
        );
    }

    pub fn missedCostLimit(
        self: *const Reporter,
        label: []const u8,
        cost: u64,
        limit: u64,
        loc: ?ir.SourceLoc,
    ) !void {
        try self.missedFmt(
            label,
            "cost: callee cost {d} exceeds limit {d}",
            .{ cost, limit },
            "reduce the callee size or raise the optimization level",
            loc,
        );
    }

    pub fn missedGrowth(
        self: *const Reporter,
        label: []const u8,
        caller_cost: u64,
        callee_cost: u64,
        limit: u64,
        loc: ?ir.SourceLoc,
    ) !void {
        try self.missedFmt(
            label,
            "cost: caller growth {d} + {d} exceeds limit {d}",
            .{ caller_cost, callee_cost, limit },
            "reduce the caller size or raise the optimization level",
            loc,
        );
    }

    pub fn applied(
        self: *const Reporter,
        label: []const u8,
        cost: u64,
        blocks: usize,
        values: usize,
        loc: ?ir.SourceLoc,
    ) !void {
        const rec = self.rec orelse return;
        const function = try self.functionName();
        const remark_subject = try self.subject(label);
        try rec.addAppliedFmtAt(
            remarks.pass_inline,
            function,
            remark_subject,
            "inlined callee cost {d} ({d} blocks, {d} values)",
            .{ cost, blocks, values },
            null,
            loc,
        );
    }

    fn missed(
        self: *const Reporter,
        label: []const u8,
        message: []const u8,
        hint: ?[]const u8,
        loc: ?ir.SourceLoc,
    ) !void {
        const rec = self.rec orelse return;
        const function = try self.functionName();
        const remark_subject = try self.subject(label);
        try rec.addMissedAt(remarks.pass_inline, function, remark_subject, message, hint, loc);
    }

    fn missedFmt(
        self: *const Reporter,
        label: []const u8,
        comptime fmt: []const u8,
        args: anytype,
        hint: ?[]const u8,
        loc: ?ir.SourceLoc,
    ) !void {
        const rec = self.rec orelse return;
        const function = try self.functionName();
        const remark_subject = try self.subject(label);
        try rec.addMissedFmtAt(remarks.pass_inline, function, remark_subject, fmt, args, hint, loc);
    }

    fn functionName(self: *const Reporter) ![]const u8 {
        return try std.fmt.allocPrint(self.temp, "@{s}", .{self.caller.name});
    }

    fn subject(self: *const Reporter, label: []const u8) ![]const u8 {
        return try std.fmt.allocPrint(self.temp, "@{s} -> {s}", .{ self.caller.name, label });
    }
};
