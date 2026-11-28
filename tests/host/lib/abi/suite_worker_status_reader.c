/* Laws of the worker status reader (worker_status_reader.h lists them with
 * their planted defects). The writer is the worker's own, boot_machine.c, so
 * every published page here is one a worker can leave. */
#include "boot_machine.h"
#include "check.h"
#include "prop.h"
#include "worker_status_reader.h"

#include <stdatomic.h>
#include <string.h>

static chryso_worker_status shared;
static chryso_worker_status scratch;
static chryso_worker_status output;

/* The pages a run published, so the copy law can ask whether a copy is one
 * of them. */
static constexpr size_t max_published = 64;
static chryso_worker_status published[max_published];
static size_t published_count;

static void remember(void) {
  if (published_count < max_published) {
    published[published_count++] = shared;
  }
}

static bool was_published(const chryso_worker_status *page) {
  for (size_t i = 0; i < published_count; i++) {
    if (memcmp(&published[i], page, sizeof(*page)) == 0) {
      return true;
    }
  }
  return false;
}

static worker_status_fields fields;

/* What a worker publishes, drawn per run: any slot and class, generations
 * from a boundary menu or anywhere, any CRC and round. */
static worker_status_fields draw_fields(prop_rng *rng) {
  const uint64_t generations[] = {1, 2, UINT64_MAX - 1, UINT64_MAX};
  return (worker_status_fields){
      .slot = (uint16_t)prop_below(rng, 64),
      .klass = (uint16_t)prop_below(rng, 2),
      .generation = prop_chance(rng, 50) ? generations[prop_below(rng, 4)]
                                         : prop_next(rng),
      .identity_crc32 = (uint32_t)prop_next(rng),
      .round_echo = prop_next(rng),
  };
}

/* A fresh incarnation that has published a few times. */
static worker_boot boot_some(prop_rng *rng) {
  memset(&shared, 0, sizeof shared);
  published_count = 0;
  fields = draw_fields(rng);
  worker_boot b = worker_boot_new(64);
  CHECK(worker_status_begin(&shared, &b, &fields));
  remember();
  CHECK(worker_boot_apply(&b, worker_boot_identity_valid,
                          chryso_worker_fail_reason_none));
  const size_t n = prop_below(rng, 4);
  for (size_t i = 0; i < n; i++) {
    b.scrubbed += 1;
    CHECK(worker_status_publish(&shared, &b, &fields));
    remember();
  }
  return b;
}

/* A copy split across a publication. begin sees one page, the writer
 * then publishes (or stops half way, with an odd sequence), and the scratch
 * copy is any mix of the old and new bytes. Only a copy no write overlapped
 * may come back ok, and then it equals a published page. */
static void test_split_copies(void) {
  for (uint64_t seed = 1; seed <= 500; seed++) {
    prop_rng rng = prop_seed(seed);
    worker_boot b = boot_some(&rng);
    const chryso_worker_status before = shared;
    uint64_t seq = 0;
    CHECK(worker_status_copy_begin(&shared, &scratch, &seq));
    const unsigned int writer = (unsigned int)prop_below(&rng, 3);
    if (writer >= 1) {
      b.scrubbed += 1;
      CHECK(worker_status_publish(&shared, &b, &fields));
      remember();
    }
    if (writer == 2) {
      /* Stopped half way: the next write opened and never closed. */
      atomic_store(&shared.header.status_seq,
                   atomic_load(&shared.header.status_seq) + 1);
    }
    /* The copy itself straddles: each byte from before or after. */
    if (writer >= 1) {
      uint8_t *s = (uint8_t *)&scratch;
      const uint8_t *now = (const uint8_t *)&shared;
      const uint8_t *old = (const uint8_t *)&before;
      for (size_t i = 0; i < sizeof scratch; i++) {
        s[i] = prop_chance(&rng, 50) ? now[i] : old[i];
      }
    }
    memset(&output, 0x5a, sizeof output);
    const worker_status_read_result r =
        worker_status_copy_finish(&shared, &scratch, &output, seq);
    if (writer == 0) {
      CHECK(r == worker_status_read_ok);
    } else {
      CHECK(r == worker_status_read_torn);
    }
    if (r == worker_status_read_ok) {
      CHECK(was_published(&output));
    }
  }
}

