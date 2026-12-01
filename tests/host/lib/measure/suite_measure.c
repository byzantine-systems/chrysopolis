/* Laws of src/lib/measure (measure.h), each over seeded random inputs with
 * boundary values mixed in: lengths 0, 1, 2, 999, 1000, 1001 and runs of
 * equal samples, ranks 0, 1, 500, 999, 1000, 1001, and tick counts and
 * frequencies at 0, 1, the QEMU virt board's 62.5 MHz and UINT64_MAX.
 *
 * Planted defects (each on a copy of measure.c, each killing its law):
 * | Defect | Law |
 * |---|---|
 * | sift_down stops before the last level (`root * 2 + 2 < end`) | sort |
 * | `part` rounds down (`+ 0` for `+ 999`) | rank |
 * | rank 0 accepted (no `per_mille == 0` check, reads index -1) | refusal |
 * | the remainder term dropped (`ckd_add(&ns, whole, 0)`) | conversion |
 * | zero frequency not refused (divides by zero, a UBSan trap) | conversion |
 */
#include "../../check.h"
#include "../../prop.h"

#include "measure.h"

#include <inttypes.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

enum { max_n = 2100, cases = 400 };

static const size_t edge_lengths[] = {0, 1, 2, 999, 1000, 1001};
static const unsigned int edge_ranks[] = {0, 1, 500, 900, 990, 999, 1000, 1001};

static size_t draw_length(prop_rng *rng) {
  if (prop_chance(rng, 30)) {
    return edge_lengths[prop_below(rng, sizeof edge_lengths /
                                            sizeof edge_lengths[0])];
  }
  return prop_below(rng, max_n + 1);
}

/* Samples from a small range half the time, so runs of equal values are
 * common, else from the whole 64-bit range. */
static void draw_samples(prop_rng *rng, uint64_t xs[], size_t n) {
  const bool narrow = prop_chance(rng, 50);
  for (size_t i = 0; i < n; i++) {
    xs[i] = narrow ? prop_below(rng, 8) : prop_next(rng);
  }
}

static int cmp_u64(const void *a, const void *b) {
  const uint64_t x = *(const uint64_t *)a;
  const uint64_t y = *(const uint64_t *)b;
  return (x > y) - (x < y);
}

/* Sort: nondecreasing, and a permutation of the input (compared against
 * qsort of a copy, so equal multisets). */
static void test_sort(void) {
  static uint64_t xs[max_n];
  static uint64_t want[max_n];
  prop_rng rng = prop_seed(0x5047);
  for (int c = 0; c < cases; c++) {
    const size_t n = draw_length(&rng);
    draw_samples(&rng, xs, n);
    memcpy(want, xs, n * sizeof xs[0]);
    qsort(want, n, sizeof want[0], cmp_u64);
    measure_sort(xs, n);
    CHECK(memcmp(xs, want, n * sizeof xs[0]) == 0);
  }
  measure_sort(nullptr, 0);
}

/* Rank r: the smallest sample with at least ceil(r * n / 1000) samples at
 * or below it, counted over the unsorted input; out of range or no samples
 * is refused with the output untouched. */
static void test_rank(void) {
  static uint64_t xs[max_n];
  static uint64_t sorted[max_n];
  prop_rng rng = prop_seed(0x52414e4b);
  size_t refused = 0;
  size_t answered = 0;
  for (int c = 0; c < cases * 4; c++) {
    const size_t n = draw_length(&rng);
    draw_samples(&rng, xs, n);
    memcpy(sorted, xs, n * sizeof xs[0]);
    measure_sort(sorted, n);
    const unsigned int r =
        prop_chance(&rng, 40)
            ? edge_ranks[prop_below(&rng,
                                    sizeof edge_ranks / sizeof edge_ranks[0])]
            : (unsigned int)prop_below(&rng, 1002);
    uint64_t got = UINT64_C(0xdeadbeef);
    const measure_status s = measure_rank(sorted, n, r, &got);
    if (n == 0 || r == 0 || r > 1000) {
      refused++;
      CHECK(s == (n == 0 ? measure_empty : measure_bad_rank));
      CHECK_EQ_U64(got, UINT64_C(0xdeadbeef));
      continue;
    }
    answered++;
    CHECK(s == measure_ok);
    /* The need: ceil(r * n / 1000), in 64 bits (n and r are small here). */
    const uint64_t need = ((uint64_t)r * n + 999) / 1000;
    uint64_t best = UINT64_MAX;
    bool found = false;
    for (size_t i = 0; i < n; i++) {
      size_t at_or_below = 0;
      for (size_t j = 0; j < n; j++) {
        at_or_below += xs[j] <= xs[i];
      }
      if (at_or_below >= need && (!found || xs[i] < best)) {
        best = xs[i];
        found = true;
      }
    }
    CHECK(found);
    CHECK_EQ_U64(got, best);
    if (n > 600) {
      /* The quadratic restatement is slow; long inputs are few. */
      c += 20;
    }
  }
  CHECK(refused > 0);
  CHECK(answered > 0);
}

