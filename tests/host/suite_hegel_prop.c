/*
 * Laws of the Hegel harness (hegel_prop.h), each with the planted defect that
 * kills it, on a copy of the tree:
 *
 * - a failing body is a failure with a blob, shrunk to the boundary.
 *   Defect: complete() reports an interesting case as valid.
 * - the blob replays that failure.
 *   Defect: hp_run ignores config.replay and explores.
 * - one seed draws one sequence.
 *   Defect: configure() leaves has_seed false.
 * - a draw past the choice budget is an overrun, never valid.
 *   Defect: hp_below ignores HEGEL_E_STOP_TEST.
 * - a machine failure shrinks to the rules that reach it.
 *   Defect: hp_machine_next never ends its round.
 */
#include "check.h"
#include "hegel_prop.h"

#include <string.h>

/* Fails from 500 up, so the smallest counterexample is 500. */
typedef struct {
  uint64_t last_failing;
} threshold_seen;

static void threshold(hp_case *c, void *ctx) {
  threshold_seen *seen = ctx;
  const uint64_t x = hp_below(c, 1000);
  if (!hp_stopped(c) && x >= 500) {
    seen->last_failing = x;
    hp_fail(c, "x >= 500");
  }
}

static void test_failure_shrinks_and_replays(void) {
  threshold_seen seen = {};
  hp_result first = {};
  hp_run(&(hp_config){.name = "failure", .seed = 1, .cases = 200}, threshold,
         &seen, &first);
  CHECK_EQ_U64(first.verdict, hp_failed);
  CHECK(first.interesting > 0);
  CHECK(first.blob[0] != '\0');
  /* libhegel replays the shrunk case last. */
  CHECK_EQ_U64(seen.last_failing, 500);

  threshold_seen again = {};
  hp_result replayed = {};
  hp_run(
      &(hp_config){
          .name = "replay", .seed = 2, .cases = 200, .replay = first.blob},
      threshold, &again, &replayed);
  CHECK_EQ_U64(replayed.verdict, hp_failed);
  CHECK_EQ_U64(again.last_failing, 500);
  /* A replay runs the recorded case, never a fresh exploration. */
  CHECK(replayed.valid == 0);
}

/* Every draw of the run, folded in order. The first case alone proves
 * nothing: libhegel starts from the simplest case, whatever the seed. */
typedef struct {
  uint64_t hash;
  uint64_t draws;
} run_draws;

static void record(hp_case *c, void *ctx) {
  run_draws *seen = ctx;
  for (size_t i = 0; i < 8; i++) {
    const uint64_t x = hp_below(c, UINT64_C(1) << 62);
    /* FNV-1a over the value's bytes. */
    for (size_t b = 0; b < 8; b++) {
      seen->hash ^= (x >> (8 * b)) & 0xff;
      seen->hash *= UINT64_C(0x100000001b3);
    }
    seen->draws++;
  }
}

static void run_seed(const char *name, uint64_t seed, run_draws *seen) {
  hp_result r = {};
  *seen = (run_draws){.hash = UINT64_C(0xcbf29ce484222325)};
  hp_run(&(hp_config){.name = name, .seed = seed, .cases = 50}, record, seen,
         &r);
  CHECK_EQ_U64(r.verdict, hp_passed);
}

static void test_seed_fixes_the_sequence(void) {
  run_draws a = {};
  run_draws b = {};
  run_draws other = {};
  run_seed("seed-a", 42, &a);
  run_seed("seed-a-again", 42, &b);
  run_seed("seed-b", 43, &other);
  CHECK(a.draws > 8);
  CHECK_EQ_U64(a.draws, b.draws);
  CHECK_EQ_U64(a.hash, b.hash);
  /* The seed drives the run, so another seed draws another sequence. */
  CHECK(a.hash != other.hash);
}

/* Draws until the engine stops the case. */
static void unbounded(hp_case *c, void *ctx) {
  (void)ctx;
  for (uint64_t i = 0; i < UINT64_C(10000000) && !hp_stopped(c); i++) {
    (void)hp_below(c, UINT64_C(1) << 62);
  }
}

static void test_budget_is_an_overrun(void) {
  hp_result r = {};
  hp_run(&(hp_config){.name = "overrun", .seed = 3, .cases = 10}, unbounded,
         nullptr, &r);
  CHECK(r.overrun > 0);
  CHECK_EQ_U64(r.valid, 0);
  CHECK(r.verdict != hp_passed);
}

/* Rule 3 of five fails on its fourth call, so the shrunk machine runs
 * rule 3 four times and nothing else. */
typedef struct {
  uint64_t last_steps;
  uint64_t last_threes;
} machine_seen;

static void machine(hp_case *c, void *ctx) {
  machine_seen *seen = ctx;
  static const char *const names[] = {"a", "b", "c", "d", "e"};
  static const double weights[] = {1.0, 1.0, 1.0, 1.0, 1.0};
  hp_machine *m = hp_machine_new(c, 50, names, weights, 5);
  uint64_t steps = 0;
  uint64_t threes = 0;
  for (int64_t rule = hp_machine_next(c, m); rule >= 0;
       rule = hp_machine_next(c, m)) {
    steps++;
    threes += rule == 3;
    if (threes == 4) {
      seen->last_steps = steps;
      seen->last_threes = threes;
      hp_fail(c, "rule 3 ran four times");
      break;
    }
  }
  hp_machine_free(c, m);
}

static void test_machine_shrinks_to_its_rules(void) {
  machine_seen seen = {};
  hp_result r = {};
  hp_run(&(hp_config){.name = "machine", .seed = 5, .cases = 200}, machine,
         &seen, &r);
  CHECK_EQ_U64(r.verdict, hp_failed);
  CHECK_EQ_U64(seen.last_threes, 4);
  CHECK_EQ_U64(seen.last_steps, 4);
}

int main(void) {
  test_failure_shrinks_and_replays();
  test_seed_fixes_the_sequence();
  test_budget_is_an_overrun();
  test_machine_shrinks_to_its_rules();
  return check_finish("hegel_prop");
}
