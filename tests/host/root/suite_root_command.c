/* Root's PPC command decisions without Microkit headers. A decision with no
 * action is what keeps the adapter away from every capability, so each
 * rejection below also checks action == root_command_none. command.h is
 * included twice to check its guard.
 *
 * Slot laws, each killed by the planted defect beside it on a copy:
 * - START_SLOT runs only a present, stopped slot, with an entry, at a
 *   generation newer than its own (start at the same generation; start of a
 *   running slot; start without an entry; a driver accepted as a slot)
 * - over seeded streams, a slot's generation only grows and no two
 *   accepted starts share one (the START_SLOT defects also fail here)
 * - STOP_CHILD stops only the running incarnation the caller observed
 *   (stop at any generation)
 * - RECLAIM_SLOT acts only on a quarantined slot, at the generation it was
 *   quarantined at, under the observed fence; an identical retry is
 *   already_done and any other mismatch stale; START_SLOT of a quarantined
 *   slot is refused (reclaim of a stopped slot; reclaim at any generation;
 *   reclaim without the fence; START accepted while quarantined) */
#include "check.h"
#include "command.h"

static constexpr unsigned int pp = 11;
static constexpr uint32_t capacity = 32;
/* 32 tokens per 3200 ticks: one token every 100 ticks. */
static constexpr uint64_t refill = 3200;
static constexpr uint64_t interval = 100;
/* Serial, timer, blk, eth, crasher and beam present; drivers 0..3. */
static constexpr uint64_t present = UINT64_C(0x3f);
static constexpr uint64_t drivers = UINT64_C(0x0f);
static constexpr unsigned int beam = 5;
static constexpr unsigned int crasher = 4;
static constexpr unsigned int timer = 1;

static root_child_record records[chryso_child_count];
static root_command_state state;
static root_command_view view;

static void fresh(void) {
  for (size_t i = 0; i < chryso_child_count; i++) {
    records[i] = (root_child_record){};
  }
  root_command_init(&state, capacity, refill, 1000, true);
  view = (root_command_view){
      .abi_version = chryso_abi_version,
      .root_generation = 1,
      .beam_incarnation = 1,
      .cntfrq = 62500000,
      .seq = 2,
      .publishing = true,
      .present_mask = present,
      .driver_mask = drivers,
      .child_count = chryso_child_count,
      .records = records,
  };
}

static root_command_decision call(uint16_t opcode, uint64_t a0, uint64_t a1,
                                  uint64_t a2, uint64_t a3, uint64_t now) {
  const uint64_t args[root_command_words] = {a0, a1, a2, a3};
  return root_command_decide(&state, &view, opcode, args, now, true);
}

static root_command_decision restart(unsigned int child, uint64_t now) {
  return call(chryso_pp_opcode_restart_child, child, view.root_generation,
              view.seq, records[child].lifetime_count, now);
}

/* What the adapter does after an ok restart: charge, publish, reply. */
static void perform(root_command_decision *d) {
  CHECK(d->action == root_command_restart);
  records[d->child.value].lifetime_count++;
  view.seq += 2;
  d->values[0] = chryso_root_event_kind_restart;
  d->values[1] = 0;
  d->values[2] = records[d->child.value].lifetime_count;
  d->values[3] = view.seq;
  root_command_complete(&state, d);
}

static void rejected_without_action(root_command_decision d,
                                    chryso_ctl_result want) {
  CHECK_EQ_U64(d.result, want);
  CHECK(d.action == root_command_none);
}

