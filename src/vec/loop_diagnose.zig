const std = @import("std");
const ir = @import("../ir/ir.zig");
const loops_mod = @import("../analysis/loops.zig");
const loop_memory = @import("loop_memory.zig");
const legality = @import("loop_legality.zig");
const vec_unit = @import("vec_unit");
const vec_query = @import("vec_query.zig");

const Value = ir.Value;
const Block = ir.Block;
const Type = ir.Type;
const Function = ir.Function;
const Loop = loops_mod.Loop;
const Loops = loops_mod.Loops;

pub const Diagnosis = struct {
    message: []const u8,
    hint: ?[]const u8,
};

const Resolved = struct {
    kind: loop_memory.AccessKind,
    root: *Value,
    const_offset: i128,
    iv_ext: loop_memory.IvExt,
    instruction: *Value,
};

pub fn diagnose(
    temp: std.mem.Allocator,
    func: *Function,
    loop: *const Loop,
    loops: *const Loops,
    blocks_by_id: []?*Block,
    unit: *const vec_unit.VecUnit,
) std.mem.Allocator.Error!Diagnosis {
    if (loop.parent != null) {
        return .{
            .message = "legality: loop is nested inside another loop",
            .hint = "vectorize the innermost loop or flatten the loop nest",
        };
    }

    if (countExits(loop, blocks_by_id) > 1) {
        return .{
            .message = "legality: loop has multiple exits",
            .hint = "rewrite the loop as a single-exit counted loop",
        };
    }

    if (loop.blocks.len < 2 or loop.blocks.len > 3) {
        return .{
            .message = try std.fmt.allocPrint(
                temp,
                "legality: loop has {d} blocks, expected 2 or 3",
                .{loop.blocks.len},
            ),
            .hint = "use a canonical counted loop with header, body and optional latch",
        };
    }

    for (loops.loops) |other| {
        if (other.header_id == loop.header_id) continue;
        if (loops_mod.contains(loop, other.header_id)) {
            return .{
                .message = "legality: loop contains a nested loop",
                .hint = "vectorize the innermost loop or flatten the loop nest",
            };
        }
    }

    if (loop.header_id >= blocks_by_id.len) return generic();
    const header = blocks_by_id[loop.header_id] orelse return generic();
    if (header == func.entry) {
        return .{
            .message = "legality: loop header is the function entry block",
            .hint = "add a preheader block before the loop",
        };
    }

    for (loop.blocks) |block_id| {
        if (block_id >= blocks_by_id.len) return generic();
        const block = blocks_by_id[block_id] orelse return generic();
        if (block.name) |name| {
            if (std.mem.startsWith(u8, name, loop_memory.marker_prefix) or
                std.mem.startsWith(u8, name, "__ingot_runtime_unroll"))
            {
                return .{
                    .message = "legality: loop contains existing vector or unroll markers",
                    .hint = "run the vectorizer on loops produced by the front end",
                };
            }
        }
        for (block.params.items) |param| {
            if (param.ty.isVector()) {
                return .{
                    .message = "legality: loop already contains vector operations",
                    .hint = "vectorize scalar loops only",
                };
            }
        }
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op == .safepoint_poll) {
                return .{
                    .message = "legality: loop contains a safepoint poll",
                    .hint = "move safepoint polls outside the loop before vectorizing",
                };
            }
            if (value.ty.isVector()) {
                return .{
                    .message = "legality: loop already contains vector operations",
                    .hint = "vectorize scalar loops only",
                };
            }
        }
    }

    const header_term = header.last orelse return generic();
    if (header_term.op != .brif or header_term.operands.len != 1) {
        return .{
            .message = "legality: loop header does not branch on a loop condition",
            .hint = "use a counted loop with a conditional header branch",
        };
    }
    const header_info = switch (header_term.extra) {
        .brif => |info| info,
        else => return generic(),
    };
    const then_in = loops_mod.contains(loop, header_info.then_edge.block.id);
    const else_in = loops_mod.contains(loop, header_info.else_edge.block.id);
    if (then_in == else_in) {
        return .{
            .message = "legality: loop header must have one edge inside and one edge outside the loop",
            .hint = "use a canonical counted loop with a single header exit",
        };
    }
    const body = if (then_in) header_info.then_edge.block else header_info.else_edge.block;
    if (body == header) {
        return .{
            .message = "legality: loop header jumps directly to itself",
            .hint = "give the loop a separate body block",
        };
    }

    var outside_edge: ?*ir.Edge = null;
    var backedge_edge: ?*ir.Edge = null;
    for (header.preds.items) |pred| {
        const term = pred.block.last orelse return generic();
        const edge = func.edgePtr(term, pred.edge) orelse return generic();
        if (edge.block != header) return generic();
        if (loops_mod.contains(loop, pred.block.id)) {
            if (backedge_edge != null) return generic();
            backedge_edge = edge;
        } else {
            if (outside_edge != null) return generic();
            outside_edge = edge;
        }
    }
    const outside = outside_edge orelse return generic();
    const backedge = backedge_edge orelse return generic();
    if (header.params.items.len == 0) {
        return .{
            .message = "legality: loop header has no block parameters",
            .hint = "pass the induction variable and reductions as loop header parameters",
        };
    }

    const condition = header_term.operands[0];
    if (condition.op != .icmp or condition.operands.len != 2) {
        return .{
            .message = "legality: loop condition is not a comparison",
            .hint = "compare a unit-step integer induction variable against an invariant bound",
        };
    }

    var iv: ?*Value = null;
    var bound: ?*Value = null;
    for (condition.operands) |operand| {
        if (operand.op == .param and operand.block == header) {
            iv = operand;
            continue;
        }
        if (!isDefinedInLoop(operand, loop)) bound = operand;
    }
    const iv_value = iv orelse {
        return .{
            .message = "legality: loop condition does not use a header induction variable",
            .hint = "compare a header block parameter against an invariant bound",
        };
    };
    const bound_value = bound orelse {
        return .{
            .message = "legality: loop bound is not loop invariant",
            .hint = "hoist the bound computation before the loop",
        };
    };
    if (!iv_value.ty.isInt() or (iv_value.ty.bits != 32 and iv_value.ty.bits != 64)) {
        var buf: [64]u8 = undefined;
        return .{
            .message = try std.fmt.allocPrint(
                temp,
                "legality: unsupported induction variable type {s}",
                .{iv_value.ty.name(&buf)},
            ),
            .hint = "use an i32 or i64 induction variable",
        };
    }
    if (!bound_value.ty.eql(iv_value.ty)) {
        return .{
            .message = "legality: loop bound type does not match the induction variable",
            .hint = "use the same integer type for the induction variable and bound",
        };
    }

    const iv_index = iv_value.param_index;
    if (iv_index >= header.params.items.len or header.params.items[iv_index] != iv_value) return generic();
    if (outside.args.len != header.params.items.len or backedge.args.len != header.params.items.len) return generic();
    const initial_iv = outside.args[iv_index] orelse return generic();
    if (loop_memory.constIntValue(initial_iv) == null) {
        return .{
            .message = "legality: induction variable initial value is not a constant",
            .hint = "start the loop at a constant trip index",
        };
    }
    const back_iv = backedge.args[iv_index] orelse return generic();
    if (back_iv.op != .add or !clean(back_iv) or !flagsEmpty(back_iv) or back_iv.operands.len != 2) {
        return .{
            .message = "legality: unsupported induction variable update",
            .hint = "use a unit-step add for the induction variable",
        };
    }
    var step: ?*Value = null;
    if (back_iv.operands[0] == iv_value and loop_memory.constIntValue(back_iv.operands[1]) != null) {
        step = back_iv.operands[1];
    } else if (back_iv.operands[1] == iv_value and loop_memory.constIntValue(back_iv.operands[0]) != null) {
        step = back_iv.operands[0];
    }
    const step_value = step orelse {
        return .{
            .message = "legality: induction variable step is not a constant",
            .hint = "use a unit-step induction variable",
        };
    };
    if (loop_memory.constIntValue(step_value) != 1) {
        return .{
            .message = "legality: induction variable step must be 1",
            .hint = "normalize the loop to a unit-step induction variable",
        };
    }

    for (header.params.items, 0..) |param, index| {
        if (index == iv_index) continue;
        const back_arg = backedge.args[index] orelse return generic();
        if (back_arg == param) continue;
        if (back_arg.ty.kind == .float and (back_arg.op == .fadd or back_arg.op == .fmul)) {
            if (!back_arg.flags.reassoc or !flagsEmptyExceptReassoc(back_arg)) {
                return .{
                    .message = "legality: floating-point reduction requires reassoc",
                    .hint = "add the reassoc flag to the floating-point reduction operation",
                };
            }
        }
    }

    const loop_scan = try scanLoopInstructions(temp, loop, blocks_by_id, unit);
    if (loop_scan) |diagnosis| return diagnosis;

    var memory_list: std.ArrayList(*Value) = .empty;
    defer memory_list.deinit(temp);
    var cur = body.first;
    while (cur) |value| : (cur = value.next) {
        if (value.isTerminator()) break;
        if (value.op == .load or value.op == .store) try memory_list.append(temp, value);
    }
    if (memory_list.items.len == 0) {
        return .{
            .message = "legality: loop has no vectorizable memory access or reduction",
            .hint = "add a contiguous load or store inside the loop",
        };
    }

    const anchor = memory_list.items[0];
    if (anchor.op == .load and anchor.operands.len != 1) return generic();
    if (anchor.op == .store and anchor.operands.len != 2) return generic();
    const elem_ty = if (anchor.op == .load) anchor.ty else anchor.operands[1].ty;
    var type_buf: [64]u8 = undefined;
    const elem_name = elem_ty.name(&type_buf);
    if (!elem_ty.isInt() and elem_ty.kind != .float) {
        return .{
            .message = try std.fmt.allocPrint(temp, "legality: unsupported element type {s}", .{elem_name}),
            .hint = "use scalar integer or floating-point elements in the loop",
        };
    }
    if (elem_ty.isVector() or elem_ty.isTuple() or elem_ty.isVoid() or elem_ty.sizeBytes() == 0) {
        return .{
            .message = try std.fmt.allocPrint(temp, "legality: unsupported element type {s}", .{elem_name}),
            .hint = "use scalar integer or floating-point elements in the loop",
        };
    }
    const lane = vec_query.scalarLane(elem_ty) orelse return generic();
    if (!unit.hasLane(lane.elem_kind, lane.bits)) {
        return .{
            .message = try std.fmt.allocPrint(
                temp,
                "legality: unsupported element type {s} for target vector unit {s}",
                .{ elem_name, unit.name },
            ),
            .hint = "use an element width supported by the target SIMD unit",
        };
    }

    var addr_set = std.AutoHashMap(*Value, void).init(temp);
    defer addr_set.deinit();
    for (memory_list.items) |instruction| {
        if (instruction.operands.len == 0) continue;
        try legality.markAddressChain(temp, instruction.operands[0], body, iv_value, &addr_set);
    }
    var body_cur = body.first;
    while (body_cur) |value| : (body_cur = value.next) {
        if (value.isTerminator()) break;
        if (value.op == .load or value.op == .store) continue;
        if (value.op == .const_int or value.op == .const_float or value.op == .param) continue;
        if (value == back_iv) continue;
        if (addr_set.contains(value)) continue;
        if (!value.ty.eql(elem_ty) or !legality.dataOpAllowed(value.op, elem_ty)) {
            return .{
                .message = try std.fmt.allocPrint(
                    temp,
                    "legality: unsupported loop body operation {s}",
                    .{@tagName(value.op)},
                ),
                .hint = "restrict the loop body to arithmetic and memory operations supported by the vector unit",
            };
        }
        const op_name = vec_query.opName(value.op) orelse {
            return .{
                .message = try std.fmt.allocPrint(
                    temp,
                    "legality: unsupported loop body operation {s}",
                    .{@tagName(value.op)},
                ),
                .hint = "restrict the loop body to arithmetic and memory operations supported by the vector unit",
            };
        };
        if (!unit.supports(op_name, lane.elem_kind, lane.bits)) {
            return .{
                .message = try std.fmt.allocPrint(
                    temp,
                    "legality: target vector unit {s} does not support {s} for {s}",
                    .{ unit.name, op_name, elem_name },
                ),
                .hint = "use operations and element types supported by the target SIMD unit",
            };
        }
    }

    var resolved_list: std.ArrayList(Resolved) = .empty;
    defer resolved_list.deinit(temp);
    const elem_size = elem_ty.sizeBytes();
    for (memory_list.items) |instruction| {
        if (!clean(instruction) or !flagsEmpty(instruction)) {
            return .{
                .message = "legality: memory operation carries secret, frame_state, or flags",
                .hint = "remove secret, frame_state, and flags from loop memory operations",
            };
        }
        if (instruction.op == .load) {
            if (instruction.operands.len != 1 or !instruction.ty.eql(elem_ty)) {
                return .{
                    .message = "legality: loop accesses use different element types",
                    .hint = "use the same scalar element type for all loop loads and stores",
                };
            }
        } else {
            if (instruction.operands.len != 2 or !instruction.ty.isVoid() or
                !instruction.operands[1].ty.eql(elem_ty))
            {
                return .{
                    .message = "legality: loop accesses use different element types",
                    .hint = "use the same scalar element type for all loop loads and stores",
                };
            }
        }
        const memory = switch (instruction.extra) {
            .memory => |info| info,
            else => return generic(),
        };
        if (memory.volatile_) {
            return .{
                .message = "legality: volatile memory access cannot be vectorized",
                .hint = "remove volatile from the loop access",
            };
        }
        if (memory.alignment == 0 or !std.math.isPowerOfTwo(memory.alignment)) {
            return .{
                .message = "legality: unsupported memory alignment",
                .hint = "use a power-of-two alignment for loop accesses",
            };
        }
        const resolved = loop_memory.resolveAccess(instruction.operands[0], iv_value, loop, elem_ty) orelse {
            return .{
                .message = "legality: loop memory address is not a unit-stride contiguous access",
                .hint = "use base + induction-variable * element-size addressing",
            };
        };
        if (resolved.elem_size != elem_size) return generic();
        try resolved_list.append(temp, .{
            .kind = if (instruction.op == .load) .load else .store,
            .root = resolved.root,
            .const_offset = resolved.const_offset,
            .iv_ext = resolved.iv_ext,
            .instruction = instruction,
        });
    }

    var needs_guard = false;
    for (resolved_list.items, 0..) |a, index| {
        for (resolved_list.items[index + 1 ..]) |b| {
            if (a.kind != .store and b.kind != .store) continue;
            const root_a = loop_memory.classifyRoot(a.root);
            const root_b = loop_memory.classifyRoot(b.root);
            if (loop_memory.sameRoot(root_a, root_b)) {
                if (a.const_offset != b.const_offset) {
                    return .{
                        .message = "legality: store may alias load through the same base at a different offset",
                        .hint = "use disjoint bases or matching constant offsets for loop accesses",
                    };
                }
                continue;
            }
            if (loop_memory.isKnownRoot(root_a) and loop_memory.isKnownRoot(root_b)) continue;
            needs_guard = true;
        }
    }
    if (needs_guard) {
        const initial_index = loop_memory.constIntValue(initial_iv) orelse {
            return .{
                .message = "legality: runtime alias guard requires a constant induction variable start",
                .hint = "start the loop at a constant index or use disjoint noalias scopes",
            };
        };
        for (resolved_list.items) |access| {
            if (std.math.cast(i64, access.const_offset) == null) {
                return .{
                    .message = "legality: runtime alias guard offset does not fit in i64",
                    .hint = "use smaller constant offsets or disjoint noalias scopes",
                };
            }
            const start_bytes = std.math.add(
                i128,
                std.math.mul(i128, initial_index, @as(i128, elem_size)) catch return guardUnsupported(),
                access.const_offset,
            ) catch return guardUnsupported();
            if (std.math.cast(i64, start_bytes) == null) return guardUnsupported();
            if (!access.root.ty.isPointer()) {
                if (!(access.root.ty.isInt() and access.root.ty.bits == 64)) return guardUnsupported();
            }
            if (iv_value.ty.bits != 64 and access.iv_ext == .none) return guardUnsupported();
        }
    }

    if (unit.total_widths.len == 0) {
        return .{
            .message = try std.fmt.allocPrint(
                temp,
                "legality: no legal vector width for {s} on target vector unit {s}",
                .{ elem_name, unit.name },
            ),
            .hint = "select a target with SIMD widths or use a scalar element type with a legal width",
        };
    }
    var has_legal_width = false;
    for (unit.total_widths) |width| {
        if (width == 0) continue;
        if (@rem(@as(u32, width), @as(u32, lane.bits)) != 0) continue;
        const lanes = @as(u32, width) / @as(u32, lane.bits);
        if (lanes >= 2 and lanes <= 16) has_legal_width = true;
    }
    if (!has_legal_width) {
        return .{
            .message = try std.fmt.allocPrint(
                temp,
                "legality: no legal vector width for {s} on target vector unit {s}",
                .{ elem_name, unit.name },
            ),
            .hint = "use an element type with 2 to 16 lanes in the target vector widths",
        };
    }

    if (!unit.supports("load", lane.elem_kind, lane.bits)) {
        return .{
            .message = try std.fmt.allocPrint(
                temp,
                "legality: target vector unit {s} does not support vector loads of {s}",
                .{ unit.name, elem_name },
            ),
            .hint = "use an element type supported by the target load operations",
        };
    }
    if (!unit.supports("store", lane.elem_kind, lane.bits)) {
        return .{
            .message = try std.fmt.allocPrint(
                temp,
                "legality: target vector unit {s} does not support vector stores of {s}",
                .{ unit.name, elem_name },
            ),
            .hint = "use an element type supported by the target store operations",
        };
    }

    return generic();
}

