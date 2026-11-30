/* Laws of the native worker's execution machine (exec.h lists them), run
 * against the real journal pages with a BEAM side that publishes requests
 * and takes completions at a drawn pace. Every completion the BEAM takes is
 * judged against an independent model of what was asked, and each world is
 * then settled (the BEAM takes everything, the worker pumps until idle) and
 * judged whole. Histories are command plans drawn from boundary menus and
 * shrunk on failure. The world's knobs (generation, deadlines on or off,
 * budgets, how many completions the BEAM takes at once) are drawn per run.
 *
 * Planted defects, each killed on a copy (the harness checks that the law
 * reported is the one named):
 *
 * | Planted defect                                   | Law reported |
 * |---|---|
 * | credit counted without the owed completions      | credit |
 * | the BEAM's completion ack taken without bounds   | credit |
 * | an entry it cannot afford consumed anyway        | once |
 * | the generation check at publication skipped      | generation |
 * | a deadline equal to now not expired              | deadline |
 * | the deadline checked only at acceptance          | deadline |
 * | a cancelled job not counted as failed            | counts |
 * | a finished job answered twice                    | table |
 * | stall moves progress                             | results |
 * | spin runs one chunk too few                      | results |
 * | a running job cancelled                          | cancel |
 * | drained published while jobs are queued          | drain |
 * | the ack announced only after the step (the order before P9) | acceptance |
 * | a rejection answered before its ack moves         | acceptance |
 *
 * acceptance: every completion is published after an announcement whose ack
 * covers the entry it answers, and a round that ran a chunk announced every
 * entry it took first, so a worker stopped at any point leaves no effect of
 * an entry past its page's ack.
 *
 * table: every move a request makes as the BEAM sees it (published, taken by
 * the worker's request_ack, answered) is a row of the generated
 * chryso_request_transitions, the table chryso_request:transitions/0 is held
 * to. Nothing leaves a terminal state, so a second answer is not a row; once
 * keeps answers for ids never asked and answers of the wrong kind.
 */
#include "check.h"
#include "exec.h"
#include "journal.h"
#include "prop.h"

#include <stdio.h>
#include <string.h>

static constexpr size_t capacity = chryso_journal_capacity;
static constexpr unsigned int runs = 300;
static constexpr size_t max_commands = 160;
static constexpr size_t max_requests = 200;
static constexpr size_t settle_rounds = 20000;
static constexpr uint16_t slot = 3;

typedef enum : uint8_t {
  op_work,
  op_cancel,
  op_drain,
  op_pump,
  op_tick,
  op_consume,
} op_kind;

static const char *const op_names[] = {"work", "cancel", "drain",
                                       "pump", "tick",   "consume"};

typedef struct {
  op_kind op;
  uint8_t a;
  uint8_t b;
  uint8_t c;
} command;

typedef struct {
  uint64_t generation;
  bool deadlines;
  uint8_t consume_batch;
} config;

typedef enum : uint8_t {
  law_none,
  law_credit,
  law_generation,
  law_deadline,
  law_counts,
  law_once,
  law_results,
  law_cancel,
  law_drain,
  law_settle,
  law_table,
  law_acceptance,
} law;

static const char *const law_names[] = {
    "none",    "credit", "generation", "deadline", "counts", "once",
    "results", "cancel", "drain",      "settle",   "table",  "acceptance",
};

/* What the BEAM asked for one work request, and what came back. */
typedef struct {
  uint64_t id;
  uint64_t workload;
  uint64_t deadline;
  uint32_t chunks;
  uint16_t length;
  uint8_t payload[chryso_journal_payload_size];
  bool valid;
  bool after_drain;
  bool cancel_sent;
  uint32_t answers;
  uint32_t status;
  uint64_t answer_order;
  /* Its request journal sequence, and its state as the ledger would hold
   * it, moved only along rows of chryso_request_transitions. */
  uint64_t seq;
  chryso_request_state state;
} asked;

typedef struct {
  asked requests[max_requests];
  size_t count;
  uint64_t next_id;
  uint64_t now;
  uint64_t beam_ack;
  uint64_t answers;
  bool drain_sent;
  uint64_t drain_id;
  uint32_t drained;
  uint64_t drained_order;
  uint64_t ran_total;
  /* Counter reading at which each completion sequence was published. */
  uint64_t published_at[2048];
  uint64_t seen_head;
  /* The announcements of the current pump: the completion head when each
   * was made and the ack it carried, and the last ack announced before. */
  uint64_t announce_head[64];
  uint64_t announce_ack[64];
  size_t announces;
  uint64_t announced_before;
  law broken;
} world;