static void test_frame(void) {
  fresh();
  CHECK_EQ_U64(root_command_frame(&state, pp, pp, chryso_pp_opcode_hello, 4),
               chryso_ctl_result_ok);
  CHECK_EQ_U64(
      root_command_frame(&state, pp + 1, pp, chryso_pp_opcode_hello, 4),
      chryso_ctl_result_refused);
  CHECK_EQ_U64(root_command_frame(&state, 0, pp, chryso_pp_opcode_hello, 4),
               chryso_ctl_result_refused);
  const uint64_t counts[] = {0, 1, 3, 5, 64, UINT64_MAX};
  for (size_t i = 0; i < sizeof(counts) / sizeof(counts[0]); i++) {
    CHECK_EQ_U64(root_command_frame(&state, pp, pp,
                                    chryso_pp_opcode_restart_child, counts[i]),
                 chryso_ctl_result_bad_arg);
  }
  const uint64_t labels[] = {0, 8, 0xffff, 0x10001, 0x10007, UINT64_MAX};
  for (size_t i = 0; i < sizeof(labels) / sizeof(labels[0]); i++) {
    CHECK_EQ_U64(root_command_frame(&state, pp, pp, labels[i], 4),
                 chryso_ctl_result_bad_arg);
  }
  for (uint64_t op = chryso_pp_opcode_hello; op <= chryso_pp_opcode_sync;
       op++) {
    CHECK_EQ_U64(root_command_frame(&state, pp, pp, op, 4),
                 chryso_ctl_result_ok);
  }
  /* Frame rejections are tallied but spend no token. */
  CHECK_EQ_U64(state.rejected, 2 + 6 + 6);
  CHECK_EQ_U64(state.tokens, capacity);
}

static void test_unused_words(void) {
  fresh();
  rejected_without_action(
      call(chryso_pp_opcode_hello, chryso_abi_version, 1, 0, 0, 1000),
      chryso_ctl_result_bad_arg);
  rejected_without_action(
      call(chryso_pp_opcode_hello, chryso_abi_version, 0, 0, 1, 1000),
      chryso_ctl_result_bad_arg);
  for (size_t w = 0; w < root_command_words; w++) {
    uint64_t args[root_command_words] = {};
    args[w] = 1;
    rejected_without_action(root_command_decide(&state, &view,
                                                chryso_pp_opcode_sync, args,
                                                1000, true),
                            chryso_ctl_result_bad_arg);
  }
  CHECK_EQ_U64(state.tokens, capacity);
  CHECK_EQ_U64(state.rejected, 6);
}

static void test_hello(void) {
  fresh();
  root_command_decision d =
      call(chryso_pp_opcode_hello, chryso_abi_version, 0, 0, 0, 1000);
  CHECK_EQ_U64(d.result, chryso_ctl_result_ok);
  CHECK(d.action == root_command_none);
  CHECK_EQ_U64(d.values[0], chryso_abi_version);
  CHECK_EQ_U64(d.values[1], 1);
  CHECK_EQ_U64(d.values[2], 1);
  CHECK_EQ_U64(d.values[3], 62500000);
  d = call(chryso_pp_opcode_hello, chryso_abi_version + 1, 0, 0, 0, 1000);
  rejected_without_action(d, chryso_ctl_result_bad_version);
  CHECK_EQ_U64(d.values[0], chryso_abi_version);
  /* HELLO does not depend on publication. */
  view.publishing = false;
  CHECK_EQ_U64(
      call(chryso_pp_opcode_hello, chryso_abi_version, 0, 0, 0, 1000).result,
      chryso_ctl_result_ok);
  CHECK_EQ_U64(state.tokens, capacity - 3);
}

static void test_sync(void) {
  fresh();
  (void)root_command_frame(&state, pp + 1, pp, chryso_pp_opcode_sync, 4);
  (void)call(chryso_pp_opcode_hello, chryso_abi_version, 0, 0, 0, 1000);
  root_command_decision d = call(chryso_pp_opcode_sync, 0, 0, 0, 0, 1000);
  CHECK_EQ_U64(d.result, chryso_ctl_result_ok);
  CHECK_EQ_U64(d.values[0], 2);
  CHECK_EQ_U64(d.values[1], 2);
  CHECK_EQ_U64(d.values[2], 0);
  CHECK_EQ_U64(d.values[3], 1);
  view.publishing = false;
  rejected_without_action(call(chryso_pp_opcode_sync, 0, 0, 0, 0, 1000),
                          chryso_ctl_result_refused);
}

