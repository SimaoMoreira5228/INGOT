const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");

const Type = types.Type;
const Layout = ir.StructLayout;

pub const max_parts = 4;

pub const Part = struct {
    offset: u32,
    bytes: u32,
    is_float: bool,
    float_pair: bool = false,
    place: ir.ArgPlace = .assigned,
};

pub const Parts = struct {
    items: [max_parts]Part = undefined,
    len: usize = 0,
    skips_register: bool = false,

    pub fn slice(self: *const Parts) []const Part {
        return self.items[0..self.len];
    }

    fn append(self: *Parts, part: Part) void {
        self.items[self.len] = part;
        self.len += 1;
    }
};

pub const Passing = union(enum) {
    parts: Parts,
    memory,
    reference,
};

fn fieldWidth(ty: *const Type) u32 {
    if (ty.isPtr() or ty.isRef()) return 8;
    return @max(1, (@as(u32, ty.bits) + 7) / 8);
}

fn wordCount(layout: *const Layout) u32 {
    return std.math.divCeil(u32, layout.size, 8) catch unreachable;
}

pub fn partType(ctx: *ir.Context, part: Part) error{OutOfMemory}!*const Type {
    const bytes = if (std.math.isPowerOfTwo(part.bytes)) part.bytes else 8;
    const bits: u16 = @intCast(bytes * 8);
    const made = if (part.float_pair)
        ctx.typeVector(2, ctx.typeFloat(32) catch return error.OutOfMemory, false)
    else if (part.is_float)
        ctx.typeFloat(bits)
    else
        ctx.typeInt(bits);
    return made catch return error.OutOfMemory;
}

fn holdsOnlyFloats32(layout: *const Layout, word: usize) bool {
    for (layout.fields) |field| {
        if (field.offset / 8 == word and field.ty.bits != 32) return false;
    }
    return true;
}

pub fn wordPart(layout: *const Layout, word: u32) Part {
    const offset = word * 8;
    return .{ .offset = offset, .bytes = @min(8, layout.size - offset), .is_float = false };
}

const Class = enum {
    none,
    integer,
    sse,
    x87,
    x87up,
    memory,
};

fn merge(a: Class, b: Class) Class {
    if (a == b or b == .none) return a;
    if (a == .none) return b;
    if (a == .memory or b == .memory) return .memory;
    if (a == .integer or b == .integer) return .integer;
    if (a == .x87 or a == .x87up or b == .x87 or b == .x87up) return .memory;
    return .sse;
}

fn systemVClasses(layout: *const Layout) ?[2]Class {
    if (layout.size > 16) return null;

    var classes = [2]Class{ .none, .none };
    for (layout.fields) |field| {
        if (field.offset % fieldWidth(field.ty) != 0) return null;
        const word = field.offset / 8;
        if (field.ty.isX87()) {
            classes[word] = merge(classes[word], .x87);
            classes[word + 1] = merge(classes[word + 1], .x87up);
            continue;
        }
        classes[word] = merge(classes[word], if (field.ty.isFloat()) .sse else .integer);
    }

    for (classes) |class| {
        if (class == .memory) return null;
    }
    if (classes[1] == .x87up and classes[0] != .x87) return null;
    if (classes[0] == .x87 and classes[1] != .x87up) return null;
    return classes;
}

// NOTE: a struct of one `x87` value is passed in memory but returned in `st0`.
pub fn returnsInX87(arch: ir.TargetArch, layout: *const Layout) bool {
    if (arch != .x86_64) return false;
    const classes = systemVClasses(layout) orelse return false;
    return classes[0] == .x87;
}

pub fn systemVParts(layout: *const Layout) ?Parts {
    const classes = systemVClasses(layout) orelse return null;
    if (classes[0] == .x87) return null;

    var parts = Parts{};
    for (classes, 0..) |class, word| {
        if (class == .none) continue;
        var part = wordPart(layout, @intCast(word));
        part.is_float = class == .sse;
        if (part.is_float and part.bytes != 4 and part.bytes != 8) return null;
        part.float_pair = part.is_float and part.bytes == 8 and holdsOnlyFloats32(layout, word);
        parts.append(part);
    }
    return parts;
}

pub fn homogeneousFloats(layout: *const Layout) ?Parts {
    const first = layout.fields[0].ty;
    if (!first.isFloat() or (first.bits != 32 and first.bits != 64)) return null;
    for (layout.fields) |field| {
        if (!field.ty.isFloat() or field.ty.bits != first.bits) return null;
    }

    const width = fieldWidth(first);
    const count = layout.size / width;
    if (layout.size % width != 0 or count > max_parts) return null;

    var parts = Parts{};
    for (0..count) |i| {
        const offset: u32 = @intCast(i * width);
        for (layout.fields) |field| {
            if (field.offset == offset) break;
        } else return null;
        parts.append(.{ .offset = offset, .bytes = width, .is_float = true });
    }
    return parts;
}