static chryso_journal_page requests;
static chryso_journal_page scratch;
static chryso_journal_page completions;
static chryso_journal_page beam_scratch;
static exec_state machine;
static exec_io io;
static world w;

/* Reach, across every run. */
static uint32_t pump_seen[exec_pump_failed + 1];
static uint32_t status_seen[chryso_completion_status_cancelled + 1];
static uint32_t drained_seen;
static uint32_t row_seen[sizeof chryso_request_transitions /
                         sizeof chryso_request_transitions[0]];

static void violate(law which) {
  if (w.broken == law_none) {
    w.broken = which;
  }
}

static const uint64_t workloads[] = {
    chryso_native_workload_echo,
    chryso_native_workload_checksum,
    chryso_native_workload_spin,
    chryso_native_workload_stall,
    0,
    5,
    (UINT64_C(1) << 32) | chryso_native_workload_echo,
};
static const uint32_t counts[] = {1, 2, 3, 7, 40, 0, exec_max_chunks + 1};
static const uint16_t lengths[] = {0, 1, 7, 192};
static const uint32_t budgets[] = {1, 2, 3, 8};
static const uint64_t ticks[] = {0, 1, 3, 50};

#define PICK(menu, i) ((menu)[(i) % (sizeof(menu) / sizeof((menu)[0]))])

static bool is_burn(uint64_t workload) {
  return workload == chryso_native_workload_spin ||
         workload == chryso_native_workload_stall;
}

static bool is_member(uint64_t workload) {
  return workload <= UINT32_MAX &&
         chryso_native_workload_is_member((uint32_t)workload);
}

/* Moves r along the row from its state under event, or breaks the table law
 * and leaves it where it was. */
static void move(asked *r, chryso_request_event event) {
  constexpr size_t rows =
      sizeof chryso_request_transitions / sizeof chryso_request_transitions[0];
  for (size_t i = 0; i < rows; i++) {
    const chryso_request_transition *t = &chryso_request_transitions[i];
    if (t->from == r->state && t->event == event) {
      r->state = t->to;
      row_seen[i]++;
      return;
    }
  }
  violate(law_table);
}

/* Every published request the worker's ack now covers was taken. */
static void follow_ack(void) {
  for (size_t i = 0; i < w.count; i++) {
    asked *r = &w.requests[i];
    if (r->state == chryso_request_state_published &&
        r->seq <= io.request_ack) {
      move(r, chryso_request_event_ack);
    }
  }
}

static void publish_work(const command *c, const config *cfg) {
  if (w.count == max_requests) {
    return;
  }
  asked *r = &w.requests[w.count];
  memset(r, 0, sizeof *r);
  r->id = w.next_id;
  r->workload = PICK(workloads, c->a);
  if (is_burn(r->workload)) {
    r->chunks = PICK(counts, c->b);
    /* One in eight carries a count of the wrong width. */
    r->length = (c->c % 8 == 0) ? 3 : 4;
    for (size_t i = 0; i < 4; i++) {
      r->payload[i] = (uint8_t)(r->chunks >> (8 * i));
    }
    r->valid = r->length == 4 && r->chunks != 0 && r->chunks <= exec_max_chunks;
  } else {
    r->length = PICK(lengths, c->b);
    for (size_t i = 0; i < r->length; i++) {
      r->payload[i] = (uint8_t)(r->id * 31u + i);
    }
    r->valid = is_member(r->workload);
  }
  if (cfg->deadlines) {
    /* None, due now, one before now, or a little or far ahead. */
    switch (c->c % 6) {
    case 0:
      r->deadline = 0;
      break;
    case 1:
      r->deadline = w.now;
      break;
    case 2:
      r->deadline = w.now - 1;
      break;
    case 3:
      r->deadline = w.now + 1;
      break;
    case 4:
      r->deadline = w.now + 6;
      break;
    default:
      r->deadline = w.now + 200;
      break;
    }
  }
  r->after_drain = w.drain_sent;
  const journal_item item = {
      .kind = chryso_request_kind_work,
      .request_id = r->id,
      .workload_id = r->workload,
      .deadline_ticks = r->deadline,
      .payload_length = r->length,
      .payload = r->payload,
  };
  /* The BEAM credits against the worker's own ack, keeping the reserve. */
  if (journal_publish(&requests, io.request_ack, &item, journal_work_reserve) ==
      journal_ok) {
    r->seq = journal_head(&requests);
    r->state = chryso_request_state_queued;
    move(r, chryso_request_event_publish);
    w.count++;
    w.next_id++;
  }
}

