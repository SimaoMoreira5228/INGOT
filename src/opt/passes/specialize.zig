const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const ir_clone = @import("../../ir/clone.zig");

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

            if (callee.variadic or ir.hasAbiMarks(callee) or info.args_abi.len != 0 or info.result_layout != null) {
                temp.free(constants);
                continue;
            }

            const clone_name = try uniqueCloneName(temp, module, callee.name);
            const clone = try module.createFunction(clone_name, callee.cc, &.{}, callee.ret_type);
            try ir_clone.cloneInto(clone, callee);
            clone.linkage = .local;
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
