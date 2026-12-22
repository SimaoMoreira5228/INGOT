const std = @import("std");
const rdi_format = @import("rdi_format.zig");

const Writer = rdi_format.Writer;

pub const StringInterner = struct {
    alloc: std.mem.Allocator,
    map: std.StringHashMap(u32),
    data: std.ArrayList(u8) = .empty,
    offsets: std.ArrayList(u32) = .empty,

    pub fn init(alloc: std.mem.Allocator) !StringInterner {
        var offsets: std.ArrayList(u32) = .empty;
        try offsets.append(alloc, 0);
        return .{
            .alloc = alloc,
            .map = std.StringHashMap(u32).init(alloc),
            .offsets = offsets,
        };
    }

    pub fn intern(self: *StringInterner, text: []const u8) !u32 {
        if (text.len == 0) return 0;
        if (self.map.get(text)) |index| return index;
        if (self.offsets.items.len >= std.math.maxInt(u32)) return error.OutputTooLarge;
        if (self.data.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;
        const index: u32 = @intCast(self.offsets.items.len);
        const offset: u32 = @intCast(self.data.items.len);
        try self.offsets.append(self.alloc, offset);
        try self.data.appendSlice(self.alloc, text);
        try self.map.put(text, index);
        return index;
    }
};

const PathNode = struct {
    name: []const u8,
    parent: u32 = 0,
    first_child: u32 = 0,
    next_sibling: u32 = 0,
    source_file_idx: u32 = 0,
};

pub const PathTree = struct {
    alloc: std.mem.Allocator,
    nodes: std.ArrayList(PathNode) = .empty,

    pub fn init(alloc: std.mem.Allocator) !PathTree {
        var tree = PathTree{ .alloc = alloc };
        try tree.nodes.append(alloc, .{ .name = "<nil>" });
        return tree;
    }

    fn findChild(self: *const PathTree, parent: u32, name: []const u8) ?u32 {
        var child = if (parent == 0) self.nodes.items[0].next_sibling else self.nodes.items[parent].first_child;
        while (child != 0) : (child = self.nodes.items[child].next_sibling) {
            if (std.mem.eql(u8, self.nodes.items[child].name, name)) return child;
        }
        return null;
    }

    fn appendSibling(self: *PathTree, first: u32, node: u32) void {
        var sibling = first;
        while (self.nodes.items[sibling].next_sibling != 0) {
            sibling = self.nodes.items[sibling].next_sibling;
        }
        self.nodes.items[sibling].next_sibling = node;
    }

    fn addChild(self: *PathTree, parent: u32, name: []const u8) !u32 {
        if (self.nodes.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;
        const index: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.alloc, .{ .name = name, .parent = parent });
        if (parent == 0) {
            const first = self.nodes.items[0].next_sibling;
            if (first == 0) {
                self.nodes.items[0].next_sibling = index;
            } else {
                self.appendSibling(first, index);
            }
        } else if (self.nodes.items[parent].first_child == 0) {
            self.nodes.items[parent].first_child = index;
        } else {
            self.appendSibling(self.nodes.items[parent].first_child, index);
        }
        return index;
    }

    pub fn insert(self: *PathTree, path: []const u8) !u32 {
        var node: u32 = 0;
        var pos: usize = 0;
        var first = true;
        while (pos < path.len) {
            var start: usize = undefined;
            if (first and (path[pos] == '/' or path[pos] == '\\')) {
                start = pos;
                pos += 1;
                while (pos < path.len and path[pos] != '/' and path[pos] != '\\') pos += 1;
                first = false;
            } else {
                while (pos < path.len and (path[pos] == '/' or path[pos] == '\\')) pos += 1;
                if (pos >= path.len) break;
                start = pos;
                while (pos < path.len and path[pos] != '/' and path[pos] != '\\') pos += 1;
                first = false;
            }
            if (start >= pos) continue;
            const part = path[start..pos];
            if (std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                if (node != 0 and self.nodes.items[node].parent != 0) {
                    node = self.nodes.items[node].parent;
                }
                continue;
            }
            if (self.findChild(node, part)) |child| {
                node = child;
            } else {
                node = try self.addChild(node, part);
            }
        }
        return node;
    }
};

pub const IndexedName = struct {
    name: []const u8,
    idx: u32,
};

const Group = struct {
    name: []const u8,
    indices: std.ArrayList(u32) = .empty,
};

const NameMapData = struct {
    bucket_base_idx: u32 = 0,
    node_base_idx: u32 = 0,
    bucket_count: u32 = 0,
    node_count: u32 = 0,
};

pub fn normalizePath(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    const out = try alloc.alloc(u8, path.len);
    for (path, 0..) |byte, index| {
        if (byte == '\\') {
            out[index] = '/';
        } else {
            out[index] = std.ascii.toLower(byte);
        }
    }
    return out;
}

fn buildNameMap(
    alloc: std.mem.Allocator,
    strings: *StringInterner,
    index_runs: *std.ArrayList(u32),
    entries: []const IndexedName,
    buckets_writer: *Writer,
    nodes_writer: *Writer,
    next_bucket: *u32,
    next_node: *u32,
) !NameMapData {
    if (entries.len == 0) {
        return .{
            .bucket_base_idx = next_bucket.*,
            .node_base_idx = next_node.*,
            .bucket_count = 0,
            .node_count = 0,
        };
    }

    var groups: std.ArrayList(Group) = .empty;
    var group_map = std.StringHashMap(usize).init(alloc);
    defer group_map.deinit();
    for (entries) |entry| {
        if (entry.name.len == 0) continue;
        if (group_map.get(entry.name)) |group_index| {
            const group = &groups.items[group_index];
            var exists = false;
            for (group.indices.items) |existing| {
                if (existing == entry.idx) {
                    exists = true;
                    break;
                }
            }
            if (!exists) try group.indices.append(alloc, entry.idx);
        } else {
            const group_index = groups.items.len;
            var group = Group{ .name = entry.name };
            try group.indices.append(alloc, entry.idx);
            try groups.append(alloc, group);
            try group_map.put(entry.name, group_index);
        }
    }
    if (groups.items.len == 0) {
        return .{
            .bucket_base_idx = next_bucket.*,
            .node_base_idx = next_node.*,
            .bucket_count = 0,
            .node_count = 0,
        };
    }
    if (groups.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;

    const bucket_count: u32 = @intCast(groups.items.len);
    const bucket_lists = try alloc.alloc(std.ArrayList(usize), bucket_count);
    for (bucket_lists) |*list| list.* = .empty;
    for (groups.items, 0..) |group, group_index| {
        const bucket: usize = @intCast(rdi_format.hash(group.name) % bucket_count);
        try bucket_lists[bucket].append(alloc, group_index);
    }

    const bucket_base = next_bucket.*;
    const node_base = next_node.*;
    var local_nodes: u32 = 0;
    for (bucket_lists) |list| {
        const first_node = local_nodes;
        for (list.items) |group_index| {
            const group = groups.items[group_index];
            if (group.indices.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;
            const string_idx = try strings.intern(group.name);
            var match: u32 = 0;
            if (group.indices.items.len == 1) {
                match = group.indices.items[0];
            } else {
                if (index_runs.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;
                match = @intCast(index_runs.items.len);
                try index_runs.appendSlice(alloc, group.indices.items);
            }
            try nodes_writer.writeU32(string_idx);
            try nodes_writer.writeU32(@intCast(group.indices.items.len));
            try nodes_writer.writeU32(match);
            local_nodes = std.math.add(u32, local_nodes, 1) catch return error.OutputTooLarge;
        }
        try buckets_writer.writeU32(first_node);
        try buckets_writer.writeU32(local_nodes - first_node);
    }
    next_bucket.* = std.math.add(u32, next_bucket.*, bucket_count) catch return error.OutputTooLarge;
    next_node.* = std.math.add(u32, next_node.*, local_nodes) catch return error.OutputTooLarge;
    return .{
        .bucket_base_idx = bucket_base,
        .node_base_idx = node_base,
        .bucket_count = bucket_count,
        .node_count = local_nodes,
    };
}

pub fn writeNameMaps(
    alloc: std.mem.Allocator,
    strings: *StringInterner,
    index_runs: *std.ArrayList(u32),
    procedure_entries: []const IndexedName,
    type_entries: []const IndexedName,
    path_entries: []const IndexedName,
    unit_entries: []const IndexedName,
    map_writer: *Writer,
    buckets_writer: *Writer,
    nodes_writer: *Writer,
) !void {
    var next_bucket: u32 = 0;
    var next_node: u32 = 0;
    var maps: [rdi_format.name_map_count]NameMapData = @splat(.{});
    const empty: []const IndexedName = &.{};

    maps[@backingInt(rdi_format.NameMapKind.global_variables)] = try buildNameMap(
        alloc,
        strings,
        index_runs,
        empty,
        buckets_writer,
        nodes_writer,
        &next_bucket,
        &next_node,
    );
    maps[@backingInt(rdi_format.NameMapKind.thread_variables)] = try buildNameMap(
        alloc,
        strings,
        index_runs,
        empty,
        buckets_writer,
        nodes_writer,
        &next_bucket,
        &next_node,
    );
    maps[@backingInt(rdi_format.NameMapKind.constants)] = try buildNameMap(
        alloc,
        strings,
        index_runs,
        empty,
        buckets_writer,
        nodes_writer,
        &next_bucket,
        &next_node,
    );
    maps[@backingInt(rdi_format.NameMapKind.procedures)] = try buildNameMap(
        alloc,
        strings,
        index_runs,
        procedure_entries,
        buckets_writer,
        nodes_writer,
        &next_bucket,
        &next_node,
    );
    maps[@backingInt(rdi_format.NameMapKind.types)] = try buildNameMap(
        alloc,
        strings,
        index_runs,
        type_entries,
        buckets_writer,
        nodes_writer,
        &next_bucket,
        &next_node,
    );
    maps[@backingInt(rdi_format.NameMapKind.link_name_procedures)] = try buildNameMap(
        alloc,
        strings,
        index_runs,
        procedure_entries,
        buckets_writer,
        nodes_writer,
        &next_bucket,
        &next_node,
    );
    maps[@backingInt(rdi_format.NameMapKind.normal_source_paths)] = try buildNameMap(
        alloc,
        strings,
        index_runs,
        path_entries,
        buckets_writer,
        nodes_writer,
        &next_bucket,
        &next_node,
    );
    maps[@backingInt(rdi_format.NameMapKind.units)] = try buildNameMap(
        alloc,
        strings,
        index_runs,
        unit_entries,
        buckets_writer,
        nodes_writer,
        &next_bucket,
        &next_node,
    );

    for (maps) |map| {
        try map_writer.writeU32(map.bucket_base_idx);
        try map_writer.writeU32(map.node_base_idx);
        try map_writer.writeU32(map.bucket_count);
        try map_writer.writeU32(map.node_count);
    }
}
