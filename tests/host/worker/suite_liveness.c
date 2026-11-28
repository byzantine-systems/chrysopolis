/* liveness.h: the worker's half of a liveness round, then one slot's rounds
 * end to end, from the BEAM's bump to the worker's answer, as traces the
 * Erlang window replays (apps/chryso_core/test/prop_liveness_traces.erl).
 *
 * The unit, over random looks against the header's rule table:
 *
 * - answer: ready and not stalled, a round above the echo is answered with
 *   exactly that round
 * - stall: a stall never answers or stamps
 * - echo: the echo never decreases, even when the word is lowered
 * - phase: a worker that is not serving (ready, draining or drained) never
 *   answers
 * - stamp: the stamp never decreases, even when the counter is drawn going
 *   back
 *
 * The world: one slot, with identity pages from the shared writer, bumps
 * through the real runtime_pool_round_decide, the worker through the real
 * worker_live_on_wake, and a counter every action advances. On ok the world
 * reads the counter, then stores the round, then queues a wake, as
 * runtime_pool_dev.c does. A worker mode is drawn per run (idle answers
 * every wake, spin also moves progress, stall never answers or moves, slow
 * drops every other wake, dead never wakes), and an adversary adds refused
 * bumps (another generation, a slot past the pool), lost replies, dropped
 * wakes, torn reads, reads before the wake and new generations, which zero
 * the round and clear the worker. hang_rounds and grace_rounds are drawn per
 * run.
 *
 * Each round ends with C's own account of it, from what happened rather
 * than from the page: answered when a readable read followed the worker's
 * answer to this round's bump, moved when a readable read showed progress
 * above the last one read before the bump, silent when reads told neither,
 * nothing with no readable read, and the bump's refusal or loss. In C the
 * world also checks that echo, stamp and progress never go back within a
 * generation, and that the round moved by exactly the applied bumps.
 *
 * Trace lines (--traces DIR writes 64 seeded runs and a manifest):
 *   config <hang_rounds> <grace_rounds>
 *   start <generation> <initial_round>
 *   bump ok <round> <ticks> | bump refused <reason> | bump lost
 *   wake answer | wake quiet | wake dropped
 *   work (a spinning worker published progress)
 *   read <generation> <echo> <progress> <ticks> | read torn
 *   close answered | moved | silent | nothing | refused | lost
 *   end <round>
 *
 * Review against the property-test failure modes: rounds and counters reach
 * UINT64_MAX, every phase and activity is drawn, the invalid direction is a
 * lowered word and a counter going back, and the world's knobs are drawn per
 * run. Reach counters require every rule, every bump result and every round
 * outcome.
 *
 * Planted defects, each killed by the law named:
 *   answer only while spinning (idle silent)          answer
 *   the stall branch removed (stall echoes)           stall
 *   answer when round != echo                         echo
 *   the phase check dropped                           phase
 *   a draining worker kept quiet                      phase
 *   ticks = now                                       stamp
 *   the counter read after the wake (wrong order)     the Erlang replay
 *   a refused bump counted as applied                 round accounting
 */
#include "check.h"
#include "prop.h"

#include "identity_writer.h"
#include "liveness.h"
#include "runtime_pool_device.h"

#include <inttypes.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

static const char suite_name[] = "liveness";

static constexpr size_t activity_count = worker_live_other + 1;

static uint64_t pick(prop_rng *rng, const uint64_t *menu, size_t n) {
  return prop_chance(rng, 70) ? menu[prop_below(rng, n)] : prop_next(rng);
}

/* ---- the unit ---- */

typedef enum : uint8_t {
  rule_not_ready,
  rule_stall,
  rule_old_round,
  rule_answer,
  rule_count,
} rule;

static uint64_t reach_rule[rule_count];

static void test_activity_of(void) {
  CHECK_EQ_U64(worker_live_activity_of(0), worker_live_idle);
  CHECK_EQ_U64(worker_live_activity_of(chryso_native_workload_spin),
               worker_live_spin);
  CHECK_EQ_U64(worker_live_activity_of(chryso_native_workload_stall),
               worker_live_stall);
  CHECK_EQ_U64(worker_live_activity_of(chryso_native_workload_echo),
               worker_live_other);
  CHECK_EQ_U64(worker_live_activity_of(chryso_native_workload_checksum),
               worker_live_other);
  CHECK_EQ_U64(worker_live_activity_of(UINT32_MAX), worker_live_other);
}

