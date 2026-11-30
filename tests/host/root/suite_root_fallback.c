/*
 * Root's fallback laws as properties. The pure units are composed the
 * way main.c composes them: refresh the spec, plan, commit, publish. That
 * composition is restated here, so these properties cover the units and
 * their contract; main.c's own wiring is covered by orch-fallback-smoke.
 *
 *   spec model   after every refresh, the retained policy equals an
 *                independent bank model (empty, invalid or sealed; the active
 *                bank if newer or the same, otherwise the other if newer),
 *                over commits stopped after any step and corrupted banks
 *   identity     with no spec ever applied, decisions equal a plain counter
 *                against the compiled budget
 *   cap          the effective budget is min(spec ?: compiled, hard_max)
 *   absorption   a gone child ignores everything and keeps its record, and
 *                lifetime counts never decrease (checked every step)
 *   substitution replacing each accepted RESTART_CHILD of d by
 *                a direct restart of d and deleting every other command
 *                leaves d's outcomes and record unchanged, so commands reach a
 *                driver only through the shared budget path
 *   refresh      a refresh that applies nothing keeps the policy
 *   commands     only an accepted RESTART_CHILD acts, tokens stay within
 *                capacity, and every command call is tallied once
 *   slot window  over a grid of records and inputs, a slot's plan equals an
 *                independent window model (test_slot_window): gone ignores,
 *                then the lifetime ceiling and the entry give up, then the
 *                fault is charged and leaks what the clock allows, and the
 *                charge that fills the window quarantines (Q1, Q2). A
 *                driver's plan does not move with the window inputs, and no
 *                driver is ever held or quarantined (the driver-only
 *                properties above). Without a clock a slot quarantines
 *                whenever it would with one (Q5). F consecutive faults with no
 *                leak quarantine exactly at the F-th, and faults a leak apart
 *                never do. A reclaim empties the window of a quarantined slot
 *                only, keeping its lifetime and generation (Q3). Planted on a
 *                copy (testbed-out/mutants/p9): the window applied to drivers,
 *                quarantine one charge late, the window checked before the
 *                lifetime ceiling, the no-clock path leaking, and a reclaim
 *                that charges lifetime, each fail test_slot_window
 *
 * With --traces DIR it also writes generated runs as differential traces for
 * apps/chryso_core, whose Erlang model of Root must reproduce every output.
 */
#include "check.h"
#include "command.h"
#include "prop.h"
#include "restart_plan.h"
#include "root_policy.h"
#include "spec.h"
#include "spec_writer.h"
#include "status.h"

#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

/* Serial, timer, blk, eth and beam; the crasher (4) is absent. */
static constexpr uint64_t present = UINT64_C(0x2f);
static constexpr uint64_t drivers = UINT64_C(0x0f);
static constexpr unsigned int beam = 5;
static constexpr unsigned int driver_budget = 3;
static constexpr unsigned int beam_budget = 2;
/* runtime_abi.h's chryso_control_hard_budget_max, which tests/host lacks. */
static constexpr unsigned int hard_max = 64;
static constexpr uint64_t entry = 0x200000;
static constexpr unsigned int pp = 11;
static constexpr uint32_t tokens = 4;
static constexpr uint64_t refill_ticks = 400;
static constexpr size_t max_events = 192;
static constexpr unsigned int cases = 400;

static_assert(chryso_child_count > beam);

static unsigned int compiled_of(unsigned int child) {
  return child == beam ? beam_budget : driver_budget;
}

static bool is_present(unsigned int child) {
  return child < chryso_child_count && ((present >> child) & 1u) != 0;
}

/* --- events ---------------------------------------------------------- */

typedef enum : uint8_t {
  ev_fault,
  /* variant: 0 fresh preconditions, 1 stale seq, 2 verbatim repeat. */
  ev_restart_cmd,
  ev_hello,
  ev_sync,
  /* variant: 0 short frame, 1 nonzero unused word, 2 unknown opcode. */
  ev_malformed,
  ev_slot_cmd,
  /* variant: steps run, 0..5; 5 is a whole commit. value picks budgets. */
  ev_spec_commit,
  ev_spec_corrupt,
  /* value: ticks to advance. */
  ev_tick,
  /* A restart decision with no command around it, as the debug-restart
   * notification makes. Only the substitution law produces it. */
  ev_direct,
  ev_kind_count,
} ev_kind;

typedef struct {
  ev_kind kind;
  uint8_t child;
  uint8_t variant;
  uint32_t value;
} event;

static const char *const ev_names[ev_kind_count] = {
    [ev_fault] = "fault",         [ev_restart_cmd] = "restart_cmd",
    [ev_hello] = "hello",         [ev_sync] = "sync",
    [ev_malformed] = "malformed", [ev_slot_cmd] = "slot_cmd",
    [ev_spec_commit] = "spec",    [ev_spec_corrupt] = "corrupt",
    [ev_tick] = "tick",           [ev_direct] = "direct",
};

/* Budget values a commit may name: 0 means "use the compiled budget", 70 is
 * above the hard maximum. */
static constexpr uint32_t budget_choices[] = {0, 1, 2, 3, 5, 70};
static constexpr size_t budget_choice_count =
    sizeof(budget_choices) / sizeof(budget_choices[0]);

static uint32_t budget_for(uint32_t value, unsigned int child) {
  return budget_choices[(value >> (3 * child)) % budget_choice_count];
}

/* --- the composition under test --------------------------------------- */

static chryso_spec_page spec_page;
static chryso_spec_page spec_scratch;
static chryso_root_status_page status_page;

typedef struct {
  bool mapped;
  root_child_record records[chryso_child_count];
  root_spec_state spec;
  root_command_state cmd;
  root_status_state status;
  uint64_t generation;
  uint64_t now;
  uint64_t calls;
  bool have_last;
  uint16_t last_opcode;
  uint64_t last_args[root_command_words];
} sut;

/* What one event did, as the reference needs it. */
typedef struct {
  bool refreshed;
  bool decided;
  unsigned int child;
  root_restart_action action;
  /* A command that reached the restart path for child. */
  bool accepted_restart;
  chryso_ctl_result result;
  /* The retained policy after the step. */
  uint64_t retained_generation;
  uint32_t retained_budget[chryso_child_count];
} step_out;

typedef struct {
  unsigned int giveups;
  unsigned int applied;
  unsigned int rate_limited;
  unsigned int stale;
  unsigned int already_done;
  unsigned int accepted_restarts;
  unsigned int ignored;
} coverage;

static coverage cover;

