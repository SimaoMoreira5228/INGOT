const std = @import("std");

const Io = std.Io;
const elf = std.elf;

pub fn textSize(io: Io, dir: Io.Dir, path: []const u8) !u64 {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);

    var header: elf.Elf64_Ehdr = undefined;
    if (try file.readPositionalAll(io, std.mem.asBytes(&header), 0) != @sizeOf(elf.Elf64_Ehdr)) {
        return error.InvalidObject;
    }

    var total: u64 = 0;
    var index: u64 = 0;
    while (index < header.e_shnum) : (index += 1) {
        var section: elf.Elf64_Shdr = undefined;
        const offset = header.e_shoff + index * header.e_shentsize;
        if (try file.readPositionalAll(io, std.mem.asBytes(&section), offset) != @sizeOf(elf.Elf64_Shdr)) {
            return error.InvalidObject;
        }
        if (section.sh_flags & elf.SHF_EXECINSTR != 0) {
            total += section.sh_size;
        }
    }

    return total;
}
