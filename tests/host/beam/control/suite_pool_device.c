/* runtime_pool_device.h: the command side of /dev/chrysopool, and the
 * shared owner table in runtime_owner.h.
 *
 * The bump decision, against a model of how each identity copy was built
 * (never against the decision's own reading of the page):
 *
 * - channel: ok exactly when the slot is in the pool, and then the channel is
 *   base + slot. Any other result notifies nothing.
 * - identity: ok only for a written, checked identity whose slot and generation
 *   are the command's. The result follows the header's precedence.
 * - round: ok answers round + 1, and a page at UINT64_MAX is exhausted.
 * - refusal: a refusal answers the page's round unchanged (0 with no page).
 *
 * The owner, as random sequences against a reference machine:
 *
 * - owner: every status and next phase is the table's, a foreign fd changes
 *   nothing, a reply is read at most once, close drops it, a reply never
 *   crosses a close or another fd, and a zeroed owner is closed.
 * - malformed: a write the checker rejects is malformed and leaves the owner
 * idle with no command to decide.
 * - reach: every result, every status and every phase is reached, so no law
 *   passes vacuously.
 *
 * Inputs come from menus of boundary values (slots 0, 1, 15, 16, 17 and
 * 65535 against pools of 1, 2, 16 and 64; generations 0, 1, 2, max - 1 and
 * max; rounds 0, 1, max - 1 and max) mixed with uniform draws, and identity
 * copies of five kinds: valid, dormant (body zero, live fields not), one
 * covered byte flipped, another slot's page, another generation's page.
 *
 * Review against the property-test failure modes: domains are as wide as
 * the contract (u64 generations and rounds, every u16 slot, pools of 1 to
 * 64, channel bases 0 to 62), every invalid direction is generated (five
 * identity kinds, pages past the pool, malformed and short records, foreign
 * fds), and the decision property checks the channel, identity, round and
 * refusal laws on one case but names the failing field. Passing a page only
 * inside the pool left the slot bound untested behind the null guard, so pages
 * past the pool are passed too.
 *
 * The request ops, each as drawn cases against its own model:
 *
 * - commit: ok only while Root's row is readable and stopped and the new
 *   generation exceeds both the page's and Root's (so a slot's generation
 *   only grows); on ok the identity is the new generation's and the request
 *   journal restarts empty at it.
 * - publish (a refusal the journal makes answers the request_ack it was
 *   judged against, so a caller can check the credit after the fact): ok
 *   exactly when the identity is live at the command's
 *   generation, the request journal is that generation's, the worker's ack
 *   is a position the journal allows, the head is not exhausted and
 *   head - ack + reserve < capacity (reserve 2 for WORK, 0 for control); ok
 *   answers the new head and the entry sits there.
 * - ack: ok exactly when the identity is live and stored < ack <= head.
 * - hint: on a live identity, ok and a notification exactly when a request
 *   waits (head > ack) or the worker reports queued jobs (queue_depth > 0),
 *   idle otherwise.
 * - no-write: every refusal leaves the identity and request pages
 *   byte-identical, and a refusal never notifies.
 * - request reach: every result each op can give occurred.
 *
 * Planted defects, each killed by the law named:
 *   slot <= slots accepted                      channel
 *   generation comparison dropped               identity
 *   round wraps to 0 at UINT64_MAX              round
 *   round + 1 answered on a refusal             refusal
 *   read leaves the reply in place              owner
 *   the command checker skipped                 malformed
 *   commit without Root's stopped check         commit
 *   commit at an equal generation               commit
 *   no reserve for WORK                         publish
 *   publish without the live identity check     publish
 *   an ack past the completion head accepted    ack
 *   hint notifying when nothing waits           hint
 *   hint blind to the worker's queued jobs      hint
 *   a journal refusal answering 0, not its ack  publish
 *
 * The request ops draw the pool (1, 2, 16 or 64 slots, the small class three
 * quarters of it) and the channel base per case, and slots around the drawn
 * pool's bound, rather than pinning the shipped 16 and base 6 (review, check
 * 9: configuration pinned to defaults).
 */
#include "check.h"
#include "prop.h"

#include "identity_writer.h"
#include "runtime_pool_device.h"

#include <inttypes.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

static const char suite_name[] = "pool_device";

static constexpr int owner_fd = 5;
static constexpr int other_fd = 6;
static constexpr uint16_t channel_base = 6;
static const uint64_t channel_base_menu[] = {0, 6, 40, 62};
static constexpr size_t phase_count = runtime_owner_reply_ready + 1;
static constexpr size_t result_count = chryso_pool_result_exhausted + 1;
static constexpr size_t status_count = runtime_pool_out_of_order + 1;

static uint64_t reach_result[result_count];
static uint64_t reach_status[status_count];
static uint64_t reach_phase[phase_count];

static uint64_t pick_u64(prop_rng *rng, const uint64_t *menu, size_t n) {
  return prop_chance(rng, 70) ? menu[prop_below(rng, n)] : prop_next(rng);
}

static chryso_pool_command valid_command(uint16_t slot, uint64_t generation) {
  return (chryso_pool_command){
      .magic = chryso_magic_pool_command,
      .version = (uint16_t)chryso_abi_version,
      .op = chryso_pool_op_bump_round,
      .slot = slot,
      .generation = generation,
  };
}

/* ---- the decision ---- */

typedef enum : uint8_t {
  kind_valid,
  kind_dormant,
  kind_flipped,
  kind_other_slot,
  kind_other_generation,
  kind_count,
} identity_kind;

