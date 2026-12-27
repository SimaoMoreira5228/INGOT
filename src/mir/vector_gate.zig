const std = @import("std");
const ir = @import("../ir/mod.zig");
const lower_validate = @import("lower/validate.zig");

// NOTE: `Encode` is a generated target module, whose spec declares which vector operations exist.
pub fn Gate(comptime Encode: type, comptime unit_name: []const u8) type {
    return struct {
        pub const Lane = struct {
            kind: Encode.VecElemKind,
            bits: u16,
        };

        fn findUnit() ?*const Encode.VecUnitDesc {
            return Encode.findVecUnit(unit_name);
        }

        pub fn partialVectors() bool {
            const unit = findUnit() orelse return false;
            return unit.partial;
        }

        fn laneOf(ty: *const ir.Type) ?Lane {
            if (!ty.isVector() or ty.scalable or ty.lanes == 0 or ty.lanes > std.math.maxInt(u16)) return null;
            const elem = ty.elem orelse return null;
            if (elem.kind != .int and elem.kind != .float) return null;
            if (elem.bits == 0 or elem.bits > std.math.maxInt(u16)) return null;
            return .{
                .kind = if (elem.kind == .float) .float else .int,
                .bits = elem.bits,
            };
        }

        fn totalBitsOf(ty: *const ir.Type, lane: Lane) ?u16 {
            const total = @as(u64, lane.bits) * ty.lanes;
            if (total == 0 or total > std.math.maxInt(u16)) return null;
            return @intCast(total);
        }

        pub fn typeSupported(ty: *const ir.Type) bool {
            const unit = findUnit() orelse return false;
            const lane = laneOf(ty) orelse return false;
            const total = totalBitsOf(ty, lane) orelse return false;
            if (!Encode.vecUnitHasLane(unit, lane.kind, lane.bits)) return false;
            return Encode.vecUnitHasTotalWidth(unit, total);
        }

        pub fn opName(op: ir.Op) ?[]const u8 {
            return switch (op) {
                .add => "add",
                .sub => "sub",
                .mul => "mul",
                .and_ => "and",
                .or_ => "or",
                .xor => "xor",
                .shl => "shl",
                .lshr => "lshr",
                .ashr => "ashr",
                .fadd => "fadd",
                .fsub => "fsub",
                .fmul => "fmul",
                .fdiv => "fdiv",
                .fneg => "fneg",
                .fabs => "fabs",
                .splat => "splat",
                .extract => "extract",
                .insert => "insert",
                .shuffle => "shuffle",
                .load => "load",
                .store => "store",
                .freeze => "freeze",
                else => null,
            };
        }

        pub fn opSupported(op: ir.Op, ty: *const ir.Type) bool {
            const unit = findUnit() orelse return false;
            if (!typeSupported(ty)) return false;
            // NOTE: a bitcast moves the register and needs no instruction of the unit's.
            if (op == .bitcast) return true;
            const lane = laneOf(ty) orelse return false;
            const name = opName(op) orelse return false;
            return Encode.vecUnitSupports(unit, name, lane.kind, lane.bits);
        }

        pub fn opCost(op: ir.Op, ty: *const ir.Type) ?u16 {
            const unit = findUnit() orelse return null;
            if (!typeSupported(ty)) return null;
            const lane = laneOf(ty) orelse return null;
            const name = opName(op) orelse return null;
            return Encode.vecUnitCost(unit, name, lane.kind, lane.bits);
        }

        pub fn lowerGate() lower_validate.VectorGate {
            return .{
                .type_supported = typeSupported,
                .op_supported = opSupported,
            };
        }
    };
}