static void test_restart_ok_and_duplicate(void) {
  fresh();
  root_command_decision d = restart(timer, 1000);
  CHECK_EQ_U64(d.result, chryso_ctl_result_ok);
  CHECK_EQ_U64(d.child.value, timer);
  const uint64_t observed_seq = view.seq;
  perform(&d);
  /* The lost-reply retry: identical words, now behind the published seq. */
  const root_command_decision again =
      call(chryso_pp_opcode_restart_child, timer, 1, observed_seq, 0, 1000);
  rejected_without_action(again, chryso_ctl_result_already_done);
  for (size_t i = 0; i < root_command_words; i++) {
    CHECK_EQ_U64(again.values[i], d.values[i]);
  }
  CHECK_EQ_U64(records[timer].lifetime_count, 1);
  /* A fresh observation is a new command. */
  d = restart(timer, 1000);
  CHECK_EQ_U64(d.result, chryso_ctl_result_ok);
  perform(&d);
  /* The first command again, now reordered behind the second: stale. */
  const root_command_decision late =
      call(chryso_pp_opcode_restart_child, timer, 1, observed_seq, 0, 1000);
  rejected_without_action(late, chryso_ctl_result_stale);
  CHECK_EQ_U64(late.values[0], 1);
  CHECK_EQ_U64(late.values[1], view.seq);
  CHECK_EQ_U64(late.values[2], 2);
}

static void test_restart_preconditions(void) {
  fresh();
  rejected_without_action(
      call(chryso_pp_opcode_restart_child, timer, 2, view.seq, 0, 1000),
      chryso_ctl_result_stale);
  rejected_without_action(
      call(chryso_pp_opcode_restart_child, timer, 1, view.seq + 2, 0, 1000),
      chryso_ctl_result_stale);
  rejected_without_action(
      call(chryso_pp_opcode_restart_child, timer, 1, view.seq, 1, 1000),
      chryso_ctl_result_stale);
  rejected_without_action(restart(beam, 1000), chryso_ctl_result_refused);
  rejected_without_action(restart(crasher, 1000), chryso_ctl_result_refused);
  const uint64_t bad_children[] = {6,          chryso_child_count, 64,
                                   UINT32_MAX, UINT64_C(1) << 32,  UINT64_MAX};
  for (size_t i = 0; i < sizeof(bad_children) / sizeof(bad_children[0]); i++) {
    rejected_without_action(call(chryso_pp_opcode_restart_child,
                                 bad_children[i], 1, view.seq, 0, 1000),
                            chryso_ctl_result_bad_arg);
  }
  /* The crasher is absent in production. */
  view.present_mask = present & ~(UINT64_C(1) << crasher);
  rejected_without_action(restart(crasher, 1000), chryso_ctl_result_bad_arg);
  records[timer].state = root_child_gone;
  rejected_without_action(restart(timer, 1000), chryso_ctl_result_refused);
  records[timer].state = root_child_live;
  view.publishing = false;
  rejected_without_action(restart(timer, 1000), chryso_ctl_result_refused);
}

/* A completed command stays already_done even if publication stopped
 * during it or the child went gone afterwards. */
static void test_duplicate_survives_later_state(void) {
  fresh();
  root_command_decision d = restart(timer, 1000);
  const uint64_t observed_seq = view.seq;
  perform(&d);
  view.publishing = false;
  records[timer].state = root_child_gone;
  rejected_without_action(
      call(chryso_pp_opcode_restart_child, timer, 1, observed_seq, 0, 1000),
      chryso_ctl_result_already_done);
}

/* xorshift64: deterministic, no libc rand. */
static uint64_t next(uint64_t *s) {
  *s ^= *s << 13;
  *s ^= *s >> 7;
  *s ^= *s << 17;
  return *s;
}

/* Without slots in the image, START_SLOT, STOP_CHILD and RECLAIM_SLOT
 * address nothing (bad_arg for every id), and RESUME_CHILD stays refused. */
static void test_slot_opcodes(void) {
  fresh();
  /* One interval per call keeps the bucket from limiting the sweep. */
  uint64_t now = 1000;
  for (uint64_t child = 0; child < chryso_child_count; child++) {
    now += interval;
    rejected_without_action(
        call(chryso_pp_opcode_start_slot, child, 1, view.seq, 1, now),
        chryso_ctl_result_bad_arg);
    now += interval;
    rejected_without_action(
        call(chryso_pp_opcode_stop_child, child, 1, view.seq, 0, now),
        chryso_ctl_result_bad_arg);
    now += interval;
    rejected_without_action(
        call(chryso_pp_opcode_resume_child, child, 1, view.seq, 0, now),
        chryso_ctl_result_refused);
    now += interval;
    rejected_without_action(
        call(chryso_pp_opcode_reclaim_slot, child, 1, view.seq, 0, now),
        chryso_ctl_result_bad_arg);
  }
}