static bool same_policy(const root_spec_policy *a, const root_spec_policy *b) {
  if (a->generation != b->generation || a->bank != b->bank ||
      a->crc32 != b->crc32) {
    return false;
  }
  for (size_t c = 0; c < chryso_child_count; c++) {
    if (a->budget[c] != b->budget[c] || a->desired[c] != b->desired[c]) {
      return false;
    }
  }
  return true;
}

static void sut_init(sut *s, bool mapped) {
  *s = (sut){.mapped = mapped, .now = 1000};
  memset(&spec_page, 0, sizeof(spec_page));
  memset(&status_page, 0, sizeof(status_page));
  root_spec_init(&s->spec);
  root_command_init(&s->cmd, tokens, refill_ticks, s->now, true);
  uint32_t budget[chryso_child_count] = {};
  for (unsigned int c = 0; c < chryso_child_count; c++) {
    budget[c] = compiled_of(c);
  }
  root_status_init(&s->status, mapped ? &status_page : nullptr, present, 0,
                   s->now, 62500000, budget);
}

/* --- differential traces ----------------------------------------------- */

/* Children a trace reports: the present set fits below this. */
static constexpr unsigned int trace_children = 6;

/* Set only by --traces; every hook below is a no-op otherwise. */
static FILE *trace_out;

static const char *const action_names[] = {
    [root_restart_resume] = "resume",
    [root_restart_giveup_budget_exhausted] = "giveup_budget",
    [root_restart_giveup_window_exhausted] = "giveup_window",
    [root_restart_giveup_lifetime_exhausted] = "giveup_lifetime",
    [root_restart_giveup_no_entry] = "giveup_no_entry",
    [root_restart_ignore_gone] = "ignore_gone",
};

static const char *const result_names[] = {
    [chryso_ctl_result_unset] = "unset",
    [chryso_ctl_result_ok] = "ok",
    [chryso_ctl_result_refused] = "refused",
    [chryso_ctl_result_ignored] = "ignored",
    [chryso_ctl_result_rate_limited] = "rate_limited",
    [chryso_ctl_result_bad_arg] = "bad_arg",
    [chryso_ctl_result_bad_version] = "bad_version",
    [chryso_ctl_result_internal_error] = "internal_error",
    [chryso_ctl_result_already_done] = "already_done",
    [chryso_ctl_result_stale] = "stale",
};

static const char *const outcome_names[] = {
    [root_spec_absent] = "absent",
    [root_spec_applied] = "applied",
    [root_spec_unchanged] = "unchanged",
    [root_spec_kept] = "kept",
};

/* The bank as the generated codec classifies it, before any comparison with
 * the retained policy: the syntax the model takes as input. */
static void trace_bank(const chryso_spec_page *page, size_t bank) {
  const chryso_spec_bank *b = &page->banks[bank];
  if (atomic_load(&b->bank_seq) == 0) {
    fputs(" empty", trace_out);
    return;
  }
  const chryso_abi_reject verdict =
      chryso_check_spec_bank((const uint8_t *)page, sizeof(*page), bank);
  if (verdict != chryso_abi_reject_ok) {
    const char *reason = verdict == chryso_abi_reject_torn ? "bank_torn"
                         : verdict == chryso_abi_reject_checksum
                             ? "bank_checksum"
                             : "bank_malformed";
    fprintf(trace_out, " rej/%s/0", reason);
    return;
  }
  if (b->generation == 0) {
    fputs(" empty", trace_out);
    return;
  }
  for (unsigned int c = 0; c < chryso_child_count; c++) {
    if (!is_present(c) && (b->budget[c] != 0 || b->desired[c] != 0)) {
      fprintf(trace_out, " rej/undeclared_child/%llu",
              (unsigned long long)b->generation);
      return;
    }
  }
  fprintf(trace_out, " bank/%llu/", (unsigned long long)b->generation);
  for (unsigned int c = 0; c < trace_children; c++) {
    fprintf(trace_out, "%s%u", c ? "," : "", b->budget[c]);
  }
  fputc('/', trace_out);
  for (unsigned int c = 0; c < trace_children; c++) {
    fprintf(trace_out, "%s%u", c ? "," : "", b->desired[c]);
  }
}

/* What the next refresh reads: no page, a zero header, a bad header, or the
 * active bank and the other one. */
static void trace_spec(const sut *s) {
  if (trace_out == nullptr) {
    return;
  }
  const uint8_t *bytes = (const uint8_t *)&spec_page;
  bool zero = true;
  for (size_t i = 0; i < sizeof(chryso_spec_header); i++) {
    zero &= bytes[i] == 0;
  }
  if (!s->mapped || zero) {
    fputs("spec absent\n", trace_out);
    return;
  }
  if (chryso_check_spec_header(bytes, sizeof(spec_page)) !=
      chryso_abi_reject_ok) {
    fputs("spec header\n", trace_out);
    return;
  }
  const uint32_t active = atomic_load(&spec_page.header.active_bank);
  fprintf(trace_out, "spec bank%u", active);
  trace_bank(&spec_page, active);
  trace_bank(&spec_page, 1 - active);
  fputc('\n', trace_out);
}

static void trace_words(const char *label, const uint64_t words[static 4]) {
  fprintf(trace_out, " %s=%llu,%llu,%llu,%llu", label,
          (unsigned long long)words[0], (unsigned long long)words[1],
          (unsigned long long)words[2], (unsigned long long)words[3]);
}

/* The record checks that hold after every decision: absorption and
 * monotone lifetime counts. */
static bool record_laws(const root_child_record *before,
                        const root_child_record *after,
                        root_restart_action action) {
  bool ok = after->lifetime_count >= before->lifetime_count;
  ok &= after->lifetime_count <= hard_max;
  if (before->state == root_child_gone) {
    ok &= action == root_restart_ignore_gone;
    ok &= after->state == root_child_gone &&
          after->lifetime_count == before->lifetime_count &&
          after->window_count == before->window_count;
  }
  return ok;
}

static bool law_failed;