typedef struct {
  uint16_t slot;
  uint64_t generation;
  size_t slots;
  identity_kind kind;
  uint64_t round;
  size_t flip;
  /* Outside the pool, whether a page is passed anyway. */
  bool page_anyway;
  uint16_t base;
} decide_case;

static void store_u64(uint8_t *at, uint64_t v) {
  for (size_t i = 0; i < 8; i++) {
    at[i] = (uint8_t)(v >> (8 * i));
  }
}

/* The copy a case describes, built with the shared writer. Identities use a
 * 65536-slot pool so every u16 slot is writable. */
static void build_identity(const decide_case *c, chryso_worker_identity *page) {
  *page = (chryso_worker_identity){};
  uint16_t page_slot = c->slot;
  uint64_t page_generation = c->generation == 0 ? 1 : c->generation;
  if (c->kind == kind_other_slot) {
    page_slot = (uint16_t)(c->slot ^ 1u);
  }
  if (c->kind == kind_other_generation) {
    page_generation = c->generation == UINT64_MAX ? 1 : c->generation + 1;
  }
  identity_write_result written = identity_write(
      page,
      (identity_assignment){
          .slot = page_slot, .generation = page_generation, .workload_ref = 3},
      65536u, 8u);
  CHECK_EQ_U64(written, identity_write_ok);
  uint8_t *bytes = (uint8_t *)page;
  store_u64(bytes + offsetof(chryso_worker_identity_header, round), c->round);
  constexpr size_t body = offsetof(chryso_worker_identity_header, desired);
  if (c->kind == kind_dormant) {
    memset(bytes, 0, body);
  }
  if (c->kind == kind_flipped) {
    bytes[c->flip % body] ^= 0x5au;
  }
}

/* The result the case's construction calls for, by the header's
 * precedence. A command for generation 0 never matches a written page,
 * since the writer refuses generation 0. */
static chryso_pool_result expected_result(const decide_case *c) {
  if ((size_t)c->slot >= c->slots) {
    return chryso_pool_result_bad_slot;
  }
  switch (c->kind) {
  case kind_dormant:
    return chryso_pool_result_dormant;
  case kind_flipped:
  case kind_other_slot:
    return chryso_pool_result_invalid_identity;
  case kind_other_generation:
    return chryso_pool_result_stale;
  case kind_valid:
  case kind_count:
    break;
  }
  if (c->generation == 0) {
    return chryso_pool_result_stale;
  }
  return c->round == UINT64_MAX ? chryso_pool_result_exhausted
                                : chryso_pool_result_ok;
}

static decide_case draw_case(prop_rng *rng) {
  static const uint64_t slots_menu[] = {1, 2, 16, 64};
  static const uint64_t slot_menu[] = {0, 1, 15, 16, 17, 63, 64, 65535};
  static const uint64_t gen_menu[] = {0, 1, 2, UINT64_MAX - 1, UINT64_MAX};
  static const uint64_t round_menu[] = {0, 1, UINT64_MAX - 1, UINT64_MAX};
  decide_case c = {
      .slots = (size_t)slots_menu[prop_below(rng, 4)],
      .slot = (uint16_t)pick_u64(rng, slot_menu, 8),
      .generation = pick_u64(rng, gen_menu, 5),
      .kind = (identity_kind)prop_below(rng, kind_count),
      .round = pick_u64(rng, round_menu, 4),
      .flip = (size_t)prop_next(rng),
      .page_anyway = prop_chance(rng, 50),
      .base = (uint16_t)channel_base_menu[prop_below(rng, 4)],
  };
  if (prop_chance(rng, 50)) {
    /* Inside the pool half the time, so ok is common. */
    c.slot = (uint16_t)prop_below(rng, c.slots);
  }
  return c;
}

static bool decide_holds(const decide_case *c) {
  chryso_worker_identity page = {};
  build_identity(c, &page);
  const bool in_pool = (size_t)c->slot < c->slots;
  const runtime_pool_decision d = runtime_pool_round_decide(
      c->slot, c->generation, c->slots, c->base,
      in_pool || c->page_anyway ? (const uint8_t *)&page : nullptr);
  const chryso_pool_result want = expected_result(c);
  if ((size_t)d.result < result_count) {
    reach_result[d.result]++;
  }
  bool ok = d.result == want;
  /* channel */
  ok = ok && d.notify == (d.result == chryso_pool_result_ok);
  ok = ok && (!d.notify || (in_pool && d.channel == c->base + c->slot));
  /* the round and refusal laws */
  if (d.result == chryso_pool_result_ok) {
    ok = ok && c->round != UINT64_MAX && d.round == c->round + 1;
  } else {
    ok = ok && d.round == (in_pool ? c->round : 0);
  }
  if (!ok) {
    fprintf(stderr,
            "%s: decide slot=%u slots=%zu gen=%" PRIu64
            " kind=%u round=%" PRIu64
            " -> result=%u notify=%d channel=%u round=%" PRIu64
            " (want result=%u)\n",
            suite_name, c->slot, c->slots, c->generation, (unsigned)c->kind,
            c->round, (unsigned)d.result, d.notify, d.channel, d.round,
            (unsigned)want);
  }
  return ok;
}

/* Anchors use the shipped channel base. */
static bool anchor_holds(decide_case c) {
  c.base = channel_base;
  return decide_holds(&c);
}

