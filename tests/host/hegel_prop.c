/* Property runs over libhegel's C ABI. See hegel_prop.h. */
#include "hegel_prop.h"

#include <hegel.h>

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct hp_case {
  hegel_context_t *ctx;
  hegel_test_case_t *tc;
  /* The choice budget ran out (HEGEL_E_STOP_TEST). */
  bool stopped;
  /* An engine call failed in a way the body cannot recover from. */
  bool broken;
  const char *origin;
};

/* What the output callback prints its lines under. */
typedef struct {
  const char *name;
} printer;

static hegel_string_t text(const char *s) {
  return (hegel_string_t){.data = s, .len = strlen(s)};
}

/* A length for %.*s, which takes an int. */
static int print_width(size_t len) {
  return len > (size_t)INT_MAX ? INT_MAX : (int)len;
}

static void report(const hp_config *config, const hegel_context_t *ctx,
                   const char *call) {
  const hegel_string_t why = hegel_context_last_error(ctx);
  fprintf(stderr, "%s: %s failed: %.*s\n", config->name, call,
          print_width(why.len), why.data != nullptr ? why.data : "");
}

static void print_line(void *user_data, const char *line, size_t len) {
  const printer *p = user_data;
  fprintf(stderr, "%s: %.*s\n", p->name, print_width(len), line);
}

uint64_t hp_below(hp_case *c, uint64_t bound) {
  if (bound == 0 || c->stopped || c->broken) {
    return 0;
  }
  const int64_t top =
      bound - 1 > (uint64_t)INT64_MAX ? INT64_MAX : (int64_t)(bound - 1);
  int64_t value = 0;
  const hegel_result_t rc =
      hegel_generate_integer(c->ctx, c->tc, 0, top, &value);
  if (rc == HEGEL_E_STOP_TEST) {
    c->stopped = true;
    return 0;
  }
  if (rc != HEGEL_OK) {
    c->broken = true;
    return 0;
  }
  return (uint64_t)value;
}

bool hp_chance(hp_case *c, unsigned int percent) {
  return hp_below(c, 100) < percent;
}

void hp_span_begin(hp_case *c, uint64_t label) {
  if (c->stopped || c->broken) {
    return;
  }
  if (hegel_start_span(c->ctx, c->tc, label) != HEGEL_OK) {
    c->broken = true;
  }
}

void hp_span_end(hp_case *c) {
  if (c->stopped || c->broken) {
    return;
  }
  if (hegel_stop_span(c->ctx, c->tc, false) != HEGEL_OK) {
    c->broken = true;
  }
}

void hp_fail(hp_case *c, const char *origin) {
  if (c->origin == nullptr) {
    c->origin = origin;
  }
}

bool hp_stopped(const hp_case *c) { return c->stopped || c->broken; }

struct hp_machine {
  hegel_state_machine_t *sm;
  /* A round is open: next_rule may hand out a rule. */
  bool in_round;
};

/* Records a machine call's failure on the case. True when the call worked. */
static bool machine_call(hp_case *c, hegel_result_t rc) {
  if (rc == HEGEL_E_STOP_TEST) {
    c->stopped = true;
  } else if (rc != HEGEL_OK) {
    c->broken = true;
  }
  return rc == HEGEL_OK;
}

hp_machine *hp_machine_new(hp_case *c, int64_t steps, const char *const names[],
                           const double weights[], size_t n) {
  if (c->stopped || c->broken) {
    return nullptr;
  }
  hp_machine *m = calloc(1, sizeof *m);
  if (m == nullptr) {
    c->broken = true;
    return nullptr;
  }
  const hegel_result_t made =
      hegel_new_state_machine(c->ctx, c->tc, 1, 1, steps, &m->sm);
  if (!machine_call(c, made)) {
    free(m);
    return nullptr;
  }
  static const int64_t only_group[] = {0};
  for (size_t i = 0; i < n; i++) {
    const hegel_result_t added = hegel_state_machine_add_rule(
        c->ctx, c->tc, m->sm, text(names[i]), weights[i], only_group, 1);
    if (!machine_call(c, added)) {
      hp_machine_free(c, m);
      return nullptr;
    }
  }
  int64_t concurrency = 0;
  const hegel_result_t started =
      hegel_state_machine_start(c->ctx, c->tc, m->sm, &concurrency);
  if (!machine_call(c, started)) {
    hp_machine_free(c, m);
    return nullptr;
  }
  return m;
}