fn guardUnsupported() Diagnosis {
    return .{
        .message = "legality: runtime alias guard is not supported for these accesses",
        .hint = "use disjoint noalias scopes or constant trip-count bases",
    };
}

fn generic() Diagnosis {
    return .{
        .message = "legality: loop does not match the supported counted-loop vectorization pattern",
        .hint = "simplify the loop to a counted, single-exit loop with contiguous memory accesses",
    };
}

fn scanLoopInstructions(
    temp: std.mem.Allocator,
    loop: *const Loop,
    blocks_by_id: []?*Block,
    unit: *const vec_unit.VecUnit,
) std.mem.Allocator.Error!?Diagnosis {
    _ = temp;
    _ = unit;
    for (loop.blocks) |block_id| {
        if (block_id >= blocks_by_id.len) continue;
        const block = blocks_by_id[block_id] orelse continue;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op == .call) {
                return .{
                    .message = "legality: loop body contains a call",
                    .hint = "inline or outline the call before vectorizing",
                };
            }
            if (value.secret) {
                return .{
                    .message = "legality: loop contains secret operations",
                    .hint = "constant-time code is not automatically vectorized",
                };
            }
            if (value.frame_state.len != 0) {
                return .{
                    .message = "legality: loop contains frame_state operands",
                    .hint = "remove deoptimization state from the loop",
                };
            }
            if (value.trap_code != 0 or value.op == .trap or
                value.op == .check_bounds or value.op == .check_null)
            {
                return .{
                    .message = "legality: loop contains trapping operations",
                    .hint = "hoist or remove the trapping check before vectorizing",
                };
            }
        }
    }
    return null;
}