static void test_decide_anchors(void) {
  decide_case c = {.slot = 3, .generation = 7, .slots = 16, .round = 41};
  CHECK(anchor_holds(c));
  c.round = UINT64_MAX;
  CHECK(anchor_holds(c));
  c.round = UINT64_MAX - 1;
  CHECK(anchor_holds(c));
  c = (decide_case){.slot = 16, .generation = 7, .slots = 16};
  CHECK(anchor_holds(c));
  c.page_anyway = true;
  CHECK(anchor_holds(c));
  c = (decide_case){.slot = 15, .generation = 7, .slots = 16};
  CHECK(anchor_holds(c));
  for (identity_kind k = kind_dormant; k < kind_count; k++) {
    c = (decide_case){.slot = 2,
                      .generation = 5,
                      .slots = 16,
                      .kind = k,
                      .round = 9,
                      .flip = 17};
    CHECK(anchor_holds(c));
  }
  /* A null copy is refused even for a slot inside the pool. */
  const runtime_pool_decision none =
      runtime_pool_round_decide(0, 1, 16, channel_base, nullptr);
  CHECK_EQ_U64(none.result, chryso_pool_result_bad_slot);
  CHECK(!none.notify);
}

static void test_decide_property(void) {
  prop_rng rng = prop_seed(UINT64_C(0x9b05688c2b3e6c1f));
  for (size_t i = 0; i < 20000; i++) {
    const decide_case c = draw_case(&rng);
    if (!decide_holds(&c)) {
      CHECK(false);
      return;
    }
  }
  CHECK(true);
}

/* ---- the owner ---- */

typedef enum : uint8_t {
  op_open,
  op_write_valid,
  op_write_malformed,
  op_write_short,
  op_answer,
  op_read,
  op_read_short,
  op_close,
  op_count,
} op_kind;

typedef struct {
  op_kind op;
  int fd;
  uint16_t slot;
  uint64_t generation;
  uint8_t result;
  uint64_t round;
  uint64_t ticks;
  size_t corrupt;
} step;

/* The reference machine: the header table written out again. */
typedef struct {
  runtime_owner_phase phase;
  int fd;
  bool pending;
  chryso_pool_reply reply;
  runtime_pool_call call;
} model;

static runtime_pool_status model_admit(const model *m, int fd,
                                       runtime_owner_event ev) {
  static const runtime_pool_status cell[phase_count][5] = {
      [runtime_owner_closed] = {runtime_pool_ok, runtime_pool_not_owner,
                                runtime_pool_not_owner, runtime_pool_not_owner,
                                runtime_pool_not_owner},
      [runtime_owner_idle] = {runtime_pool_busy, runtime_pool_ok,
                              runtime_pool_out_of_order, runtime_pool_no_reply,
                              runtime_pool_ok},
      [runtime_owner_calling] = {runtime_pool_busy, runtime_pool_busy,
                                 runtime_pool_ok, runtime_pool_busy,
                                 runtime_pool_ok},
      [runtime_owner_reply_ready] = {runtime_pool_busy, runtime_pool_busy,
                                     runtime_pool_out_of_order, runtime_pool_ok,
                                     runtime_pool_ok},
  };
  if (m->phase != runtime_owner_closed && ev != runtime_owner_ev_open &&
      fd != m->fd) {
    return runtime_pool_not_owner;
  }
  return cell[m->phase][ev];
}

static runtime_pool_decision step_decision(const step *s) {
  const bool ok = s->result == chryso_pool_result_ok;
  return (runtime_pool_decision){
      .result = (chryso_pool_result)s->result,
      .notify = ok,
      .channel = ok ? (uint16_t)(channel_base + s->slot) : 0,
      .round = s->round,
  };
}

