/* Laws of the worker's identity gate (identity_gate.h lists them with their
 * planted defects). The byte-level rules are the generated checker's and are
 * held to the golden vectors elsewhere; this suite holds the gate's own
 * decisions: dormancy, the slot and class cross-check, the reason it names,
 * and the slot name parser. */
#include "check.h"
#include "identity_gate.h"
#include "identity_writer.h"
#include "prop.h"

#include <stdio.h>
#include <string.h>

static constexpr uint16_t slot = 3;
static constexpr uint16_t klass = 0;

/* Pages are sealed with the BEAM's own seal (identity_writer.h), so a
 * broken field still passes the CRC and reaches the rule under test. */
static void seal(uint8_t page[static sizeof(chryso_worker_identity)]) {
  identity_seal(page);
}

static void sample(uint8_t page[static sizeof(chryso_worker_identity)]) {
  memset(page, 0, sizeof(chryso_worker_identity));
  const chryso_worker_identity_header h = {
      .magic = chryso_magic_worker_identity,
      .abi_version = chryso_abi_version,
      .slot = slot,
      .class = klass,
      .generation = 7,
      .workload_ref = 11,
      .desired = chryso_slot_desired_run,
  };
  memcpy(page, &h, sizeof h);
  seal(page);
}

static void put(uint8_t *page, size_t at, uint64_t value, size_t width) {
  for (size_t i = 0; i < width; i++) {
    page[at + i] = (uint8_t)(value >> (8 * i));
  }
}

#define AT(field) offsetof(chryso_worker_identity_header, field)
#define WIDTH(field) sizeof(((chryso_worker_identity_header *)nullptr)->field)

/* One edit of the sample and the verdict it must get. */
typedef struct {
  const char *name;
  size_t at;
  size_t width;
  uint64_t value;
  /* Add value to the field instead of storing it. */
  bool add;
  bool reseal;
  worker_identity_kind kind;
  chryso_worker_fail_reason reason;
} edit_case;

static const edit_case edits[] = {
    {"sample", 0, 0, 0, false, false, worker_identity_valid,
     chryso_worker_fail_reason_none},
    {"magic", AT(magic), 8, 1, false, true, worker_identity_invalid,
     chryso_worker_fail_reason_identity_magic},
    {"version", AT(abi_version), 4, 2, false, true, worker_identity_invalid,
     chryso_worker_fail_reason_identity_version},
    {"generation 0", AT(generation), 8, 0, false, true, worker_identity_invalid,
     chryso_worker_fail_reason_identity_generation},
    {"generation max", AT(generation), 8, UINT64_MAX, false, true,
     worker_identity_valid, chryso_worker_fail_reason_none},
    {"torn body", AT(workload_ref), 8, 12, false, false,
     worker_identity_invalid, chryso_worker_fail_reason_identity_checksum},
    {"crc off by one", AT(crc32), 4, 1, true, false, worker_identity_invalid,
     chryso_worker_fail_reason_identity_checksum},
    {"reserved", AT(reserved), 1, 1, false, false, worker_identity_invalid,
     chryso_worker_fail_reason_identity_reserved},
    {"tail", sizeof(chryso_worker_identity) - 1, 1, 1, false, false,
     worker_identity_invalid, chryso_worker_fail_reason_identity_reserved},
    {"desired unset", AT(desired), 4, 0, false, false, worker_identity_invalid,
     chryso_worker_fail_reason_identity_desired},
    {"desired drain", AT(desired), 4, chryso_slot_desired_drain, false, false,
     worker_identity_valid, chryso_worker_fail_reason_none},
    {"desired past", AT(desired), 4, 3, false, false, worker_identity_invalid,
     chryso_worker_fail_reason_identity_desired},
    {"round", AT(round), 8, UINT64_MAX, false, false, worker_identity_valid,
     chryso_worker_fail_reason_none},
    {"other slot", AT(slot), 2, slot + 1, false, true, worker_identity_invalid,
     chryso_worker_fail_reason_identity_slot},
    {"slot 0", AT(slot), 2, 0, false, true, worker_identity_invalid,
     chryso_worker_fail_reason_identity_slot},
    {"other class", AT(class), 2, 1, false, true, worker_identity_invalid,
     chryso_worker_fail_reason_identity_class},
};