static bool unit_holds(prop_rng *rng) {
  static const uint64_t round_menu[] = {0, 1, 2, UINT64_MAX - 1, UINT64_MAX};
  static const uint32_t phases[] = {
      chryso_worker_phase_unset,     chryso_worker_phase_booting,
      chryso_worker_phase_scrubbing, chryso_worker_phase_reconciling,
      chryso_worker_phase_ready,     chryso_worker_phase_failed,
      chryso_worker_phase_draining,  chryso_worker_phase_drained,
  };
  worker_live live = {};
  uint64_t now = pick(rng, round_menu, 5);
  const size_t looks = 1 + prop_below(rng, 64);
  for (size_t i = 0; i < looks; i++) {
    const uint32_t phase =
        prop_chance(rng, 70)
            ? chryso_worker_phase_ready
            : phases[prop_below(rng, sizeof(phases) / sizeof(phases[0]))];
    const worker_live_activity activity =
        (worker_live_activity)prop_below(rng, activity_count);
    /* The word mostly rises by small steps, and sometimes jumps or falls. */
    uint64_t round = live.echo + 1 + prop_below(rng, 3);
    if (prop_chance(rng, 25)) {
      round = pick(rng, round_menu, 5);
    }
    /* The counter mostly rises, and sometimes goes back. */
    now = prop_chance(rng, 85) ? now + prop_below(rng, 1000)
                               : pick(rng, round_menu, 5);
    const worker_live before = live;
    const worker_live_action got =
        worker_live_on_wake(&live, phase, activity, round, now);
    rule want = rule_answer;
    if (phase != chryso_worker_phase_ready &&
        phase != chryso_worker_phase_draining &&
        phase != chryso_worker_phase_drained) {
      want = rule_not_ready;
    } else if (activity == worker_live_stall) {
      want = rule_stall;
    } else if (round <= before.echo) {
      want = rule_old_round;
    }
    reach_rule[want]++;
    bool ok = true;
    if (want == rule_answer) {
      /* answer, and the stamp law */
      ok = got == worker_live_answer && live.echo == round &&
           live.ticks == (now > before.ticks ? now : before.ticks);
    } else {
      /* stall, echo and phase: quiet and untouched */
      ok = got == worker_live_quiet && live.echo == before.echo &&
           live.ticks == before.ticks;
    }
    /* echo and stamp as stated, whatever the rule */
    ok = ok && live.echo >= before.echo && live.ticks >= before.ticks;
    if (!ok) {
      fprintf(stderr,
              "%s: look %zu phase=%u activity=%u round=%" PRIu64 " now=%" PRIu64
              " echo %" PRIu64 "->%" PRIu64 " ticks %" PRIu64 "->%" PRIu64
              " action=%u (want rule %u)\n",
              suite_name, i, phase, (unsigned)activity, round, now, before.echo,
              live.echo, before.ticks, live.ticks, (unsigned)got,
              (unsigned)want);
      return false;
    }
  }
  return true;
}

static void test_unit(void) {
  prop_rng rng = prop_seed(UINT64_C(0x6a09e667f3bcc909));
  for (size_t run = 0; run < 5000; run++) {
    if (!unit_holds(&rng)) {
      CHECK(false);
      return;
    }
  }
  CHECK(true);
}

/* ---- the world ---- */

typedef enum : uint8_t {
  mode_idle,
  mode_spin,
  mode_stall,
  mode_slow,
  mode_dead,
  mode_count,
} mode;

typedef enum : uint8_t {
  outcome_answered,
  outcome_moved,
  outcome_silent,
  outcome_nothing,
  outcome_refused,
  outcome_lost,
  outcome_count,
} outcome;

static const char *const outcome_names[outcome_count] = {
    "answered", "moved", "silent", "nothing", "refused", "lost",
};

