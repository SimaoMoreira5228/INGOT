const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");

const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const Type = ir.Type;
const Module = ir.Module;
const Allocator = std.mem.Allocator;

const max_specializations_per_callee: usize = 4;
const max_total_specializations: usize = 64;

const ConstKind = enum {
    int,
    float,
    null_value,
};

const ConstArg = struct {
    index: usize,
    ty: *const Type,
    kind: ConstKind,
    int_bytes: []const u8 = &.{},
    float_bits: u64 = 0,
};

const Specialization = struct {
    callee: *Function,
    clone: *Function,
    constants: []const ConstArg,
};

fn constArgOf(value: *const Value) ?ConstArg {
    return switch (value.op) {
        .const_int => blk: {
            const bytes = switch (value.extra) {
                .int_const => |data| data,
                else => return null,
            };
            break :blk .{
                .index = 0,
                .ty = value.ty,
                .kind = .int,
                .int_bytes = bytes,
            };
        },
        .const_float => blk: {
            const bits = switch (value.extra) {
                .float_const => |data| data,
                else => return null,
            };
            break :blk .{
                .index = 0,
                .ty = value.ty,
                .kind = .float,
                .float_bits = bits,
            };
        },
        .const_null => .{
            .index = 0,
            .ty = value.ty,
            .kind = .null_value,
        },
        else => null,
    };
}

fn constArgEql(a: ConstArg, b: ConstArg) bool {
    if (a.index != b.index) return false;
    if (!a.ty.eql(b.ty)) return false;
    if (a.kind != b.kind) return false;
    return switch (a.kind) {
        .int => std.mem.eql(u8, a.int_bytes, b.int_bytes),
        .float => a.float_bits == b.float_bits,
        .null_value => true,
    };
}

fn constantsMatch(a: []const ConstArg, b: []const ConstArg) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!constArgEql(left, right)) return false;
    }
    return true;
}

fn collectConstants(temp: Allocator, callee: *const Function, call: *const Value) !?[]ConstArg {
    if (call.operands.len != callee.params.items.len) return null;
    var args: std.ArrayList(ConstArg) = .empty;
    errdefer args.deinit(temp);
    for (callee.params.items, call.operands, 0..) |param, operand, index| {
        if (!operand.ty.eql(param.ty)) return null;
        const arg = constArgOf(operand) orelse continue;
        var copy = arg;
        copy.index = index;
        try args.append(temp, copy);
    }
    if (args.items.len == 0) {
        args.deinit(temp);
        return null;
    }
    return try args.toOwnedSlice(temp);
}

fn remapExtra(
    alloc: Allocator,
    extra: ir.Extra,
    value_map: *std.AutoHashMap(*Value, *Value),
    block_map: *std.AutoHashMap(*Block, *Block),
) !ir.Extra {
    return switch (extra) {
        .none => .none,
        .int_const => |bytes| .{ .int_const = try alloc.dupe(u8, bytes) },
        .float_const => |bits| .{ .float_const = bits },
        .cmp => |pred| .{ .cmp = pred },
        .memory => |memory| .{ .memory = memory },
        .alloca => |info| .{ .alloca = info },
        .call => |info| .{ .call = info },
        .global => |global| .{ .global = global },
        .extract_index => |index| .{ .extract_index = index },
        .insert_lane => |lane| .{ .insert_lane = lane },
        .shuffle => |mask| .{ .shuffle = try alloc.dupe(u32, mask) },
        .atomic => |info| .{ .atomic = info },
        .fence => |ordering| .{ .fence = ordering },
        .br => |edge| .{ .br = try remapEdge(alloc, edge, value_map, block_map) },
        .brif => |info| .{ .brif = .{
            .then_edge = try remapEdge(alloc, info.then_edge, value_map, block_map),
            .else_edge = try remapEdge(alloc, info.else_edge, value_map, block_map),
        } },
    };
}

