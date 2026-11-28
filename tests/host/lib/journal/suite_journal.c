/* Laws of the one-writer journal (journal.h lists them with their planted
 * defects), held to a list model: the entries a consumer takes must be the
 * entries its producer published, whatever the interleaving. Fill levels,
 * sequences and generations come from menus around their boundaries, and a
 * coverage law requires every result to be reached.
 *
 * H, the hostile producer: whatever bytes the producer's page holds, take
 * returns ok only for the entry whose generation and sequence are the ones
 * it asked for, and never moves past the head (the identity check skipped
 * in take). */
#include "check.h"
#include "journal.h"
#include "prop.h"

#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

static constexpr uint64_t capacity = chryso_journal_capacity;
static constexpr unsigned int runs = 400;
static constexpr size_t steps_per_run = 120;

static chryso_journal_page page;
static chryso_journal_page scratch;
static chryso_journal_page before;

/* What the model remembers of each published entry. */
typedef struct {
  uint64_t request_id;
  uint32_t kind;
  uint16_t length;
  uint8_t first;
} published;

static uint32_t counts[journal_invalid + 1];
/* What a consumer still on the old generation met after a restart. */
static uint32_t after_restart[journal_invalid + 1];
static uint32_t restarts_with_work_in_flight;

static void note(journal_result r) { counts[r]++; }

/* A generation other than current, from a menu around the boundaries. */
static uint64_t other_generation(prop_rng *rng, uint64_t current) {
  const uint64_t menu[] = {1, 2, 3, UINT64_MAX - 1, UINT64_MAX};
  for (;;) {
    const uint64_t g = menu[prop_below(rng, sizeof menu / sizeof menu[0])];
    if (g != current) {
      return g;
    }
  }
}

static uint16_t draw_length(prop_rng *rng) {
  const uint16_t menu[] = {0, 1, 2, 191, 192};
  return menu[prop_below(rng, sizeof menu / sizeof menu[0])];
}

static journal_item item_for(journal_kind kind, uint64_t id, uint16_t length,
                             uint8_t first, bool control,
                             uint8_t payload[static 192]) {
  memset(payload, 0, 192);
  for (uint16_t i = 0; i < length; i++) {
    payload[i] = (uint8_t)(first + i);
  }
  journal_item item = {.request_id = id,
                       .workload_id = id ^ 7u,
                       .deadline_ticks = id * 3u,
                       .payload_length = length,
                       .payload = payload};
  if (kind == journal_requests) {
    item.kind = control ? chryso_request_kind_cancel : chryso_request_kind_work;
  } else {
    item.kind =
        control ? chryso_completion_kind_rejected : chryso_completion_kind_work;
    item.status = control ? chryso_completion_status_cancelled
                          : chryso_completion_status_ok;
  }
  return item;
}

/* Random producer, consumer and restart schedules against the list model.
 *
 * Conservation (J1): across every restart of a run,
 *   published = taken + in_flight + dropped
 * where in_flight is head - acked of the live generation and dropped counts
 * the entries a restart left untaken. Checked after every step.
 *
 * Restart (J2): after journal_reset to g', a consumer still holding the old
 * generation g and its old ack never takes an entry: it reads corrupt (its
 * ack is past the new head, or too far behind it), empty, or stale, by the
 * journal's precedence, and the page is unchanged. A producer publishing
 * against an old ack past the new head reads corrupt and changes nothing.
 * Nothing published before the reset is ever taken after it. */