/* A pool image: slots 6..9 present and stopped, as Root's init leaves them. */
static constexpr unsigned int slot = 6;
static constexpr uint64_t slots = UINT64_C(0xf) << slot;

static void fresh_pool(void) {
  fresh();
  view.present_mask = present | slots;
  view.slot_mask = slots;
  view.slot_entry = 0x200000;
  for (unsigned int i = slot; i < slot + 4; i++) {
    records[i].state = root_child_stopped;
  }
}

static root_command_decision start_at(unsigned int child, uint64_t gen,
                                      uint64_t now) {
  return call(chryso_pp_opcode_start_slot, child, view.root_generation,
              view.seq, gen, now);
}

static root_command_decision stop_at(unsigned int child, uint64_t gen,
                                     uint64_t now) {
  return call(chryso_pp_opcode_stop_child, child, view.root_generation,
              view.seq, gen, now);
}

/* What the adapter does after an ok slot command: commit, publish, reply. */
static void perform_slot(root_command_decision *d) {
  root_child_record *r = &records[d->child.value];
  if (d->action == root_command_start_slot) {
    r->slot_generation = d->args[3];
    r->state = root_child_live;
  } else if (d->action == root_command_reclaim_slot) {
    CHECK(r->state == root_child_quarantined);
    r->state = root_child_stopped;
    r->window_count = 0;
    r->last_charge_valid = false;
  } else {
    CHECK(d->action == root_command_stop_slot);
    r->state = root_child_stopped;
  }
  view.seq += 2;
  d->values[0] = r->slot_generation;
  d->values[1] = view.seq;
  d->values[2] = r->lifetime_count;
  root_command_complete(&state, d);
}

static void expect_stale_slot(root_command_decision d, unsigned int child) {
  rejected_without_action(d, chryso_ctl_result_stale);
  CHECK_EQ_U64(d.values[0], view.root_generation);
  CHECK_EQ_U64(d.values[1], view.seq);
  CHECK_EQ_U64(d.values[2], records[child].slot_generation);
}

/* START_SLOT runs a stopped slot once per generation. A start of a
 * non-slot, an absent or gone slot, a running slot, or at a generation not
 * newer than the slot's has no effect. */
static void test_start_slot(void) {
  fresh_pool();
  uint64_t now = 1000;
  /* Generation 0 is never newer: it means "never started". */
  expect_stale_slot(start_at(slot, 0, now += interval), slot);
  root_command_decision d = start_at(slot, 1, now += interval);
  CHECK_EQ_U64(d.result, chryso_ctl_result_ok);
  CHECK(d.action == root_command_start_slot);
  CHECK_EQ_U64(d.child.value, slot);
  perform_slot(&d);
  CHECK_EQ_U64(state.memo_values[0], 1);

  /* A lost reply: the identical retry is already_done with the stored reply. */
  const uint64_t observed = view.seq - 2;
  const uint64_t args[root_command_words] = {slot, 1, observed, 1};
  root_command_decision retry = root_command_decide(
      &state, &view, chryso_pp_opcode_start_slot, args, now += interval, true);
  rejected_without_action(retry, chryso_ctl_result_already_done);
  CHECK_EQ_U64(retry.values[0], 1);

  /* Running: refused, whatever the generation. */
  rejected_without_action(start_at(slot, 2, now += interval),
                          chryso_ctl_result_refused);
  /* A driver, the BEAM and an id outside the image are not slots. */
  rejected_without_action(start_at(timer, 1, now += interval),
                          chryso_ctl_result_bad_arg);
  rejected_without_action(start_at(beam, 1, now += interval),
                          chryso_ctl_result_bad_arg);
  rejected_without_action(start_at(slot + 4, 1, now += interval),
                          chryso_ctl_result_bad_arg);
  /* An observation from before the last publication is stale. */
  const uint64_t old[root_command_words] = {slot + 1, 1, view.seq - 2, 1};
  expect_stale_slot(root_command_decide(&state, &view,
                                        chryso_pp_opcode_start_slot, old,
                                        now += interval, true),
                    slot + 1);
  /* An image without an entry refuses every start. */
  view.slot_entry = 0;
  rejected_without_action(start_at(slot + 1, 1, now += interval),
                          chryso_ctl_result_refused);
  view.slot_entry = 0x200000;
  /* A gone slot is refused, and no publication refuses every state change. */
  records[slot + 2].state = root_child_gone;
  rejected_without_action(start_at(slot + 2, 1, now += interval),
                          chryso_ctl_result_refused);
  view.publishing = false;
  rejected_without_action(start_at(slot + 3, 1, now += interval),
                          chryso_ctl_result_refused);
}