static void publish_control(uint32_t kind, uint64_t id) {
  const journal_item item = {.kind = kind, .request_id = id};
  (void)journal_publish(&requests, io.request_ack, &item, 0);
}

static void publish_cancel(const command *c) {
  /* A published request, or an id nobody asked for. */
  if (w.count == 0 || c->b % 5 == 0) {
    publish_control(chryso_request_kind_cancel, UINT64_C(1) << 40);
    return;
  }
  asked *r = &w.requests[c->a % w.count];
  const uint64_t head = journal_head(&requests);
  publish_control(chryso_request_kind_cancel, r->id);
  if (journal_head(&requests) != head) {
    r->cancel_sent = true;
  }
}

static void publish_drain(void) {
  const uint64_t id = (UINT64_C(1) << 41) + w.next_id;
  const uint64_t head = journal_head(&requests);
  publish_control(chryso_request_kind_drain, id);
  if (journal_head(&requests) != head && !w.drain_sent) {
    w.drain_sent = true;
    w.drain_id = id;
  }
}

static asked *find(uint64_t id) {
  for (size_t i = 0; i < w.count; i++) {
    if (w.requests[i].id == id) {
      return &w.requests[i];
    }
  }
  return nullptr;
}

static bool every_before_drain_answered(void) {
  for (size_t i = 0; i < w.count; i++) {
    if (!w.requests[i].after_drain && w.requests[i].answers == 0) {
      return false;
    }
  }
  return true;
}

/* Judges one completion the BEAM took, published at counter reading at. */
static void judge(const chryso_journal_entry *e, uint64_t at) {
  w.answers++;
  if (e->kind == chryso_completion_kind_drained) {
    drained_seen++;
    w.drained++;
    w.drained_order = w.answers;
    if (!w.drain_sent || e->request_id != w.drain_id || w.drained > 1 ||
        !every_before_drain_answered()) {
      violate(law_drain);
    }
    return;
  }
  asked *r = find(e->request_id);
  if (r == nullptr || e->kind != chryso_completion_kind_work) {
    violate(law_once);
    return;
  }
  r->answers++;
  r->status = e->status;
  r->answer_order = w.answers;
  move(r, e->status == chryso_completion_status_cancelled
              ? chryso_request_event_complete_cancelled
              : chryso_request_event_complete);
  if (r->answers > 1) {
    violate(law_once);
    return;
  }
  if (e->status <= chryso_completion_status_cancelled) {
    status_seen[e->status]++;
  }
  if (r->after_drain) {
    if (e->status != chryso_completion_status_draining) {
      violate(law_drain);
    }
    return;
  }
  switch (e->status) {
  case chryso_completion_status_ok:
    if (r->deadline != 0 && at >= r->deadline) {
      violate(law_deadline);
    } else if (!r->valid) {
      violate(law_results);
    } else if (r->workload == chryso_native_workload_echo) {
      if (e->payload_length != r->length ||
          memcmp(e->payload, r->payload, r->length) != 0) {
        violate(law_results);
      }
    } else if (r->workload == chryso_native_workload_checksum) {
      const uint32_t crc = chryso_abi_crc32(r->payload, r->length);
      if (e->payload_length != 4 || chryso_abi_load_u32le(e->payload) != crc) {
        violate(law_results);
      }
    } else if (e->payload_length != 0) {
      violate(law_results);
    }
    break;
  case chryso_completion_status_deadline_expired:
    if (r->deadline == 0 || at < r->deadline) {
      violate(law_deadline);
    }
    break;
  case chryso_completion_status_cancelled:
    if (!r->cancel_sent) {
      violate(law_cancel);
    }
    break;
  case chryso_completion_status_unsupported:
    if (is_member(r->workload)) {
      violate(law_results);
    }
    break;
  case chryso_completion_status_bad_request:
    if (!is_burn(r->workload) || r->valid) {
      violate(law_results);
    }
    break;
  default:
    violate(law_results);
    break;
  }
}

static void consume(size_t most) {
  for (size_t i = 0; i < most; i++) {
    chryso_journal_entry e;
    const journal_result r =
        journal_take(&completions, journal_completions, io.generation,
                     w.beam_ack, &beam_scratch, &e);
    if (r == journal_empty) {
      return;
    }
    if (r != journal_ok) {
      violate(law_generation);
      return;
    }
    judge(&e, w.published_at[e.sequence % 2048]);
    w.beam_ack++;
  }
}

