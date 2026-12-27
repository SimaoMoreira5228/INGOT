#include <stdint.h>

uint64_t bench_kernel(uint64_t n) {
    uint64_t a = n + 1;
    uint64_t b = n + 2;
    uint64_t c = n + 3;
    uint64_t d = n + 5;
    uint64_t e = n + 7;
    uint64_t f = n + 11;
    uint64_t g = n + 13;
    uint64_t h = n + 17;
    uint64_t i = n + 19;
    uint64_t j = n + 23;
    uint64_t k = n + 29;
    uint64_t l = n + 31;
    uint64_t m = n + 37;
    uint64_t o = n + 41;
    uint64_t p = n + 43;
    uint64_t q = n + 47;
    uint64_t r = n + 53;
    uint64_t s = n + 59;
    uint64_t t = n + 61;
    uint64_t u = n + 67;

    for (uint64_t step = 0; step < n; step++) {
        a += b ^ step;
        b += c >> 3;
        c ^= d + a;
        d += e << 1;
        e ^= f >> 5;
        f += g ^ c;
        g += h >> 7;
        h ^= i + e;
        i += j << 2;
        j ^= k >> 11;
        k += l ^ g;
        l += m >> 13;
        m ^= o + i;
        o += p << 3;
        p ^= q >> 17;
        q += r ^ k;
        r += s >> 19;
        s ^= t + m;
        t += u << 4;
        u ^= a >> 23;
    }

    uint64_t acc = a;
    acc = acc * 31 + b;
    acc = acc * 31 + c;
    acc = acc * 31 + d;
    acc = acc * 31 + e;
    acc = acc * 31 + f;
    acc = acc * 31 + g;
    acc = acc * 31 + h;
    acc = acc * 31 + i;
    acc = acc * 31 + j;
    acc = acc * 31 + k;
    acc = acc * 31 + l;
    acc = acc * 31 + m;
    acc = acc * 31 + o;
    acc = acc * 31 + p;
    acc = acc * 31 + q;
    acc = acc * 31 + r;
    acc = acc * 31 + s;
    acc = acc * 31 + t;
    acc = acc * 31 + u;
    return acc;
}