/* STOP_CHILD stops only the incarnation the caller observed. */
static void test_stop_slot(void) {
  fresh_pool();
  uint64_t now = 1000;
  root_command_decision d = start_at(slot, 4, now += interval);
  perform_slot(&d);
  /* A late stop meant for an older incarnation, or a future one, is stale. */
  expect_stale_slot(stop_at(slot, 3, now += interval), slot);
  expect_stale_slot(stop_at(slot, 5, now += interval), slot);
  CHECK(records[slot].state == root_child_live);
  d = stop_at(slot, 4, now += interval);
  CHECK_EQ_U64(d.result, chryso_ctl_result_ok);
  CHECK(d.action == root_command_stop_slot);
  perform_slot(&d);
  /* Stopped already: refused. A restart at the same generation is stale. */
  rejected_without_action(stop_at(slot, 4, now += interval),
                          chryso_ctl_result_refused);
  expect_stale_slot(start_at(slot, 4, now += interval), slot);
  d = start_at(slot, 5, now += interval);
  CHECK_EQ_U64(d.result, chryso_ctl_result_ok);
  /* RESTART_CHILD never reaches a slot, which is not a driver. */
  perform_slot(&d);
  rejected_without_action(restart(slot, now += interval),
                          chryso_ctl_result_refused);
}

static root_command_decision reclaim_at(unsigned int child, uint64_t gen,
                                        uint64_t now) {
  return call(chryso_pp_opcode_reclaim_slot, child, view.root_generation,
              view.seq, gen, now);
}

/* RECLAIM_SLOT returns a quarantined slot to stopped, at its own generation
 * and under the observed fence; START_SLOT of a quarantined slot is refused;
 * a reclaim leaves the lifetime count where it was. */
static void test_reclaim_slot(void) {
  fresh_pool();
  uint64_t now = 1000;
  records[slot].state = root_child_quarantined;
  records[slot].slot_generation = 3;
  records[slot].lifetime_count = 3;
  records[slot].window_count = 3;
  records[slot].last_charge_valid = true;
  /* Quarantined: no start, at any generation. */
  rejected_without_action(start_at(slot, 4, now += interval),
                          chryso_ctl_result_refused);
  rejected_without_action(start_at(slot, 1000, now += interval),
                          chryso_ctl_result_refused);
  /* Another generation, or an old fence, is stale. */
  expect_stale_slot(reclaim_at(slot, 2, now += interval), slot);
  expect_stale_slot(reclaim_at(slot, 4, now += interval), slot);
  const uint64_t old[root_command_words] = {slot, 1, view.seq - 2, 3};
  expect_stale_slot(root_command_decide(&state, &view,
                                        chryso_pp_opcode_reclaim_slot, old,
                                        now += interval, true),
                    slot);
  /* A stopped or running slot is not quarantined: refused. */
  rejected_without_action(reclaim_at(slot + 1, 0, now += interval),
                          chryso_ctl_result_refused);
  /* The reclaim, then its lost reply's identical retry. */
  const uint64_t observed = view.seq;
  root_command_decision d = reclaim_at(slot, 3, now += interval);
  CHECK_EQ_U64(d.result, chryso_ctl_result_ok);
  CHECK(d.action == root_command_reclaim_slot);
  perform_slot(&d);
  CHECK(records[slot].state == root_child_stopped);
  CHECK_EQ_U64(records[slot].lifetime_count, 3);
  CHECK_EQ_U64(records[slot].slot_generation, 3);
  const uint64_t again[root_command_words] = {slot, 1, observed, 3};
  root_command_decision retry =
      root_command_decide(&state, &view, chryso_pp_opcode_reclaim_slot, again,
                          now += interval, true);
  rejected_without_action(retry, chryso_ctl_result_already_done);
  CHECK_EQ_U64(retry.values[0], 3);
  /* A fresh reclaim of the now stopped slot is refused; it starts again. */
  rejected_without_action(reclaim_at(slot, 3, now += interval),
                          chryso_ctl_result_refused);
  d = start_at(slot, 4, now += interval);
  CHECK_EQ_U64(d.result, chryso_ctl_result_ok);
  /* A gone slot is refused, and no publication refuses every reclaim. */
  records[slot + 2].state = root_child_gone;
  rejected_without_action(reclaim_at(slot + 2, 0, now += interval),
                          chryso_ctl_result_refused);
  records[slot + 3].state = root_child_quarantined;
  view.publishing = false;
  rejected_without_action(reclaim_at(slot + 3, 0, now += interval),
                          chryso_ctl_result_refused);
}

