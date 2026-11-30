#include "restart_plan.h"

/* What an action does to the child's record. */
typedef enum : uint8_t {
  outcome_none,
  outcome_charge,
  outcome_stop,
  /* Charge, then hold a slot stopped. */
  outcome_hold,
  /* Charge, then quarantine a slot. */
  outcome_quarantine,
  outcome_count,
} outcome;

static constexpr size_t state_count = root_child_quarantined + 1;

/* The child machine, one row per root_child_state. A gone child absorbs
 * every outcome, which makes the absorption law hold by construction. A
 * stopped or quarantined slot cannot fault (Root suspended it), so its rows
 * are never reached by a fault and keep it where it is but for a give-up.
 * Only root_slot_reclaim leaves quarantined for stopped. */
static constexpr root_child_state child_next[state_count][outcome_count] = {
    [root_child_live] =
        {
            [outcome_none] = root_child_live,
            [outcome_charge] = root_child_live,
            [outcome_stop] = root_child_gone,
            [outcome_hold] = root_child_stopped,
            [outcome_quarantine] = root_child_quarantined,
        },
    [root_child_gone] =
        {
            [outcome_none] = root_child_gone,
            [outcome_charge] = root_child_gone,
            [outcome_stop] = root_child_gone,
            [outcome_hold] = root_child_gone,
            [outcome_quarantine] = root_child_gone,
        },
    [root_child_stopped] =
        {
            [outcome_none] = root_child_stopped,
            [outcome_charge] = root_child_stopped,
            [outcome_stop] = root_child_gone,
            [outcome_hold] = root_child_stopped,
            [outcome_quarantine] = root_child_quarantined,
        },
    [root_child_quarantined] =
        {
            [outcome_none] = root_child_quarantined,
            [outcome_charge] = root_child_quarantined,
            [outcome_stop] = root_child_gone,
            [outcome_hold] = root_child_quarantined,
            [outcome_quarantine] = root_child_quarantined,
        },
};

static outcome outcome_of(root_restart_action action) {
  switch (action) {
  case root_restart_resume:
    return outcome_charge;
  case root_restart_hold:
    return outcome_hold;
  case root_restart_quarantine:
    return outcome_quarantine;
  case root_restart_giveup_budget_exhausted:
  case root_restart_giveup_window_exhausted:
  case root_restart_giveup_lifetime_exhausted:
  case root_restart_giveup_no_entry:
    return outcome_stop;
  case root_restart_ignore_gone:
    break;
  }
  return outcome_none;
}

/* An undeclared state is treated as gone, the safe end of the machine. */
static root_child_state state_of(root_child_state state) {
  switch (state) {
  case root_child_live:
  case root_child_gone:
  case root_child_stopped:
  case root_child_quarantined:
    return state;
  }
  return root_child_gone;
}

static unsigned int min_u(unsigned int a, unsigned int b) {
  return a < b ? a : b;
}

/* Which selector decides. Chosen per call from the inputs, so a clock lost
 * mid-incarnation moves timed to lifetime_fallback and never back. */
typedef enum : uint8_t {
  selector_lifetime,
  selector_timed,
  selector_lifetime_fallback,
} selector;

static selector select_of(const root_restart_inputs *in) {
  if (!in->timed.enabled) {
    return selector_lifetime;
  }
  return in->clock_available && in->timed.policy.capacity != 0
             ? selector_timed
             : selector_lifetime_fallback;
}

unsigned int root_restart_ceiling(const root_spec_state *spec,
                                  const root_restart_inputs *in) {
  const unsigned int budget =
      root_spec_budget(spec, in->child, in->compiled, in->hard_max);
  if (!in->timed.enabled) {
    return budget;
  }
  const unsigned int limit = in->timed.policy.capacity != 0
                                 ? in->timed.policy.lifetime_limit
                                 : in->timed.lifetime_limit;
  return min_u(budget, limit);
}

/* The slot window after leaking what the clock allows. Without a usable
 * clock nothing leaks, so the count only grows (the no-clock law). A record
 * the window could not have produced (more charges than faults, or a count
 * without a valid charge time) reads as full: the safe end is quarantine. */