fn remapEdge(
    alloc: Allocator,
    edge: ir.Edge,
    value_map: *std.AutoHashMap(*Value, *Value),
    block_map: *std.AutoHashMap(*Block, *Block),
) !ir.Edge {
    const target = block_map.get(edge.block) orelse return error.InvalidBlock;
    var args: []?*Value = &.{};
    if (edge.args.len > 0) {
        const mapped = try alloc.alloc(?*Value, edge.args.len);
        for (edge.args, 0..) |maybe_arg, index| {
            mapped[index] = if (maybe_arg) |arg| value_map.get(arg) orelse return error.InvalidOperand else null;
        }
        args = mapped;
    }
    return .{ .block = target, .args = args };
}

fn cloneFunction(
    temp: Allocator,
    module: *Module,
    original: *Function,
    name: []const u8,
) !*Function {
    _ = temp;
    const alloc = module.ctx.alloc;
    const clone = try module.createFunction(name, original.cc, &.{}, original.ret_type);
    if (original.gc_strategy) |strategy| {
        clone.gc_strategy = try alloc.dupe(u8, strategy);
    }

    var value_map = std.AutoHashMap(*Value, *Value).init(alloc);
    defer value_map.deinit();
    var block_map = std.AutoHashMap(*Block, *Block).init(alloc);
    defer block_map.deinit();

    for (original.params.items) |old_param| {
        const new_param = try clone.newValue(.param, old_param.ty, &.{}, old_param.flags, .none);
        new_param.name = old_param.name;
        new_param.source_loc = old_param.source_loc;
        new_param.secret = old_param.secret;
        new_param.param_index = @intCast(clone.params.items.len);
        try clone.params.append(alloc, new_param);
        try value_map.put(old_param, new_param);
    }

    for (original.blocks.items) |old_block| {
        const new_block = try clone.createBlock(old_block.name);
        new_block.sealed = old_block.sealed;
        try block_map.put(old_block, new_block);
    }
    if (original.entry) |entry| {
        clone.entry = block_map.get(entry);
    }

    for (original.blocks.items) |old_block| {
        const new_block = block_map.get(old_block).?;
        for (old_block.params.items, 0..) |old_param, index| {
            const new_param = try clone.newValue(.param, old_param.ty, &.{}, old_param.flags, .none);
            new_param.block = new_block;
            new_param.param_index = @intCast(index);
            new_param.name = old_param.name;
            new_param.source_loc = old_param.source_loc;
            new_param.secret = old_param.secret;
            try new_block.params.append(alloc, new_param);
            try value_map.put(old_param, new_param);
        }
        var cur = old_block.first;
        while (cur) |old_value| : (cur = old_value.next) {
            const new_value = try clone.newValue(old_value.op, old_value.ty, &.{}, old_value.flags, .none);
            new_value.name = old_value.name;
            new_value.source_loc = old_value.source_loc;
            new_value.trap_code = old_value.trap_code;
            new_value.secret = old_value.secret;
            try value_map.put(old_value, new_value);
        }
    }

    for (original.blocks.items) |old_block| {
        const new_block = block_map.get(old_block).?;
        var cur = old_block.first;
        while (cur) |old_value| : (cur = old_value.next) {
            const new_value = value_map.get(old_value).?;
            if (old_value.operands.len > 0) {
                const operands = try alloc.alloc(*Value, old_value.operands.len);
                for (old_value.operands, 0..) |operand, index| {
                    operands[index] = value_map.get(operand) orelse return error.InvalidOperand;
                }
                new_value.operands = operands;
            }
            new_value.extra = try remapExtra(alloc, old_value.extra, &value_map, &block_map);
            if (old_value.frame_state.len > 0) {
                const frame_state = try alloc.alloc(*Value, old_value.frame_state.len);
                for (old_value.frame_state, 0..) |operand, index| {
                    frame_state[index] = value_map.get(operand) orelse return error.InvalidOperand;
                }
                new_value.frame_state = frame_state;
            }
            try clone.appendInst(new_block, new_value);
        }
    }
    try edit.rebuildPreds(clone);
    return clone;
}

