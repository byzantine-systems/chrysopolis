/* Laws of the worker's boot machine and status writer (boot_machine.h lists
 * them with their planted defects). */
#include "boot_machine.h"
#include "check.h"
#include "prop.h"

#include <stdatomic.h>
#include <string.h>

/* Heap sizes from a menu around the boundaries a chunk can cross: empty, one
 * word, and either side of the largest chunk drawn below. */
static constexpr size_t heap_max = 4097;
static constexpr size_t heap_sizes[] = {0, 1, 2, 1000, 4095, 4096, heap_max};
static uint64_t heap[heap_max];

static void fill(prop_rng *rng, size_t words) {
  for (size_t i = 0; i < words; i++) {
    heap[i] = prop_next(rng) | 1u;
  }
}

static bool all_zero(size_t words) {
  for (size_t i = 0; i < words; i++) {
    if (heap[i] != 0) {
      return false;
    }
  }
  return true;
}

/* One seeded run toward ready: chunk sizes from a menu of boundary values, a
 * premature scrubbed attempted at random. step, when non-null, sees the
 * machine after every chunk. Returns the machine once it is ready. */
typedef void scrub_step(const worker_boot *b);

static worker_boot run_to_ready(uint64_t seed, size_t words, scrub_step *step) {
  prop_rng rng = prop_seed(seed);
  fill(&rng, words);
  const size_t chunks[] = {1, 2, 7, 4095, 4096, 4097};
  worker_boot b = worker_boot_new(words);
  CHECK(worker_boot_apply(&b, worker_boot_identity_valid,
                          chryso_worker_fail_reason_none));
  for (size_t n = 0;
       n <= 2 * heap_max && b.phase == chryso_worker_phase_scrubbing; n++) {
    const size_t chunk =
        chunks[prop_below(&rng, sizeof chunks / sizeof chunks[0])];
    const size_t left = worker_boot_scrub(&b, heap, chunk);
    CHECK_EQ_U64(left, words - b.scrubbed);
    if (step != nullptr) {
      step(&b);
    }
    if (prop_chance(&rng, 20) || left == 0) {
      const bool took = worker_boot_apply(&b, worker_boot_scrubbed,
                                          chryso_worker_fail_reason_none);
      CHECK_EQ_U64(took, left == 0);
    }
  }
  CHECK(worker_boot_apply(&b, worker_boot_reconciled,
                          chryso_worker_fail_reason_none));
  return b;
}

/* Ready first appears with every heap word zero, whatever the heap size
 * and however the chunks fall. */
static void test_ready_after_full_scrub(void) {
  for (size_t h = 0; h < sizeof heap_sizes / sizeof heap_sizes[0]; h++) {
    for (uint64_t seed = 1; seed <= 64; seed++) {
      const worker_boot b = run_to_ready(seed, heap_sizes[h], nullptr);
      CHECK(b.phase == chryso_worker_phase_ready);
      CHECK(all_zero(heap_sizes[h]));
    }
  }
}

/* Progress, the words zeroed so far, never falls within an incarnation. */
static size_t last_progress;

static void progress_never_falls(const worker_boot *b) {
  CHECK(b->scrubbed >= last_progress);
  last_progress = b->scrubbed;
}

static void test_progress_monotone(void) {
  for (size_t h = 0; h < sizeof heap_sizes / sizeof heap_sizes[0]; h++) {
    for (uint64_t seed = 1; seed <= 64; seed++) {
      last_progress = 0;
      (void)run_to_ready(seed, heap_sizes[h], progress_never_falls);
    }
  }
}

/* The whole table, stated independently: every phase and event, a
 * refused event leaves the machine byte for byte as it was. */