/* main.c's root_restart_child plus the publish at the end of its callback. */
static root_restart_action sut_decide(sut *s, unsigned int child) {
  const root_spec_policy kept = s->spec.retained;
  trace_spec(s);
  const root_spec_result refreshed = root_spec_consume(
      &s->spec, s->mapped ? &spec_page : nullptr, &spec_scratch, present);
  if (refreshed.outcome == root_spec_applied) {
    cover.applied++;
  } else if (!same_policy(&kept, &s->spec.retained)) {
    law_failed = true; /* a refresh that applied nothing changed the policy */
  }
  root_child_record *record = &s->records[child];
  const root_child_record before = *record;
  const root_restart_inputs in = {
      .child = child,
      .compiled = compiled_of(child),
      .hard_max = hard_max,
      .entry = entry,
      .clock_available = true,
      .now_ticks = s->now,
  };
  const root_restart_plan_result plan =
      root_restart_plan(&s->spec, record, &in);
  switch (plan.action) {
  case root_restart_ignore_gone:
    cover.ignored++;
    break;
  case root_restart_resume:
    *record = plan.next;
    root_status_note_restart(&s->status, child, s->now, true, child == beam);
    break;
  case root_restart_giveup_budget_exhausted:
  case root_restart_giveup_window_exhausted:
  case root_restart_giveup_lifetime_exhausted:
  case root_restart_giveup_no_entry:
    cover.giveups++;
    root_record_give_up(record);
    root_status_note_gone(&s->status, child, s->now, true);
    break;
  case root_restart_hold:
  case root_restart_quarantine:
    /* These children are drivers and the BEAM, which are never held. */
    CHECK(false);
    break;
  }
  if (!record_laws(&before, record, plan.action)) {
    law_failed = true;
  }
  if (s->mapped && s->status.enabled) {
    const chryso_root_event outcome = {
        .ticks = s->now,
        .kind = chryso_root_event_kind_restart,
        .child = (uint8_t)child,
        .a = record->lifetime_count,
    };
    (void)root_status_publish(&s->status, &status_page, child, record, s->now,
                              true, &outcome, 1);
  }
  if (trace_out != nullptr) {
    fprintf(trace_out,
            "decide child=%u action=%s state=%s lifetime=%u outcome=%s "
            "reason=%u record=%d retained=%llu budgets=",
            child, action_names[plan.action],
            record->state == root_child_gone ? "gone" : "live",
            record->lifetime_count, outcome_names[refreshed.outcome],
            (unsigned)refreshed.reason, refreshed.record,
            (unsigned long long)s->spec.retained.generation);
    for (unsigned int c = 0; c < trace_children; c++) {
      fprintf(trace_out, "%s%u", c ? "," : "", s->spec.retained.budget[c]);
    }
    fprintf(trace_out, " seq=%llu\n", (unsigned long long)s->status.seq);
  }
  return plan.action;
}

/* main.c's protected() and root_command_restart_child. */
static void sut_command(sut *s, uint16_t opcode, uint64_t count,
                        const uint64_t args[static root_command_words],
                        step_out *out) {
  s->calls++;
  if (trace_out != nullptr) {
    fprintf(trace_out, "cmd op=%u count=%llu now=%llu", opcode,
            (unsigned long long)count, (unsigned long long)s->now);
    trace_words("args", args);
    fputc('\n', trace_out);
  }
  const chryso_ctl_result framed =
      root_command_frame(&s->cmd, pp, pp, opcode, count);
  if (framed != chryso_ctl_result_ok) {
    out->result = framed;
    if (trace_out != nullptr) {
      fprintf(trace_out, "reply result=%s values=0,0,0,0\n",
              result_names[framed]);
    }
    return;
  }
  const root_command_view view = {
      .abi_version = chryso_abi_version,
      .root_generation = s->status.root_generation,
      .beam_incarnation = s->status.beam_incarnation,
      .cntfrq = s->status.frequency,
      .seq = s->status.seq,
      .publishing = s->mapped && s->status.enabled,
      .present_mask = present,
      .driver_mask = drivers,
      .child_count = chryso_child_count,
      .records = s->records,
  };
  root_command_decision d =
      root_command_decide(&s->cmd, &view, opcode, args, s->now, true);
  out->result = d.result;
  switch (d.result) {
  case chryso_ctl_result_rate_limited:
    cover.rate_limited++;
    break;
  case chryso_ctl_result_stale:
    cover.stale++;
    break;
  case chryso_ctl_result_already_done:
    cover.already_done++;
    break;
  default:
    break;
  }
  /* Only an accepted RESTART_CHILD carries an action. */
  if (d.action != root_command_none &&
      (opcode != chryso_pp_opcode_restart_child ||
       d.result != chryso_ctl_result_ok)) {
    law_failed = true;
  }
  if (d.action == root_command_restart) {
    const unsigned int child = d.child.value;
    const root_restart_action action = sut_decide(s, child);
    out->refreshed = true;
    out->decided = true;
    out->accepted_restart = true;
    out->child = child;
    out->action = action;
    if (action == root_restart_ignore_gone) {
      d.result = chryso_ctl_result_refused;
    } else {
      cover.accepted_restarts++;
      d.values[0] = action == root_restart_resume
                        ? chryso_root_event_kind_restart
                        : chryso_root_event_kind_giveup;
      d.values[2] = s->records[child].lifetime_count;
      d.values[3] = s->status.seq;
      root_command_complete(&s->cmd, &d);
    }
  }
  if (trace_out != nullptr) {
    fprintf(trace_out, "reply result=%s", result_names[d.result]);
    trace_words("values", d.values);
    fprintf(trace_out, " tokens=%u\n", s->cmd.tokens);
  }
  if (s->cmd.tokens > tokens) {
    law_failed = true; /* tokens above capacity */
  }
  s->have_last = true;
  s->last_opcode = opcode;
  memcpy(s->last_args, args, sizeof(s->last_args));
}

static void sut_spec_commit(sut *s, unsigned int steps, uint32_t value) {
  uint32_t budget[chryso_child_count] = {};
  uint8_t desired[chryso_child_count] = {};
  for (unsigned int c = 0; c < chryso_child_count; c++) {
    if (is_present(c)) {
      budget[c] = budget_for(value, c);
      desired[c] = chryso_root_desired_running;
    }
  }
  spec_writer writer = {};
  spec_writer_init(&writer);
  if (spec_writer_begin(&writer, &spec_page, ++s->generation, budget,
                        desired) != spec_write_ok) {
    return;
  }
  for (unsigned int i = 0; i < steps && i < spec_writer_step_count; i++) {
    if (spec_writer_step(&writer, (spec_writer_step_kind)i) != spec_write_ok) {
      law_failed = true;
      return;
    }
  }
}

static uint32_t active_bank(void) {
  return atomic_load(&spec_page.header.active_bank);
}

static bool spec_header_written(void) {
  const uint8_t *bytes = (const uint8_t *)&spec_page;
  for (size_t i = 0; i < sizeof(chryso_spec_header); i++) {
    if (bytes[i] != 0) {
      return true;
    }
  }
  return false;
}

/* Flips one budget byte of the active bank without resealing it. */
static void sut_spec_corrupt(void) {
  if (!spec_header_written()) {
    return;
  }
  uint8_t *bank = (uint8_t *)&spec_page.banks[active_bank()];
  bank[offsetof(chryso_spec_bank, budget)] ^= 0x40;
}

