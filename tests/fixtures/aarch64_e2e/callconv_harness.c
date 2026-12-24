#include <stdint.h>
#include <stdio.h>

extern int64_t call_vm_add(int64_t a, int64_t b);
extern int64_t call_vm_compose(int64_t a, int64_t b, int64_t c);
extern double call_vm_fp_mix(double x, double y, int64_t k);
extern int64_t call_vm_indirect(void *fn, int64_t a, int64_t b);
extern void call_vm_void(int64_t x, int64_t *p);
extern int64_t call_observe(void *probe, int64_t value);
extern double call_observe_fp(void *probe, double value);
extern int64_t vm_add(int64_t a, int64_t b);
extern int64_t probe9_fn(int64_t v);
extern double probev8_fn(double v);
extern int64_t hop_step(void);
extern int64_t hop_sum(int64_t n, void *fn);

#define CHECK(cond, code) do { if (!(cond)) { printf("FAIL %d: %s\n", (code), #cond); return (code); } } while (0)

int main(void) {
    CHECK(call_vm_add(20, 22) == 42, 1);
    CHECK(call_vm_add(-7, 9) == 2, 2);
    CHECK(call_vm_compose(10, 20, 12) == 42, 3);
    CHECK(call_vm_fp_mix(2.5, 1.5, 3) == 30.0, 4);
    CHECK(call_vm_indirect((void *)&vm_add, 19, 23) == 42, 5);
    int64_t value = 0;
    call_vm_void(77, &value);
    CHECK(value == 77, 6);
    CHECK(call_observe((void *)&probe9_fn, 17) == 42, 7);
    CHECK(call_observe((void *)&probe9_fn, -5) == 42, 8);
    CHECK(call_observe_fp((void *)&probev8_fn, 0.5) == 2.5, 9);
    int64_t hops = 1000000;
    CHECK(hop_sum(hops, (void *)&hop_step) == hops * (hops + 1) / 2 + 2 * hops + hops * hops, 10);
    printf("ok\n");
    return 0;
}