static void test_table(void) {
  const chryso_worker_phase phases[] = {
      chryso_worker_phase_unset,     chryso_worker_phase_booting,
      chryso_worker_phase_scrubbing, chryso_worker_phase_reconciling,
      chryso_worker_phase_ready,     chryso_worker_phase_failed,
      chryso_worker_phase_draining,  chryso_worker_phase_drained,
      (chryso_worker_phase)99,
  };
  const worker_boot_event events[] = {
      worker_boot_identity_valid, worker_boot_identity_bad,
      worker_boot_scrubbed,       worker_boot_reconciled,
      worker_boot_journal_bad,    worker_boot_drain_started,
      worker_boot_drain_done,     (worker_boot_event)9};
  for (size_t p = 0; p < sizeof phases / sizeof phases[0]; p++) {
    for (size_t e = 0; e < sizeof events / sizeof events[0]; e++) {
      worker_boot b = worker_boot_new(4);
      b.phase = phases[p];
      b.scrubbed = 4; /* a complete scrub, so only the table decides */
      const worker_boot before = b;
      chryso_worker_phase want = chryso_worker_phase_unset;
      if (phases[p] == chryso_worker_phase_booting &&
          events[e] == worker_boot_identity_valid) {
        want = chryso_worker_phase_scrubbing;
      } else if (phases[p] == chryso_worker_phase_booting &&
                 events[e] == worker_boot_identity_bad) {
        want = chryso_worker_phase_failed;
      } else if (phases[p] == chryso_worker_phase_scrubbing &&
                 events[e] == worker_boot_scrubbed) {
        want = chryso_worker_phase_reconciling;
      } else if (phases[p] == chryso_worker_phase_reconciling &&
                 events[e] == worker_boot_reconciled) {
        want = chryso_worker_phase_ready;
      } else if ((phases[p] == chryso_worker_phase_reconciling ||
                  phases[p] == chryso_worker_phase_ready ||
                  phases[p] == chryso_worker_phase_draining ||
                  phases[p] == chryso_worker_phase_drained) &&
                 events[e] == worker_boot_journal_bad) {
        want = chryso_worker_phase_failed;
      } else if (phases[p] == chryso_worker_phase_ready &&
                 events[e] == worker_boot_drain_started) {
        want = chryso_worker_phase_draining;
      } else if (phases[p] == chryso_worker_phase_draining &&
                 events[e] == worker_boot_drain_done) {
        want = chryso_worker_phase_drained;
      }
      const bool bad = events[e] == worker_boot_identity_bad ||
                       events[e] == worker_boot_journal_bad;
      const chryso_worker_fail_reason given =
          events[e] == worker_boot_journal_bad
              ? chryso_worker_fail_reason_journal
              : chryso_worker_fail_reason_identity_slot;
      const bool took = worker_boot_apply(&b, events[e], given);
      CHECK_EQ_U64(took, want != chryso_worker_phase_unset);
      if (took) {
        CHECK_EQ_U64(b.phase, want);
        CHECK_EQ_U64(b.reason, bad ? given : chryso_worker_fail_reason_none);
      } else {
        CHECK(memcmp(&b, &before, sizeof b) == 0);
      }
    }
  }
}

static chryso_worker_status page;

static bool page_ok(void) {
  return chryso_check_worker_status((const uint8_t *)&page, sizeof page) ==
         chryso_abi_reject_ok;
}

/* Begin over a previous incarnation's page (junk, an odd seq), then
 * publications. Every one leaves an even, larger seq and a page the
 * generated checker accepts, and begin clears what it does not write. */