static const char *result_name(chryso_pool_result r) {
  switch (r) {
  case chryso_pool_result_bad_slot:
    return "bad_slot";
  case chryso_pool_result_dormant:
    return "dormant";
  case chryso_pool_result_invalid_identity:
    return "invalid_identity";
  case chryso_pool_result_stale:
    return "stale";
  case chryso_pool_result_exhausted:
    return "exhausted";
  case chryso_pool_result_ok:
    return "ok";
  /* Results of the request path; a round never answers them. */
  case chryso_pool_result_full:
    return "full";
  case chryso_pool_result_corrupt:
    return "corrupt";
  case chryso_pool_result_invalid_entry:
    return "invalid_entry";
  case chryso_pool_result_not_stopped:
    return "not_stopped";
  case chryso_pool_result_idle:
    return "idle";
  case chryso_pool_result_unset:
    break;
  }
  return "unset";
}

static constexpr size_t result_count = chryso_pool_result_exhausted + 1;
static uint64_t reach_result[result_count];
static uint64_t reach_outcome[outcome_count];
static uint64_t reach_lost;

static constexpr uint16_t world_slot = 3;
static constexpr size_t world_slots = 16;
static constexpr uint16_t channel_base = 6;

typedef struct {
  prop_rng rng;
  FILE *out;
  mode mode;
  /* The identity page, as the BEAM's device sees it. */
  chryso_worker_identity identity;
  uint64_t generation;
  uint64_t initial_round;
  uint64_t applied;
  /* The worker. */
  worker_live live;
  uint64_t progress;
  bool wake_pending;
  unsigned int wakes;
  /* The published page: what a read sees. */
  uint64_t page_echo;
  uint64_t page_ticks;
  uint64_t page_progress;
  /* The counter. */
  uint64_t now;
  /* The last facts read in this generation, so none go back. */
  uint64_t seen_echo;
  uint64_t seen_ticks;
  uint64_t seen_progress;
  bool seen_any;
  /* The round in progress. */
  bool round_open;
  outcome issue;
  uint64_t round;
  bool answered_since_store;
  bool baseline_known;
  uint64_t baseline;
  int heard;
  bool ok;
} world;

/* What the round has heard so far, ranked as the window ranks it. */
enum { heard_nothing, heard_silent, heard_moved, heard_answered };

static void tick(world *w) { w->now += 1 + prop_below(&w->rng, 1000); }

static uint64_t identity_round(const world *w) {
  return chryso_abi_load_u64le((const uint8_t *)&w->identity +
                               offsetof(chryso_worker_identity_header, round));
}

static void set_identity_round(world *w, uint64_t round) {
  uint8_t *at =
      (uint8_t *)&w->identity + offsetof(chryso_worker_identity_header, round);
  for (size_t i = 0; i < 8; i++) {
    at[i] = (uint8_t)(round >> (8 * i));
  }
}

static void say(world *w, const char *fmt, ...)
    __attribute__((format(printf, 2, 3)));
static void say(world *w, const char *fmt, ...) {
  if (w->out == nullptr) {
    return;
  }
  va_list ap;
  va_start(ap, fmt);
  vfprintf(w->out, fmt, ap);
  va_end(ap);
  fputc('\n', w->out);
}

/* A new identity at generation g: the round word starts at initial, and the
 * worker starts over. */
static void start(world *w, uint64_t g, uint64_t initial) {
  w->identity = (chryso_worker_identity){};
  const identity_write_result r = identity_write(
      &w->identity,
      (identity_assignment){
          .slot = world_slot, .generation = g, .workload_ref = 1},
      (unsigned int)world_slots, 8u);
  if (r != identity_write_ok) {
    w->ok = false;
  }
  set_identity_round(w, initial);
  w->generation = g;
  w->initial_round = initial;
  w->applied = 0;
  w->live = (worker_live){};
  w->progress = 0;
  w->wake_pending = false;
  w->page_echo = 0;
  w->page_ticks = 0;
  w->page_progress = 0;
  w->seen_any = false;
  w->baseline_known = false;
  say(w, "start %" PRIu64 " %" PRIu64, g, initial);
}

/* The BEAM's bump, through the real decision. A wrong generation or a slot
 * past the pool is refused. */