int64_t hp_machine_next(hp_case *c, hp_machine *m) {
  /* A round per rule at concurrency 1, so this loops at most twice. */
  for (int round = 0; round < 2; round++) {
    if (m == nullptr || c->stopped || c->broken) {
      return -1;
    }
    if (!m->in_round) {
      int64_t group = 0;
      int64_t concurrency = 0;
      const hegel_result_t grouped = hegel_state_machine_next_group(
          c->ctx, c->tc, m->sm, &group, &concurrency);
      const bool called = machine_call(c, grouped);
      if (!called || group == HEGEL_STATE_MACHINE_DONE) {
        return -1;
      }
      m->in_round = true;
    }
    int64_t rule = 0;
    const hegel_result_t drawn =
        hegel_state_machine_next_rule(c->ctx, c->tc, m->sm, 0, &rule);
    if (!machine_call(c, drawn)) {
      return -1;
    }
    if (rule != HEGEL_STATE_MACHINE_DONE) {
      return rule;
    }
    m->in_round = false;
  }
  /* A new round that hands out no rule is an engine fault. */
  c->broken = true;
  return -1;
}

void hp_machine_free(hp_case *c, hp_machine *m) {
  if (m == nullptr) {
    return;
  }
  if (m->sm != nullptr) {
    const hegel_result_t freed = hegel_state_machine_free(c->ctx, m->sm);
    if (freed != HEGEL_OK) {
      c->broken = true;
    }
  }
  free(m);
}

/* Completes one case with the status its body earned. False when the engine
 * refused the completion. */
static bool complete(hp_case *c, hp_result *out) {
  if (c->stopped) {
    out->overrun++;
    return hegel_mark_complete(c->ctx, c->tc, HEGEL_STATUS_OVERRUN, nullptr,
                               nullptr, nullptr) == HEGEL_OK;
  }
  if (c->origin == nullptr) {
    out->valid++;
    return hegel_mark_complete(c->ctx, c->tc, HEGEL_STATUS_VALID, nullptr,
                               nullptr, nullptr) == HEGEL_OK;
  }
  out->interesting++;
  const hegel_string_t why = text(c->origin);
  return hegel_mark_complete(c->ctx, c->tc, HEGEL_STATUS_INTERESTING, &why,
                             &why, &why) == HEGEL_OK;
}

/* Overrides what hegel_settings_new took from the HEGEL_* environment that
 * would make a run depend on anything but the config. */
static bool configure(const hp_config *config, hegel_context_t *ctx,
                      hegel_settings_t *settings) {
  const hegel_string_t no_database = text("");
  if (hegel_settings_set_seed(ctx, settings, config->seed, true) != HEGEL_OK) {
    return false;
  }
  if (hegel_settings_set_database(ctx, settings, &no_database) != HEGEL_OK) {
    return false;
  }
  return hegel_settings_set_test_cases(ctx, settings, config->cases) ==
         HEGEL_OK;
}

/* Copies the reported failure's blob into out. False when the result has no
 * failure to read, or its blob does not fit. */
static bool copy_blob(hegel_context_t *ctx, const hegel_run_result_t *result,
                      hp_result *out) {
  size_t failures = 0;
  if (hegel_run_result_failure_count(ctx, result, &failures) != HEGEL_OK ||
      failures == 0) {
    return false;
  }
  hegel_failure_t *failure = nullptr;
  if (hegel_run_result_failure(ctx, result, 0, &failure) != HEGEL_OK) {
    return false;
  }
  const hegel_string_t *blob = nullptr;
  bool copied = false;
  if (hegel_failure_reproduction_blob(ctx, failure, &blob) == HEGEL_OK &&
      blob != nullptr && blob->len < sizeof out->blob) {
    memcpy(out->blob, blob->data, blob->len);
    out->blob[blob->len] = '\0';
    copied = true;
  }
  if (hegel_failure_free(ctx, failure) != HEGEL_OK) {
    copied = false;
  }
  return copied;
}

