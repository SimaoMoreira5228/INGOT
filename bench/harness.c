#define _POSIX_C_SOURCE 200809L

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

extern uint64_t bench_kernel(uint64_t);

static uint64_t elapsed(struct timespec start, struct timespec finish) {
    return (uint64_t)(finish.tv_sec - start.tv_sec) * 1000000000ull
        + (uint64_t)finish.tv_nsec - (uint64_t)start.tv_nsec;
}

int main(int argc, char **argv) {
    if (argc != 2) {
        return 2;
    }

    char *end = 0;
    unsigned long long parsed = strtoull(argv[1], &end, 10);
    if (end == argv[1] || *end != '\0') {
        return 2;
    }

    uint64_t n = (uint64_t)parsed;
    uint64_t warmup = bench_kernel(n);

    struct timespec start;
    struct timespec finish;
    if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &start) != 0) {
        return 3;
    }

    uint64_t result = bench_kernel(n);
    if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &finish) != 0) {
        return 3;
    }

    if (result != warmup) {
        return 4;
    }

    int written = printf("%llu %llu\n", (unsigned long long)result, (unsigned long long)elapsed(start, finish));
    if (written < 0) {
        return 5;
    }
    if (fflush(stdout) != 0) {
        return 5;
    }
    return 0;
}