static void test_model(void) {
  prop_rng rng = prop_seed(11);
  static published log[4096];
  uint8_t payload[192];
  for (unsigned int run = 0; run < runs; run++) {
    const journal_kind kind =
        prop_chance(&rng, 50) ? journal_requests : journal_completions;
    const uint64_t generations[] = {1, 2, UINT64_MAX};
    uint64_t generation = generations[prop_below(&rng, 3)];
    journal_reset(&page, kind, 3, generation);
    uint64_t acked = 0;
    uint64_t head = 0;
    uint64_t next_id = 1;
    /* Totals across restarts, for conservation. */
    uint64_t published_total = 0;
    uint64_t taken_total = 0;
    uint64_t dropped_total = 0;
    /* The consumer left behind by the last restart, if any. */
    bool restarted = false;
    uint64_t old_generation = 0;
    uint64_t old_acked = 0;
    /* Ids at or below this were published before the last restart. */
    uint64_t last_old_id = 0;
    for (size_t step = 0; step < steps_per_run; step++) {
      const unsigned int what = (unsigned int)prop_below(&rng, 12);
      if (what < 5) {
        const bool control = prop_chance(&rng, 25);
        const uint16_t length = draw_length(&rng);
        const uint8_t first = (uint8_t)prop_below(&rng, 256);
        const journal_item item =
            item_for(kind, next_id, length, first, control, payload);
        const unsigned int reserve = control ? 0 : journal_work_reserve;
        const journal_result r = journal_publish(&page, acked, &item, reserve);
        note(r);
        const uint64_t in_flight = head - acked;
        /* Work stops with the reserve free, control at capacity. */
        const bool room = in_flight + reserve < capacity;
        CHECK_EQ_U64(r, room ? journal_ok : journal_full);
        if (r == journal_ok) {
          log[head % 4096] = (published){next_id, item.kind, length, first};
          head++;
          next_id++;
          published_total++;
        }
      } else if (what < 8) {
        chryso_journal_entry out;
        const journal_result r =
            journal_take(&page, kind, generation, acked, &scratch, &out);
        note(r);
        CHECK_EQ_U64(r, head == acked ? journal_empty : journal_ok);
        if (r == journal_ok) {
          /* The next entry taken is the next one published. */
          const published want = log[acked % 4096];
          CHECK_EQ_U64(out.sequence, acked + 1);
          CHECK_EQ_U64(out.generation, generation);
          CHECK_EQ_U64(out.request_id, want.request_id);
          CHECK_EQ_U64(out.kind, want.kind);
          CHECK_EQ_U64(out.payload_length, want.length);
          if (want.length > 0) {
            CHECK_EQ_U64(out.payload[0], want.first);
          }
          /* Nothing from before the last restart comes back. */
          CHECK(out.request_id > last_old_id);
          acked++;
          taken_total++;
        }
      } else if (what == 8) {
        /* A consumer of another generation changes nothing. */
        chryso_journal_entry out = {.request_id = 99};
        memcpy(&before, &page, sizeof page);
        const journal_result r =
            journal_take(&page, kind, generation + 1, acked, &scratch, &out);
        note(r);
        CHECK_EQ_U64(r, head == acked ? journal_empty : journal_stale);
        CHECK_EQ_U64(out.request_id, 99);
        CHECK(memcmp(&page, &before, sizeof page) == 0);
      } else if (what == 9) {
        /* The producer restarts on a new generation; whatever the consumer
         * had not taken is dropped, and both sides start from zero. */
        if (head != acked) {
          restarts_with_work_in_flight++;
        }
        restarted = true;
        old_generation = generation;
        old_acked = acked;
        last_old_id = next_id - 1;
        dropped_total += head - acked;
        generation = other_generation(&rng, generation);
        journal_reset(&page, kind, 3, generation);
        CHECK_EQ_U64(journal_head(&page), 0);
        head = 0;
        acked = 0;
      } else if (restarted) {
        /* The consumer and producer left on the old generation. */
        chryso_journal_entry out = {.request_id = 88};
        memcpy(&before, &page, sizeof page);
        const journal_result r = journal_take(&page, kind, old_generation,
                                              old_acked, &scratch, &out);
        note(r);
        after_restart[r]++;
        const journal_result want =
            old_acked > head || head - old_acked > capacity ? journal_corrupt
            : head == old_acked                             ? journal_empty
                                                            : journal_stale;
        CHECK_EQ_U64(r, want);
        CHECK_EQ_U64(out.request_id, 88);
        CHECK(memcmp(&page, &before, sizeof page) == 0);
        if (old_acked > head) {
          const bool control = prop_chance(&rng, 50);
          const journal_item item =
              item_for(kind, next_id, 1, 0, control, payload);
          const journal_result put = journal_publish(
              &page, old_acked, &item, control ? 0 : journal_work_reserve);
          note(put);
          CHECK_EQ_U64(put, journal_corrupt);
          CHECK(memcmp(&page, &before, sizeof page) == 0);
        }
      }
      CHECK_EQ_U64(published_total,
                   taken_total + (head - acked) + dropped_total);
    }
    /* Whatever the interleaving, everything published is taken in
     * order once the consumer catches up. */
    chryso_journal_entry out;
    while (journal_take(&page, kind, generation, acked, &scratch, &out) ==
           journal_ok) {
      CHECK_EQ_U64(out.request_id, log[acked % 4096].request_id);
      acked++;
      taken_total++;
    }
    CHECK_EQ_U64(acked, head);
    CHECK_EQ_U64(published_total, taken_total + dropped_total);
  }
}

