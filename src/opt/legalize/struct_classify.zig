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

pub fn wordPart(layout: *const Layout, word: u32) Part {
    const offset = word * 8;
    return .{ .offset = offset, .bytes = @min(8, layout.size - offset), .is_float = false };
}

pub fn systemVParts(layout: *const Layout) ?Parts {
    if (layout.size > 16) return null;

    var used = [2]bool{ false, false };
    var integer = [2]bool{ false, false };
    for (layout.fields) |field| {
        if (field.offset % fieldWidth(field.ty) != 0) return null;
        const word = field.offset / 8;
        used[word] = true;
        if (!field.ty.isFloat()) integer[word] = true;
    }

    var parts = Parts{};
    for (used, integer, 0..) |present, is_integer, word| {
        if (!present) continue;
        var part = wordPart(layout, @intCast(word));
        part.is_float = !is_integer;
        if (part.is_float and part.bytes != 4 and part.bytes != 8) return null;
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

// NOTE: LP64D gives floating registers to one float, two floats, or one float beside one integer.
fn riscvFloatParts(layout: *const Layout) ?Parts {
    if (layout.fields.len > 2) return null;

    var parts = Parts{};
    var has_float = false;
    for (layout.fields) |field| {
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

    // NOTE: a struct goes entirely in registers or entirely in memory, and in memory it uses none.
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

// NOTE: null means the result is written through a pointer the caller provides.
pub fn resultParts(arch: ir.TargetArch, layout: *const Layout) ?Parts {
    var registers = Registers{ .arch = arch };
    return switch (registers.take(layout, true)) {
        .parts => |parts| parts,
        .memory, .reference => null,
    };
}