/* Over seeded streams of slot commands from menus of boundary values
 * (generation 0, the slot's, one either side, far ahead; the current or an
 * old seq; retries of earlier words), with running slots quarantined at
 * random as Root's faults would: a slot's generation only grows, no two
 * accepted starts share a generation, no start runs a quarantined slot,
 * every accepted stop names the running incarnation, every accepted reclaim
 * names a quarantined slot's own generation, and no accepted command reuses
 * an observed seq. */
static void test_slot_streams(void) {
  size_t total_reclaims = 0;
  for (uint64_t seed = 1; seed <= 64; seed++) {
    fresh_pool();
    uint64_t s = seed * UINT64_C(0xd1b54a32d192ed03);
    uint64_t history[32][root_command_words + 1] = {};
    size_t kept = 0;
    uint64_t started[4][64] = {};
    size_t starts[4] = {};
    uint64_t now = 1000;
    size_t accepted = 0;
    size_t reclaims = 0;
    for (size_t step = 0; step < 400; step++) {
      now += next(&s) % (2 * interval);
      /* A fault Root quarantines: a running slot is held, as restart_plan
       * would after its window filled. */
      if (next(&s) % 6 == 0) {
        root_child_record *r = &records[slot + next(&s) % 4];
        if (r->state == root_child_live) {
          r->state = root_child_quarantined;
        }
        continue;
      }
      uint64_t args[root_command_words] = {};
      static constexpr uint16_t ops[] = {chryso_pp_opcode_start_slot,
                                         chryso_pp_opcode_stop_child,
                                         chryso_pp_opcode_reclaim_slot};
      uint16_t opcode = ops[next(&s) % 3];
      const unsigned int child = slot + (unsigned int)(next(&s) % 5);
      const uint64_t gen =
          child < slot + 4 ? records[child].slot_generation : 0;
      const uint64_t menu[] = {0,          gen,
                               gen + 1,    gen > 0 ? gen - 1 : 0,
                               gen + 1000, UINT64_MAX - 1,
                               UINT64_MAX};
      if (next(&s) % 4 == 0 && kept != 0) {
        const size_t k = next(&s) % kept;
        for (size_t w = 0; w < root_command_words; w++) {
          args[w] = history[k][w];
        }
        opcode = (uint16_t)history[k][root_command_words];
      } else {
        args[0] = child;
        args[1] = next(&s) % 8 == 0 ? 2 : 1;
        args[2] = next(&s) % 4 == 0 ? view.seq - 2 : view.seq;
        args[3] = menu[next(&s) % (sizeof menu / sizeof menu[0])];
      }
      if (kept < 32) {
        for (size_t w = 0; w < root_command_words; w++) {
          history[kept][w] = args[w];
        }
        history[kept][root_command_words] = opcode;
        kept++;
      }
      root_command_decision d =
          root_command_decide(&state, &view, opcode, args, now, true);
      if (d.action == root_command_none) {
        continue;
      }
      accepted++;
      const unsigned int c = d.child.value;
      CHECK(((slots >> c) & 1u) != 0);
      CHECK_EQ_U64(args[1], view.root_generation);
      CHECK_EQ_U64(args[2], view.seq);
      if (d.action == root_command_start_slot) {
        CHECK(records[c].state == root_child_stopped);
        CHECK(args[3] > records[c].slot_generation);
        for (size_t i = 0; i < starts[c - slot]; i++) {
          CHECK(started[c - slot][i] != args[3]);
        }
        if (starts[c - slot] < 64) {
          started[c - slot][starts[c - slot]++] = args[3];
        }
      } else if (d.action == root_command_reclaim_slot) {
        CHECK(records[c].state == root_child_quarantined);
        CHECK_EQ_U64(args[3], records[c].slot_generation);
        reclaims++;
      } else {
        CHECK(records[c].state == root_child_live);
        CHECK_EQ_U64(args[3], records[c].slot_generation);
      }
      const uint64_t before = records[c].slot_generation;
      perform_slot(&d);
      CHECK(records[c].slot_generation >= before);
    }
    CHECK(accepted > 0);
    total_reclaims += reclaims;
  }
  /* The reclaim half of the law was reached. */
  CHECK(total_reclaims > 0);
}