fn countExits(loop: *const Loop, blocks_by_id: []?*Block) usize {
    var exits: usize = 0;
    for (loop.blocks) |block_id| {
        if (block_id >= blocks_by_id.len) continue;
        const block = blocks_by_id[block_id] orelse continue;
        const term = block.last orelse continue;
        switch (term.extra) {
            .br => |edge| {
                if (!loops_mod.contains(loop, edge.block.id)) exits += 1;
            },
            .brif => |info| {
                if (!loops_mod.contains(loop, info.then_edge.block.id)) exits += 1;
                if (!loops_mod.contains(loop, info.else_edge.block.id)) exits += 1;
            },
            else => exits += 1,
        }
    }
    return exits;
}

fn isDefinedInLoop(value: *const Value, loop: *const Loop) bool {
    const block = value.block orelse return false;
    return loops_mod.contains(loop, block.id);
}

fn clean(value: *const Value) bool {
    return !value.secret and value.frame_state.len == 0 and value.trap_code == 0;
}

fn flagsEmpty(value: *const Value) bool {
    return ir.flagsToBits(value.flags) == 0;
}

fn flagsEmptyExceptReassoc(value: *const Value) bool {
    var flags = value.flags;
    flags.reassoc = false;
    return ir.flagsToBits(flags) == 0;
}