/* Runs one step on both machines. Returns false on any disagreement. */
static bool run_step(runtime_pool_owner *o, model *m, const step *s) {
  runtime_pool_status got = runtime_pool_ok;
  runtime_pool_status want = runtime_pool_ok;
  const runtime_pool_owner before = *o;
  bool ok = true;
  switch (s->op) {
  case op_open:
    want = model_admit(m, s->fd, runtime_owner_ev_open);
    got = runtime_pool_open(o, s->fd);
    if (want == runtime_pool_ok) {
      *m = (model){.phase = runtime_owner_idle, .fd = s->fd};
    }
    break;
  case op_write_valid:
  case op_write_malformed:
  case op_write_short: {
    chryso_pool_command cmd = valid_command(s->slot, s->generation);
    uint8_t bytes[sizeof(cmd) + 1] = {};
    memcpy(bytes, &cmd, sizeof(cmd));
    size_t count = sizeof(cmd);
    if (s->op == op_write_malformed) {
      /* Any byte but slot and generation breaks a rule: magic, version, op,
       * the reserved spans or the body. */
      static const size_t spots[] = {0, 8, 10, 14, 24, 63, 64, 200, 319};
      bytes[spots[s->corrupt % 9]] ^= 0x80u;
    }
    if (s->op == op_write_short) {
      count = s->corrupt % 2 == 0 ? sizeof(cmd) - 1 : sizeof(cmd) + 1;
    }
    runtime_pool_call call = {.op = 0xeeee};
    want = model_admit(m, s->fd, runtime_owner_ev_write);
    if (want == runtime_pool_ok) {
      want = s->op == op_write_short       ? runtime_pool_size
             : s->op == op_write_malformed ? runtime_pool_malformed
                                           : runtime_pool_ok;
    }
    got = runtime_pool_write(o, s->fd, bytes, count, &call);
    if (want == runtime_pool_ok) {
      m->phase = runtime_owner_calling;
      m->call = (runtime_pool_call){.op = chryso_pool_op_bump_round,
                                    .slot = s->slot,
                                    .generation = s->generation};
      ok = ok && memcmp(&call, &m->call, sizeof(call)) == 0;
    } else {
      /* malformed: nothing to decide. */
      ok = ok && call.op == 0xeeee;
    }
    break;
  }
  case op_answer: {
    const runtime_pool_decision d = step_decision(s);
    want = model_admit(m, s->fd, runtime_owner_ev_reply);
    got = runtime_pool_answer(o, s->fd, &m->call, &d, s->ticks);
    if (want == runtime_pool_ok) {
      m->phase = runtime_owner_reply_ready;
      m->pending = true;
      m->reply = (chryso_pool_reply){
          .magic = chryso_magic_pool_reply,
          .version = (uint16_t)chryso_abi_version,
          .result = s->result,
          .slot = m->call.slot,
          .generation = m->call.generation,
          .round = s->round,
          .ticks = d.notify ? s->ticks : 0,
      };
    }
    break;
  }
  case op_read:
  case op_read_short: {
    uint8_t out[sizeof(chryso_pool_reply) + 1] = {};
    const size_t count = s->op == op_read_short ? sizeof(chryso_pool_reply) - 1
                                                : sizeof(chryso_pool_reply);
    want = model_admit(m, s->fd, runtime_owner_ev_read);
    if (want == runtime_pool_ok && s->op == op_read_short) {
      want = runtime_pool_size;
    }
    got = runtime_pool_read(o, s->fd, out, count);
    if (want == runtime_pool_ok) {
      ok = ok && m->pending && memcmp(out, &m->reply, sizeof(m->reply)) == 0 &&
           chryso_check_pool_reply(out, sizeof(chryso_pool_reply)) ==
               chryso_abi_reject_ok;
      m->pending = false;
      m->phase = runtime_owner_idle;
    }
    break;
  }
  case op_close:
    want = model_admit(m, s->fd, runtime_owner_ev_close);
    got = runtime_pool_close(o, s->fd);
    if (want == runtime_pool_ok) {
      *m = (model){};
    }
    break;
  case op_count:
    break;
  }
  if ((size_t)got < status_count) {
    reach_status[got]++;
  }
  ok = ok && got == want && o->phase == m->phase;
  ok = ok && (m->phase == runtime_owner_closed || o->fd == m->fd);
  /* A refused step leaves the owner exactly as it was. */
  if (want != runtime_pool_ok) {
    ok = ok && memcmp(&before, o, sizeof(before)) == 0;
  }
  if ((size_t)o->phase < phase_count) {
    reach_phase[o->phase]++;
  }
  return ok;
}

static bool sequence_holds(const void *items, size_t count, void *ctx) {
  (void)ctx;
  const step *steps = items;
  runtime_pool_owner o = {};
  model m = {};
  for (size_t i = 0; i < count; i++) {
    if (!run_step(&o, &m, &steps[i])) {
      return false;
    }
  }
  return true;
}

static step draw_step(prop_rng *rng, const unsigned int weight[op_count]) {
  unsigned int total = 0;
  for (size_t k = 0; k < op_count; k++) {
    total += weight[k];
  }
  size_t pick = prop_below(rng, total);
  op_kind op = op_open;
  for (size_t k = 0; k < op_count; k++) {
    if (pick < weight[k]) {
      op = (op_kind)k;
      break;
    }
    pick -= weight[k];
  }
  static const uint64_t round_menu[] = {0, 1, UINT64_MAX - 1, UINT64_MAX};
  return (step){
      .op = op,
      .fd = prop_chance(rng, 85) ? owner_fd : other_fd,
      .slot = (uint16_t)prop_below(rng, 20),
      .generation = prop_next(rng),
      .result = (uint8_t)(1 + prop_below(rng, result_count - 1)),
      .round = pick_u64(rng, round_menu, 4),
      .ticks = prop_next(rng),
      .corrupt = (size_t)prop_next(rng),
  };
}

static void print_steps(const step *steps, size_t count) {
  for (size_t i = 0; i < count; i++) {
    fprintf(stderr, "  op=%u fd=%d slot=%u result=%u\n", (unsigned)steps[i].op,
            steps[i].fd, steps[i].slot, (unsigned)steps[i].result);
  }
}

static void test_sequences(void) {
  static step steps[64];
  static step scratch[64];
  prop_rng rng = prop_seed(UINT64_C(0x2f7a4d3c5b6e8190));
  for (size_t round = 0; round < 4000; round++) {
    /* A random subset of operations with random weights per case. */
    unsigned int weight[op_count] = {};
    for (size_t k = 0; k < op_count; k++) {
      weight[k] =
          prop_chance(&rng, 80) ? 1 + (unsigned int)prop_below(&rng, 8) : 0;
    }
    weight[op_open] += 1;
    const size_t count = 1 + prop_below(&rng, 64);
    for (size_t i = 0; i < count; i++) {
      steps[i] = draw_step(&rng, weight);
    }
    if (!sequence_holds(steps, count, nullptr)) {
      const size_t shrunk = prop_shrink(steps, count, sizeof(step), scratch,
                                        sequence_holds, nullptr);
      fprintf(stderr, "%s: round %zu fails with %zu steps:\n", suite_name,
              round, shrunk);
      print_steps(steps, shrunk);
      CHECK(false);
      return;
    }
  }
  CHECK(true);
}

