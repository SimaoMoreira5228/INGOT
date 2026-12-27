#include <stdint.h>

struct Particle {
    uint64_t id;
    uint32_t x;
    uint32_t y;
    uint32_t vx;
    uint32_t vy;
    uint32_t hits;
    uint32_t kind;
};

struct Stats {
    uint64_t total;
    uint64_t highest;
    uint32_t count;
};

static void advance(struct Particle *particle, struct Stats *stats) {
    particle->x += particle->vx;
    particle->y += particle->vy;
    if (particle->x > 100000u) {
        particle->vx = 0u - particle->vx;
        particle->hits++;
    }
    if (particle->y > 100000u) {
        particle->vy = 0u - particle->vy;
        particle->hits++;
    }
    stats->total += particle->x;
    stats->total += particle->y;
    if (particle->id > stats->highest) {
        stats->highest = particle->id;
    }
    stats->count += particle->kind;
}

static void exchange(struct Particle *first, struct Particle *second) {
    first->vx += second->vx >> 5;
    second->vy -= first->vy >> 7;
    first->hits += 1;
    second->hits += first->hits & 3;
    first->id += second->kind;
}

uint64_t bench_kernel(uint64_t n) {
    struct Particle particles[1024];
    struct Stats stats = {0, 0, 0};
    for (uint32_t i = 0; i < 1024; i++) {
        particles[i].id = i + n;
        particles[i].x = i * 97u % 100000u;
        particles[i].y = i * 89u % 100000u;
        particles[i].vx = i % 17u + 1;
        particles[i].vy = i % 13u + 1;
        particles[i].hits = 0;
        particles[i].kind = i & 3;
    }

    for (uint64_t round = 0; round < n; round++) {
        for (uint32_t i = 0; i < 1024; i++) {
            uint32_t j = (i * 7u + (uint32_t)round) & 1023u;
            advance(&particles[i], &stats);
            exchange(&particles[i], &particles[j]);
            if ((particles[i].hits & 31u) == 0) {
                struct Particle held = particles[i];
                particles[i] = particles[j];
                particles[j] = held;
            }
        }
    }

    uint64_t acc = stats.total ^ stats.highest ^ stats.count;
    for (uint32_t i = 0; i < 1024; i++) {
        acc = acc * 31 + particles[i].id + particles[i].x + particles[i].vy + particles[i].hits;
    }
    return acc;
}