static void test_bucket_refill(void) {
  fresh();
  for (uint32_t i = 0; i < capacity; i++) {
    CHECK_EQ_U64(call(chryso_pp_opcode_sync, 0, 0, 0, 0, 1000).result,
                 chryso_ctl_result_ok);
  }
  rejected_without_action(call(chryso_pp_opcode_sync, 0, 0, 0, 0, 1000),
                          chryso_ctl_result_rate_limited);
  /* One tick short of an interval: still empty. */
  rejected_without_action(
      call(chryso_pp_opcode_sync, 0, 0, 0, 0, 1000 + interval - 1),
      chryso_ctl_result_rate_limited);
  CHECK_EQ_U64(call(chryso_pp_opcode_sync, 0, 0, 0, 0, 1000 + interval).result,
               chryso_ctl_result_ok);
  rejected_without_action(
      call(chryso_pp_opcode_sync, 0, 0, 0, 0, 1000 + interval),
      chryso_ctl_result_rate_limited);
  /* 2.5 intervals later: two tokens, the half interval carries over. */
  const uint64_t t = 1000 + interval + 2 * interval + interval / 2;
  CHECK_EQ_U64(call(chryso_pp_opcode_sync, 0, 0, 0, 0, t).result,
               chryso_ctl_result_ok);
  CHECK_EQ_U64(state.tokens, 1);
  CHECK_EQ_U64(call(chryso_pp_opcode_sync, 0, 0, 0, 0, t + interval / 2).result,
               chryso_ctl_result_ok);
  CHECK_EQ_U64(state.tokens, 1);
  /* A long idle period caps at capacity. */
  (void)call(chryso_pp_opcode_sync, 0, 0, 0, 0, UINT64_MAX / 2);
  CHECK_EQ_U64(state.tokens, capacity - 1);
  CHECK_EQ_U64(state.last_ticks, UINT64_MAX / 2);
  CHECK_EQ_U64(state.rate_limited, 3);
  CHECK(state.refill == root_command_refill_running);
}

static void test_clock_rollback(void) {
  fresh();
  for (uint32_t i = 0; i < capacity; i++) {
    (void)call(chryso_pp_opcode_sync, 0, 0, 0, 0, 5000);
  }
  CHECK_EQ_U64(state.tokens, 0);
  /* The sample at 5000 granted nothing beyond the full bucket; go back. */
  rejected_without_action(call(chryso_pp_opcode_sync, 0, 0, 0, 0, 999),
                          chryso_ctl_result_rate_limited);
  CHECK(state.refill == root_command_refill_off);
  /* off is absorbing: no later sample refills. */
  rejected_without_action(call(chryso_pp_opcode_sync, 0, 0, 0, 0, UINT64_MAX),
                          chryso_ctl_result_rate_limited);
  CHECK_EQ_U64(state.tokens, 0);
}

static void test_clock_unavailable(void) {
  fresh();
  const uint64_t args[root_command_words] = {};
  CHECK_EQ_U64(root_command_decide(&state, &view, chryso_pp_opcode_sync, args,
                                   2000, false)
                   .result,
               chryso_ctl_result_ok);
  CHECK(state.refill == root_command_refill_off);
  CHECK_EQ_U64(state.tokens, capacity - 1);
  /* Unavailable at init: spend the initial bucket, never refill. */
  root_command_init(&state, capacity, refill, 0, false);
  CHECK(state.refill == root_command_refill_off);
  for (uint32_t i = 0; i < capacity; i++) {
    CHECK_EQ_U64(call(chryso_pp_opcode_sync, 0, 0, 0, 0, i * interval).result,
                 chryso_ctl_result_ok);
  }
  rejected_without_action(call(chryso_pp_opcode_sync, 0, 0, 0, 0, UINT64_MAX),
                          chryso_ctl_result_rate_limited);
  /* No refill interval or no capacity. */
  root_command_init(&state, capacity, 0, 0, true);
  CHECK(state.refill == root_command_refill_off);
  root_command_init(&state, 0, refill, 0, true);
  rejected_without_action(call(chryso_pp_opcode_sync, 0, 0, 0, 0, 1000),
                          chryso_ctl_result_rate_limited);
  /* An interval that does not divide evenly rounds up. */
  root_command_init(&state, 3, 10, 0, true);
  CHECK_EQ_U64(state.interval_ticks, 4);
}