static void check_counts(void) {
  if (machine.accepted !=
          machine.completed + machine.failed + exec_queue_depth(&machine) ||
      exec_queue_depth(&machine) > capacity) {
    violate(law_counts);
  }
}

/* exec_io.announce: what the worker would put on its status page. */
static void record_announce(void *ctx, uint64_t ack) {
  (void)ctx;
  if (w.announces < sizeof w.announce_ack / sizeof w.announce_ack[0]) {
    w.announce_head[w.announces] = journal_head(&completions);
    w.announce_ack[w.announces] = ack;
    w.announces++;
  }
}

/* The ack announced before completion seq was published. */
static uint64_t announced_before(uint64_t seq) {
  uint64_t ack = w.announced_before;
  for (size_t k = 0; k < w.announces && w.announce_head[k] < seq; k++) {
    ack = w.announce_ack[k];
  }
  return ack;
}

/* The request sequence a completion answers, from its id: a work request,
 * or the entry a rejection or the drained answer names. 0 when the id is
 * none the BEAM sent as work (a cancel's or drain's own id). */
static uint64_t answered_seq(const chryso_journal_entry *e) {
  const asked *r = nullptr;
  for (size_t i = 0; i < w.count && r == nullptr; i++) {
    if (w.requests[i].id == e->request_id) {
      r = &w.requests[i];
    }
  }
  return r != nullptr ? r->seq : 0;
}

static void check_acceptance(const exec_pump_report *report, uint64_t head) {
  for (uint64_t s = w.seen_head + 1; s <= head; s++) {
    const chryso_journal_entry *e = &completions.entries[(s - 1) % capacity];
    if (answered_seq(e) > announced_before(s)) {
      violate(law_acceptance);
    }
  }
  /* The step runs last, so a round that ran a chunk announced it all. */
  const uint64_t last =
      w.announces != 0 ? w.announce_ack[w.announces - 1] : w.announced_before;
  if (report->ran != 0 && last != io.request_ack) {
    violate(law_acceptance);
  }
  w.announced_before = last;
  w.announces = 0;
}

static exec_pump_result pump(uint32_t budget) {
  io.completion_ack = w.beam_ack;
  exec_pump_report report;
  const exec_pump_result r = exec_pump(&machine, &io, w.now, budget, &report);
  if (r != exec_pump_failed) {
    check_acceptance(&report, journal_head(&completions));
  }
  pump_seen[r]++;
  w.ran_total += report.ran;
  if (r == exec_pump_failed) {
    violate(law_credit);
  }
  const uint64_t head = journal_head(&completions);
  for (uint64_t s = w.seen_head + 1; s <= head; s++) {
    w.published_at[s % 2048] = w.now;
  }
  w.seen_head = head;
  follow_ack();
  check_counts();
  return r;
}

static void begin(const config *cfg) {
  memset(&w, 0, sizeof w);
  w.next_id = 1;
  w.now = 1000;
  journal_reset(&requests, journal_requests, slot, cfg->generation);
  memset(&completions, 0, sizeof completions);
  exec_reset(&machine);
  CHECK_EQ_U64(
      exec_reconcile(&requests, &scratch, &completions, slot, cfg->generation),
      exec_reconcile_ok);
  io = (exec_io){.requests = &requests,
                 .scratch = &scratch,
                 .completions = &completions,
                 .generation = cfg->generation,
                 .announce = record_announce};
}

/* The BEAM takes everything and the worker pumps until neither side has
 * anything left. */
static void settle(void) {
  for (size_t round = 0; round < settle_rounds; round++) {
    consume(capacity);
    const exec_pump_result r = pump(64);
    if (r == exec_pump_failed) {
      return;
    }
    consume(capacity);
    if (r == exec_pump_idle && io.request_ack == journal_head(&requests) &&
        w.beam_ack == journal_head(&completions)) {
      return;
    }
  }
  violate(law_settle);
}

/* The end state of a settled world. */
static void judge_settled(const config *cfg) {
  uint64_t spin_ok = 0;
  uint64_t spin_valid = 0;
  uint64_t burn_ok = 0;
  for (size_t i = 0; i < w.count; i++) {
    const asked *r = &w.requests[i];
    if (r->answers != 1) {
      violate(law_once);
    }
    if (r->workload == chryso_native_workload_spin && r->valid &&
        !r->after_drain) {
      spin_valid += r->chunks;
      if (r->status == chryso_completion_status_ok) {
        spin_ok += r->chunks;
      }
    }
    if (is_burn(r->workload) && r->status == chryso_completion_status_ok &&
        !r->after_drain) {
      burn_ok += r->chunks;
    }
  }
  if (w.drained != (w.drain_sent ? 1u : 0u)) {
    violate(law_drain);
  }
  /* Only spin moves progress, by exactly the chunks it ran. Without
   * deadlines nothing stops a job part way, so every chunk run belongs to a
   * job answered ok: a cancelled or stalled job ran none extra. */
  if (machine.progress < spin_ok || machine.progress > spin_valid) {
    violate(law_results);
  }
  if (!cfg->deadlines && w.ran_total != burn_ok) {
    violate(machine.failed > 0 && w.ran_total > burn_ok ? law_cancel
                                                        : law_results);
  }
  if (exec_queue_depth(&machine) != 0) {
    violate(law_counts);
  }
}

