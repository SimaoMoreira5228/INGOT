const std = @import("std");

pub const Delta = [3]i32;

const Item = struct {
    height: u32,
    unit: u32,

    fn order(_: void, a: Item, b: Item) std.math.Order {
        if (a.height != b.height) return std.math.order(b.height, a.height);
        return std.math.order(a.unit, b.unit);
    }
};

// NOTE: units with one delta overflow alike, so only the tallest of each bucket can be picked.
const Bucket = struct {
    delta: Delta,
    items: std.PriorityQueue(Item, void, Item.order) = .empty,
};

pub const Ready = struct {
    arena: std.mem.Allocator,
    queued: []?Delta,
    buckets: std.ArrayList(Bucket) = .empty,

    pub fn init(arena: std.mem.Allocator, unit_count: usize) !Ready {
        const queued = try arena.alloc(?Delta, unit_count);
        @memset(queued, null);
        return .{ .arena = arena, .queued = queued };
    }

    pub fn push(self: *Ready, unit: u32, delta: Delta, height: u32) !void {
        self.queued[unit] = delta;
        const bucket = try self.bucketOf(delta);
        try bucket.items.push(self.arena, .{ .height = height, .unit = unit });
    }

    fn bucketOf(self: *Ready, delta: Delta) !*Bucket {
        for (self.buckets.items) |*bucket| {
            if (std.mem.eql(i32, &bucket.delta, &delta)) return bucket;
        }
        try self.buckets.append(self.arena, .{ .delta = delta });
        return &self.buckets.items[self.buckets.items.len - 1];
    }

    pub fn top(self: *Ready, bucket: *Bucket) ?u32 {
        while (bucket.items.peek()) |item| {
            if (self.queued[item.unit]) |delta| {
                if (std.mem.eql(i32, &bucket.delta, &delta)) return item.unit;
            }
            _ = bucket.items.pop();
        }
        return null;
    }
};