/* A never-written page is dormant and handed out as zeros. */
static void test_dormant(void) {
  memset(&shared, 0, sizeof shared);
  memset(&output, 0x5a, sizeof output);
  CHECK(worker_status_read(&shared, &scratch, &output, sizeof output, 3) ==
        worker_status_read_dormant);
  for (size_t i = 0; i < sizeof output; i++) {
    CHECK(((const uint8_t *)&output)[i] == 0);
  }
}

/* The verdict: a page whose sequence never settles even is torn, for
 * any odd sequence and any attempt budget, and output is left alone. */
static void test_torn_verdict(void) {
  for (uint64_t seed = 1; seed <= 200; seed++) {
    prop_rng rng = prop_seed(seed);
    (void)boot_some(&rng);
    atomic_store(&shared.header.status_seq, prop_next(&rng) | 1u);
    memset(&output, 0x5a, sizeof output);
    const chryso_worker_status untouched = output;
    CHECK(worker_status_read(&shared, &scratch, &output, sizeof output,
                             (unsigned int)prop_below(&rng, 6)) ==
          worker_status_read_torn);
    CHECK(memcmp(&output, &untouched, sizeof output) == 0);
  }
}

/* The encoding: whatever the buffer held, the in-band torn form is one
 * the generated checker reads as torn, never valid and never dormant. */
static void test_torn_encoding(void) {
  for (uint64_t seed = 1; seed <= 200; seed++) {
    prop_rng rng = prop_seed(seed);
    uint8_t *bytes = (uint8_t *)&output;
    for (size_t i = 0; i < sizeof output; i++) {
      bytes[i] = (uint8_t)prop_next(&rng);
    }
    worker_status_mark_torn(&output);
    CHECK(chryso_check_worker_status(bytes, sizeof output) ==
          chryso_abi_reject_torn);
  }
}

/* Behind sequence 0: any nonzero byte anywhere but the sequence makes
 * the page invalid, never dormant. No writer leaves that, since its first
 * store is the odd sequence. */
static void test_junk_behind_zero(void) {
  constexpr size_t seq_at = offsetof(chryso_worker_status, header.status_seq);
  constexpr size_t seq_end = seq_at + sizeof(uint64_t);
  prop_rng rng = prop_seed(11);
  for (size_t at = 0; at < sizeof shared; at++) {
    if (at >= seq_at && at < seq_end) {
      continue;
    }
    memset(&shared, 0, sizeof shared);
    ((uint8_t *)&shared)[at] = (uint8_t)(1 + prop_below(&rng, 255));
    CHECK(worker_status_read(&shared, &scratch, &output, sizeof output, 3) ==
          worker_status_read_invalid);
  }
}

/* A published page the checker rejects: a flipped magic, an undeclared
 * phase, a reason outside failed, a nonzero reserved byte. Each is stable,
 * so the verdict is invalid. */
static void test_stable_rejects(void) {
  for (uint64_t seed = 1; seed <= 200; seed++) {
    prop_rng rng = prop_seed(seed);
    (void)boot_some(&rng);
    switch (prop_below(&rng, 4)) {
    case 0:
      shared.header.magic ^= UINT64_C(1) << prop_below(&rng, 64);
      break;
    case 1:
      shared.header.phase = 8 + (uint32_t)prop_below(&rng, 100);
      break;
    case 2:
      shared.header.fail_reason = 1 + (uint32_t)prop_below(&rng, 9);
      break;
    default:
      shared.reserved_tail[prop_below(&rng, sizeof shared.reserved_tail)] = 1;
      break;
    }
    CHECK(worker_status_read(&shared, &scratch, &output, sizeof output, 3) ==
          worker_status_read_invalid);
  }
}

static void test_bounds(void) {
  CHECK(worker_status_read(nullptr, &scratch, &output, sizeof output, 3) ==
        worker_status_read_size);
  CHECK(worker_status_read(&shared, &shared, &output, sizeof output, 3) ==
        worker_status_read_size);
  CHECK(worker_status_read(&shared, &scratch, &scratch, sizeof output, 3) ==
        worker_status_read_size);
  CHECK(worker_status_read(&shared, &scratch, &output, sizeof output - 1, 3) ==
        worker_status_read_size);
}

int main(void) {
  test_split_copies();
  test_dormant();
  test_torn_verdict();
  test_torn_encoding();
  test_junk_behind_zero();
  test_stable_rejects();
  test_bounds();
  return check_finish("worker_status_reader");
}