static void test_zeroed_owner_is_closed(void) {
  runtime_pool_owner o = {};
  CHECK_EQ_U64(o.phase, runtime_owner_closed);
  uint8_t out[sizeof(chryso_pool_reply)] = {};
  CHECK_EQ_U64(runtime_pool_read(&o, owner_fd, out, sizeof(out)),
               runtime_pool_not_owner);
  CHECK_EQ_U64(runtime_pool_open(&o, owner_fd), runtime_pool_ok);
  CHECK_EQ_U64(runtime_pool_open(&o, other_fd), runtime_pool_busy);
  o.phase = (runtime_owner_phase)9;
  CHECK_EQ_U64(runtime_pool_close(&o, owner_fd), runtime_pool_out_of_order);
}

/* ---- the request ops (COMMIT_IDENTITY, PUBLISH_REQUEST, ACK_COMPLETION,
 * HINT), each against its own model ---- */

typedef enum : uint8_t {
  rop_commit,
  rop_publish,
  rop_ack,
  rop_hint,
  rop_count,
} request_op;

static const char *const rop_names[rop_count] = {"commit", "publish", "ack",
                                                 "hint"};
static constexpr size_t rop_result_count = chryso_pool_result_idle + 1;
static uint64_t reach_rop[rop_count][rop_result_count];

/* The pool a request-op case runs against, drawn per case (draw_pool). */
static size_t pool_slots = 16;
static size_t pool_small = 12;
static uint16_t rop_base = channel_base;
static const size_t pool_menu[] = {1, 2, 16, 64};
static constexpr unsigned int rop_runs = 20000;

static const uint64_t rop_gen_menu[] = {1, 2, 3, UINT64_MAX - 1, UINT64_MAX};
static const uint64_t rop_slot_menu[] = {0, 1, 11, 12, 15, 16, 17, 65535};

static chryso_worker_identity rop_identity;
static chryso_worker_identity rop_identity_before;
static chryso_journal_page rop_request;
static chryso_journal_page rop_request_before;

/* How the identity page of a case was built. */
typedef enum : uint8_t {
  live_valid,
  live_dormant,
  live_flipped,
  live_other_generation,
  live_count,
} live_kind;

/* A pool size from the menu, its small class three quarters of it, and a
 * channel base from the bump property's menu. */
static void draw_pool(prop_rng *rng) {
  pool_slots =
      pool_menu[prop_below(rng, sizeof pool_menu / sizeof pool_menu[0])];
  pool_small = pool_slots * 3 / 4;
  rop_base = (uint16_t)channel_base_menu[prop_below(
      rng, sizeof channel_base_menu / sizeof channel_base_menu[0])];
}

/* Slots around the drawn pool's bound as often as from the fixed menu. */
static uint16_t draw_slot(prop_rng *rng) {
  const unsigned int how = (unsigned int)prop_below(rng, 10);
  if (how < 4) {
    const size_t around[] = {0, pool_slots - 1, pool_slots, pool_slots + 1};
    return (uint16_t)around[prop_below(rng, 4)];
  }
  if (how < 8) {
    return (uint16_t)rop_slot_menu[prop_below(
        rng, sizeof rop_slot_menu / sizeof rop_slot_menu[0])];
  }
  return (uint16_t)prop_below(rng, 65536);
}

static uint64_t draw_gen(prop_rng *rng) {
  return pick_u64(rng, rop_gen_menu,
                  sizeof rop_gen_menu / sizeof rop_gen_menu[0]);
}

/* Writes the identity page for slot at generation g (a pool slot only),
 * then spoils it as kind says. */
static void build_live(uint16_t slot, uint64_t g, live_kind kind) {
  rop_identity = (chryso_worker_identity){};
  if (slot >= pool_slots) {
    return;
  }
  CHECK_EQ_U64(
      identity_write(&rop_identity,
                     (identity_assignment){
                         .slot = slot, .generation = g, .workload_ref = 7},
                     /* At most 64, from pool_menu. */
                     (unsigned int)pool_slots, (unsigned int)pool_small),
      identity_write_ok);
  uint8_t *bytes = (uint8_t *)&rop_identity;
  constexpr size_t body = offsetof(chryso_worker_identity_header, desired);
  if (kind == live_dormant) {
    memset(bytes, 0, body);
  } else if (kind == live_flipped) {
    bytes[11] ^= 0x5au;
  }
}

/* The model's verdict on the four rows every live op shares. */
static chryso_pool_result model_live(uint16_t slot, uint64_t cmd_gen,
                                     uint64_t page_gen, live_kind kind) {
  if (slot >= pool_slots) {
    return chryso_pool_result_bad_slot;
  }
  if (kind == live_dormant) {
    return chryso_pool_result_dormant;
  }
  if (kind == live_flipped) {
    return chryso_pool_result_invalid_identity;
  }
  if (page_gen != cmd_gen) {
    return chryso_pool_result_stale;
  }
  return chryso_pool_result_ok;
}

static runtime_pool_call request_call(uint16_t op, uint16_t slot,
                                      uint64_t generation, const void *body,
                                      size_t len) {
  runtime_pool_call call = {.op = op, .slot = slot, .generation = generation};
  memcpy(call.body, body, len);
  return call;
}

static bool pages_unchanged(void) {
  return memcmp(&rop_identity, &rop_identity_before, sizeof rop_identity) ==
             0 &&
         memcmp(&rop_request, &rop_request_before, sizeof rop_request) == 0;
}