/* An ack ahead of the head, or more than capacity behind it, is
 * corrupt on both sides and changes nothing. */
static void test_positions(void) {
  uint8_t payload[192];
  const journal_item item = item_for(journal_requests, 1, 4, 9, false, payload);
  for (uint64_t head = 0; head <= 2 * capacity; head++) {
    journal_reset(&page, journal_requests, 0, 5);
    atomic_store(&page.header.published_seq, head);
    const uint64_t bad[] = {head + 1, head + 2, UINT64_MAX,
                            head > capacity ? head - capacity - 1 : head + 3};
    for (size_t i = 0; i < sizeof bad / sizeof bad[0]; i++) {
      memcpy(&before, &page, sizeof page);
      chryso_journal_entry out = {.request_id = 77};
      const journal_result taken =
          journal_take(&page, journal_requests, 5, bad[i], &scratch, &out);
      const journal_result put = journal_publish(&page, bad[i], &item, 0);
      note(taken);
      note(put);
      CHECK_EQ_U64(taken, journal_corrupt);
      CHECK_EQ_U64(put, journal_corrupt);
      CHECK_EQ_U64(out.request_id, 77);
      CHECK(memcmp(&page, &before, sizeof page) == 0);
    }
  }
}

/* A head at UINT64_MAX is exhausted for good. */
static void test_exhaustion(void) {
  uint8_t payload[192];
  const journal_item item =
      item_for(journal_completions, 1, 0, 0, false, payload);
  journal_reset(&page, journal_completions, 1, 2);
  atomic_store(&page.header.published_seq, UINT64_MAX - 2);
  uint64_t acked = UINT64_MAX - 2;
  for (unsigned int i = 0; i < 6; i++) {
    const journal_result r = journal_publish(&page, acked, &item, 0);
    note(r);
    const uint64_t head = journal_head(&page);
    if (i < 2) {
      CHECK_EQ_U64(r, journal_ok);
    } else {
      CHECK_EQ_U64(r, journal_exhausted);
      CHECK_EQ_U64(head, UINT64_MAX);
    }
    acked = head;
  }
}

/* The checkers' precedence, highest first, as journalRules lists them. */
static unsigned int rank(chryso_abi_reject r) {
  switch (r) {
  case chryso_abi_reject_size:
    return 0;
  case chryso_abi_reject_magic:
    return 1;
  case chryso_abi_reject_version:
    return 2;
  case chryso_abi_reject_torn:
    return 3;
  case chryso_abi_reject_checksum:
    return 4;
  case chryso_abi_reject_reserved:
    return 5;
  case chryso_abi_reject_unknown_kind:
    return 6;
  case chryso_abi_reject_range:
    return 7;
  case chryso_abi_reject_ok:
    return 8;
  }
  return 8;
}

/* A valid wrapped journal, then a few random bytes changed. */
static void mutated_page(prop_rng *rng, journal_kind kind) {
  uint8_t payload[192];
  journal_reset(&page, kind, 2, 1 + prop_below(rng, 3));
  uint64_t acked = 0;
  const size_t published = prop_below(rng, 40);
  for (size_t i = 0; i < published; i++) {
    const journal_item item =
        item_for(kind, i + 1, draw_length(rng), (uint8_t)i,
                 prop_chance(rng, 20), payload);
    (void)journal_publish(&page, acked, &item, 0);
    if (journal_head(&page) - acked >= capacity - 1) {
      acked = journal_head(&page);
    }
  }
  const size_t edits = prop_below(rng, 4);
  for (size_t i = 0; i < edits; i++) {
    const size_t at = prop_below(rng, sizeof page);
    ((uint8_t *)&page)[at] = (uint8_t)prop_next(rng);
  }
}