static void collect(const hp_config *config, hegel_context_t *ctx,
                    hegel_run_t *run, hp_result *out) {
  hegel_run_result_t *result = nullptr;
  if (hegel_run_result(ctx, run, &result) != HEGEL_OK) {
    report(config, ctx, "hegel_run_result");
    return;
  }
  hegel_run_status_t status = HEGEL_RUN_STATUS_ERROR;
  if (hegel_run_result_status(ctx, result, &status) != HEGEL_OK) {
    report(config, ctx, "hegel_run_result_status");
  } else if (status == HEGEL_RUN_STATUS_PASSED) {
    out->verdict = hp_passed;
  } else if (status == HEGEL_RUN_STATUS_FAILED) {
    out->verdict = hp_failed;
    if (copy_blob(ctx, result, out)) {
      fprintf(stderr, "%s: failed, replay with HEGEL_REPLAY=%s\n", config->name,
              out->blob);
    }
  }
  if (hegel_run_result_free(ctx, result) != HEGEL_OK) {
    report(config, ctx, "hegel_run_result_free");
    out->verdict = hp_errored;
  }
}

/* Runs every case of an already started run. False when the engine refused a
 * call, which the caller has reported. */
static bool drive(const hp_config *config, hegel_context_t *ctx,
                  hegel_run_t *run, hp_body *body, void *ctx_user,
                  hp_result *out) {
  for (;;) {
    hegel_test_case_t *tc = nullptr;
    if (hegel_next_test_case(ctx, run, &tc) != HEGEL_OK) {
      report(config, ctx, "hegel_next_test_case");
      return false;
    }
    if (tc == nullptr) {
      return true;
    }
    hp_case c = {.ctx = ctx, .tc = tc};
    body(&c, ctx_user);
    bool completed = false;
    if (!c.broken) {
      completed = complete(&c, out);
    }
    if (!completed) {
      report(config, ctx, "a test case");
    }
    if (hegel_test_case_free(ctx, tc) != HEGEL_OK) {
      report(config, ctx, "hegel_test_case_free");
      completed = false;
    }
    if (!completed) {
      return false;
    }
  }
}

void hp_run(const hp_config *config, hp_body *body, void *ctx_user,
            hp_result *out) {
  /* Everything the cleanup touches, before the first jump to it. */
  hegel_settings_t *settings = nullptr;
  hegel_run_t *run = nullptr;
  printer lines = {.name = config->name};
  const char *replay =
      config->replay != nullptr ? config->replay : getenv("HEGEL_REPLAY");
  hegel_result_t started = HEGEL_OK;

  *out = (hp_result){.verdict = hp_errored};
  hegel_context_t *ctx = hegel_context_new();
  if (ctx == nullptr) {
    fprintf(stderr, "%s: hegel_context_new failed\n", config->name);
    return;
  }
  if (hegel_settings_new(ctx, &settings) != HEGEL_OK ||
      !configure(config, ctx, settings)) {
    report(config, ctx, "hegel settings");
    goto done;
  }
  if (replay != nullptr && replay[0] != '\0') {
    started = hegel_run_start_blob(ctx, settings, text(replay), print_line,
                                   &lines, &run);
  } else {
    started = hegel_run_start(ctx, settings, print_line, &lines, &run);
  }
  if (started != HEGEL_OK) {
    report(config, ctx, "hegel_run_start");
    goto done;
  }
  if (drive(config, ctx, run, body, ctx_user, out)) {
    collect(config, ctx, run, out);
  }
done:
  if (hegel_run_free(ctx, run) != HEGEL_OK) {
    report(config, ctx, "hegel_run_free");
    out->verdict = hp_errored;
  }
  if (hegel_settings_free(ctx, settings) != HEGEL_OK) {
    report(config, ctx, "hegel_settings_free");
    out->verdict = hp_errored;
  }
  if (hegel_context_free(ctx) != HEGEL_OK) {
    fprintf(stderr, "%s: hegel_context_free failed\n", config->name);
    out->verdict = hp_errored;
  }
}