/* Each edit gets exactly its stated verdict and reason. */
static void test_edits(void) {
  static uint8_t page[sizeof(chryso_worker_identity)];
  for (size_t i = 0; i < sizeof edits / sizeof edits[0]; i++) {
    const edit_case *e = &edits[i];
    sample(page);
    if (e->width != 0) {
      const uint64_t base = e->add ? chryso_abi_load_u32le(page + e->at) : 0;
      put(page, e->at, base + e->value, e->width);
    }
    if (e->reseal) {
      seal(page);
    }
    const worker_identity_verdict v = worker_identity_check(page, slot, klass);
    if (v.kind != e->kind || v.reason != e->reason) {
      printf("identity_gate: %s gave kind %d reason %u\n", e->name, v.kind,
             (unsigned)v.reason);
    }
    CHECK(v.kind == e->kind);
    CHECK_EQ_U64(v.reason, e->reason);
    /* A valid verdict never carries a reason, and an invalid one always does.
     */
    CHECK((v.kind == worker_identity_invalid) ==
          (v.reason != chryso_worker_fail_reason_none));
  }
}

/* An all-zero body is dormant whatever the rest holds, and any written
 * body byte makes the page judged rather than dormant. */
static void test_dormant(void) {
  static uint8_t page[sizeof(chryso_worker_identity)];
  memset(page, 0, sizeof page);
  CHECK(worker_identity_check(page, slot, klass).kind ==
        worker_identity_dormant);
  /* The run-time words may be set before the body: still dormant. */
  put(page, AT(round), 5, 8);
  put(page, AT(desired), chryso_slot_desired_run, 4);
  CHECK(worker_identity_check(page, slot, klass).kind ==
        worker_identity_dormant);
  constexpr size_t body = offsetof(chryso_worker_identity_header, desired);
  for (size_t at = 0; at < body; at++) {
    memset(page, 0, sizeof page);
    page[at] = 0x5a;
    const worker_identity_verdict v = worker_identity_check(page, slot, klass);
    CHECK(v.kind == worker_identity_invalid);
  }
}

/* Only "worker<k>", k below the count, no leading zero, terminated. */
static void test_names(void) {
  const struct {
    const char *name;
    bool ok;
    uint16_t slot;
  } names[] = {
      {"worker0", true, 0},
      {"worker15", true, 15},
      {"worker7", true, 7},
      {"worker16", false, 0},
      {"worker", false, 0},
      {"worker07", false, 0},
      {"worker1a", false, 0},
      {"workers1", false, 0},
      {"Worker1", false, 0},
      {"worker-1", false, 0},
      {"root", false, 0},
      {"", false, 0},
      {"worker99999999999", false, 0},
  };
  for (size_t i = 0; i < sizeof names / sizeof names[0]; i++) {
    char buf[64] = {};
    memcpy(buf, names[i].name, strlen(names[i].name));
    uint16_t got = 0xffff;
    const bool ok = worker_slot_of_name(buf, sizeof buf, 16, &got);
    CHECK_EQ_U64(ok, names[i].ok);
    CHECK_EQ_U64(got, names[i].ok ? names[i].slot : 0xffff);
  }
  /* Unterminated within cap: refused, however valid the prefix reads. */
  const char cut[8] = {'w', 'o', 'r', 'k', 'e', 'r', '1', '2'};
  uint16_t got = 0;
  CHECK(!worker_slot_of_name(cut, sizeof cut, 16, &got));
  CHECK(worker_slot_of_name("worker1", 8, 16, &got) && got == 1);
  /* Classes: the small slots first. */
  CHECK_EQ_U64(worker_class_of(0, 12), 0);
  CHECK_EQ_U64(worker_class_of(11, 12), 0);
  CHECK_EQ_U64(worker_class_of(12, 12), 1);
  CHECK_EQ_U64(worker_class_of(15, 12), 1);
}