static step_out sut_step(sut *s, const event *e) {
  step_out out = {};
  if (trace_out != nullptr && (e->kind == ev_fault || e->kind == ev_direct)) {
    fprintf(trace_out, "fault child=%u now=%llu\n", e->child,
            (unsigned long long)s->now);
  }
  switch (e->kind) {
  case ev_fault:
    out.child = e->child;
    out.action = sut_decide(s, e->child);
    out.refreshed = true;
    out.decided = true;
    break;
  case ev_restart_cmd: {
    uint64_t args[root_command_words] = {e->child, s->status.root_generation,
                                         s->status.seq,
                                         s->records[e->child].lifetime_count};
    uint16_t opcode = chryso_pp_opcode_restart_child;
    if (e->variant == 1) {
      args[2] = s->status.seq + 2;
    } else if (e->variant == 2 && s->have_last) {
      opcode = s->last_opcode;
      memcpy(args, s->last_args, sizeof(args));
    }
    sut_command(s, opcode, root_command_words, args, &out);
    break;
  }
  case ev_hello: {
    const uint64_t args[root_command_words] = {chryso_abi_version};
    sut_command(s, chryso_pp_opcode_hello, root_command_words, args, &out);
    break;
  }
  case ev_sync: {
    const uint64_t args[root_command_words] = {};
    sut_command(s, chryso_pp_opcode_sync, root_command_words, args, &out);
    break;
  }
  case ev_malformed: {
    uint64_t args[root_command_words] = {};
    switch (e->variant) {
    case 0:
      sut_command(s, chryso_pp_opcode_sync, root_command_words - 1, args, &out);
      break;
    case 1:
      args[3] = 1;
      sut_command(s, chryso_pp_opcode_sync, root_command_words, args, &out);
      break;
    default:
      sut_command(s, 0x7777, root_command_words, args, &out);
      break;
    }
    break;
  }
  case ev_slot_cmd: {
    const uint64_t args[root_command_words] = {e->child};
    sut_command(s, chryso_pp_opcode_sync + 1, root_command_words, args, &out);
    break;
  }
  case ev_spec_commit:
    sut_spec_commit(s, e->variant, e->value);
    break;
  case ev_spec_corrupt:
    sut_spec_corrupt();
    break;
  case ev_tick:
    s->now += e->value;
    break;
  case ev_direct:
    out.child = e->child;
    out.action = sut_decide(s, e->child);
    out.refreshed = true;
    out.decided = true;
    break;
  case ev_kind_count:
    break;
  }
  out.retained_generation = s->spec.retained.generation;
  memcpy(out.retained_budget, s->spec.retained.budget,
         sizeof(out.retained_budget));
  return out;
}

/* --- the reference model ---------------------------------------------- */

typedef enum : uint8_t {
  bank_empty,
  bank_invalid,
  bank_sealed,
} bank_state;

typedef struct {
  bank_state state;
  /* Each corruption flips the same bit, so an even count restores it. */
  bool flipped;
  uint64_t generation;
  uint32_t budget[chryso_child_count];
} model_bank;

typedef struct {
  bool mapped;
  bool header;
  unsigned int active;
  model_bank banks[2];
  uint64_t retained_generation;
  uint32_t retained_budget[chryso_child_count];
  uint64_t generation;
  unsigned int count[chryso_child_count];
  bool gone[chryso_child_count];
} model;

typedef enum : uint8_t {
  pick_none,
  pick_same,
  pick_newer,
} pick;

static pick model_classify(const model *m, const model_bank *b) {
  if (b->state != bank_sealed || b->flipped ||
      b->generation < m->retained_generation) {
    return pick_none;
  }
  if (b->generation > m->retained_generation) {
    return pick_newer;
  }
  return memcmp(b->budget, m->retained_budget, sizeof(b->budget)) == 0
             ? pick_same
             : pick_none;
}

static void model_adopt(model *m, const model_bank *b) {
  m->retained_generation = b->generation;
  memcpy(m->retained_budget, b->budget, sizeof(m->retained_budget));
}

static void model_refresh(model *m) {
  if (!m->mapped || !m->header) {
    return;
  }
  const model_bank *first = &m->banks[m->active];
  const model_bank *second = &m->banks[1 - m->active];
  switch (model_classify(m, first)) {
  case pick_newer:
    model_adopt(m, first);
    return;
  case pick_same:
    return;
  case pick_none:
    break;
  }
  if (model_classify(m, second) == pick_newer) {
    model_adopt(m, second);
  }
}

static unsigned int model_budget(const model *m, unsigned int child) {
  const uint32_t named =
      m->retained_generation != 0 ? m->retained_budget[child] : 0;
  if (named == 0) {
    return compiled_of(child);
  }
  return named < hard_max ? named : hard_max;
}

static root_restart_action model_decide(model *m, unsigned int child) {
  if (m->gone[child]) {
    return root_restart_ignore_gone;
  }
  if (m->count[child] >= model_budget(m, child)) {
    m->gone[child] = true;
    return root_restart_giveup_budget_exhausted;
  }
  m->count[child]++;
  return root_restart_resume;
}

static void model_spec_commit(model *m, unsigned int steps, uint32_t value) {
  m->generation++;
  if (!m->header) {
    m->header = true;
    m->active = 0;
  }
  if (steps == 0) {
    return;
  }
  model_bank *target = &m->banks[1 - m->active];
  target->flipped = false;
  if (steps < 4) {
    target->state = bank_invalid;
    return;
  }
  target->state = bank_sealed;
  target->generation = m->generation;
  for (unsigned int c = 0; c < chryso_child_count; c++) {
    target->budget[c] = is_present(c) ? budget_for(value, c) : 0;
  }
  if (steps >= 5) {
    m->active = 1 - m->active;
  }
}

static void model_spec_corrupt(model *m) {
  if (m->header) {
    m->banks[m->active].flipped = !m->banks[m->active].flipped;
  }
}

/* --- properties ------------------------------------------------------- */

typedef struct {
  bool mapped;
  /* Driver whose outcomes the substitution law compares. */
  unsigned int driver;
} prop_ctx;

/* What a run leaves behind: every step's output and the final records. */
typedef struct {
  step_out outs[max_events];
  root_child_record records[chryso_child_count];
  uint64_t retained_generation;
} run_result;

static void run_sut(const event *events, size_t n, bool mapped, run_result *r) {
  static sut s;
  sut_init(&s, mapped);
  for (size_t i = 0; i < n; i++) {
    r->outs[i] = sut_step(&s, &events[i]);
    /* Every call is tallied exactly once. */
    if (s.cmd.accepted + s.cmd.rate_limited + s.cmd.rejected != s.calls) {
      law_failed = true;
    }
  }
  memcpy(r->records, s.records, sizeof(r->records));
  r->retained_generation = s.spec.retained.generation;
}