static void snapshot_pages(void) {
  memcpy(&rop_identity_before, &rop_identity, sizeof rop_identity);
  memcpy(&rop_request_before, &rop_request, sizeof rop_request);
}

/* A refusal notifies nothing; ok notifies base + slot exactly when the op
 * notifies at all. */
static bool notify_follows(const runtime_pool_decision *d, uint16_t slot,
                           bool notifying) {
  if (d->result != chryso_pool_result_ok || !notifying) {
    return !d->notify;
  }
  return d->notify && d->channel == rop_base + slot;
}

/* commit: ok only while Root's row is readable and stopped and the
 * generation passes both the page's and Root's; on ok the identity is the
 * new generation's and the request journal restarts empty at it; any
 * refusal writes nothing. */
static void test_commit(void) {
  prop_rng rng = prop_seed(41);
  const uint8_t states[] = {chryso_root_child_wire_state_stopped,
                            chryso_root_child_wire_state_live,
                            chryso_root_child_wire_state_gone,
                            chryso_root_child_wire_state_quarantined,
                            chryso_root_child_wire_state_unset};
  for (unsigned int run = 0; run < rop_runs; run++) {
    draw_pool(&rng);
    const uint16_t slot = draw_slot(&rng);
    const bool dormant = prop_chance(&rng, 30);
    const uint64_t page_gen = dormant ? 0 : draw_gen(&rng);
    build_live(slot, page_gen == 0 ? 1 : page_gen,
               dormant ? live_dormant : live_valid);
    if (dormant) {
      rop_identity = (chryso_worker_identity){};
    }
    journal_reset(&rop_request, journal_requests, slot, 5);
    atomic_store(&rop_request.header.published_seq, 9);
    const runtime_pool_root_row root = {
        .readable = prop_chance(&rng, 85),
        .state =
            prop_chance(&rng, 60) ? states[0] : states[prop_below(&rng, 5)],
        .slot_generation = prop_chance(&rng, 50) ? 0 : draw_gen(&rng),
    };
    const uint64_t gen = draw_gen(&rng);
    const chryso_pool_commit_body body = {.workload_ref = prop_next(&rng)};
    const runtime_pool_call call = request_call(chryso_pool_op_commit_identity,
                                                slot, gen, &body, sizeof body);
    uint8_t copy[sizeof(chryso_worker_identity)];
    memcpy(copy, &rop_identity, sizeof copy);
    snapshot_pages();
    const runtime_pool_decision d =
        runtime_pool_commit(&call, pool_slots, pool_small, &root, copy,
                            &rop_identity, &rop_request);
    chryso_pool_result want = chryso_pool_result_ok;
    if (slot >= pool_slots) {
      want = chryso_pool_result_bad_slot;
    } else if (!root.readable ||
               root.state != chryso_root_child_wire_state_stopped) {
      want = chryso_pool_result_not_stopped;
    } else if (gen <= page_gen || gen <= root.slot_generation) {
      want = chryso_pool_result_stale;
    }
    reach_rop[rop_commit][d.result]++;
    CHECK_EQ_U64(d.result, want);
    CHECK(!d.notify);
    if (d.result != chryso_pool_result_ok) {
      CHECK(pages_unchanged());
      continue;
    }
    CHECK_EQ_U64(chryso_check_worker_identity((const uint8_t *)&rop_identity,
                                              sizeof rop_identity),
                 chryso_abi_reject_ok);
    CHECK_EQ_U64(rop_identity.header.generation, gen);
    CHECK_EQ_U64(rop_identity.header.slot, slot);
    CHECK_EQ_U64(rop_identity.header.workload_ref, body.workload_ref);
    CHECK(gen > page_gen);
    CHECK_EQ_U64(rop_request.header.generation, gen);
    CHECK_EQ_U64(journal_head(&rop_request), 0);
  }
}

/* publish: ok exactly when the slot's identity is live at the command's
 * generation, the request journal is that generation's, the worker's ack is
 * a position the journal allows, the head is not exhausted and
 * head - ack + reserve < capacity (reserve 2 for WORK, 0 for control); ok
 * answers the new head and puts the entry there; a refusal writes
 * nothing. */
