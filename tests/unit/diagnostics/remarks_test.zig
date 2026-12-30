const std = @import("std");
const remarks = @import("../../../src/diagnostics/mod.zig");

const alloc = std.testing.allocator;

test "recorder deduplicates and caps remarks" {
    var recorder = remarks.Recorder.init(alloc);
    defer recorder.deinit();

    try recorder.addMissed(
        remarks.pass_vectorize_loop,
        "@kernel",
        "loop.3",
        "legality: store to %out may alias load from %in",
        "mark %out and %in with disjoint noalias scopes",
    );
    try recorder.addMissed(
        remarks.pass_vectorize_loop,
        "@kernel",
        "loop.3",
        "legality: store to %out may alias load from %in",
        "mark %out and %in with disjoint noalias scopes",
    );
    try recorder.addApplied(
        remarks.pass_vectorize_loop,
        "@kernel",
        "loop.1",
        "vectorized with v4xi32 (4 lanes), scalar epilogue",
        null,
    );
    try std.testing.expectEqual(@as(usize, 2), recorder.remarks.items.len);

    for (0..remarks.max_per_function_pass + 4) |index| {
        const message = try std.fmt.allocPrint(alloc, "reason {d}", .{index});
        defer alloc.free(message);
        try recorder.addMissed(remarks.pass_vectorize_loop, "@kernel", "loop.3", message, null);
    }
    try std.testing.expectEqual(@as(usize, remarks.max_per_function_pass), recorder.remarks.items.len);
}

test "formatExplain matches why-not aliases and selectors" {
    var recorder = remarks.Recorder.init(alloc);
    defer recorder.deinit();

    try recorder.addMissed(
        remarks.pass_vectorize_loop,
        "@kernel",
        "loop.3",
        "legality: store to %out may alias load from %in",
        "mark %out and %in with disjoint noalias scopes",
    );
    try recorder.addApplied(
        remarks.pass_vectorize_loop,
        "@kernel",
        "loop.1",
        "vectorized with v4xi32 (4 lanes), scalar epilogue",
        null,
    );
    try recorder.addMissed(
        remarks.pass_vectorize_slp,
        "@kernel",
        "slp.2",
        "legality: store offsets are not contiguous",
        "place stores at consecutive element offsets from one base",
    );
    try recorder.addMissed(
        remarks.pass_inline,
        "@parse_header",
        "@parse_header -> @read_u32",
        "legality: callee cost 600 exceeds limit 480",
        "reduce the callee size or raise the optimization level",
    );
    try recorder.addApplied(
        remarks.pass_inline,
        "@parse_header",
        "@parse_header -> @decode",
        "inlined callee cost 12 (1 blocks, 9 values)",
        null,
    );

    const loop_only = try remarks.formatExplain(alloc, recorder.remarks.items, "vectorized", "@kernel:loop.3");
    defer alloc.free(loop_only);
    try std.testing.expectEqualStrings(
        \\# loop.3 in @kernel was not vectorized:
        \\#   legality: store to %out may alias load from %in
        \\#   hint: mark %out and %in with disjoint noalias scopes
        \\
    , loop_only);

    const loop_prefix = try remarks.formatExplain(alloc, recorder.remarks.items, "vectorize-loop", "@kernel:loop");
    defer alloc.free(loop_prefix);
    try std.testing.expect(std.mem.indexOf(u8, loop_prefix, "# loop.1 in @kernel was vectorized:") != null);
    try std.testing.expect(std.mem.indexOf(u8, loop_prefix, "# loop.3 in @kernel was not vectorized:") != null);
    try std.testing.expect(std.mem.indexOf(u8, loop_prefix, "slp.2") == null);

    const all_vectorized = try remarks.formatExplain(alloc, recorder.remarks.items, "vectorized", "@kernel");
    defer alloc.free(all_vectorized);
    try std.testing.expect(std.mem.indexOf(u8, all_vectorized, "# slp.2 in @kernel was not vectorized:") != null);
    try std.testing.expect(std.mem.indexOf(u8, all_vectorized, "inlined") == null);

    const inlined_pair = try remarks.formatExplain(
        alloc,
        recorder.remarks.items,
        "inlined",
        "@parse_header -> @read_u32",
    );
    defer alloc.free(inlined_pair);
    try std.testing.expectEqualStrings(
        \\# @parse_header -> @read_u32 was not inlined:
        \\#   legality: callee cost 600 exceeds limit 480
        \\#   hint: reduce the callee size or raise the optimization level
        \\
    , inlined_pair);

    const inlined_caller = try remarks.formatExplain(alloc, recorder.remarks.items, "inline", "@parse_header");
    defer alloc.free(inlined_caller);
    try std.testing.expect(std.mem.indexOf(u8, inlined_caller, "# @parse_header -> @read_u32 was not inlined:") != null);
    try std.testing.expect(std.mem.indexOf(u8, inlined_caller, "# @parse_header -> @decode was inlined:") != null);

    const no_match = try remarks.formatExplain(alloc, recorder.remarks.items, "vectorized", "@missing");
    defer alloc.free(no_match);
    try std.testing.expectEqualStrings("# no remarks matched\n", no_match);

    try std.testing.expectError(
        error.UnknownWhyNot,
        remarks.formatExplain(alloc, recorder.remarks.items, "vectorised", null),
    );
}

test "formatExplain is deterministic" {
    var recorder = remarks.Recorder.init(alloc);
    defer recorder.deinit();
    try recorder.addMissed(
        remarks.pass_vectorize_loop,
        "@kernel",
        "loop.2",
        "legality: loop has multiple exits",
        "rewrite the loop as a single-exit counted loop",
    );
    try recorder.addMissed(
        remarks.pass_vectorize_loop,
        "@kernel",
        "loop.4",
        "legality: loop body contains a call",
        "inline or outline the call before vectorizing",
    );

    const first = try remarks.formatExplain(alloc, recorder.remarks.items, "vectorized", null);
    defer alloc.free(first);
    const second = try remarks.formatExplain(alloc, recorder.remarks.items, "vectorized", null);
    defer alloc.free(second);
    try std.testing.expectEqualStrings(first, second);
    try std.testing.expect(std.mem.indexOf(u8, first, "loop.2") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "loop.4") != null);
}

test "why-not allocated selects the register allocator's remarks" {
    try std.testing.expect(remarks.isValidWhyNot("allocated"));
    try std.testing.expect(remarks.passMatchesWhyNot(remarks.pass_regalloc, "allocated"));
    try std.testing.expect(!remarks.passMatchesWhyNot(remarks.pass_inline, "allocated"));
}
