#ifndef CHRYSOPOLIS_HOST_HEGEL_PROP_H
#define CHRYSOPOLIS_HOST_HEGEL_PROP_H 1

/*
 * Property runs on Hegel's engine (libhegel, from -Dhegel), shaped like
 * prop.h so a suite can move between engines without changing its laws.
 *
 * A body draws its inputs from an hp_case and calls hp_fail when the property
 * breaks. libhegel decides which cases to run, shrinks a failure to a
 * smallest one and replays it last, so a body's record of the case it saw
 * last describes the shrunk counterexample.
 *
 * Every run is reproducible: the seed and case count are the config's, no
 * example database is kept, and a failure's reproduce blob replays it
 * (config.replay, or the HEGEL_REPLAY environment variable when config.replay
 * is null). libhegel still reads its other HEGEL_* variables (phases,
 * verbosity, health checks), which the Nix checks never set. A body must
 * be a function of its draws, and must not use check.h: during shrinking it
 * runs many times on cases that are not the answer.
 *
 * Laws of this harness, in suite_hegel_prop.c, each with a planted defect:
 * H1 a failing body is a failure with a blob, shrunk to the boundary
 * H2 the blob replays that failure
 * H3 one seed draws one sequence
 * H4 a draw past the choice budget is an overrun, never a valid case
 * H5 a machine failure shrinks to the rules that reach it
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef enum : uint8_t {
  hp_passed,
  hp_failed,
  /* The run gave no verdict: a health check, a nondeterminism abort, or an
   * engine call the harness could not complete. */
  hp_errored,
} hp_verdict;

typedef struct {
  hp_verdict verdict;
  /* Test cases completed, by status. */
  uint64_t valid;
  uint64_t invalid;
  uint64_t overrun;
  uint64_t interesting;
  /* The reported failure's reproduce blob, empty when there is none. */
  char blob[4096];
} hp_result;

typedef struct {
  const char *name;
  uint64_t seed;
  uint64_t cases;
  /* A reproduce blob to replay instead of exploring, or null. */
  const char *replay;
} hp_config;

/* One test case in flight. */
typedef struct hp_case hp_case;

typedef void hp_body(hp_case *c, void *ctx);

/* Runs body until libhegel is done and fills out. Never touches check.h. */
void hp_run(const hp_config *config, hp_body *body, void *ctx, hp_result *out);

/* A value in [0, bound), or 0 when bound is 0 or the case has stopped. */
[[__nodiscard__]] uint64_t hp_below(hp_case *c, uint64_t bound);

/* True with probability percent/100, false once the case has stopped. */
[[__nodiscard__]] bool hp_chance(hp_case *c, unsigned int percent);

/* Groups the draws between the two calls, so the shrinker treats them as one
 * unit, such as one command of a sequence. */
void hp_span_begin(hp_case *c, uint64_t label);
void hp_span_end(hp_case *c);

/* The property broke. origin is one line naming how, kept static. */
void hp_fail(hp_case *c, const char *origin);

/* True once libhegel's choice budget ran out: the body should return. */
[[__nodiscard__]] bool hp_stopped(const hp_case *c);

/* A sequential rule-based machine on libhegel's state machine, which picks
 * each step's rule (with swarm subsets) and shrinks a failing sequence by
 * whole rules. */
typedef struct hp_machine hp_machine;

/* Declares n rules (names[i], weights[i] > 0) running at most steps rules per
 * case. Null when it could not be built, which hp_machine_next treats as
 * done and hp_stopped reports. */
[[__nodiscard__]] hp_machine *hp_machine_new(hp_case *c, int64_t steps,
                                             const char *const names[],
                                             const double weights[], size_t n);

/* The index of the next rule to run, or -1 when the machine is done or the
 * case has stopped. */
[[__nodiscard__]] int64_t hp_machine_next(hp_case *c, hp_machine *m);

/* Releases m. Null is a no-op. */
void hp_machine_free(hp_case *c, hp_machine *m);

#endif
