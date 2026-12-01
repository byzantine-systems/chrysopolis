/* Sample summaries for the timing fixtures. The interface and its laws are
 * in measure.h.
 *
 * Heapsort rather than an insertion sort: the clock fixture sorts 4096
 * samples before ERTS starts, under TCG, and insertion sort's worst case
 * there is about eight million moves. Heapsort's bound holds on every
 * input and it needs no stack beyond a few locals.
 *
 * The conversion splits ticks into whole seconds and a remainder,
 * ns = (ticks / freq) * 10^9 + (ticks % freq) * 10^9 / freq, so the only
 * products are checked with ckd_mul and ckd_add. The remainder term's
 * product can still overflow for a frequency above about 1.8e10 Hz;
 * ARM's generic timer runs at tens of MHz (QEMU's virt board at 62.5 MHz),
 * so that path is reported as overflow, never truncated. */
#include "measure.h"

#include <stdckdint.h>
#include <stdint.h>

static constexpr uint64_t ns_per_s = UINT64_C(1000000000);

static void sift_down(uint64_t xs[], size_t root, size_t end) {
  while (root * 2 + 1 < end) {
    size_t child = root * 2 + 1;
    if (child + 1 < end && xs[child] < xs[child + 1]) {
      child++;
    }
    if (xs[root] >= xs[child]) {
      return;
    }
    const uint64_t t = xs[root];
    xs[root] = xs[child];
    xs[child] = t;
    root = child;
  }
}

void measure_sort(uint64_t xs[], size_t n) {
  if (n < 2) {
    return;
  }
  for (size_t start = n / 2; start > 0; start--) {
    sift_down(xs, start - 1, n);
  }
  for (size_t end = n - 1; end > 0; end--) {
    const uint64_t t = xs[0];
    xs[0] = xs[end];
    xs[end] = t;
    sift_down(xs, 0, end);
  }
}

measure_status measure_rank(const uint64_t sorted[], size_t n,
                            unsigned int per_mille, uint64_t *out) {
  if (n == 0) {
    return measure_empty;
  }
  if (per_mille == 0 || per_mille > 1000) {
    return measure_bad_rank;
  }
  /* ceil(per_mille * n / 1000) without overflow: n / 1000 and n % 1000
   * apart, each product below 1000 * SIZE_MAX / 1000. */
  const size_t whole = (n / 1000) * per_mille;
  const size_t part = ((n % 1000) * per_mille + 999) / 1000;
  const size_t count = whole + part;
  *out = sorted[count - 1];
  return measure_ok;
}

measure_status measure_ticks_to_ns(uint64_t ticks, uint64_t freq,
                                   uint64_t *out) {
  if (freq == 0) {
    return measure_zero_freq;
  }
  uint64_t whole = 0;
  uint64_t frac = 0;
  uint64_t ns = 0;
  if (ckd_mul(&whole, ticks / freq, ns_per_s) ||
      ckd_mul(&frac, ticks % freq, ns_per_s) ||
      ckd_add(&ns, whole, frac / freq)) {
    return measure_overflow;
  }
  *out = ns;
  return measure_ok;
}