static void bump(world *w) {
  uint16_t slot = world_slot;
  uint64_t generation = w->generation;
  const size_t adversary = prop_below(&w->rng, 100);
  if (adversary < 6) {
    generation = w->generation + 1;
  } else if (adversary < 9) {
    slot = (uint16_t)world_slots;
  }
  const runtime_pool_decision d = runtime_pool_round_decide(
      slot, generation, world_slots, channel_base,
      slot < world_slots ? (const uint8_t *)&w->identity : nullptr);
  reach_result[d.result]++;
  w->round_open = true;
  w->answered_since_store = false;
  w->heard = heard_nothing;
  /* The baseline is the most progress read in this generation so far. */
  w->baseline_known = w->seen_any;
  w->baseline = w->seen_progress;
  if (!d.notify) {
    w->issue = outcome_refused;
    say(w, "bump refused %s", result_name(d.result));
    return;
  }
  /* The adapter's order: the counter, then the store, then the wake. */
  tick(w);
  const uint64_t ticks = w->now;
  set_identity_round(w, d.round);
  w->applied++;
  w->wake_pending = true;
  w->round = d.round;
  if (prop_chance(&w->rng, 5)) {
    reach_lost++;
    w->issue = outcome_lost;
    say(w, "bump lost");
  } else {
    w->issue = outcome_answered;
    say(w, "bump ok %" PRIu64 " %" PRIu64, d.round, ticks);
  }
}

static void wake(world *w) {
  if (!w->wake_pending) {
    return;
  }
  w->wake_pending = false;
  w->wakes++;
  if (w->mode == mode_dead || (w->mode == mode_slow && w->wakes % 2 == 0) ||
      prop_chance(&w->rng, 8)) {
    say(w, "wake dropped");
    return;
  }
  tick(w);
  const worker_live_activity activity =
      w->mode == mode_stall  ? worker_live_stall
      : w->mode == mode_spin ? worker_live_spin
                             : worker_live_idle;
  if (w->mode == mode_spin) {
    w->progress += 1 + prop_below(&w->rng, 3);
  }
  const worker_live_action a = worker_live_on_wake(
      &w->live, chryso_worker_phase_ready, activity, identity_round(w), w->now);
  if (a == worker_live_answer && w->round_open && w->live.echo >= w->round) {
    w->answered_since_store = true;
  }
  /* The worker publishes what it has after every wake. */
  w->page_echo = w->live.echo;
  w->page_ticks = w->live.ticks;
  w->page_progress = w->progress;
  say(w, "wake %s", a == worker_live_answer ? "answer" : "quiet");
}

/* A spinning worker publishes progress between batches without looking at
 * the round. */
static void work(world *w) {
  if (w->mode != mode_spin) {
    return;
  }
  w->progress += 1 + prop_below(&w->rng, 3);
  w->page_progress = w->progress;
  say(w, "work");
}

static void read_page(world *w) {
  tick(w);
  if (prop_chance(&w->rng, 10)) {
    say(w, "read torn");
    return;
  }
  /* Nothing read goes back within a generation. */
  if (w->seen_any &&
      (w->page_echo < w->seen_echo || w->page_ticks < w->seen_ticks ||
       w->page_progress < w->seen_progress)) {
    w->ok = false;
  }
  w->seen_any = true;
  w->seen_echo = w->page_echo;
  w->seen_ticks = w->page_ticks;
  w->seen_progress = w->page_progress;
  say(w, "read %" PRIu64 " %" PRIu64 " %" PRIu64 " %" PRIu64, w->generation,
      w->page_echo, w->page_progress, w->page_ticks);
  if (!w->round_open) {
    return;
  }
  int heard = heard_silent;
  if (w->issue == outcome_answered && w->answered_since_store) {
    heard = heard_answered;
  } else if (w->baseline_known && w->page_progress > w->baseline) {
    heard = heard_moved;
  }
  if (heard > w->heard) {
    w->heard = heard;
  }
}

static void close_round(world *w) {
  outcome o = w->issue;
  if (o == outcome_answered) {
    o = w->heard == heard_answered ? outcome_answered
        : w->heard == heard_moved  ? outcome_moved
        : w->heard == heard_silent ? outcome_silent
                                   : outcome_nothing;
  }
  reach_outcome[o]++;
  say(w, "close %s", outcome_names[o]);
  w->round_open = false;
}