// NOTE: LP64D uses float registers for one float, two floats, or one float beside one integer.
// A pointer does not count as an integer here.
fn riscvFloatParts(layout: *const Layout) ?Parts {
    if (layout.fields.len > 2) return null;

    var parts = Parts{};
    var has_float = false;
    for (layout.fields) |field| {
        if (field.ty.isPtr() or field.ty.isRef()) return null;

        const width = fieldWidth(field.ty);
        for (parts.slice()) |other| {
            if (field.offset < other.offset + other.bytes and other.offset < field.offset + width) return null;
        }
        has_float = has_float or field.ty.isFloat();
        parts.append(.{ .offset = field.offset, .bytes = width, .is_float = field.ty.isFloat() });
    }
    return if (has_float) parts else null;
}

pub const Registers = struct {
    arch: ir.TargetArch,
    ints: usize = 0,
    floats: usize = 0,
    stack: usize = 0,

    const float_registers = 8;

    fn intRegisters(self: *const Registers) usize {
        return if (self.arch == .x86_64) 6 else 8;
    }

    pub fn scalar(self: *Registers, ty: *const Type) ir.ArgPlace {
        if (ty.isX87()) {
            self.stack = std.mem.alignForward(usize, self.stack, 2) + 2;
            return .stack;
        }
        if (ty.isVector()) {
            if (self.floats < float_registers) {
                self.floats += 1;
                return .assigned;
            }
            const words: usize = if (ty.totalBits() > 128) 4 else 2;
            self.stack = std.mem.alignForward(usize, self.stack, words) + words;
            return .stack;
        }
        if (ty.isFloat() and self.floats < float_registers) {
            self.floats += 1;
            return .assigned;
        }
        const takes_int = !ty.isFloat() or self.arch == .riscv64;
        if (takes_int and self.ints < self.intRegisters()) {
            self.ints += 1;
            return .assigned;
        }
        self.stack += 1;
        return .stack;
    }

    // NOTE: LP64D passes every unnamed argument by the integer rules.
    pub fn unnamed(self: *Registers, ty: *const Type) ir.ArgPlace {
        if (self.arch != .riscv64 or !ty.isFloat()) return self.scalar(ty);
        if (self.ints < self.intRegisters()) {
            self.ints += 1;
            return .integer;
        }
        self.stack += 1;
        return .stack;
    }

    pub fn take(self: *Registers, layout: *const Layout, named: bool) Passing {
        if (layout.size == 0) return .{ .parts = .{} };
        return switch (self.arch) {
            .x86_64 => self.takeSystemV(layout),
            .aarch64 => self.takeAapcs64(layout),
            .riscv64 => self.takeLp64d(layout, named),
        };
    }

    fn fits(self: *const Registers, parts: Parts) bool {
        var ints: usize = 0;
        var floats: usize = 0;
        for (parts.slice()) |part| {
            if (part.is_float) floats += 1 else ints += 1;
        }
        return self.ints + ints <= self.intRegisters() and self.floats + floats <= float_registers;
    }

    fn claim(self: *Registers, parts: Parts) Passing {
        for (parts.slice()) |part| {
            if (part.is_float) self.floats += 1 else self.ints += 1;
        }
        return .{ .parts = parts };
    }

    // NOTE: a struct goes entirely in registers or entirely in memory, using no registers.
    fn takeSystemV(self: *Registers, layout: *const Layout) Passing {
        const parts = systemVParts(layout) orelse return .memory;
        return if (self.fits(parts)) self.claim(parts) else .memory;
    }

    // NOTE: once a struct spills, its whole register class is used up.
    fn takeAapcs64(self: *Registers, layout: *const Layout) Passing {
        if (homogeneousFloats(layout)) |parts| {
            if (self.fits(parts)) return self.claim(parts);
            self.floats = float_registers;
            return .memory;
        }
        if (layout.size > 16) return .reference;

        var parts = Parts{ .skips_register = layout.alignment >= 16 and self.ints % 2 != 0 };
        for (0..wordCount(layout)) |word| {
            parts.append(wordPart(layout, @intCast(word)));
        }
        const skipped: usize = @intFromBool(parts.skips_register);
        if (self.ints + skipped + parts.len > self.intRegisters()) {
            self.ints = self.intRegisters();
            return .memory;
        }
        self.ints += skipped;
        return self.claim(parts);
    }

    fn takeLp64d(self: *Registers, layout: *const Layout, named: bool) Passing {
        if (riscvFloatParts(layout)) |parts| {
            if (named and self.fits(parts)) return self.claim(parts);
        }
        if (layout.size > 16) return .reference;
        if (self.ints == self.intRegisters()) return .memory;

        // NOTE: an unnamed argument aligned to 16 bytes starts in an even register.
        var parts = Parts{ .skips_register = !named and layout.alignment >= 16 and self.ints % 2 != 0 };
        if (parts.skips_register) self.ints += 1;
        for (0..wordCount(layout)) |word| {
            var part = wordPart(layout, @intCast(word));
            if (self.ints < self.intRegisters()) {
                self.ints += 1;
            } else {
                part.place = .stack;
                self.stack += 1;
            }
            parts.append(part);
        }
        return .{ .parts = parts };
    }
};

pub fn resultParts(arch: ir.TargetArch, layout: *const Layout) ?Parts {
    var registers = Registers{ .arch = arch };
    return switch (registers.take(layout, true)) {
        .parts => |parts| parts,
        .memory, .reference => null,
    };
}