static bool run(const command *cmds, size_t count, const config *cfg) {
  begin(cfg);
  for (size_t i = 0; i < count && w.broken == law_none; i++) {
    const command *c = &cmds[i];
    switch (c->op) {
    case op_work:
      publish_work(c, cfg);
      break;
    case op_cancel:
      publish_cancel(c);
      break;
    case op_drain:
      publish_drain();
      break;
    case op_pump:
      (void)pump(PICK(budgets, c->a));
      break;
    case op_tick:
      w.now += PICK(ticks, c->a);
      break;
    case op_consume:
      consume(cfg->consume_batch);
      break;
    }
  }
  if (w.broken == law_none) {
    settle();
  }
  if (w.broken == law_none) {
    judge_settled(cfg);
  }
  return w.broken == law_none;
}

static bool holds(const void *items, size_t count, void *ctx) {
  return run(items, count, ctx);
}

static command draw(prop_rng *rng) {
  /* Pumps and work dominate. Drains are rare, so most of a run serves. */
  const unsigned int roll = (unsigned int)prop_below(rng, 100);
  const op_kind op = roll < 35   ? op_work
                     : roll < 43 ? op_cancel
                     : roll < 45 ? op_drain
                     : roll < 75 ? op_pump
                     : roll < 85 ? op_tick
                                 : op_consume;
  return (command){op, (uint8_t)prop_next(rng), (uint8_t)prop_next(rng),
                   (uint8_t)prop_next(rng)};
}

static void report_failure(const command *cmds, size_t count, const config *cfg,
                           unsigned int run_index) {
  static command shrunk_scratch[max_commands];
  command shrunk[max_commands];
  memcpy(shrunk, cmds, count * sizeof *cmds);
  config ctx = *cfg;
  const size_t n =
      prop_shrink(shrunk, count, sizeof *shrunk, shrunk_scratch, holds, &ctx);
  (void)run(shrunk, n, cfg);
  printf("VIOLATED %s (run %u, generation %llu, deadlines %d, consume %u)\n",
         law_names[w.broken], run_index, (unsigned long long)cfg->generation,
         cfg->deadlines, cfg->consume_batch);
  for (size_t i = 0; i < n; i++) {
    printf("  %s %u %u %u\n", op_names[shrunk[i].op], shrunk[i].a, shrunk[i].b,
           shrunk[i].c);
  }
}

/* Every law over drawn worlds. */
static void test_worlds(void) {
  prop_rng rng = prop_seed(29);
  static command cmds[max_commands];
  const uint64_t generations[] = {1, 2, UINT64_MAX};
  const uint8_t batches[] = {1, 2, 15};
  for (unsigned int run_index = 0; run_index < runs; run_index++) {
    const config cfg = {
        .generation = generations[prop_below(&rng, 3)],
        .deadlines = prop_chance(&rng, 50),
        .consume_batch = batches[prop_below(&rng, 3)],
    };
    const size_t count = 20 + prop_below(&rng, max_commands - 20);
    for (size_t i = 0; i < count; i++) {
      cmds[i] = draw(&rng);
    }
    if (!run(cmds, count, &cfg)) {
      report_failure(cmds, count, &cfg, run_index);
      CHECK(false);
      return;
    }
  }
}

static chryso_journal_entry work_entry(uint64_t workload, uint64_t deadline,
                                       uint16_t length, uint32_t chunks) {
  chryso_journal_entry e;
  memset(&e, 0, sizeof e);
  e.kind = chryso_request_kind_work;
  e.request_id = 7;
  e.workload_id = workload;
  e.deadline_ticks = deadline;
  e.payload_length = length;
  for (size_t i = 0; i < 4 && i < length; i++) {
    e.payload[i] = (uint8_t)(chunks >> (8 * i));
  }
  return e;
}

