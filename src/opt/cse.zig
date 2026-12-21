const std = @import("std");
const ir = @import("../ir/ir.zig");

const Value = ir.Value;

pub fn localCse(temp: std.mem.Allocator, func: *ir.Function) !bool {
    var changed = false;
    for (func.blocks.items) |block| {
        var buckets = std.AutoHashMap(u64, std.ArrayList(*Value)).init(temp);
        defer buckets.deinit();

        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            if (!eligible(v)) continue;
            canonicalizeOperands(v);

            const hash = hashDefinition(v);
            const gop = try buckets.getOrPut(hash);
            if (!gop.found_existing) {
                gop.value_ptr.* = .empty;
            }

            var duplicate: ?*Value = null;
            for (gop.value_ptr.items) |candidate| {
                if (sameDefinition(candidate, v)) {
                    duplicate = candidate;
                    break;
                }
            }

            if (duplicate) |earlier| {
                func.replaceAllUses(v, earlier);
                changed = true;
            } else {
                try gop.value_ptr.append(temp, v);
            }
        }
    }
    return changed;
}

fn eligible(v: *const Value) bool {
    if (!v.op.isPure()) return false;
    if (v.op == .param or v.op == .freeze) return false;
    if (v.secret or v.frame_state.len != 0) return false;
    return switch (v.extra) {
        .none,
        .int_const,
        .float_const,
        .cmp,
        .global,
        .extract_index,
        => true,
        else => false,
    };
}

fn isCommutative(op: ir.Op) bool {
    return switch (op) {
        .add, .mul, .and_, .or_, .xor => true,
        else => false,
    };
}

fn canonicalizeOperands(v: *Value) void {
    if (!isCommutative(v.op)) return;
    if (v.operands.len != 2) return;
    if (v.operands[0].id <= v.operands[1].id) return;
    const tmp = v.operands[0];
    v.operands[0] = v.operands[1];
    v.operands[1] = tmp;
}

fn mix(hash: *u64, value: u64) void {
    hash.* ^= value;
    hash.* *%= 0x100000001b3;
}

fn mixBytes(hash: *u64, bytes: []const u8) void {
    for (bytes) |byte| {
        hash.* ^= byte;
        hash.* *%= 0x100000001b3;
    }
}

fn hashDefinition(v: *const Value) u64 {
    var hash: u64 = 0xcbf29ce484222325;
    mix(&hash, @backingInt(v.op));
    mix(&hash, @intFromPtr(v.ty));
    mix(&hash, ir.flagsToBits(v.flags));
    mix(&hash, v.trap_code);
    mix(&hash, v.operands.len);

    for (v.operands) |operand| {
        mix(&hash, operand.id);
    }

    switch (v.extra) {
        .none => mix(&hash, 1),
        .int_const => |bytes| {
            mix(&hash, 2);
            mixBytes(&hash, bytes);
        },
        .float_const => |bits| {
            mix(&hash, 3);
            mix(&hash, bits);
        },
        .cmp => |pred| {
            mix(&hash, 4);
            mix(&hash, @backingInt(pred));
        },
        .extract_index => |index| {
            mix(&hash, 5);
            mix(&hash, index);
        },
        .global => |global| {
            mix(&hash, 6);
            mix(&hash, @intFromPtr(global));
        },
        else => mix(&hash, 7),
    }

    return hash;
}

fn sameDefinition(a: *const Value, b: *const Value) bool {
    if (a.op != b.op) return false;
    if (a.ty != b.ty) return false;
    if (ir.flagsToBits(a.flags) != ir.flagsToBits(b.flags)) return false;
    if (a.trap_code != b.trap_code) return false;
    if (a.operands.len != b.operands.len) return false;
    if (a.secret != b.secret) return false;
    if (a.frame_state.len != b.frame_state.len) return false;

    for (a.operands, b.operands) |x, y| {
        if (x != y) return false;
    }

    return extraEqual(a.extra, b.extra);
}

fn extraEqual(a: ir.Extra, b: ir.Extra) bool {
    return switch (a) {
        .none => b == .none,
        .int_const => |bytes_a| switch (b) {
            .int_const => |bytes_b| std.mem.eql(u8, bytes_a, bytes_b),
            else => false,
        },
        .float_const => |bits_a| switch (b) {
            .float_const => |bits_b| bits_a == bits_b,
            else => false,
        },
        .cmp => |pred_a| switch (b) {
            .cmp => |pred_b| pred_a == pred_b,
            else => false,
        },
        .extract_index => |index_a| switch (b) {
            .extract_index => |index_b| index_a == index_b,
            else => false,
        },
        .global => |global_a| switch (b) {
            .global => |global_b| global_a == global_b,
            else => false,
        },
        else => false,
    };
}
