#ifndef CHRYSOPOLIS_HOST_PILOT_H
#define CHRYSOPOLIS_HOST_PILOT_H 1

/*
 * The engine comparison's hooks, for property suites built on both prop.c
 * and Hegel (CHRYSO_HEGEL). A run may take another seed from
 * CHRYSO_PILOT_SEED and prints one line the driver reads:
 *
 *   PILOT engine=<prop|hegel> seed=<n> killed=<0|1> shrunk=<steps> ms=<t>
 *
 * Include after check.h: a malformed seed or a failed clock read fails the
 * suite rather than running quietly on a default.
 */

#include "check.h"

#include <errno.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

static inline uint64_t pilot_seed(const char *suite, uint64_t fallback) {
  const char *text = getenv("CHRYSO_PILOT_SEED");
  if (text == nullptr) {
    return fallback;
  }
  char *end = nullptr;
  errno = 0;
  const unsigned long long seed = strtoull(text, &end, 0);
  const bool ok = errno == 0 && end != text && *end == '\0';
  if (!ok) {
    fprintf(stderr, "%s: CHRYSO_PILOT_SEED=%s is not a number\n", suite, text);
  }
  CHECK(ok);
  return ok ? (uint64_t)seed : fallback;
}

static inline struct timespec pilot_now(void) {
  struct timespec t = {};
  CHECK(clock_gettime(CLOCK_MONOTONIC, &t) == 0);
  return t;
}

static inline double pilot_elapsed_ms(const struct timespec *from) {
  const struct timespec to = pilot_now();
  return (double)(to.tv_sec - from->tv_sec) * 1e3 +
         (double)(to.tv_nsec - from->tv_nsec) / 1e6;
}

static inline void pilot_line(const char *engine, uint64_t seed, bool killed,
                              size_t shrunk, double ms) {
  printf("PILOT engine=%s seed=%" PRIu64 " killed=%d shrunk=%zu ms=%.1f\n",
         engine, seed, killed, shrunk, ms);
}

#endif
