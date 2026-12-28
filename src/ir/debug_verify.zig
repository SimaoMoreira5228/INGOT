const std = @import("std");
const ir = @import("mod.zig");
const debug = @import("debug.zig");

const Info = debug.Info;
const TypeRef = debug.TypeRef;

pub const Error = error{ InvalidDebugInfo, OutOfMemory };

const State = enum { unseen, open, done };

pub fn verifyModule(gpa: std.mem.Allocator, module: *const ir.Module) Error!void {
    const info = &module.debug;
    const states = try gpa.alloc(State, info.types.items.len);
    defer gpa.free(states);
    @memset(states, .unseen);

    for (info.types.items) |ty| {
        try verifyType(info, ty);
    }
    for (1..info.types.items.len + 1) |ref| {
        try verifyContainment(info, states, @intCast(ref));
    }
    for (info.types.items) |ty| {
        try verifyMembers(info, ty);
    }
    for (info.globals.items) |global| {
        try verifyName(global.name);
        try verifyName(global.symbol);
        try verifyRef(info, global.type);
        try verifyLoc(module, global.loc, 0);
    }
    for (module.functions.items) |func| {
        try verifyFunction(module, func);
    }
}

fn verifyName(name: []const u8) Error!void {
    for (name) |byte| {
        if (byte == '"' or byte == '\\' or byte == '\n' or byte == 0) return error.InvalidDebugInfo;
    }
}

fn verifyRef(info: *const Info, ref: TypeRef) Error!void {
    if (ref > info.types.items.len) return error.InvalidDebugInfo;
}

fn verifyType(info: *const Info, ty: debug.Type) Error!void {
    switch (ty) {
        .base => |base| {
            try verifyName(base.name);
            if (base.size == 0 or base.size > 64) return error.InvalidDebugInfo;
        },
        .pointer => |pointee| try verifyRef(info, pointee),
        .qualified => |qualified| try verifyRef(info, qualified.type),
        .typedef => |typedef| {
            try verifyName(typedef.name);
            try verifyRef(info, typedef.type);
        },
        .array => |array| {
            try verifyRef(info, array.element);
            if (array.element == debug.void_type) return error.InvalidDebugInfo;
        },
        .function => |signature| {
            try verifyRef(info, signature.result);
            for (signature.params) |param| {
                try verifyRef(info, param);
                if (param == debug.void_type) return error.InvalidDebugInfo;
            }
        },
        .record => |record| {
            try verifyName(record.name);
            if (!record.complete and record.members.len != 0) return error.InvalidDebugInfo;
            for (record.members) |member| {
                try verifyName(member.name);
                try verifyRef(info, member.type);
                if (member.type == debug.void_type) return error.InvalidDebugInfo;
            }
        },
        .enumeration => |enumeration| {
            try verifyName(enumeration.name);
            try verifyRef(info, enumeration.underlying);
            const underlying = info.get(enumeration.underlying) orelse return error.InvalidDebugInfo;
            if (underlying.* != .base) return error.InvalidDebugInfo;
            for (enumeration.enumerators) |enumerator| {
                try verifyName(enumerator.name);
            }
        },
    }
}

// NOTE: only pointers and function types may close a cycle, or the type would have no end.
fn verifyContainment(info: *const Info, states: []State, ref: TypeRef) Error!void {
    if (ref == debug.void_type) return;
    switch (states[ref - 1]) {
        .done => return,
        .open => return error.InvalidDebugInfo,
        .unseen => {},
    }
    states[ref - 1] = .open;
    switch (info.types.items[ref - 1]) {
        .base, .pointer, .function => {},
        .qualified => |qualified| try verifyContainment(info, states, qualified.type),
        .typedef => |typedef| try verifyContainment(info, states, typedef.type),
        .array => |array| try verifyContainment(info, states, array.element),
        .enumeration => |enumeration| try verifyContainment(info, states, enumeration.underlying),
        .record => |record| for (record.members) |member| {
            try verifyContainment(info, states, member.type);
        },
    }
    states[ref - 1] = .done;
}

fn verifyMembers(info: *const Info, ty: debug.Type) Error!void {
    if (ty != .record or !ty.record.complete) return;
    const record_bits = std.math.mul(u64, ty.record.size, 8) catch return error.InvalidDebugInfo;
    for (ty.record.members) |member| {
        // NOTE: a flexible array member has no size.
        const bytes = info.sizeOf(member.type) orelse 0;
        const bits = if (member.bit_size != 0) member.bit_size else std.math.mul(u64, bytes, 8) catch
            return error.InvalidDebugInfo;
        if (member.bit_size != 0 and member.bit_size > bytes * 8) return error.InvalidDebugInfo;
        const end = std.math.add(u64, member.bit_offset, bits) catch return error.InvalidDebugInfo;
        if (end > record_bits) return error.InvalidDebugInfo;
    }
}

fn verifyLoc(module: *const ir.Module, loc: ir.SourceLoc, scope_count: usize) Error!void {
    if (loc.file >= module.source_files.items.len) return error.InvalidDebugInfo;
    if (loc.scope > scope_count) return error.InvalidDebugInfo;
}

fn verifyFunction(module: *const ir.Module, func: *const ir.Function) Error!void {
    const scope_count = if (func.debug) |found| found.scopes.items.len else 0;
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            const loc = value.source_loc orelse continue;
            if (loc.scope > scope_count) return error.InvalidDebugInfo;
        }
    }

    const described = func.debug orelse return;
    const info = &module.debug;
    try verifyLoc(module, described.loc, 0);
    try verifyRef(info, described.result);
    for (described.scopes.items, 1..) |scope, id| {
        if (scope.parent >= id) return error.InvalidDebugInfo;
        try verifyLoc(module, scope.loc, 0);
    }

    for (described.variables.items) |variable| {
        try verifyName(variable.name);
        if (variable.name.len == 0) return error.InvalidDebugInfo;
        try verifyRef(info, variable.type);
        if (variable.type == debug.void_type) return error.InvalidDebugInfo;
        try verifyLoc(module, variable.loc, 0);
        if (variable.scope > scope_count) return error.InvalidDebugInfo;
        if (variable.realign != 0 and !std.math.isPowerOfTwo(variable.realign)) return error.InvalidDebugInfo;
        switch (variable.storage) {
            .none => {},
            .symbol => |symbol| try verifyName(symbol),
            // NOTE: a removed `alloca` stays referenced, and is read as no location.
            .address => |value| {
                const block = value.block orelse continue;
                if (block.func != func or value.op != .alloca) return error.InvalidDebugInfo;
            },
        }
    }
}
