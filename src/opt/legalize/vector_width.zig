const types = @import("../../ir/types.zig");

const Type = types.Type;

pub const baseline_bits = 128;

// NOTE: zero bits splits every vector into its lanes, for targets without vector registers.
pub const Width = struct {
    bits: u32,

    pub const scalar = Width{ .bits = 0 };
    pub const baseline = Width{ .bits = baseline_bits };
    pub const avx2 = Width{ .bits = 256 };

    pub fn lanesPer(self: Width, ty: *const Type) u32 {
        if (!ty.isVector() or ty.scalable) return ty.lanes;
        const lane_bits = ty.elem.?.bits;
        if (lane_bits < 8 or lane_bits % 8 != 0) return ty.lanes;
        if (self.bits == 0) return 1;

        const total = ty.totalBits();
        if (total <= self.bits) return ty.lanes;
        if (total % self.bits == 0) return @divExact(self.bits, lane_bits);
        if (total % baseline_bits == 0) return @divExact(baseline_bits, lane_bits);
        return ty.lanes;
    }

    pub fn splits(self: Width, ty: *const Type) bool {
        if (!ty.isVector() or ty.scalable) return false;
        const lane_bits = ty.elem.?.bits;
        if (lane_bits < 8 or lane_bits % 8 != 0) return false;
        return self.bits == 0 or self.lanesPer(ty) < ty.lanes;
    }
};
