/* Test-image-only clock cost fixture (B6.11). Off unless modules/images.nix
 * patches the magic into .clock_fixture_config, so the shared ERTS test ELF
 * behaves as before in every other image.
 *
 * It runs from runtime_lifecycle_start, before libc and ERTS, so nothing
 * else in beam_server runs between its reads, and measures two series
 * against the generic counter (CNTPCT_EL0):
 *   - floor: two back-to-back counter reads, the cost of the bracket itself;
 *   - ppc: one sddf_timer_time_now, the PPC beam_server makes to the timer
 *     driver for every clock read (runtime_sys_time.c, runtime_timer.c),
 *     bracketed by counter reads.
 *
 * Patterns taken from other seL4 systems (the P10 plan):
 *   - the counter frequency is read first and a zero frequency prints
 *     CLOCK_FIXTURE|unavailable|freq=0 and no figure (NeptuneOS and nowayos
 *     both refuse a zero cntfrq);
 *   - the first warmup calls are discarded (Genode's timer_rate test treats
 *     its first period the same way);
 *   - a bracket wider than bound_ns is a disturbed sample, counted and never
 *     kept, since a higher-priority PD (the timer driver's IRQ, Root) ran
 *     inside it, and a series with fewer than three quarters of its samples
 *     good prints CLOCK_FIXTURE|<series>|too-few instead of figures
 *     (Genode's timeout test drops disturbed samples and fails on too few);
 *   - figures are integer nanoseconds only, through the pure measure.h.
 *
 * Under QEMU's TCG these are the emulator's costs, not hardware's: the
 * testbed records them as observations and judges only their validity. */
#include "measure.h"

#include "fixture_ppc.h"

#include <microkit.h>

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* "CLOCKFX1" little-endian. The image build writes it to enable the
 * fixture. */
static constexpr uint64_t clock_fixture_magic = UINT64_C(0x3158464b434f4c43);

__attribute__((__section__(".clock_fixture_config"),
               used)) volatile uint64_t clock_fixture_config = 0;

void clock_fixture_run(void);

/* The glue's clock read (runtime_timer.h): one sddf_timer_time_now PPC on
 * the timer channel. Declared here because beam_test.elf's fixtures do not
 * see the glue's include paths. */
extern uint64_t beam_timer_now(void);

enum : size_t { samples_max = 2048, warmup = 64 };

/* A bracket wider than this was disturbed. */
static constexpr uint64_t bound_ns = UINT64_C(1000000);

/* The series' good samples, in counter ticks. .bss: one fixture run per
 * incarnation, and the buffer is the fixture's alone. */
static uint64_t samples[samples_max];

static inline uint64_t read_cntpct(void) {
  uint64_t v = 0;
  __asm__ volatile("isb; mrs %0, cntpct_el0" : "=r"(v)::"memory");
  return v;
}

static inline uint64_t read_cntfrq(void) {
  uint64_t v = 0;
  __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(v));
  return v;
}

typedef enum : uint8_t { series_floor, series_ppc } series;

static const char *series_name(series s) {
  return s == series_floor ? "floor" : "ppc";
}

/* One bracketed sample of the series, in ticks. */
static uint64_t sample_once(series s) {
  const uint64_t before = read_cntpct();
  if (s == series_ppc) {
    (void)beam_timer_now();
  }
  const uint64_t after = read_cntpct();
  return after - before;
}

static void put_field(const char *name, uint64_t v) {
  microkit_dbg_puts("|");
  microkit_dbg_puts(name);
  microkit_dbg_puts("=");
  fixture_put_dec(v);
}

/* Prints one rank of the sorted series in ns; false when it cannot (no
 * time base, or a value past 64 bits), which the caller reports. */
static bool put_rank(const char *name, size_t n, unsigned int per_mille,
                     uint64_t freq) {
  uint64_t ticks = 0;
  uint64_t ns = 0;
  if (measure_rank(samples, n, per_mille, &ticks) != measure_ok ||
      measure_ticks_to_ns(ticks, freq, &ns) != measure_ok) {
    return false;
  }
  put_field(name, ns);
  return true;
}

static void run_series(series s, uint64_t freq, uint64_t bound_ticks) {
  for (size_t i = 0; i < warmup; i++) {
    (void)sample_once(s);
  }
  size_t good = 0;
  size_t disturbed = 0;
  for (size_t i = 0; i < samples_max; i++) {
    const uint64_t t = sample_once(s);
    if (t > bound_ticks) {
      disturbed++;
    } else {
      samples[good++] = t;
    }
  }
  microkit_dbg_puts("CLOCK_FIXTURE|");
  microkit_dbg_puts(series_name(s));
  if (good * 4 < samples_max * 3) {
    microkit_dbg_puts("|too-few");
    put_field("n", good);
    put_field("disturbed", disturbed);
    microkit_dbg_puts("\n");
    return;
  }
  measure_sort(samples, good);
  put_field("n", good);
  put_field("warmup", warmup);
  put_field("disturbed", disturbed);
  put_field("bound_ns", bound_ns);
  put_field("freq", freq);
  const bool ok = put_rank("min_ns", good, 1, freq) &&
                  put_rank("p50_ns", good, 500, freq) &&
                  put_rank("p90_ns", good, 900, freq) &&
                  put_rank("p99_ns", good, 990, freq) &&
                  put_rank("max_ns", good, 1000, freq);
  microkit_dbg_puts(ok ? "|ok\n" : "|unconvertible\n");
}

void clock_fixture_run(void) {
  if (clock_fixture_config != clock_fixture_magic) {
    return;
  }
  const uint64_t freq = read_cntfrq();
  if (freq == 0) {
    microkit_dbg_puts("CLOCK_FIXTURE|unavailable|freq=0\n");
    return;
  }
  /* bound_ns in ticks, rounded up so a bracket of exactly the bound is
   * kept; the product fits since freq is a counter rate, far below 2^34. */
  const uint64_t bound_ticks =
      (bound_ns * freq + UINT64_C(999999999)) / UINT64_C(1000000000);
  run_series(series_floor, freq, bound_ticks);
  run_series(series_ppc, freq, bound_ticks);
  microkit_dbg_puts("CLOCK_FIXTURE|done\n");
}