/* The spec model, identity and cap: after every refresh the retained policy
 * equals the bank model's, and every decision equals the reference counter
 * against the model's budget. With no commit ever closed, the model never
 * adopts anything, so that budget is the compiled one. */
static bool model_holds(const void *items, size_t n, void *raw) {
  const event *events = items;
  const prop_ctx *ctx = raw;
  static run_result r;
  law_failed = false;
  run_sut(events, n, ctx->mapped, &r);
  model m = {.mapped = ctx->mapped};
  bool ok = !law_failed;
  for (size_t i = 0; i < n && ok; i++) {
    switch (events[i].kind) {
    case ev_spec_commit:
      model_spec_commit(&m, events[i].variant, events[i].value);
      break;
    case ev_spec_corrupt:
      model_spec_corrupt(&m);
      break;
    default:
      break;
    }
    const step_out *out = &r.outs[i];
    if (!out->refreshed) {
      continue;
    }
    model_refresh(&m);
    ok &= out->retained_generation == m.retained_generation;
    if (m.retained_generation != 0) {
      ok &= memcmp(out->retained_budget, m.retained_budget,
                   sizeof(m.retained_budget)) == 0;
    }
    ok &= out->action == model_decide(&m, out->child);
  }
  return ok;
}

/* Accepted restarts become direct restarts, every other command goes,
 * and nothing a driver can observe changes. */
static bool substitution_holds(const void *items, size_t n, void *raw) {
  const event *events = items;
  const prop_ctx *ctx = raw;
  static run_result full;
  static run_result plain;
  static event kept[max_events];
  law_failed = false;
  run_sut(events, n, ctx->mapped, &full);
  size_t k = 0;
  for (size_t i = 0; i < n; i++) {
    switch (events[i].kind) {
    case ev_restart_cmd:
    case ev_hello:
    case ev_sync:
    case ev_malformed:
    case ev_slot_cmd:
      if (full.outs[i].accepted_restart) {
        kept[k++] =
            (event){.kind = ev_direct, .child = (uint8_t)full.outs[i].child};
      }
      break;
    default:
      kept[k++] = events[i];
      break;
    }
  }
  run_sut(kept, k, ctx->mapped, &plain);
  if (law_failed || full.retained_generation != plain.retained_generation) {
    return false;
  }
  for (unsigned int c = 0; c < chryso_child_count; c++) {
    const root_child_record *a = &full.records[c];
    const root_child_record *b = &plain.records[c];
    if (a->lifetime_count != b->lifetime_count || a->state != b->state) {
      return false;
    }
  }
  /* The driver's outcomes, in order, are the same in both runs. */
  size_t j = 0;
  for (size_t i = 0; i < n; i++) {
    if (!full.outs[i].decided || full.outs[i].child != ctx->driver) {
      continue;
    }
    while (j < k &&
           !(plain.outs[j].decided && plain.outs[j].child == ctx->driver)) {
      j++;
    }
    if (j == k || plain.outs[j].action != full.outs[i].action) {
      return false;
    }
    j++;
  }
  return true;
}

/* --- generation ------------------------------------------------------- */

static unsigned int pick_child(prop_rng *rng, unsigned int driver) {
  static constexpr unsigned int children[] = {0, 1, 2, 3, beam};
  if (prop_chance(rng, 50)) {
    return driver;
  }
  return children[prop_below(rng, sizeof(children) / sizeof(children[0]))];
}

/* legacy: no commit ever reaches close, so no spec is ever applied. */
static size_t generate(prop_rng *rng, event *out, unsigned int driver,
                       bool legacy) {
  const size_t n = 8 + prop_below(rng, max_events - 8);
  for (size_t i = 0; i < n; i++) {
    event e = {.child = (uint8_t)pick_child(rng, driver)};
    const size_t roll = prop_below(rng, 100);
    if (roll < 25) {
      e.kind = ev_fault;
    } else if (roll < 45) {
      e.kind = ev_restart_cmd;
      e.variant = (uint8_t)prop_below(rng, 3);
    } else if (roll < 52) {
      e.kind = ev_hello;
    } else if (roll < 60) {
      e.kind = ev_sync;
    } else if (roll < 66) {
      e.kind = ev_malformed;
      e.variant = (uint8_t)prop_below(rng, 3);
    } else if (roll < 69) {
      e.kind = ev_slot_cmd;
    } else if (roll < 79) {
      e.kind = ev_spec_commit;
      e.variant =
          (uint8_t)(legacy ? prop_below(rng, 4)
                           : (prop_chance(rng, 70) ? spec_writer_step_count
                                                   : prop_below(rng, 5)));
      e.value = (uint32_t)prop_next(rng);
    } else if (roll < 84) {
      e.kind = ev_spec_corrupt;
    } else {
      e.kind = ev_tick;
      e.value = (uint32_t)prop_below(rng, 3 * refill_ticks);
    }
    out[i] = e;
  }
  return n;
}

static void print_events(const event *events, size_t n) {
  for (size_t i = 0; i < n; i++) {
    fprintf(stderr, "  %zu: %s child=%u variant=%u value=%u\n", i,
            ev_names[events[i].kind], events[i].child, events[i].variant,
            events[i].value);
  }
}

static void run_property(const char *name, prop_holds_fn *holds, uint64_t seed,
                         bool legacy, bool mapped) {
  static event events[max_events];
  static event scratch[max_events];
  prop_rng rng = prop_seed(seed);
  for (unsigned int c = 0; c < cases; c++) {
    const unsigned int driver = (unsigned int)prop_below(&rng, 4);
    prop_ctx ctx = {.mapped = mapped, .driver = driver};
    size_t n = generate(&rng, events, driver, legacy);
    if (holds(events, n, &ctx)) {
      continue;
    }
    n = prop_shrink(events, n, sizeof(events[0]), scratch, holds, &ctx);
    fprintf(stderr,
            "%s failed: seed=0x%016" PRIx64 " case=%u driver=%u mapped=%d\n",
            name, seed, c, driver, mapped);
    print_events(events, n);
    CHECK(false);
    return;
  }
  CHECK(true);
}

/* --- directed cases --------------------------------------------------- */

/* A spec naming 70 is held to hard_max, then the child gives up. */
static void test_cap(void) {
  static sut s;
  sut_init(&s, true);
  /* value 5 names budget_choices[5] = 70 for child 0, 0 for the others. */
  sut_spec_commit(&s, spec_writer_step_count, 5);
  unsigned int resumes = 0;
  root_restart_action last = root_restart_resume;
  for (unsigned int i = 0; i < hard_max + 4; i++) {
    last = sut_decide(&s, 0);
    resumes += last == root_restart_resume;
  }
  CHECK_EQ_U64(resumes, hard_max);
  CHECK(s.records[0].state == root_child_gone);
  CHECK(last == root_restart_ignore_gone);
}