static void expect_answer(chryso_journal_entry e, uint64_t now, uint32_t status,
                          law which) {
  exec_reset(&machine);
  exec_completion out;
  const exec_offer_result r = exec_offer(&machine, &e, now, &out);
  if (r != exec_offer_answered || out.status != status ||
      exec_queue_depth(&machine) != 0 || machine.failed != 1) {
    printf("VIOLATED %s (workload %llu deadline %llu length %u)\n",
           law_names[which], (unsigned long long)e.workload_id,
           (unsigned long long)e.deadline_ticks, e.payload_length);
    CHECK(false);
  }
}

/* The boundaries the drawn worlds reach rarely, each named. */
static void test_boundaries(void) {
  /* Due exactly now is past, and never queued. */
  expect_answer(work_entry(chryso_native_workload_echo, 500, 0, 0), 500,
                chryso_completion_status_deadline_expired, law_deadline);
  /* The chunk count's limits and width. */
  expect_answer(work_entry(chryso_native_workload_spin, 0, 4, 0), 1,
                chryso_completion_status_bad_request, law_results);
  expect_answer(
      work_entry(chryso_native_workload_spin, 0, 4, exec_max_chunks + 1), 1,
      chryso_completion_status_bad_request, law_results);
  expect_answer(work_entry(chryso_native_workload_stall, 0, 5, 3), 1,
                chryso_completion_status_bad_request, law_results);
  expect_answer(work_entry(0, 0, 0, 0), 1, chryso_completion_status_unsupported,
                law_results);
  expect_answer(work_entry((UINT64_C(1) << 32) | 1u, 0, 0, 0), 1,
                chryso_completion_status_unsupported, law_results);
  /* The largest count is accepted, and the head names its workload until it
   * is answered. */
  exec_reset(&machine);
  CHECK_EQ_U64(exec_head_workload(&machine), 0);
  exec_completion out;
  chryso_journal_entry e =
      work_entry(chryso_native_workload_stall, 0, 4, exec_max_chunks);
  CHECK_EQ_U64(exec_offer(&machine, &e, 1, &out), exec_offer_queued);
  CHECK_EQ_U64(exec_head_workload(&machine), chryso_native_workload_stall);
  e.kind = chryso_request_kind_cancel;
  CHECK_EQ_U64(exec_offer(&machine, &e, 1, &out), exec_offer_answered);
  CHECK_EQ_U64(exec_head_workload(&machine), 0);
  /* A full queue refuses, changing nothing. */
  exec_reset(&machine);
  e = work_entry(chryso_native_workload_echo, 0, 0, 0);
  for (size_t i = 0; i < capacity; i++) {
    CHECK_EQ_U64(exec_offer(&machine, &e, 1, &out), exec_offer_queued);
  }
  CHECK_EQ_U64(exec_offer(&machine, &e, 1, &out), exec_offer_refused);
  CHECK_EQ_U64(machine.accepted, capacity);
  CHECK_EQ_U64(exec_queue_depth(&machine), capacity);
  /* A kind the checker admits no longer is refused. */
  e.kind = 99;
  CHECK_EQ_U64(exec_offer(&machine, &e, 1, &out), exec_offer_refused);
  /* The cost of each kind. */
  exec_reset(&machine);
  e.kind = chryso_request_kind_work;
  CHECK_EQ_U64(exec_offer_cost(&machine, &e), 1);
  e.kind = chryso_request_kind_cancel;
  CHECK_EQ_U64(exec_offer_cost(&machine, &e), 0);
  e.kind = chryso_request_kind_drain;
  CHECK_EQ_U64(exec_offer_cost(&machine, &e), 1);
  CHECK_EQ_U64(exec_offer(&machine, &e, 1, &out), exec_offer_queued);
  CHECK_EQ_U64(exec_offer_cost(&machine, &e), 0);
  CHECK_EQ_U64(exec_offer(&machine, &e, 1, &out), exec_offer_ignored);
}

/* A completion page of another generation is never written, and the
 * pump fails instead. */
static void test_foreign_completion_page(void) {
  const config cfg = {.generation = 4, .deadlines = false, .consume_batch = 1};
  begin(&cfg);
  journal_reset(&completions, journal_completions, slot, 5);
  const command c = {op_work, 0, 1, 1};
  publish_work(&c, &cfg);
  io.completion_ack = 0;
  exec_pump_report report;
  const exec_pump_result r = exec_pump(&machine, &io, w.now, 8, &report);
  if (r != exec_pump_failed || journal_head(&completions) != 0) {
    printf("VIOLATED generation (a completion page of generation 5 was "
           "written)\n");
    CHECK(false);
  }
}