/* The split checkers are the page checker, verdict for verdict. */
static void test_split(void) {
  prop_rng rng = prop_seed(23);
  for (unsigned int i = 0; i < 20 * runs; i++) {
    const journal_kind kind =
        prop_chance(&rng, 50) ? journal_requests : journal_completions;
    mutated_page(&rng, kind);
    const uint8_t *bytes = (const uint8_t *)&page;
    const chryso_abi_reject whole =
        kind == journal_requests
            ? chryso_check_request_journal(bytes, sizeof page)
            : chryso_check_completion_journal(bytes, sizeof page);
    chryso_abi_reject parts =
        kind == journal_requests
            ? chryso_check_request_journal_header(bytes, sizeof page)
            : chryso_check_completion_journal_header(bytes, sizeof page);
    const uint64_t head = chryso_abi_load_u64le(bytes + 24u);
    const uint64_t live = head < capacity ? head : capacity;
    for (uint64_t n = 0; n < live; n++) {
      const uint64_t sequence = head - live + n + 1u;
      const chryso_abi_reject entry =
          kind == journal_requests
              ? chryso_check_request_journal_entry(bytes, sizeof page, sequence)
              : chryso_check_completion_journal_entry(bytes, sizeof page,
                                                      sequence);
      if (rank(entry) < rank(parts)) {
        parts = entry;
      }
    }
    CHECK_EQ_U64(whole, parts);
  }
}

/* H: take accepts only the entry it asked for, whatever the page holds. */
static void test_hostile_producer(void) {
  prop_rng rng = prop_seed(31);
  for (unsigned int i = 0; i < 20 * runs; i++) {
    const journal_kind kind =
        prop_chance(&rng, 50) ? journal_requests : journal_completions;
    mutated_page(&rng, kind);
    if (prop_chance(&rng, 30)) {
      atomic_store(&page.header.published_seq, prop_next(&rng));
    }
    const uint64_t head = journal_head(&page);
    const uint64_t generation = page.header.generation;
    const uint64_t acked =
        head > 0 ? head - 1 - prop_below(&rng, head < 20 ? head : 20) : 0;
    memcpy(&before, &page, sizeof page);
    chryso_journal_entry out = {.request_id = 55};
    const journal_result r =
        journal_take(&page, kind, generation, acked, &scratch, &out);
    note(r);
    CHECK(memcmp(&page, &before, sizeof page) == 0);
    if (r == journal_ok) {
      CHECK_EQ_U64(out.sequence, acked + 1);
      CHECK_EQ_U64(out.generation, generation);
      CHECK(head - acked <= capacity);
    } else {
      CHECK_EQ_U64(out.request_id, 55);
    }
  }
}

/* Reach: every result occurred, so no law above held vacuously. */
static void test_reach(void) {
  for (journal_result r = journal_ok; r <= journal_invalid; r++) {
    CHECK(counts[r] > 0);
  }
  /* The restart law met each of its three outcomes, and restarts dropped
   * work that was still in flight. */
  CHECK(after_restart[journal_corrupt] > 0);
  CHECK(after_restart[journal_empty] > 0);
  CHECK(after_restart[journal_stale] > 0);
  CHECK(restarts_with_work_in_flight > 0);
}

/* --- differential traces ------------------------------------------------- */

static const char *result_name(journal_result r) {
  switch (r) {
  case journal_ok:
    return "ok";
  case journal_empty:
    return "empty";
  case journal_full:
    return "full";
  case journal_corrupt:
    return "corrupt";
  case journal_stale:
    return "stale";
  case journal_exhausted:
    return "exhausted";
  case journal_invalid:
    return "invalid";
  }
  return "invalid";
}

/* One seeded schedule as lines chryso_journal replays: every operation with
 * its inputs and the result C gave. Acks are the consumer's own, so a trace
 * also carries the corrupt and stale cases a correct consumer can meet. */