/* A rate-limited, stale or refused restart must not consume the fence. */
static void test_rejections_keep_fence(void) {
  fresh();
  root_command_decision d = restart(timer, 1000);
  const uint64_t observed_seq = view.seq;
  perform(&d);
  (void)restart(beam, 1000);
  (void)call(chryso_pp_opcode_restart_child, timer, 1, 0, 0, 1000);
  CHECK(state.fence == root_command_fence_completed);
  CHECK_EQ_U64(
      call(chryso_pp_opcode_restart_child, timer, 1, observed_seq, 0, 1000)
          .result,
      chryso_ctl_result_already_done);
}

/* Random command streams, including verbatim replays of earlier commands:
 * no observed seq ever yields two restarts, and every action matched the
 * state it was decided against. */
static void test_random_streams(void) {
  for (uint64_t seed = 1; seed <= 64; seed++) {
    fresh();
    uint64_t s = seed * UINT64_C(0x9e3779b97f4a7c15);
    uint64_t history[32][root_command_words] = {};
    size_t kept = 0;
    uint64_t acted_seqs[512] = {};
    size_t acted = 0;
    uint64_t now = 1000;
    for (size_t step = 0; step < 400; step++) {
      now += next(&s) % (2 * interval);
      uint64_t args[root_command_words] = {};
      const unsigned int child = (unsigned int)(next(&s) % 7);
      switch (next(&s) % 4) {
      case 0:
        if (kept != 0) {
          for (size_t w = 0; w < root_command_words; w++) {
            args[w] = history[next(&s) % kept][w];
          }
          break;
        }
        [[fallthrough]];
      case 1:
        args[0] = child;
        args[1] = 1;
        args[2] = view.seq;
        args[3] = records[child].lifetime_count;
        break;
      default:
        args[0] = child;
        args[1] = next(&s) % 3;
        args[2] = view.seq - 2 * (next(&s) % 3);
        args[3] = records[child].lifetime_count + next(&s) % 2;
        break;
      }
      if (next(&s) % 16 == 0) {
        view.seq += 2; /* an unrelated fault publication */
      }
      if (kept < 32) {
        for (size_t w = 0; w < root_command_words; w++) {
          history[kept][w] = args[w];
        }
        kept++;
      }
      root_command_decision d = root_command_decide(
          &state, &view, chryso_pp_opcode_restart_child, args, now, true);
      if (d.action == root_command_none) {
        continue;
      }
      CHECK(((drivers >> d.child.value) & 1u) != 0);
      CHECK_EQ_U64(args[1], view.root_generation);
      CHECK_EQ_U64(args[2], view.seq);
      CHECK_EQ_U64(args[3], records[d.child.value].lifetime_count);
      for (size_t i = 0; i < acted; i++) {
        CHECK(acted_seqs[i] != args[2]);
      }
      if (acted < sizeof(acted_seqs) / sizeof(acted_seqs[0])) {
        acted_seqs[acted++] = args[2];
      }
      perform(&d);
    }
    CHECK(acted > 0);
  }
}

int main(void) {
  test_frame();
  test_unused_words();
  test_hello();
  test_sync();
  test_restart_ok_and_duplicate();
  test_restart_preconditions();
  test_duplicate_survives_later_state();
  test_slot_opcodes();
  test_start_slot();
  test_stop_slot();
  test_reclaim_slot();
  test_slot_streams();
  test_bucket_refill();
  test_clock_rollback();
  test_clock_unavailable();
  test_rejections_keep_fence();
  test_random_streams();
  return check_finish("root_command");
}