static void test_publish(void) {
  prop_rng rng = prop_seed(43);
  const uint64_t heads[] = {0, 1, 5, 15, 30, UINT64_MAX - 1, UINT64_MAX};
  const uint32_t kinds[] = {chryso_request_kind_work,
                            chryso_request_kind_cancel,
                            chryso_request_kind_drain};
  for (unsigned int run = 0; run < rop_runs; run++) {
    draw_pool(&rng);
    const uint16_t slot = draw_slot(&rng);
    const uint64_t page_gen = draw_gen(&rng);
    const live_kind kind =
        (live_kind)(prop_chance(&rng, 70) ? live_valid
                                          : prop_below(&rng, live_count));
    build_live(slot, page_gen, kind);
    const uint64_t cmd_gen = kind == live_other_generation
                                 ? (page_gen == 1 ? 2 : page_gen - 1)
                                 : page_gen;
    const uint64_t journal_gen =
        prop_chance(&rng, 90) ? page_gen : page_gen ^ 4;
    journal_reset(&rop_request, journal_requests, slot,
                  journal_gen == 0 ? 1 : journal_gen);
    const uint64_t head = pick_u64(&rng, heads, sizeof heads / sizeof heads[0]);
    atomic_store(&rop_request.header.published_seq, head);
    const uint64_t behind[] = {0, 1, 11, 12, 13, 14, 15, 16};
    uint64_t ack = 0;
    if (prop_chance(&rng, 10)) {
      ack = head == UINT64_MAX ? head : head + 1;
    } else {
      const uint64_t b =
          behind[prop_below(&rng, sizeof behind / sizeof behind[0])];
      ack = head > b ? head - b : 0;
    }
    chryso_journal_entry entry = {};
    entry.request_id = prop_next(&rng) | 1u;
    entry.kind = kinds[prop_below(&rng, 3)];
    entry.payload_length = (uint16_t)prop_below(&rng, 193);
    for (uint16_t i = 0; i < entry.payload_length; i++) {
      entry.payload[i] = (uint8_t)(i * 7u + 1u);
    }
    const runtime_pool_call call = request_call(
        chryso_pool_op_publish_request, slot, cmd_gen, &entry, sizeof entry);
    uint8_t copy[sizeof(chryso_worker_identity)];
    memcpy(copy, &rop_identity, sizeof copy);
    snapshot_pages();
    const runtime_pool_decision d = runtime_pool_publish(
        &call, pool_slots, rop_base, copy, ack, &rop_request);
    const unsigned int reserve =
        entry.kind == chryso_request_kind_work ? journal_work_reserve : 0;
    const uint64_t cap = chryso_journal_capacity;
    chryso_pool_result want = model_live(slot, cmd_gen, page_gen, kind);
    if (want == chryso_pool_result_ok) {
      if (journal_gen != cmd_gen || ack > head || head - ack > cap) {
        want = chryso_pool_result_corrupt;
      } else if (head == UINT64_MAX) {
        want = chryso_pool_result_exhausted;
      } else if (head - ack + reserve >= cap) {
        want = chryso_pool_result_full;
      }
    }
    reach_rop[rop_publish][d.result]++;
    CHECK_EQ_U64(d.result, want);
    CHECK(notify_follows(&d, slot, true));
    if (d.result != chryso_pool_result_ok) {
      CHECK(pages_unchanged());
      /* A refusal the journal made answers the ack it judged against. */
      const bool by_journal =
          model_live(slot, cmd_gen, page_gen, kind) == chryso_pool_result_ok &&
          journal_gen == cmd_gen;
      CHECK_EQ_U64(d.value, by_journal ? ack : 0);
      continue;
    }
    CHECK_EQ_U64(d.value, head + 1);
    CHECK_EQ_U64(journal_head(&rop_request), head + 1);
    const chryso_journal_entry *put =
        &rop_request.entries[(head) % chryso_journal_capacity];
    CHECK_EQ_U64(put->sequence, head + 1);
    CHECK_EQ_U64(put->generation, cmd_gen);
    CHECK_EQ_U64(put->request_id, entry.request_id);
    CHECK_EQ_U64(put->kind, entry.kind);
    CHECK_EQ_U64(put->payload_length, entry.payload_length);
    CHECK(memcmp(put->payload, entry.payload, entry.payload_length) == 0);
  }
}

/* ack: ok exactly when the identity is live and stored < ack <= head; ok
 * answers ack and notifies. */
static void test_ack(void) {
  prop_rng rng = prop_seed(47);
  const uint64_t stores[] = {0, 1, 5, 14, UINT64_MAX - 1};
  for (unsigned int run = 0; run < rop_runs; run++) {
    draw_pool(&rng);
    const uint16_t slot = draw_slot(&rng);
    const uint64_t page_gen = draw_gen(&rng);
    const live_kind kind =
        (live_kind)(prop_chance(&rng, 70) ? live_valid
                                          : prop_below(&rng, live_count));
    build_live(slot, page_gen, kind);
    const uint64_t cmd_gen = kind == live_other_generation
                                 ? (page_gen == 1 ? 2 : page_gen - 1)
                                 : page_gen;
    const uint64_t stored =
        pick_u64(&rng, stores, sizeof stores / sizeof stores[0]);
    const uint64_t ahead[] = {0, 1, 2, 15};
    const uint64_t head = stored + ahead[prop_below(&rng, 4)] > stored
                              ? stored + ahead[prop_below(&rng, 4)]
                              : stored;
    const uint64_t candidates[] = {stored, stored + 1, head, head + 1,
                                   stored == 0 ? 1 : stored - 1};
    uint64_t ack = candidates[prop_below(&rng, 5)];
    if (ack == 0) {
      ack = 1;
    }
    const chryso_pool_ack_body body = {.ack = ack};
    const runtime_pool_call call = request_call(
        chryso_pool_op_ack_completion, slot, cmd_gen, &body, sizeof body);
    uint8_t copy[sizeof(chryso_worker_identity)];
    memcpy(copy, &rop_identity, sizeof copy);
    const runtime_pool_decision d =
        runtime_pool_ack(&call, pool_slots, rop_base, copy, stored, head);
    chryso_pool_result want = model_live(slot, cmd_gen, page_gen, kind);
    if (want == chryso_pool_result_ok && (ack <= stored || ack > head)) {
      want = chryso_pool_result_corrupt;
    }
    reach_rop[rop_ack][d.result]++;
    CHECK_EQ_U64(d.result, want);
    CHECK(notify_follows(&d, slot, true));
    if (d.result == chryso_pool_result_ok) {
      CHECK_EQ_U64(d.value, ack);
    }
  }
}

/* hint: on a live identity, ok (and a notification) exactly when the
 * request head is past the worker's ack, idle otherwise; both answer the
 * head. */