static void emit_trace(FILE *out, uint64_t seed) {
  prop_rng rng = prop_seed(seed + 1);
  uint8_t payload[192];
  const journal_kind kind =
      prop_chance(&rng, 50) ? journal_requests : journal_completions;
  const uint64_t generations[] = {1, 2, UINT64_MAX};
  uint64_t generation = generations[prop_below(&rng, 3)];
  journal_reset(&page, kind, 3, generation);
  fprintf(out, "init kind=%s generation=%llu capacity=%llu reserve=%u\n",
          kind == journal_requests ? "requests" : "completions",
          (unsigned long long)generation, (unsigned long long)capacity,
          journal_work_reserve);
  uint64_t acked = 0;
  uint64_t next_id = 1;
  /* The consumer left behind by the last restart: it keeps taking with its
   * old generation and ack, which the model must answer the same way. */
  bool restarted = false;
  uint64_t old_generation = 0;
  uint64_t old_acked = 0;
  for (size_t step = 0; step < steps_per_run; step++) {
    const unsigned int what = (unsigned int)prop_below(&rng, 14);
    if (what < 6) {
      const bool control = prop_chance(&rng, 25);
      const uint16_t length = draw_length(&rng);
      const uint8_t first = (uint8_t)prop_below(&rng, 256);
      const journal_item item =
          item_for(kind, next_id, length, first, control, payload);
      const unsigned int reserve = control ? 0 : journal_work_reserve;
      const journal_result r = journal_publish(&page, acked, &item, reserve);
      fprintf(out,
              "publish id=%llu control=%u length=%u first=%u acked=%llu %s\n",
              (unsigned long long)next_id, control ? 1u : 0u, length, first,
              (unsigned long long)acked, result_name(r));
      if (r == journal_ok) {
        next_id++;
      }
    } else if (what < 10) {
      chryso_journal_entry got = {};
      const journal_result r =
          journal_take(&page, kind, generation, acked, &scratch, &got);
      if (r == journal_ok) {
        fprintf(
            out,
            "take generation=%llu acked=%llu ok id=%llu length=%u first=%u\n",
            (unsigned long long)generation, (unsigned long long)acked,
            (unsigned long long)got.request_id, got.payload_length,
            got.payload_length > 0 ? got.payload[0] : 0u);
        acked++;
      } else {
        fprintf(out, "take generation=%llu acked=%llu %s\n",
                (unsigned long long)generation, (unsigned long long)acked,
                result_name(r));
      }
    } else if (what == 10) {
      chryso_journal_entry got = {};
      const journal_result r =
          journal_take(&page, kind, generation + 1, acked, &scratch, &got);
      fprintf(out, "take generation=%llu acked=%llu %s\n",
              (unsigned long long)(generation + 1), (unsigned long long)acked,
              result_name(r));
    } else if (what == 12) {
      old_generation = generation;
      old_acked = acked;
      restarted = true;
      generation = other_generation(&rng, generation);
      journal_reset(&page, kind, 3, generation);
      acked = 0;
      fprintf(out, "restart generation=%llu capacity=%llu reserve=%u\n",
              (unsigned long long)generation, (unsigned long long)capacity,
              journal_work_reserve);
    } else if (what == 13) {
      if (restarted) {
        chryso_journal_entry got = {};
        const journal_result r = journal_take(&page, kind, old_generation,
                                              old_acked, &scratch, &got);
        fprintf(out, "take generation=%llu acked=%llu %s\n",
                (unsigned long long)old_generation,
                (unsigned long long)old_acked, result_name(r));
      }
    } else {
      /* An ack the consumer never earned: ahead of the head. */
      const uint64_t wild = journal_head(&page) + 1 + prop_below(&rng, 3);
      chryso_journal_entry got = {};
      const journal_result r =
          journal_take(&page, kind, generation, wild, &scratch, &got);
      fprintf(out, "take generation=%llu acked=%llu %s\n",
              (unsigned long long)generation, (unsigned long long)wild,
              result_name(r));
    }
  }
  fprintf(out, "end head=%llu\n", (unsigned long long)journal_head(&page));
}

static constexpr unsigned int trace_count = 64;

static bool emit_traces(const char *dir) {
  char path[512];
  for (unsigned int t = 0; t < trace_count; t++) {
    if (snprintf(path, sizeof path, "%s/trace_%03u.txt", dir, t) >=
        (int)sizeof path) {
      return false;
    }
    FILE *out = fopen(path, "w");
    if (out == nullptr) {
      return false;
    }
    emit_trace(out, t);
    if (fclose(out) != 0) {
      return false;
    }
  }
  if (snprintf(path, sizeof path, "%s/manifest.txt", dir) >= (int)sizeof path) {
    return false;
  }
  FILE *manifest = fopen(path, "w");
  if (manifest == nullptr) {
    return false;
  }
  fprintf(manifest, "journal-traces 2\ncount %u\n", trace_count);
  return fclose(manifest) == 0;
}

int main(int argc, char **argv) {
  if (argc == 3 && strcmp(argv[1], "--traces") == 0) {
    return emit_traces(argv[2]) ? 0 : 1;
  }
  test_model();
  test_positions();
  test_exhaustion();
  test_split();
  test_hostile_producer();
  test_reach();
  return check_finish("journal");
}
