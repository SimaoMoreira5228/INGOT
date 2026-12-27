#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define NOINLINE __attribute__((noinline))

extern int64_t fp_leaf(int64_t x);
extern int64_t fp_inner(int64_t x);
extern int64_t fp_shrink(int64_t x);
extern int64_t fp_dynamic(int64_t x);
extern int64_t fp_big(int64_t x);
extern int64_t fp_tail(int64_t x);
extern void fp_wide(void);
extern int64_t fp_dyn_custom(int64_t x);
extern int64_t fp_many(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e,
                       int64_t f, int64_t g, int64_t h, int64_t i, int64_t j);
extern int64_t fp_custom(int64_t x);
extern int64_t fp_pressure(int64_t x);

int64_t to_probe(int64_t x);
int64_t to_inner(int64_t x);
int64_t to_shrink(int64_t x);
int64_t to_dynamic(int64_t x);
int64_t to_big(int64_t x);
int64_t to_tail(int64_t x);
int64_t to_custom(int64_t x);
int main(void);

static char chain[512];

struct symbol {
    const char *name;
    uintptr_t start;
};

#define SYMBOL(function) { #function, (uintptr_t)&function }

static const char *name_of(uintptr_t address)
{
    const struct symbol symbols[] = {
        SYMBOL(fp_inner), SYMBOL(fp_shrink), SYMBOL(fp_dynamic), SYMBOL(fp_big),
        SYMBOL(fp_tail), SYMBOL(fp_wide), SYMBOL(fp_dyn_custom), SYMBOL(fp_many),
        SYMBOL(fp_custom), SYMBOL(fp_pressure), SYMBOL(to_probe), SYMBOL(to_inner),
        SYMBOL(to_shrink), SYMBOL(to_dynamic), SYMBOL(to_big), SYMBOL(to_tail),
        SYMBOL(to_custom), SYMBOL(main),
    };
    const struct symbol *best = 0;

    for (size_t i = 0; i < sizeof symbols / sizeof symbols[0]; i++) {
        if (symbols[i].start >= address)
            continue;
        if (!best || symbols[i].start > best->start)
            best = &symbols[i];
    }

    return best ? best->name : "?";
}

static void walk(uintptr_t *fp)
{
    chain[0] = 0;

    for (int depth = 0; fp && depth < 32; depth++) {
#if defined(__riscv)
        uintptr_t return_address = fp[-1];
        uintptr_t *next = (uintptr_t *)fp[-2];
#else
        uintptr_t return_address = fp[1];
        uintptr_t *next = (uintptr_t *)fp[0];
#endif
#if defined(__aarch64__)
        return_address &= (UINT64_C(1) << 48) - 1;
#endif
        const char *name = name_of(return_address);
        strcat(chain, name);
        strcat(chain, " ");
        if (!strcmp(name, "main") || next <= fp)
            break;
        fp = next;
    }
}

NOINLINE int64_t to_probe(int64_t x)
{
    uintptr_t *fp;
#if defined(__x86_64__)
    __asm__ volatile("mov %%rbp, %0" : "=r"(fp));
#elif defined(__aarch64__)
    __asm__ volatile("mov %0, x29" : "=r"(fp));
#else
    __asm__ volatile("mv %0, s0" : "=r"(fp));
#endif
    walk(fp);
    return x;
}

#define FORWARD(name, target) \
    NOINLINE int64_t name(int64_t x) { return target(x) + 0 * (int64_t)strlen(chain); }

FORWARD(to_inner, fp_inner)
FORWARD(to_shrink, fp_shrink)
FORWARD(to_dynamic, fp_dynamic)
FORWARD(to_big, fp_big)
FORWARD(to_tail, fp_tail)
FORWARD(to_custom, fp_custom)

static int has_prologue(uintptr_t function)
{
#if defined(__x86_64__)
    const unsigned char link[] = { 0x55, 0x48, 0x89, 0xe5 };
    for (int offset = 0; offset <= 4; offset += 4)
        if (!memcmp((const void *)(function + offset), link, sizeof link))
            return 1;
    return 0;
#elif defined(__aarch64__)
    const uint32_t *code = (const uint32_t *)function;
    for (int i = 0; i < 3; i++)
        if (code[i] == 0xa9bf7bfd && code[i + 1] == 0x910003fd)
            return 1;
    return 0;
#else
    const uint32_t link[] = { 0xff010113, 0x00113423, 0x00813023, 0x01010413 };
    return !memcmp((const void *)function, link, sizeof link);
#endif
}

#define DEEP "fp_inner to_inner fp_shrink to_shrink fp_dynamic to_dynamic fp_big to_big to_tail fp_wide "

static int expect(const char *what, const char *expected)
{
    if (!strcmp(chain, expected))
        return 0;
    printf("%s: %s\n", what, chain);
    return 1;
}

int main(void)
{
    int failures = 0;

    if (!has_prologue((uintptr_t)&fp_leaf) || fp_leaf(21) != 42) {
        puts("leaf");
        failures++;
    }

    if (fp_dyn_custom(3) != 22)
        failures++;
    failures += expect("dynamic caller", DEEP "fp_dyn_custom main ");

    if (fp_many(1, 1, 1, 1, 1, 1, 1, 1, 1, 1) != 51)
        failures++;
    failures += expect("stack parameters", DEEP "fp_custom to_custom fp_many main ");

    if (fp_pressure(1) != 7174453)
        failures++;
    failures += expect("pressure", "fp_pressure main ");

    if (!failures)
        puts("ok");
    return failures != 0;
}
