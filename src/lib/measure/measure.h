#ifndef CHRYSOPOLIS_MEASURE_H
#define CHRYSOPOLIS_MEASURE_H 1

/* Summaries of timed samples, for the test fixtures that time a call
 * against the generic counter (B6.11, clock_fixture.c). Pure: no globals,
 * allocation, logging, floating point or Microkit calls, so it runs before
 * libc and on the host.
 *
 * A fixture records raw counter ticks into a buffer it owns, sorts it in
 * place with measure_sort, reads ranks with measure_rank and converts each
 * to nanoseconds with measure_ticks_to_ns. Output is integer nanoseconds
 * only (NeptuneOS prints its timer figures in integer fixed point for the
 * same reason: no floating point state before the runtime is up).
 *
 * Ranks are nearest rank in per mille: rank r of n sorted samples is the
 * sample at index ceil(r * n / 1000) - 1, so r = 500 is the median, 990
 * the 99th percentile, 1000 the maximum, and every rank names a sample
 * that was measured (never an interpolation between two).
 *
 * Laws (tests/host/lib/suite_measure.c), each killed by the planted defect
 * beside it on a copy:
 * - measure_sort leaves a permutation of its input in nondecreasing order
 *   (a sift that stops one level early)
 * - measure_rank of r is the smallest sample x with at least
 *   ceil(r * n / 1000) samples at or below it, the definition restated
 *   over the unsorted input (floor for ceil)
 * - a rank of 0 or above 1000, or no samples, is refused and leaves the
 *   output untouched (rank 0 read as index -1)
 * - measure_ticks_to_ns equals floor(ticks * 10^9 / freq) computed in 128
 *   bits whenever that fits 64 bits, and reports overflow otherwise; a
 *   zero frequency is refused (the remainder term dropped) */

#include <stddef.h>
#include <stdint.h>

typedef enum {
  measure_ok = 0,
  measure_empty,     /* no samples */
  measure_bad_rank,  /* rank outside 1..1000 */
  measure_zero_freq, /* counter frequency 0: no time base */
  measure_overflow,  /* the result does not fit 64 bits */
} measure_status;

/* Sorts xs[0..n) in place into nondecreasing order (heapsort: no
 * recursion, no allocation, O(n log n) on every input). xs may be null
 * only when n is 0. */
void measure_sort(uint64_t xs[], size_t n);

/* The nearest-rank sample of rank per_mille (1..1000) of the n samples in
 * sorted, which must be sorted. On anything but measure_ok, *out is left
 * as it was. */
[[nodiscard]] measure_status measure_rank(const uint64_t sorted[], size_t n,
                                          unsigned int per_mille,
                                          uint64_t *out);

/* floor(ticks * 10^9 / freq) in *out, without a 128-bit type. On anything
 * but measure_ok, *out is left as it was. */
[[nodiscard]] measure_status measure_ticks_to_ns(uint64_t ticks, uint64_t freq,
                                                 uint64_t *out);

#endif