/* Validity over random assignments: a page for any slot and class, at any
 * generation, judged by any PD. The reference is the gate's contract written
 * directly: valid exactly when the generated checker accepts the page and its
 * slot and class are the judging PD's. Generations and slots come from menus
 * that reach the boundaries (0, 1, the last slot, past it, the maximum). */
static void test_random_assignments(void) {
  static uint8_t page[sizeof(chryso_worker_identity)];
  const uint64_t generations[] = {0, 1, 2, UINT64_MAX - 1, UINT64_MAX};
  const uint16_t slots[] = {0, 1, 11, 12, 15, 16, UINT16_MAX};
  for (uint64_t seed = 1; seed <= 2000; seed++) {
    prop_rng rng = prop_seed(seed);
    sample(page);
    const uint16_t page_slot =
        slots[prop_below(&rng, sizeof slots / sizeof slots[0])];
    const uint16_t page_class = (uint16_t)prop_below(&rng, 3);
    const uint64_t generation = prop_chance(&rng, 50)
                                    ? generations[prop_below(&rng, 5)]
                                    : prop_next(&rng);
    put(page, AT(slot), page_slot, 2);
    put(page, AT(class), page_class, 2);
    put(page, AT(generation), generation, 8);
    put(page, AT(desired), prop_below(&rng, 4), 4);
    put(page, AT(round), prop_next(&rng), 8);
    if (prop_chance(&rng, 90)) {
      seal(page);
    }
    const uint16_t pd_slot =
        slots[prop_below(&rng, sizeof slots / sizeof slots[0])];
    const uint16_t pd_class = (uint16_t)prop_below(&rng, 2);
    const bool bytes_ok =
        chryso_check_worker_identity(page, sizeof page) == chryso_abi_reject_ok;
    const bool want =
        bytes_ok && page_slot == pd_slot && page_class == pd_class;
    const worker_identity_verdict v =
        worker_identity_check(page, pd_slot, pd_class);
    CHECK_EQ_U64(v.kind == worker_identity_valid, want);
    CHECK(v.kind != worker_identity_dormant);
  }
}

/* Slot names against a reference parser: random names over the characters a
 * slot name uses, plus strays, parse exactly when they equal "worker<k>"
 * written with %u for some k below the slot count. */
static void test_random_names(void) {
  static const char alphabet[] = "workerWO0123456789x-";
  for (uint64_t seed = 1; seed <= 20000; seed++) {
    prop_rng rng = prop_seed(seed);
    char name[16] = {};
    size_t len = 0;
    if (prop_chance(&rng, 40)) {
      /* Near-misses of canonical names are where the parser can go wrong. */
      len = (size_t)snprintf(name, sizeof name, "worker%u",
                             (unsigned)prop_below(&rng, 40));
      if (prop_chance(&rng, 30) && len + 1 < sizeof name) {
        name[len++] = alphabet[prop_below(&rng, sizeof alphabet - 1)];
      }
    } else {
      len = prop_below(&rng, sizeof name - 1);
      for (size_t i = 0; i < len; i++) {
        name[i] = alphabet[prop_below(&rng, sizeof alphabet - 1)];
      }
    }
    const unsigned int count = 1 + (unsigned)prop_below(&rng, 20);
    bool want = false;
    uint16_t want_slot = 0;
    for (unsigned int k = 0; k < count; k++) {
      char canonical[16] = {};
      (void)snprintf(canonical, sizeof canonical, "worker%u", k);
      if (strcmp(canonical, name) == 0) {
        want = true;
        want_slot = (uint16_t)k;
      }
    }
    uint16_t got = UINT16_MAX;
    const bool ok = worker_slot_of_name(name, sizeof name, count, &got);
    CHECK_EQ_U64(ok, want);
    CHECK_EQ_U64(got, want ? want_slot : UINT16_MAX);
  }
}

int main(void) {
  test_edits();
  test_dormant();
  test_names();
  test_random_assignments();
  test_random_names();
  return check_finish("identity_gate");
}