/* The BEAM writes completion_ack, and the worker's credit rests on it: an
 * ack ahead of the head, or more than capacity behind it, fails the pump
 * before any entry is taken or any completion written. */
static void test_hostile_completion_ack(void) {
  const config cfg = {.generation = 6, .deadlines = false, .consume_batch = 1};
  const uint64_t bad_acks[] = {1, 2, UINT64_MAX};
  for (size_t i = 0; i < sizeof bad_acks / sizeof bad_acks[0]; i++) {
    begin(&cfg);
    const command c = {op_work, 0, 1, 1};
    publish_work(&c, &cfg);
    io.completion_ack = bad_acks[i];
    exec_pump_report report;
    const exec_pump_result r = exec_pump(&machine, &io, w.now, 8, &report);
    if (r != exec_pump_failed || report.taken != 0 || io.request_ack != 0 ||
        journal_head(&completions) != 0) {
      printf("VIOLATED credit (completion_ack %llu over an empty journal)\n",
             (unsigned long long)bad_acks[i]);
      CHECK(false);
    }
  }
}

/* Reconcile: the BEAM's page must be its, the worker's is made its. */
static void test_reconcile(void) {
  memset(&requests, 0, sizeof requests);
  memset(&completions, 0, sizeof completions);
  CHECK_EQ_U64(exec_reconcile(&requests, &scratch, &completions, slot, 4),
               exec_reconcile_requests);
  journal_reset(&requests, journal_requests, slot, 3);
  CHECK_EQ_U64(exec_reconcile(&requests, &scratch, &completions, slot, 4),
               exec_reconcile_requests);
  journal_reset(&requests, journal_requests, slot, 4);
  CHECK_EQ_U64(exec_reconcile(&requests, &scratch, &completions, slot, 4),
               exec_reconcile_ok);
  CHECK_EQ_U64(completions.header.generation, 4);
  CHECK_EQ_U64(journal_head(&completions), 0);
  /* A page of this generation is kept as it is. */
  const journal_item item = {.kind = chryso_completion_kind_work,
                             .request_id = 1};
  CHECK_EQ_U64(journal_publish(&completions, 0, &item, 0), journal_ok);
  CHECK_EQ_U64(exec_reconcile(&requests, &scratch, &completions, slot, 4),
               exec_reconcile_ok);
  CHECK_EQ_U64(journal_head(&completions), 1);
  /* One of another generation is reset. */
  journal_reset(&completions, journal_completions, slot, 9);
  CHECK_EQ_U64(exec_reconcile(&requests, &scratch, &completions, slot, 4),
               exec_reconcile_ok);
  CHECK_EQ_U64(completions.header.generation, 4);
}

/* The drawn worlds reached every pump result but failed, every status the
 * machine gives and a drained completion: a law over states never reached
 * says nothing about them. */
static void test_reach(void) {
  CHECK(pump_seen[exec_pump_idle] > 0);
  CHECK(pump_seen[exec_pump_short_of_credit] > 0);
  CHECK(pump_seen[exec_pump_busy] > 0);
  const uint32_t statuses[] = {
      chryso_completion_status_ok,
      chryso_completion_status_bad_request,
      chryso_completion_status_unsupported,
      chryso_completion_status_deadline_expired,
      chryso_completion_status_draining,
      chryso_completion_status_cancelled,
  };
  for (size_t i = 0; i < sizeof statuses / sizeof statuses[0]; i++) {
    if (status_seen[statuses[i]] == 0) {
      printf("never reached: status %u\n", statuses[i]);
      CHECK(false);
    }
  }
  CHECK(drained_seen > 0);
  /* The rows a worker can show: published, taken, answered or cancelled.
   * The rest (cancel, expire, lose, publish_taken) are the BEAM's alone. */
  const chryso_request_transition shown[] = {
      {chryso_request_state_queued, chryso_request_state_published,
       chryso_request_event_publish},
      {chryso_request_state_published, chryso_request_state_active,
       chryso_request_event_ack},
      {chryso_request_state_active, chryso_request_state_completed,
       chryso_request_event_complete},
      {chryso_request_state_active, chryso_request_state_cancelled,
       chryso_request_event_complete_cancelled},
  };
  for (size_t i = 0; i < sizeof shown / sizeof shown[0]; i++) {
    bool reached = false;
    for (size_t k = 0; k < sizeof row_seen / sizeof row_seen[0]; k++) {
      const chryso_request_transition *t = &chryso_request_transitions[k];
      if (t->from == shown[i].from && t->to == shown[i].to &&
          t->event == shown[i].event && row_seen[k] > 0) {
        reached = true;
      }
    }
    if (!reached) {
      printf("never reached: request row %zu\n", i);
      CHECK(false);
    }
  }
}