static root_child_record slot_leaked(const root_child_record *record,
                                     const root_restart_inputs *in) {
  root_child_record next = *record;
  const unsigned int faults = in->window.faults;
  if (next.window_count > faults ||
      next.last_charge_valid != (next.window_count != 0)) {
    next.window_count = faults;
    next.last_charge_valid = true;
    next.last_charge_ticks = in->now_ticks;
    return next;
  }
  if (!next.last_charge_valid || !in->clock_available ||
      in->window.leak_ticks == 0 || in->now_ticks < next.last_charge_ticks) {
    return next;
  }
  const uint64_t leaked =
      (in->now_ticks - next.last_charge_ticks) / in->window.leak_ticks;
  if (leaked >= next.window_count) {
    next.window_count = 0;
    next.last_charge_valid = false;
    next.last_charge_ticks = 0;
  } else if (leaked != 0) {
    next.window_count -= (unsigned int)leaked;
    next.last_charge_ticks += leaked * in->window.leak_ticks;
  }
  return next;
}

/* A slot's fault: gone, then the lifetime ceiling, then the entry, as for a
 * driver; then the charge, which quarantines when it fills the window. */
static root_restart_plan_result plan_slot(const root_spec_state *spec,
                                          const root_child_record *record,
                                          const root_restart_inputs *in) {
  root_restart_plan_result out = {.next = *record};
  out.action =
      root_restart_decide(record, root_restart_ceiling(spec, in), in->entry);
  if (out.action != root_restart_resume) {
    out.next.state =
        child_next[state_of(record->state)][outcome_of(out.action)];
    return out;
  }
  out.next = slot_leaked(record, in);
  root_record_charge(&out.next);
  if (out.next.window_count == 0) {
    out.next.last_charge_ticks = in->now_ticks;
    out.next.last_charge_valid = true;
  }
  /* A full window stays full: window_count never passes faults. */
  if (out.next.window_count < in->window.faults) {
    out.next.window_count++;
  }
  out.action = out.next.window_count >= in->window.faults
                   ? root_restart_quarantine
                   : root_restart_hold;
  out.next.state = child_next[state_of(record->state)][outcome_of(out.action)];
  return out;
}

root_child_record root_slot_reclaim(const root_child_record *record) {
  root_child_record next = *record;
  if (record->state != root_child_quarantined) {
    return next;
  }
  next.state = root_child_stopped;
  next.window_count = 0;
  next.last_charge_valid = false;
  next.last_charge_ticks = 0;
  return next;
}

root_restart_plan_result root_restart_plan(const root_spec_state *spec,
                                           const root_child_record *record,
                                           const root_restart_inputs *in) {
  if (in->slot) {
    return plan_slot(spec, record, in);
  }
  root_restart_plan_result out = {.next = *record};
  const unsigned int budget =
      root_spec_budget(spec, in->child, in->compiled, in->hard_max);
  bool charged = false;
  switch (select_of(in)) {
  case selector_lifetime:
    out.action = root_restart_decide(record, budget, in->entry);
    break;
  case selector_lifetime_fallback:
    /* No usable clock: a lifetime-only ceiling, which never refills. */
    out.action = root_restart_decide(
        record, min_u(budget, in->timed.lifetime_limit), in->entry);
    break;
  case selector_timed: {
    /* The spec may lower the test ceiling, never raise it. */
    root_budget_policy policy = in->timed.policy;
    policy.lifetime_limit = min_u(policy.lifetime_limit, budget);
    const root_timed_decision decision =
        root_restart_decide_at(record, &policy, in->entry, in->now_ticks);
    if (decision.error != root_timed_valid) {
      out.policy_invalid = true;
      out.action = root_restart_giveup_budget_exhausted;
      break;
    }
    out.action = decision.action;
    if (out.action == root_restart_resume) {
      out.next = decision.next;
      charged = true;
    }
    break;
  }
  }
  const outcome effect = outcome_of(out.action);
  if ((effect == outcome_charge || effect == outcome_hold) && !charged) {
    root_record_charge(&out.next);
  }
  out.next.state = child_next[state_of(record->state)][effect];
  return out;
}
