#include <stdint.h>
#include <stdio.h>

int64_t ingot_gc_load_barrier_active = 0;
int64_t ingot_gc_store_barrier_active = 0;
static int64_t load_calls = 0;
static int64_t store_calls = 0;

uintptr_t ingot_gc_load_barrier(uintptr_t addr) {
    load_calls += 1;
    return *(uintptr_t *)addr;
}

void ingot_gc_store_barrier(uintptr_t addr, uintptr_t value) {
    store_calls += 1;
    *(uintptr_t *)addr = value;
}

extern uintptr_t gc_roundtrip(uintptr_t p);

int main(void) {
    uintptr_t result = gc_roundtrip(0x1000);
    if (result != 0x1008 || load_calls != 0 || store_calls != 0) return 1;

    ingot_gc_load_barrier_active = 1;
    ingot_gc_store_barrier_active = 1;
    result = gc_roundtrip(0x2000);
    if (result != 0x2008 || load_calls != 1 || store_calls != 1) return 2;

    ingot_gc_load_barrier_active = 0;
    ingot_gc_store_barrier_active = 0;
    result = gc_roundtrip(0x3000);
    if (result != 0x3008 || load_calls != 1 || store_calls != 1) return 3;

    printf("ok\n");
    return 0;
}