static void test_hint(void) {
  prop_rng rng = prop_seed(53);
  const uint64_t heads[] = {0, 1, 7, UINT64_MAX};
  for (unsigned int run = 0; run < rop_runs; run++) {
    draw_pool(&rng);
    const uint16_t slot = draw_slot(&rng);
    const uint64_t page_gen = draw_gen(&rng);
    const live_kind kind =
        (live_kind)(prop_chance(&rng, 70) ? live_valid
                                          : prop_below(&rng, live_count));
    build_live(slot, page_gen, kind);
    const uint64_t cmd_gen = kind == live_other_generation
                                 ? (page_gen == 1 ? 2 : page_gen - 1)
                                 : page_gen;
    const uint64_t head = pick_u64(&rng, heads, sizeof heads / sizeof heads[0]);
    const uint64_t ack = prop_chance(&rng, 50) ? head
                         : head == 0           ? 0
                                               : head - 1;
    const uint32_t depth_menu[] = {0, 0, 1, 15};
    const uint32_t depth = depth_menu[prop_below(&rng, 4)];
    const chryso_pool_empty_body body = {};
    const runtime_pool_call call =
        request_call(chryso_pool_op_hint, slot, cmd_gen, &body, sizeof body);
    uint8_t copy[sizeof(chryso_worker_identity)];
    memcpy(copy, &rop_identity, sizeof copy);
    const runtime_pool_decision d =
        runtime_pool_hint(&call, pool_slots, rop_base, copy, head, ack, depth);
    chryso_pool_result want = model_live(slot, cmd_gen, page_gen, kind);
    if (want == chryso_pool_result_ok && head <= ack && depth == 0) {
      want = chryso_pool_result_idle;
    }
    reach_rop[rop_hint][d.result]++;
    CHECK_EQ_U64(d.result, want);
    CHECK(notify_follows(&d, slot, true));
    if (d.result == chryso_pool_result_ok ||
        d.result == chryso_pool_result_idle) {
      CHECK_EQ_U64(d.value, head);
    }
  }
}

/* reach for the request ops: every result each op can give occurred.
 * invalid_entry is defensive only: the body checker runs at write, before
 * any decision, and holds the entry to the same rules journal_publish's
 * own check does. */
static void test_request_reach(void) {
  const chryso_pool_result commit[] = {
      chryso_pool_result_ok, chryso_pool_result_bad_slot,
      chryso_pool_result_not_stopped, chryso_pool_result_stale};
  const chryso_pool_result publish[] = {
      chryso_pool_result_ok,      chryso_pool_result_bad_slot,
      chryso_pool_result_dormant, chryso_pool_result_invalid_identity,
      chryso_pool_result_stale,   chryso_pool_result_corrupt,
      chryso_pool_result_full,    chryso_pool_result_exhausted};
  const chryso_pool_result ack[] = {
      chryso_pool_result_ok,      chryso_pool_result_bad_slot,
      chryso_pool_result_dormant, chryso_pool_result_invalid_identity,
      chryso_pool_result_stale,   chryso_pool_result_corrupt};
  const chryso_pool_result hint[] = {chryso_pool_result_ok,
                                     chryso_pool_result_idle,
                                     chryso_pool_result_bad_slot,
                                     chryso_pool_result_dormant,
                                     chryso_pool_result_invalid_identity,
                                     chryso_pool_result_stale};
  const struct {
    request_op op;
    const chryso_pool_result *results;
    size_t n;
  } wants[] = {
      {rop_commit, commit, sizeof commit / sizeof commit[0]},
      {rop_publish, publish, sizeof publish / sizeof publish[0]},
      {rop_ack, ack, sizeof ack / sizeof ack[0]},
      {rop_hint, hint, sizeof hint / sizeof hint[0]},
  };
  for (size_t w = 0; w < sizeof wants / sizeof wants[0]; w++) {
    for (size_t i = 0; i < wants[w].n; i++) {
      if (reach_rop[wants[w].op][wants[w].results[i]] == 0) {
        printf("never reached: %s result %u\n", rop_names[wants[w].op],
               (unsigned)wants[w].results[i]);
        CHECK(false);
      }
    }
  }
}

static void test_reach(void) {
  printf("REACH results");
  for (size_t r = 0; r < result_count; r++) {
    printf(" %zu=%" PRIu64, r, reach_result[r]);
  }
  printf(" statuses");
  for (size_t s = 0; s < status_count; s++) {
    printf(" %zu=%" PRIu64, s, reach_status[s]);
  }
  printf(" phases");
  for (size_t p = 0; p < phase_count; p++) {
    printf(" %zu=%" PRIu64, p, reach_phase[p]);
  }
  printf("\n");
  /* reach: unset is never a decision. */
  for (size_t r = chryso_pool_result_ok; r < result_count; r++) {
    CHECK(reach_result[r] > 0);
  }
  CHECK_EQ_U64(reach_result[chryso_pool_result_unset], 0);
  /* out_of_order comes only from a corrupt phase, pinned above. */
  for (size_t s = 0; s < runtime_pool_out_of_order; s++) {
    CHECK(reach_status[s] > 0);
  }
  for (size_t p = 0; p < phase_count; p++) {
    CHECK(reach_phase[p] > 0);
  }
}

int main(void) {
  test_decide_anchors();
  test_decide_property();
  test_zeroed_owner_is_closed();
  test_sequences();
  test_commit();
  test_publish();
  test_ack();
  test_hint();
  test_request_reach();
  test_reach();
  return check_finish(suite_name);
}