static void test_publication(void) {
  const uint64_t olds[] = {0, 1, 2, 7, UINT64_MAX - 5};
  for (size_t i = 0; i < sizeof olds / sizeof olds[0]; i++) {
    memset(&page, 0xa5, sizeof page);
    atomic_store(&page.header.status_seq, olds[i]);
    worker_boot b = worker_boot_new(heap_max);
    const worker_status_fields f = {
        .slot = 3, .klass = 0, .generation = 9, .identity_crc32 = 0x1234};
    CHECK(worker_status_begin(&page, &b, &f));
    uint64_t seq = atomic_load(&page.header.status_seq);
    CHECK(seq > olds[i] && seq % 2 == 0);
    CHECK(page_ok());
    CHECK_EQ_U64(page.header.generation, 9);
    CHECK_EQ_U64(page.header.phase, chryso_worker_phase_booting);
    CHECK_EQ_U64(page.header.accepted_count, 0);
    CHECK_EQ_U64(page.reserved_tail[0], 0);
    CHECK(worker_boot_apply(&b, worker_boot_identity_valid,
                            chryso_worker_fail_reason_none));
    for (size_t n = 0; n < 3; n++) {
      (void)worker_boot_scrub(&b, heap, 10);
      if (!worker_status_publish(&page, &b, &f)) {
        break;
      }
      const uint64_t next = atomic_load(&page.header.status_seq);
      CHECK(next == seq + 2);
      seq = next;
      CHECK(page_ok());
      CHECK_EQ_U64(page.header.progress, b.scrubbed);
    }
  }
  /* Every field the worker supplies reaches the page, request_ack
   * included, and progress is the scrub plus the work, saturating. */
  const uint64_t works[] = {0, 1, 1000, UINT64_MAX - 3, UINT64_MAX};
  for (size_t i = 0; i < sizeof works / sizeof works[0]; i++) {
    atomic_store(&page.header.status_seq, 2);
    worker_boot b = worker_boot_new(8);
    b.scrubbed = 8;
    const worker_status_fields f = {
        .slot = 2,
        .klass = 0,
        .generation = 4,
        .identity_crc32 = 9,
        .round_echo = 11,
        .heartbeat_ticks = 12345,
        .request_ack = 7 + i,
        .accepted_count = 13,
        .completed_count = 8,
        .failed_count = 3,
        .queue_depth = 2,
        .work_progress = works[i],
    };
    CHECK(worker_status_publish(&page, &b, &f));
    CHECK(page_ok());
    CHECK_EQ_U64(page.header.heartbeat_ticks, 12345);
    CHECK_EQ_U64(atomic_load(&page.header.request_ack), 7 + i);
    CHECK_EQ_U64(page.header.accepted_count, 13);
    CHECK_EQ_U64(page.header.completed_count, 8);
    CHECK_EQ_U64(page.header.failed_count, 3);
    CHECK_EQ_U64(page.header.queue_depth, 2);
    CHECK_EQ_U64(page.header.progress,
                 works[i] > UINT64_MAX - 8 ? UINT64_MAX : works[i] + 8);
  }
  /* At the top of the counter publication stops rather than wrapping. */
  atomic_store(&page.header.status_seq, UINT64_MAX - 1);
  worker_boot b = worker_boot_new(1);
  const worker_status_fields f = {.slot = 0, .generation = 1};
  CHECK(!worker_status_publish(&page, &b, &f));
  CHECK_EQ_U64(atomic_load(&page.header.status_seq), UINT64_MAX - 1);
}

/* The hook records the page at every trusted instant, in this thread.
 * Publication k carries round_echo k, so a snapshot at an even status_seq
 * must carry (seq - base) / 2. A field stored after the closing store shows
 * the previous value at the new seq, and one stored before the opening
 * store shows the next value at the old seq. */
void bracket_observe(const chryso_worker_status *seen);

static constexpr size_t bracket_max = 64;
static struct {
  uint64_t seq;
  uint64_t round_echo;
} bracket_log[bracket_max];
static size_t bracket_count;

void bracket_observe(const chryso_worker_status *seen) {
  if (bracket_count < bracket_max) {
    bracket_log[bracket_count].seq = atomic_load(&seen->header.status_seq);
    bracket_log[bracket_count].round_echo = seen->header.round_echo;
    bracket_count++;
  }
}

static void test_bracketed_instants(void) {
  memset(&page, 0, sizeof page);
  worker_boot b = worker_boot_new(0);
  worker_status_fields f = {.slot = 1, .generation = 5, .identity_crc32 = 7};
  CHECK(worker_status_begin(&page, &b, &f));
  const uint64_t base = atomic_load(&page.header.status_seq);
  bracket_count = 0;
  constexpr uint64_t publications = 20;
  for (uint64_t k = 1; k <= publications; k++) {
    f.round_echo = k;
    CHECK(worker_status_publish(&page, &b, &f));
  }
  /* Two instants per publication, both even and both judged. */
  CHECK_EQ_U64(bracket_count, 2 * publications);
  for (size_t i = 0; i < bracket_count; i++) {
    const uint64_t seq = bracket_log[i].seq;
    CHECK(seq % 2 == 0 && seq >= base);
    CHECK_EQ_U64(bracket_log[i].round_echo, (seq - base) / 2);
  }
}

int main(void) {
  test_ready_after_full_scrub();
  test_progress_monotone();
  test_table();
  test_publication();
  test_bracketed_instants();
  return check_finish("boot_machine");
}