/* Identity with nothing mapped: the legacy budget exactly, for every
 * child. */
static void test_unmapped_identity(void) {
  static sut s;
  sut_init(&s, false);
  for (unsigned int c = 0; c < chryso_child_count; c++) {
    if (!is_present(c)) {
      continue;
    }
    for (unsigned int i = 0; i < compiled_of(c); i++) {
      CHECK(sut_decide(&s, c) == root_restart_resume);
    }
    CHECK(sut_decide(&s, c) == root_restart_giveup_budget_exhausted);
    CHECK(sut_decide(&s, c) == root_restart_ignore_gone);
    CHECK_EQ_U64(s.records[c].lifetime_count, compiled_of(c));
  }
}

/* The timed selector: a lost clock falls back to the lifetime ceiling and
 * a broken policy reports policy_invalid with a give-up. */
static void test_timed_selector(void) {
  root_spec_state spec = {};
  root_spec_init(&spec);
  const root_child_record fresh = {};
  root_restart_inputs in = {
      .child = 0,
      .compiled = 5,
      .hard_max = hard_max,
      .entry = entry,
      .timed = {.enabled = true,
                .policy = {.capacity = 1,
                           .lifetime_limit = 3,
                           .leak_interval_ticks = 100},
                .lifetime_limit = 3},
      .clock_available = true,
      .now_ticks = 10,
  };
  root_restart_plan_result r = root_restart_plan(&spec, &fresh, &in);
  CHECK(r.action == root_restart_resume);
  CHECK_EQ_U64(r.next.window_count, 1);
  CHECK_EQ_U64(r.next.lifetime_count, 1);
  CHECK_EQ_U64(root_restart_ceiling(&spec, &in), 3);

  /* A full window gives up on the window, not the lifetime. */
  const root_restart_plan_result again = root_restart_plan(&spec, &r.next, &in);
  CHECK(again.action == root_restart_giveup_window_exhausted);
  CHECK(again.next.state == root_child_gone);

  in.clock_available = false;
  root_child_record spent = {.lifetime_count = 3};
  CHECK(root_restart_plan(&spec, &spent, &in).action ==
        root_restart_giveup_budget_exhausted);

  in.clock_available = true;
  root_child_record broken = {.window_count = 1};
  r = root_restart_plan(&spec, &broken, &in);
  CHECK(r.policy_invalid);
  CHECK(r.action == root_restart_giveup_budget_exhausted);

  /* No entry: give up whatever the budget. */
  in.timed.enabled = false;
  in.entry = 0;
  CHECK(root_restart_plan(&spec, &fresh, &in).action ==
        root_restart_giveup_no_entry);

  /* An undeclared state is handled as gone. */
  in.entry = entry;
  const root_child_record odd = {.state = (root_child_state)7};
  r = root_restart_plan(&spec, &odd, &in);
  CHECK(r.next.state == root_child_gone);
}

/* --- the slot window --------------------------------------------------- */

/* The window model: restart_plan.h's laws written out as plain arithmetic,
 * sharing nothing with restart_plan.c but the ceiling (which has laws of its
 * own above). */
typedef struct {
  root_restart_action action;
  root_child_record next;
} slot_model_out;

static slot_model_out slot_model(const root_child_record *r,
                                 const root_restart_inputs *in,
                                 unsigned int ceiling) {
  slot_model_out out = {.next = *r};
  if (r->state == root_child_gone) {
    out.action = root_restart_ignore_gone;
    return out;
  }
  if (r->lifetime_count >= ceiling || in->entry == 0) {
    out.action = r->lifetime_count >= ceiling
                     ? root_restart_giveup_budget_exhausted
                     : root_restart_giveup_no_entry;
    out.next.state = root_child_gone;
    return out;
  }
  const unsigned int f = in->window.faults;
  const bool consistent =
      r->window_count <= f && r->last_charge_valid == (r->window_count != 0);
  unsigned int w = consistent ? r->window_count : f;
  uint64_t since = consistent ? r->last_charge_ticks : in->now_ticks;
  bool valid = consistent ? r->last_charge_valid : true;
  if (consistent && valid && in->clock_available && in->window.leak_ticks &&
      in->now_ticks >= since) {
    const uint64_t leaked = (in->now_ticks - since) / in->window.leak_ticks;
    if (leaked >= w) {
      w = 0;
      valid = false;
      since = 0;
    } else {
      w -= (unsigned int)leaked;
      since += leaked * in->window.leak_ticks;
    }
  }
  if (w == 0) {
    since = in->now_ticks;
    valid = true;
  }
  w = w + 1 > f ? f : w + 1;
  out.action = w == f ? root_restart_quarantine : root_restart_hold;
  out.next.lifetime_count = r->lifetime_count + 1;
  out.next.window_count = w;
  out.next.last_charge_ticks = since;
  out.next.last_charge_valid = valid;
  out.next.state = out.action == root_restart_quarantine ||
                           r->state == root_child_quarantined
                       ? root_child_quarantined
                       : root_child_stopped;
  return out;
}

static bool same_record(const root_child_record *a,
                        const root_child_record *b) {
  return a->lifetime_count == b->lifetime_count &&
         a->window_count == b->window_count &&
         a->last_charge_ticks == b->last_charge_ticks &&
         a->last_charge_valid == b->last_charge_valid && a->state == b->state &&
         a->slot_generation == b->slot_generation;
}

/* The grid, read in mixed radix: the record's state, its lifetime and
 * window counts and whether its charge time agrees with them, then the
 * entry, the clock, the timed selector, the window's faults and leak, the
 * time of the fault and the compiled budget. Each menu holds its smallest
 * legal value and the values at and past every ceiling. */
static constexpr root_child_state grid_states[] = {
    root_child_live, root_child_stopped, root_child_quarantined,
    root_child_gone};
static constexpr unsigned int grid_faults[] = {1, 2, 3};
static constexpr uint64_t grid_leak[] = {0, 100};
static constexpr uint64_t grid_now[] = {5, 150, 1000};
static constexpr unsigned int grid_compiled[] = {1, 5, 64};

static size_t take(size_t *i, size_t radix) {
  const size_t d = *i % radix;
  *i /= radix;
  return d;
}

static constexpr size_t grid_count = 4 * 7 * 4 * 2 * 2 * 2 * 2 * 3 * 2 * 3 * 3;