static const uint64_t edge_ticks[] = {0, 1, 62'500'000, UINT64_MAX / 1000000000,
                                      UINT64_MAX};
static const uint64_t edge_freqs[] = {
    0, 1, 62'500'000, 1'000'000'000, UINT64_C(20'000'000'000), UINT64_MAX};

/* Conversion: floor(ticks * 10^9 / freq) in 128 bits when it fits 64,
 * overflow otherwise, and a zero frequency refused; refusals leave the
 * output untouched. The 128-bit reference is the host compiler's. */
static void test_conversion(void) {
  prop_rng rng = prop_seed(0x4e53);
  size_t fits = 0;
  size_t over = 0;
  for (int c = 0; c < cases * 50; c++) {
    const uint64_t ticks =
        prop_chance(&rng, 30)
            ? edge_ticks[prop_below(&rng,
                                    sizeof edge_ticks / sizeof edge_ticks[0])]
            : (prop_chance(&rng, 50) ? prop_below(&rng, 1u << 30)
                                     : prop_next(&rng));
    const uint64_t freq =
        prop_chance(&rng, 30)
            ? edge_freqs[prop_below(&rng,
                                    sizeof edge_freqs / sizeof edge_freqs[0])]
            : 1 + prop_below(&rng, 4'000'000'000u);
    uint64_t got = UINT64_C(0xdeadbeef);
    const measure_status s = measure_ticks_to_ns(ticks, freq, &got);
    if (freq == 0) {
      CHECK(s == measure_zero_freq);
      CHECK_EQ_U64(got, UINT64_C(0xdeadbeef));
      continue;
    }
    const unsigned __int128 exact =
        (unsigned __int128)ticks * 1'000'000'000u / freq;
    if (s == measure_ok) {
      fits++;
      CHECK(exact <= UINT64_MAX);
      CHECK_EQ_U64(got, (uint64_t)exact);
    } else {
      over++;
      CHECK(s == measure_overflow);
      CHECK_EQ_U64(got, UINT64_C(0xdeadbeef));
      /* Overflow only where the result does not fit, or where the
       * remainder's product does (a frequency past ~1.8e10 Hz, header). */
      CHECK(exact > UINT64_MAX || (ticks % freq) > UINT64_MAX / 1'000'000'000u);
    }
  }
  CHECK(fits > 0);
  CHECK(over > 0);
}

/* Anchors: QEMU's virt board counts at 62.5 MHz, so one tick is 16 ns. */
static void test_anchors(void) {
  uint64_t ns = 0;
  CHECK(measure_ticks_to_ns(1, 62'500'000, &ns) == measure_ok);
  CHECK_EQ_U64(ns, 16);
  CHECK(measure_ticks_to_ns(62'500'000, 62'500'000, &ns) == measure_ok);
  CHECK_EQ_U64(ns, 1'000'000'000);
  const uint64_t one[] = {7};
  uint64_t v = 0;
  CHECK(measure_rank(one, 1, 1, &v) == measure_ok);
  CHECK_EQ_U64(v, 7);
  const uint64_t ten[] = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10};
  CHECK(measure_rank(ten, 10, 500, &v) == measure_ok);
  CHECK_EQ_U64(v, 5);
  CHECK(measure_rank(ten, 10, 990, &v) == measure_ok);
  CHECK_EQ_U64(v, 10);
  CHECK(measure_rank(ten, 10, 1000, &v) == measure_ok);
  CHECK_EQ_U64(v, 10);
}

int main(void) {
  test_sort();
  test_rank();
  test_conversion();
  test_anchors();
  return check_finish("measure");
}