fn emitConstantInClone(clone: *Function, arg: ConstArg) !*Value {
    const alloc = clone.module.ctx.alloc;
    const value = switch (arg.kind) {
        .int => blk: {
            const bytes = try alloc.dupe(u8, arg.int_bytes);
            break :blk try clone.newValue(.const_int, arg.ty, &.{}, .{}, .{ .int_const = bytes });
        },
        .float => try clone.newValue(.const_float, arg.ty, &.{}, .{}, .{ .float_const = arg.float_bits }),
        .null_value => try clone.newValue(.const_null, arg.ty, &.{}, .{}, .none),
    };
    const entry = clone.entry orelse return error.MissingEntry;
    const first = entry.first orelse return error.MissingTerminator;
    edit.insertBefore(entry, first, value);
    return value;
}

fn applyConstants(clone: *Function, constants: []const ConstArg) !void {
    for (constants) |arg| {
        const param = clone.params.items[arg.index];
        const constant = try emitConstantInClone(clone, arg);
        clone.replaceAllUses(param, constant);
    }
}

fn uniqueCloneName(temp: Allocator, module: *Module, base_name: []const u8) ![]const u8 {
    var suffix: u32 = 0;
    while (true) : (suffix += 1) {
        const candidate = if (suffix == 0)
            try std.fmt.allocPrint(temp, "{s}.spec", .{base_name})
        else
            try std.fmt.allocPrint(temp, "{s}.spec.{d}", .{ base_name, suffix });
        if (module.findFunction(candidate) == null) return candidate;
    }
}

fn countForCallee(specs: []const Specialization, callee: *const Function) usize {
    var count: usize = 0;
    for (specs) |spec| {
        if (spec.callee == callee) count += 1;
    }
    return count;
}

pub fn specializeModule(temp: Allocator, module: *Module, opt_level: u8) !bool {
    if (opt_level < 2) return false;
    if (module.functions.items.len > max_total_specializations) return false;

    const original_functions = try temp.alloc(*Function, module.functions.items.len);
    defer temp.free(original_functions);
    @memcpy(original_functions, module.functions.items);

    var specs: std.ArrayList(Specialization) = .empty;
    defer {
        for (specs.items) |spec| temp.free(spec.constants);
        specs.deinit(temp);
    }
    var changed = false;

    for (original_functions) |caller| {
        for (caller.values.items) |value| {
            if (value.op != .call or value.block == null or value.extra != .call) continue;
            var info = value.extra.call;
            const callee = switch (info.callee) {
                .function => |target| target,
                else => continue,
            };
            if (callee == caller) continue;
            const constants = (try collectConstants(temp, callee, value)) orelse continue;

            var matched: ?*Function = null;
            for (specs.items) |spec| {
                if (spec.callee != callee) continue;
                if (constantsMatch(spec.constants, constants)) {
                    matched = spec.clone;
                    break;
                }
            }

            if (matched) |clone| {
                temp.free(constants);
                info.callee = .{ .function = clone };
                value.extra = .{ .call = info };
                changed = true;
                continue;
            }

            if (specs.items.len >= max_total_specializations or
                countForCallee(specs.items, callee) >= max_specializations_per_callee)
            {
                temp.free(constants);
                continue;
            }

            const clone_name = try uniqueCloneName(temp, module, callee.name);
            const clone = try cloneFunction(temp, module, callee, clone_name);
            try applyConstants(clone, constants);
            try specs.append(temp, .{
                .callee = callee,
                .clone = clone,
                .constants = constants,
            });
            info.callee = .{ .function = clone };
            value.extra = .{ .call = info };
            changed = true;
        }
    }
    return changed;
}