static void grid_case(size_t i, root_child_record *r, root_restart_inputs *in) {
  const unsigned int compiled = grid_compiled[take(&i, 3)];
  const uint64_t now = grid_now[take(&i, 3)];
  const uint64_t leak = grid_leak[take(&i, 2)];
  const unsigned int faults = grid_faults[take(&i, 3)];
  const bool timed = take(&i, 2) != 0;
  const bool clock = take(&i, 2) != 0;
  const bool has_entry = take(&i, 2) != 0;
  const bool agrees = take(&i, 2) != 0;
  const unsigned int window = (unsigned int)take(&i, 4);
  const unsigned int lifetime = (unsigned int)take(&i, 7);
  const root_child_state state = grid_states[take(&i, 4)];
  *r = (root_child_record){
      .lifetime_count = lifetime,
      .window_count = window,
      .last_charge_ticks = 5,
      .last_charge_valid = agrees ? window != 0 : window == 0,
      .state = state,
      .slot_generation = 9,
  };
  *in = (root_restart_inputs){
      .child = 6,
      .compiled = compiled,
      .hard_max = hard_max,
      .entry = has_entry ? entry : 0,
      .slot = true,
      .window = {.faults = faults, .leak_ticks = leak},
      .timed = {.enabled = timed,
                .policy = {.capacity = 2,
                           .lifetime_limit = 4,
                           .leak_interval_ticks = 100},
                .lifetime_limit = 4},
      .clock_available = clock,
      .now_ticks = now,
  };
}

static void test_slot_window(void) {
  root_spec_state spec = {};
  root_spec_init(&spec);
  size_t reached[root_restart_quarantine + 1] = {};
  const size_t failed_before = check_failed;
  /* Stop at the first failing case: it names the defect, and the rest of
   * the grid would only repeat it. */
  for (size_t i = 0; i < grid_count && check_failed == failed_before; i++) {
    root_child_record r = {};
    root_restart_inputs in = {};
    grid_case(i, &r, &in);
    const root_restart_plan_result got = root_restart_plan(&spec, &r, &in);
    const slot_model_out want =
        slot_model(&r, &in, root_restart_ceiling(&spec, &in));
    CHECK(got.action == want.action);
    CHECK(same_record(&got.next, &want.next));
    CHECK(!got.policy_invalid);
    reached[got.action]++;

    /* No clock: quarantined whenever the clocked plan is (Q5). */
    root_restart_inputs blind = in;
    blind.clock_available = false;
    if (got.action == root_restart_quarantine) {
      CHECK(root_restart_plan(&spec, &r, &blind).action ==
            root_restart_quarantine);
    }

    /* A driver never sees the window: its plan moves with none of the slot
     * inputs, and it is never held or quarantined. */
    if (r.state != root_child_stopped && r.state != root_child_quarantined) {
      root_restart_inputs driver = in;
      driver.slot = false;
      const root_restart_plan_result base =
          root_restart_plan(&spec, &r, &driver);
      driver.window = (root_slot_window){.faults = 1, .leak_ticks = 7};
      const root_restart_plan_result moved =
          root_restart_plan(&spec, &r, &driver);
      CHECK(base.action == moved.action &&
            same_record(&base.next, &moved.next));
      CHECK(base.action != root_restart_hold &&
            base.action != root_restart_quarantine);
    }

    /* Reclaim: a quarantined slot returns to stopped with an empty window,
     * its lifetime and generation kept; any other record is unchanged. */
    const root_child_record back = root_slot_reclaim(&r);
    if (r.state == root_child_quarantined) {
      CHECK(back.state == root_child_stopped && back.window_count == 0 &&
            !back.last_charge_valid &&
            back.lifetime_count == r.lifetime_count &&
            back.slot_generation == r.slot_generation);
    } else {
      CHECK(same_record(&back, &r));
    }
  }
  if (check_failed != failed_before) {
    return;
  }
  /* Every outcome was reached, so no half of the law is vacuous. */
  CHECK(reached[root_restart_hold] > 0);
  CHECK(reached[root_restart_quarantine] > 0);
  CHECK(reached[root_restart_giveup_budget_exhausted] > 0);
  CHECK(reached[root_restart_giveup_no_entry] > 0);
  CHECK(reached[root_restart_ignore_gone] > 0);
}

/* The window as a sequence: from a fresh or reclaimed slot, F faults with no
 * leak quarantine exactly at the F-th (Q1), and faults a leak apart never
 * quarantine; past the lifetime ceiling the slot is gone, whatever the
 * window (Q2). */
static void test_slot_window_runs(void) {
  root_spec_state spec = {};
  root_spec_init(&spec);
  for (unsigned int f = 1; f <= 4; f++) {
    root_restart_inputs in = {
        .child = 6,
        .compiled = 10,
        .hard_max = hard_max,
        .entry = entry,
        .slot = true,
        .window = {.faults = f, .leak_ticks = 100},
        .clock_available = true,
        .now_ticks = 1000,
    };
    root_child_record r = {.state = root_child_stopped};
    for (unsigned int k = 1; k <= f; k++) {
      const root_restart_plan_result p = root_restart_plan(&spec, &r, &in);
      CHECK(p.action == (k == f ? root_restart_quarantine : root_restart_hold));
      r = p.next;
      in.now_ticks += 1;
    }
    CHECK(r.state == root_child_quarantined);
    r = root_slot_reclaim(&r);
    CHECK(r.state == root_child_stopped);
    /* A leak apart: never quarantined while lifetime lasts (f > 1), or
     * quarantined at every fault (f == 1), then gone at the ceiling. */
    unsigned int held = 0;
    unsigned int quarantined = 0;
    unsigned int gave_up = 0;
    for (unsigned int k = 0; k < 20; k++) {
      in.now_ticks += 100;
      const root_restart_plan_result p = root_restart_plan(&spec, &r, &in);
      switch (p.action) {
      case root_restart_hold:
        held++;
        r = p.next;
        break;
      case root_restart_quarantine:
        quarantined++;
        r = root_slot_reclaim(&p.next);
        break;
      case root_restart_giveup_budget_exhausted:
        gave_up++;
        r = p.next;
        break;
      case root_restart_ignore_gone:
        r = p.next;
        break;
      default:
        CHECK(false);
        break;
      }
    }
    CHECK_EQ_U64(held, f == 1 ? 0 : 10 - f);
    CHECK_EQ_U64(quarantined, f == 1 ? 10 - f : 0);
    CHECK_EQ_U64(gave_up, 1);
    CHECK(r.state == root_child_gone);
  }
}

static const char *const slot_state_names[] = {
    [root_child_live] = "live",
    [root_child_gone] = "gone",
    [root_child_stopped] = "stopped",
    [root_child_quarantined] = "quarantined",
};