/* A work entry published properly, then its slot broken in place as a
 * buggy or hostile producer could: journal_publish never publishes one. */
static void publish_raw(uint64_t id) {
  const uint8_t payload[1] = {0};
  const journal_item item = {.kind = chryso_request_kind_work,
                             .request_id = id,
                             .workload_id = chryso_native_workload_echo,
                             .payload_length = 1,
                             .payload = payload};
  CHECK_EQ_U64(
      journal_publish(&requests, io.request_ack, &item, journal_work_reserve),
      journal_ok);
}

static chryso_journal_entry *raw_slot(uint64_t seq) {
  return &requests.entries[(seq - 1) % capacity];
}

/* An entry its rules refuse under a valid header is answered rejected, with
 * its request id, and the next entry is served; a refusal nothing can
 * answer (a torn entry, a bad header) still fails the slot; and a rejection
 * waits for credit like any answer. */
static void test_rejected_entries(void) {
  const config cfg = {.generation = 4, .deadlines = false, .consume_batch = 1};
  exec_pump_report report;

  /* An undeclared kind, then a good echo. */
  begin(&cfg);
  publish_raw(7);
  raw_slot(1)->kind = 99;
  publish_raw(8);
  CHECK(exec_pump(&machine, &io, 1, 4, &report) != exec_pump_failed);
  CHECK_EQ_U64(machine.rejected, 1);
  CHECK_EQ_U64(machine.accepted, 1);
  CHECK_EQ_U64(io.request_ack, 2);
  /* Acceptance: the rejection is the first completion, and the announcement
   * made before it already covers the rejected entry. */
  CHECK(w.announces >= 1);
  CHECK_EQ_U64(w.announce_head[0], 0);
  CHECK(w.announce_ack[0] >= 1);
  chryso_journal_entry got;
  CHECK_EQ_U64(journal_take(&completions, journal_completions, 4, 0,
                            &beam_scratch, &got),
               journal_ok);
  CHECK_EQ_U64(got.kind, chryso_completion_kind_rejected);
  CHECK_EQ_U64(got.status, chryso_completion_status_bad_request);
  CHECK_EQ_U64(got.request_id, 7);
  CHECK_EQ_U64(journal_take(&completions, journal_completions, 4, 1,
                            &beam_scratch, &got),
               journal_ok);
  CHECK_EQ_U64(got.kind, chryso_completion_kind_work);
  CHECK_EQ_U64(got.request_id, 8);

  /* A reserved byte set, and a payload past its length. */
  begin(&cfg);
  publish_raw(9);
  raw_slot(1)->flags = 1;
  publish_raw(10);
  raw_slot(2)->payload[5] = 1;
  CHECK(exec_pump(&machine, &io, 1, 4, &report) != exec_pump_failed);
  CHECK_EQ_U64(machine.rejected, 2);
  CHECK_EQ_U64(io.request_ack, 2);

  /* A torn entry (not the one its sequence names) fails the slot. */
  begin(&cfg);
  publish_raw(11);
  raw_slot(1)->sequence = 5;
  CHECK_EQ_U64(exec_pump(&machine, &io, 1, 4, &report), exec_pump_failed);
  CHECK_EQ_U64(machine.rejected, 0);

  /* A bad header fails the slot too. */
  begin(&cfg);
  publish_raw(12);
  requests.header.reserved0 = 1;
  CHECK_EQ_U64(exec_pump(&machine, &io, 1, 4, &report), exec_pump_failed);
  CHECK_EQ_U64(machine.rejected, 0);

  /* With the completion journal full, a rejection waits in place. */
  begin(&cfg);
  const journal_item filler = {.kind = chryso_completion_kind_work,
                               .request_id = 1};
  for (size_t i = 0; i < capacity; i++) {
    CHECK_EQ_U64(journal_publish(&completions, 0, &filler, 0), journal_ok);
  }
  publish_raw(13);
  raw_slot(1)->kind = 99;
  CHECK_EQ_U64(exec_pump(&machine, &io, 1, 4, &report),
               exec_pump_short_of_credit);
  CHECK_EQ_U64(machine.rejected, 0);
  CHECK_EQ_U64(io.request_ack, 0);
}

int main(void) {
  test_worlds();
  test_rejected_entries();
  test_boundaries();
  test_foreign_completion_page();
  test_hostile_completion_ack();
  test_reconcile();
  test_reach();
  return check_finish("exec");
}