/* One run. Returns false when a C-side law fails. */
static bool run_world(uint64_t seed, FILE *out) {
  static const uint64_t initial_menu[] = {0, 0, 0, UINT64_MAX - 2};
  static const unsigned int hang_menu[] = {2, 3, 5};
  world w = {.rng = prop_seed(seed), .out = out, .ok = true};
  w.mode = (mode)prop_below(&w.rng, mode_count);
  w.now = prop_next(&w.rng) >> 2;
  say(&w, "config %u %u", hang_menu[prop_below(&w.rng, 3)],
      (unsigned int)prop_below(&w.rng, 3));
  start(&w, 1 + prop_below(&w.rng, 3), initial_menu[prop_below(&w.rng, 4)]);
  const size_t rounds = 8 + prop_below(&w.rng, 32);
  for (size_t r = 0; r < rounds; r++) {
    if (prop_chance(&w.rng, 5)) {
      /* Round accounting for the generation that ends here. */
      w.ok = w.ok && identity_round(&w) == w.initial_round + w.applied;
      say(&w, "end %" PRIu64, identity_round(&w));
      start(&w, w.generation + 1, initial_menu[prop_below(&w.rng, 4)]);
    }
    if (prop_chance(&w.rng, 30)) {
      read_page(&w);
    }
    bump(&w);
    const size_t steps = prop_below(&w.rng, 4);
    for (size_t s = 0; s < steps + 1; s++) {
      if (prop_chance(&w.rng, 70)) {
        wake(&w);
      }
      if (prop_chance(&w.rng, 40)) {
        work(&w);
      }
      if (prop_chance(&w.rng, 80)) {
        read_page(&w);
      }
    }
    close_round(&w);
  }
  w.ok = w.ok && identity_round(&w) == w.initial_round + w.applied;
  say(&w, "end %" PRIu64, identity_round(&w));
  return w.ok;
}

static void test_world(void) {
  for (uint64_t seed = 1; seed <= 2000; seed++) {
    if (!run_world(seed * UINT64_C(0x9e3779b97f4a7c15), nullptr)) {
      fprintf(stderr,
              "%s: world seed %" PRIu64
              " let a fact go back or miscounted the round\n",
              suite_name, seed);
      CHECK(false);
      return;
    }
  }
  CHECK(true);
}

static void test_reach(void) {
  printf("REACH rules");
  for (size_t r = 0; r < rule_count; r++) {
    printf(" %zu=%" PRIu64, r, reach_rule[r]);
    CHECK(reach_rule[r] > 0);
  }
  printf(" results");
  for (size_t r = chryso_pool_result_ok; r < result_count; r++) {
    printf(" %s=%" PRIu64, result_name((chryso_pool_result)r), reach_result[r]);
  }
  printf(" lost=%" PRIu64 " outcomes", reach_lost);
  for (size_t o = 0; o < outcome_count; o++) {
    printf(" %s=%" PRIu64, outcome_names[o], reach_outcome[o]);
    CHECK(reach_outcome[o] > 0);
  }
  printf("\n");
  /* The world reaches ok, the two adversary refusals and exhaustion. Dormant
   * and invalid identities are suite_pool_device's. */
  CHECK(reach_result[chryso_pool_result_ok] > 0);
  CHECK(reach_result[chryso_pool_result_stale] > 0);
  CHECK(reach_result[chryso_pool_result_bad_slot] > 0);
  CHECK(reach_result[chryso_pool_result_exhausted] > 0);
  CHECK(reach_lost > 0);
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
    const bool ok =
        run_world(UINT64_C(0xbb67ae8584caa73b) + (uint64_t)t * 7919u, out);
    if (fclose(out) != 0 || !ok) {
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
  fprintf(manifest, "liveness-traces 1\ncount %u\n", trace_count);
  return fclose(manifest) == 0;
}

int main(int argc, char **argv) {
  if (argc == 3 && strcmp(argv[1], "--traces") == 0) {
    return emit_traces(argv[2]) ? 0 : 1;
  }
  test_activity_of();
  test_unit();
  test_world();
  test_reach();
  return check_finish(suite_name);
}
