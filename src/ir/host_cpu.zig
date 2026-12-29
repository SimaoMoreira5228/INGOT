const builtin = @import("builtin");

const Registers = struct {
    eax: u32,
    ebx: u32,
    ecx: u32,
};

fn cpuid(leaf: u32) Registers {
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [eax] "={eax}" (eax),
          [ebx] "={ebx}" (ebx),
          [ecx] "={ecx}" (ecx),
          [edx] "={edx}" (edx),
        : [leaf] "{eax}" (leaf),
          [subleaf] "{ecx}" (@as(u32, 0)),
    );
    return .{ .eax = eax, .ebx = ebx, .ecx = ecx };
}

pub fn hasSsse3() bool {
    return builtin.cpu.arch == .x86_64 and cpuid(1).ecx & (1 << 9) != 0;
}

pub fn hasSse41() bool {
    return builtin.cpu.arch == .x86_64 and cpuid(1).ecx & (1 << 19) != 0;
}

// NOTE: the OS must also save the upper halves, which `XCR0` reports once `OSXSAVE` is set.
pub fn hasAvx2() bool {
    if (builtin.cpu.arch != .x86_64) return false;
    if (cpuid(0).eax < 7) return false;

    const osxsave_and_avx: u32 = 1 << 27 | 1 << 28;
    if (cpuid(1).ecx & osxsave_and_avx != osxsave_and_avx) return false;

    var low: u32 = undefined;
    var high: u32 = undefined;
    asm volatile ("xgetbv"
        : [low] "={eax}" (low),
          [high] "={edx}" (high),
        : [register] "{ecx}" (@as(u32, 0)),
    );
    if (low & 6 != 6) return false;

    return cpuid(7).ebx & (1 << 5) != 0;
}