static const char *const slot_action_names[] = {
    [root_restart_giveup_budget_exhausted] = "giveup_budget",
    [root_restart_giveup_no_entry] = "giveup_no_entry",
    [root_restart_ignore_gone] = "ignore_gone",
    [root_restart_hold] = "hold",
    [root_restart_quarantine] = "quarantine",
};

static void slot_record_fields(FILE *out, const root_child_record *r) {
  fprintf(out, "state=%s lifetime=%u window=%u valid=%d since=%llu",
          slot_state_names[r->state], r->lifetime_count, r->window_count,
          r->last_charge_valid, (unsigned long long)r->last_charge_ticks);
}

/* Every grid case of test_slot_window as one line: the record, the inputs
 * (the ceiling already applied, so the model needs no spec), then the plan
 * and the reclaim of the input record. apps/chryso_core's
 * prop_root_slot_window replays every line through chryso_root_policy. */
static bool emit_slot_window(const char *dir) {
  char path[512] = {};
  const int n = snprintf(path, sizeof path, "%s/slot_window.txt", dir);
  if (n < 0 || (size_t)n >= sizeof path) {
    return false;
  }
  FILE *out = fopen(path, "w");
  if (out == nullptr) {
    return false;
  }
  root_spec_state spec = {};
  root_spec_init(&spec);
  fprintf(out, "slot-window 1 count %zu\n", grid_count);
  for (size_t i = 0; i < grid_count; i++) {
    root_child_record r = {};
    root_restart_inputs in = {};
    grid_case(i, &r, &in);
    const root_restart_plan_result got = root_restart_plan(&spec, &r, &in);
    const root_child_record back = root_slot_reclaim(&r);
    fputs("case ", out);
    slot_record_fields(out, &r);
    fprintf(out, " ceiling=%u entry=%d faults=%u leak=%llu clock=%d now=%llu",
            root_restart_ceiling(&spec, &in), in.entry != 0, in.window.faults,
            (unsigned long long)in.window.leak_ticks, in.clock_available,
            (unsigned long long)in.now_ticks);
    fprintf(out, " | action=%s ", slot_action_names[got.action]);
    slot_record_fields(out, &got.next);
    fputs(" | reclaim ", out);
    slot_record_fields(out, &back);
    fputc('\n', out);
  }
  return fclose(out) == 0;
}

/* One trace per seed: the constants, then each step's inputs and outputs.
 * Writes DIR/trace_NNN.txt and DIR/manifest.txt; returns false on I/O
 * failure. */
static bool emit_traces(const char *dir) {
  static event events[max_events];
  static constexpr unsigned int trace_count = 64;
  char path[512] = {};
  for (unsigned int t = 0; t < trace_count; t++) {
    const int n = snprintf(path, sizeof path, "%s/trace_%03u.txt", dir, t);
    if (n < 0 || (size_t)n >= sizeof path) {
      return false;
    }
    trace_out = fopen(path, "w");
    if (trace_out == nullptr) {
      return false;
    }
    const bool mapped = t % 4 != 3;
    prop_rng rng = prop_seed(UINT64_C(0x9e3779b97f4a7c15) + t);
    const size_t count = generate(&rng, events, (unsigned int)(t % 4), false);
    sut s = {};
    sut_init(&s, mapped);
    fprintf(trace_out,
            "init mapped=%d now=%llu tokens=%u refill=%llu hard_max=%u "
            "entry=%llu pp=%u beam=%u present=%llu drivers=%llu "
            "compiled=",
            mapped, (unsigned long long)s.now, tokens,
            (unsigned long long)refill_ticks, hard_max,
            (unsigned long long)entry, pp, beam, (unsigned long long)present,
            (unsigned long long)drivers);
    for (unsigned int c = 0; c < trace_children; c++) {
      fprintf(trace_out, "%s%u", c ? "," : "", compiled_of(c));
    }
    fprintf(trace_out,
            " generation=%llu incarnation=%llu seq=%llu abi=%u cntfrq=%llu\n",
            (unsigned long long)s.status.root_generation,
            (unsigned long long)s.status.beam_incarnation,
            (unsigned long long)s.status.seq, (unsigned)chryso_abi_version,
            (unsigned long long)s.status.frequency);
    for (size_t i = 0; i < count; i++) {
      if (events[i].kind == ev_tick) {
        fprintf(trace_out, "tick %u\n", events[i].value);
      }
      (void)sut_step(&s, &events[i]);
    }
    fputs("end\n", trace_out);
    if (fclose(trace_out) != 0) {
      trace_out = nullptr;
      return false;
    }
    trace_out = nullptr;
  }
  const int n = snprintf(path, sizeof path, "%s/manifest.txt", dir);
  if (n < 0 || (size_t)n >= sizeof path) {
    return false;
  }
  FILE *manifest = fopen(path, "w");
  if (manifest == nullptr) {
    return false;
  }
  fprintf(manifest, "root-traces 1\ncount %u\n", trace_count);
  return fclose(manifest) == 0 && emit_slot_window(dir);
}

int main(int argc, char **argv) {
  if (argc == 3 && strcmp(argv[1], "--traces") == 0) {
    if (!emit_traces(argv[2])) {
      fprintf(stderr, "root_fallback: cannot write traces to %s\n", argv[2]);
      return 1;
    }
    return 0;
  }
  test_cap();
  test_unmapped_identity();
  test_timed_selector();
  test_slot_window();
  test_slot_window_runs();

  cover = (coverage){};
  run_property("identity", model_holds, UINT64_C(0x6a09e667f3bcc908), true,
               true);
  run_property("identity unmapped", model_holds, UINT64_C(0x3c6ef372fe94f82b),
               false, false);
  run_property("spec model", model_holds, UINT64_C(0xbb67ae8584caa73b), false,
               true);
  run_property("substitution", substitution_holds, UINT64_C(0xa54ff53a5f1d36f1),
               false, true);

  /* Every semantic class must have been reached. */
  CHECK(cover.giveups != 0);
  CHECK(cover.applied != 0);
  CHECK(cover.rate_limited != 0);
  CHECK(cover.stale != 0);
  CHECK(cover.already_done != 0);
  CHECK(cover.accepted_restarts != 0);
  CHECK(cover.ignored != 0);
  printf("root_fallback: coverage giveups=%u applied=%u rate_limited=%u "
         "stale=%u already_done=%u accepted=%u ignored=%u\n",
         cover.giveups, cover.applied, cover.rate_limited, cover.stale,
         cover.already_done, cover.accepted_restarts, cover.ignored);
  return check_finish("root_fallback");
}
