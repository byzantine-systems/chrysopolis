/* runtime_ctl_device.h: the /dev/chrysoctl owner machine and the
 * /dev/chrysostat read decision. The gate table defaults a missing cell to
 * ok, so every (phase, event) cell is pinned here, from the owner's fd and a
 * foreign one.
 *
 * Then the machine as a property: random command sequences against a model,
 * the header table as a Mealy machine plus these laws:
 *
 * - every step's status and next phase are the table's
 * - outside closed, a foreign fd gets busy on open and not_owner otherwise,
 *   and changes nothing
 * - a successful write returns the command's opcode and four arguments
 * - a successful read returns the label and values of the reply that
 *   followed the reader's last write, so no reply crosses a close, a reopen or
 *   another fd
 * - a refused step leaves the owner untouched, except an invalid reply
 *   frame, which returns the call to idle
 * - a reply is read at most once: the read after it is no_reply
 * - a zeroed owner is closed, the state a BEAM restart leaves
 *
 * Inputs come from menus of the machine's boundary values (fds 0 and owner
 * plus or minus 256, sizes around one record, labels around the CtlResult
 * range and 16 bits, word counts around four), each mixed with uniform draws.
 * Each prop.c case enables a random subset of events with random weights, as
 * Hegel's state machine does per worker. Reach counters show every class the
 * laws speak about was generated, so no law passes vacuously.
 *
 * The same file builds on Hegel (CHRYSO_HEGEL) for the engine comparison,
 * which reads one PILOT and one REACH line per arm (pilot.h). prop.c runs two
 * arms, menus and plain uniform ranges, so the menus' effect is measured
 * apart from the engine's. */
#include "check.h"
#include "pilot.h"
#include "prop.h"
#ifdef CHRYSO_HEGEL
#include "hegel_prop.h"
#endif

#include "runtime_ctl_device.h"

#include <string.h>

/* A planted defect counts where its branch diverges (the engine comparison's
 * marker). Absent from every real build, so the weak reference is null. */
[[gnu::weak]] extern unsigned long chryso_mutant_reached;

static unsigned long mutant_reached(void) {
  return &chryso_mutant_reached != nullptr ? chryso_mutant_reached : 0;
}

static void mutant_reset(void) {
  if (&chryso_mutant_reached != nullptr) {
    chryso_mutant_reached = 0;
  }
}

static constexpr int owner_fd = 7;
static constexpr int other_fd = 9;
static constexpr size_t record = sizeof(chryso_ctl_command);
static constexpr uint64_t no_values[runtime_ctl_words] = {};

typedef enum : uint8_t {
  ev_open,
  ev_write,
  ev_reply,
  ev_read,
  ev_close,
  ev_count,
} event;

static constexpr size_t phase_count = runtime_ctl_reply_ready + 1;

static chryso_ctl_command valid_command(void) {
  return (chryso_ctl_command){
      .magic = chryso_magic_command,
      .version = (uint16_t)chryso_abi_version,
      .opcode = chryso_pp_opcode_restart_child,
      .args = {1, 2, 3, 4},
  };
}

/* One byte off alignment, as an Erlang binary may be. */
typedef struct {
  uint8_t bytes[record + 1];
} unaligned;

static const uint8_t *place(unaligned *u, const chryso_ctl_command *c) {
  memcpy(&u->bytes[1], c, sizeof(*c));
  return &u->bytes[1];
}

static runtime_ctl_status fire(runtime_ctl_owner *o, int fd, event ev) {
  unaligned u = {};
  const chryso_ctl_command c = valid_command();
  runtime_ctl_call call = {};
  switch (ev) {
  case ev_open:
    return runtime_ctl_open(o, fd);
  case ev_write:
    return runtime_ctl_write(o, fd, place(&u, &c), record, &call);
  case ev_reply:
    return runtime_ctl_reply(o, fd, chryso_ctl_result_ok, runtime_ctl_words,
                             no_values);
  case ev_read:
    return runtime_ctl_read(o, fd, &u.bytes[1], record);
  case ev_close:
    return runtime_ctl_close(o, fd);
  case ev_count:
    break;
  }
  return runtime_ctl_out_of_order;
}

static runtime_ctl_owner in_phase(runtime_ctl_phase phase) {
  runtime_ctl_owner o = {};
  static const event path[] = {ev_open, ev_write, ev_reply};
  for (size_t i = 0; i < (size_t)phase; i++) {
    CHECK_EQ_U64(fire(&o, owner_fd, path[i]), runtime_ctl_ok);
  }
  CHECK_EQ_U64(o.phase, phase);
  return o;
}

typedef struct {
  runtime_ctl_status status;
  runtime_ctl_phase next;
} cell;

/* The header's transition table, from the owner's fd. */
static const cell expected[phase_count][ev_count] = {
    [runtime_ctl_closed] =
        {
            [ev_open] = {runtime_ctl_ok, runtime_ctl_idle},
            [ev_write] = {runtime_ctl_not_owner, runtime_ctl_closed},
            [ev_reply] = {runtime_ctl_not_owner, runtime_ctl_closed},
            [ev_read] = {runtime_ctl_not_owner, runtime_ctl_closed},
            [ev_close] = {runtime_ctl_not_owner, runtime_ctl_closed},
        },
    [runtime_ctl_idle] =
        {
            [ev_open] = {runtime_ctl_busy, runtime_ctl_idle},
            [ev_write] = {runtime_ctl_ok, runtime_ctl_calling},
            [ev_reply] = {runtime_ctl_out_of_order, runtime_ctl_idle},
            [ev_read] = {runtime_ctl_no_reply, runtime_ctl_idle},
            [ev_close] = {runtime_ctl_ok, runtime_ctl_closed},
        },
    [runtime_ctl_calling] =
        {
            [ev_open] = {runtime_ctl_busy, runtime_ctl_calling},
            [ev_write] = {runtime_ctl_busy, runtime_ctl_calling},
            [ev_reply] = {runtime_ctl_ok, runtime_ctl_reply_ready},
            [ev_read] = {runtime_ctl_busy, runtime_ctl_calling},
            [ev_close] = {runtime_ctl_ok, runtime_ctl_closed},
        },
    [runtime_ctl_reply_ready] =
        {
            [ev_open] = {runtime_ctl_busy, runtime_ctl_reply_ready},
            [ev_write] = {runtime_ctl_busy, runtime_ctl_reply_ready},
            [ev_reply] = {runtime_ctl_out_of_order, runtime_ctl_reply_ready},
            [ev_read] = {runtime_ctl_ok, runtime_ctl_idle},
            [ev_close] = {runtime_ctl_ok, runtime_ctl_closed},
        },
};

static void test_owner_table(void) {
  for (size_t p = 0; p < phase_count; p++) {
    for (size_t e = 0; e < ev_count; e++) {
      runtime_ctl_owner o = in_phase((runtime_ctl_phase)p);
      CHECK_EQ_U64(fire(&o, owner_fd, (event)e), expected[p][e].status);
      CHECK_EQ_U64(o.phase, expected[p][e].next);
    }
  }
}

/* Outside closed, only open gets past ownership, and it is busy. */
static void test_foreign_fd(void) {
  for (size_t p = runtime_ctl_idle; p < phase_count; p++) {
    for (size_t e = 0; e < ev_count; e++) {
      runtime_ctl_owner o = in_phase((runtime_ctl_phase)p);
      const runtime_ctl_owner before = o;
      CHECK_EQ_U64(fire(&o, other_fd, (event)e),
                   e == ev_open ? runtime_ctl_busy : runtime_ctl_not_owner);
      CHECK(memcmp(&o, &before, sizeof(o)) == 0);
    }
  }
}

static void test_write_guards(void) {
  runtime_ctl_owner o = in_phase(runtime_ctl_idle);
  runtime_ctl_call call = {};
  unaligned u = {};
  const chryso_ctl_command c = valid_command();
  const uint8_t *bytes = place(&u, &c);
  static const size_t sizes[] = {0, 1, 32, record - 1, record + 1};
  for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++) {
    CHECK_EQ_U64(runtime_ctl_write(&o, owner_fd, bytes, sizes[i], &call),
                 runtime_ctl_size);
  }
  CHECK_EQ_U64(runtime_ctl_write(&o, owner_fd, nullptr, record, &call),
               runtime_ctl_size);

  /* One field broken at a time, each caught by the generated checker. */
  chryso_ctl_command bad[6] = {c, c, c, c, c, c};
  bad[0].magic ^= 1;
  bad[1].version = (uint16_t)(chryso_abi_version + 1);
  bad[2].reserved0 = 1;
  bad[3].reserved[15] = 1;
  bad[4].opcode = chryso_pp_opcode_unset;
  bad[5].opcode = 99;
  for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
    CHECK_EQ_U64(
        runtime_ctl_write(&o, owner_fd, place(&u, &bad[i]), record, &call),
        runtime_ctl_malformed);
  }
  CHECK_EQ_U64(o.phase, runtime_ctl_idle);

  CHECK_EQ_U64(runtime_ctl_write(&o, owner_fd, place(&u, &c), record, &call),
               runtime_ctl_ok);
  CHECK_EQ_U64(call.opcode, chryso_pp_opcode_restart_child);
  for (size_t i = 0; i < runtime_ctl_words; i++) {
    CHECK_EQ_U64(call.args[i], i + 1);
  }
}

static void test_reply_frames(void) {
  static const struct {
    uint64_t label;
    uint64_t count;
  } invalid[] = {
      {0, runtime_ctl_words},
      {chryso_ctl_result_stale + 1, runtime_ctl_words},
      {UINT64_C(0x10001), runtime_ctl_words},
      {chryso_ctl_result_ok, runtime_ctl_words - 1},
      {chryso_ctl_result_ok, runtime_ctl_words + 1},
      {chryso_ctl_result_ok, 0},
  };
  for (size_t i = 0; i < sizeof(invalid) / sizeof(invalid[0]); i++) {
    runtime_ctl_owner o = in_phase(runtime_ctl_calling);
    CHECK_EQ_U64(runtime_ctl_reply(&o, owner_fd, invalid[i].label,
                                   invalid[i].count, no_values),
                 runtime_ctl_unavailable);
    CHECK_EQ_U64(o.phase, runtime_ctl_idle);
    CHECK_EQ_U64(fire(&o, owner_fd, ev_read), runtime_ctl_no_reply);
  }

  static constexpr uint64_t values[runtime_ctl_words] = {11, 22, 33, 44};
  for (uint64_t r = chryso_ctl_result_ok; r <= chryso_ctl_result_stale; r++) {
    runtime_ctl_owner o = in_phase(runtime_ctl_calling);
    CHECK_EQ_U64(runtime_ctl_reply(&o, owner_fd, r, runtime_ctl_words, values),
                 runtime_ctl_ok);
    unaligned u = {};
    CHECK_EQ_U64(runtime_ctl_read(&o, owner_fd, &u.bytes[1], record),
                 runtime_ctl_ok);
    CHECK_EQ_U64(chryso_check_ctl_reply(&u.bytes[1], record),
                 chryso_abi_reject_ok);
    chryso_ctl_reply reply = {};
    memcpy(&reply, &u.bytes[1], sizeof(reply));
    CHECK_EQ_U64(reply.result, r);
    for (size_t i = 0; i < runtime_ctl_words; i++) {
      CHECK_EQ_U64(reply.values[i], values[i]);
    }
    CHECK_EQ_U64(o.phase, runtime_ctl_idle);
  }
}

static void test_read_guards(void) {
  runtime_ctl_owner o = in_phase(runtime_ctl_reply_ready);
  unaligned u = {};
  CHECK_EQ_U64(runtime_ctl_read(&o, owner_fd, &u.bytes[1], record - 1),
               runtime_ctl_size);
  CHECK_EQ_U64(runtime_ctl_read(&o, owner_fd, &u.bytes[1], record + 1),
               runtime_ctl_size);
  CHECK_EQ_U64(runtime_ctl_read(&o, owner_fd, nullptr, record),
               runtime_ctl_size);
  CHECK_EQ_U64(o.phase, runtime_ctl_reply_ready);
  CHECK_EQ_U64(runtime_ctl_read(&o, owner_fd, &u.bytes[1], record),
               runtime_ctl_ok);
  CHECK_EQ_U64(runtime_ctl_read(&o, owner_fd, &u.bytes[1], record),
               runtime_ctl_no_reply);
}

/* A reply dropped by close never reaches the next opener. */
static void test_close_drops_reply(void) {
  runtime_ctl_owner o = in_phase(runtime_ctl_reply_ready);
  CHECK_EQ_U64(runtime_ctl_close(&o, owner_fd), runtime_ctl_ok);
  CHECK_EQ_U64(runtime_ctl_open(&o, other_fd), runtime_ctl_ok);
  CHECK_EQ_U64(fire(&o, other_fd, ev_read), runtime_ctl_no_reply);
  CHECK_EQ_U64(o.reply.magic, 0);
}

static void test_corrupt_phase(void) {
  for (size_t e = 0; e < ev_count; e++) {
    runtime_ctl_owner o = {.phase = (runtime_ctl_phase)200, .fd = owner_fd};
    CHECK_EQ_U64(fire(&o, owner_fd, (event)e), runtime_ctl_out_of_order);
    CHECK_EQ_U64(o.phase, 200);
  }
}

static void test_stat_decide(void) {
  static constexpr size_t page = sizeof(chryso_root_status_page);
  CHECK_EQ_U64(runtime_stat_read_decide(page, 0, page), runtime_stat_copy);
  CHECK_EQ_U64(runtime_stat_read_decide(page + 1, 0, page), runtime_stat_copy);
  CHECK_EQ_U64(runtime_stat_read_decide(page - 1, 0, page), runtime_stat_short);
  CHECK_EQ_U64(runtime_stat_read_decide(0, 0, page), runtime_stat_short);
  CHECK_EQ_U64(runtime_stat_read_decide(page, page, page), runtime_stat_eof);
  CHECK_EQ_U64(runtime_stat_read_decide(1, 1, page), runtime_stat_eof);
}

/* ---- the machine as a property ---- */

static_assert(runtime_ctl_closed == 0, "a zeroed owner is closed");

static constexpr size_t rounds = 1000;
static constexpr size_t max_cmds = 64;
static constexpr int fd_space = 1024;

typedef enum : uint8_t {
  /* The menus of interesting values. */
  arm_menu,
  /* Every field uniform over its range, the baseline. */
  arm_uniform,
} arm;

/* One step. Kinds pick a menu entry and resolve against the model's owner
 * when the step runs, so a shortened sequence still aims at the same fds. */
typedef struct {
  event ev;
  uint8_t fd_kind;
  uint8_t size_kind;
  uint8_t label_kind;
  uint8_t count_kind;
  uint8_t word_kind;
  /* 0 valid, else the checked field a write breaks: 1 magic, 2 version,
   * 3 reserved, 4 opcode. */
  uint8_t broken;
  uint16_t fd_raw;
  uint16_t size_raw;
  uint64_t label_raw;
  uint64_t words[runtime_ctl_words];
} command;

static constexpr uint8_t uniform_kind = UINT8_MAX;

/* Draws come from either engine through this, so both share one generator. */
typedef struct {
  uint64_t (*below)(void *state, uint64_t bound);
  void *state;
} source;

static uint64_t pick(const source *s, uint64_t bound) {
  return s->below(s->state, bound);
}

static uint64_t pick64(const source *s) {
  const uint64_t high = pick(s, UINT64_C(1) << 32);
  return high << 32 | pick(s, UINT64_C(1) << 32);
}

static command draw_fields(const source *s, arm a, event ev) {
  command c = {.ev = ev};
  if (a == arm_menu) {
    /* Three draws in four take the entry a deep path needs (the owner's fd,
     * one record, a member label, four words): a second read is five such
     * steps deep. The fourth spreads over the whole menu. */
    c.fd_kind = (uint8_t)(pick(s, 4) != 0 ? 3 : pick(s, 9));
    c.size_kind = (uint8_t)(pick(s, 4) != 0 ? 3 : pick(s, 7));
    c.label_kind = (uint8_t)(pick(s, 4) != 0 ? 1 : pick(s, 7));
    c.count_kind = (uint8_t)(pick(s, 4) != 0 ? 2 : pick(s, 6));
    c.word_kind = (uint8_t)pick(s, 4);
  } else {
    c.fd_kind = uniform_kind;
    c.size_kind = uniform_kind;
    c.label_kind = uniform_kind;
    c.count_kind = uniform_kind;
    c.word_kind = uniform_kind;
  }
  if (pick(s, 4) == 0) {
    c.broken = (uint8_t)(1 + pick(s, 4));
  }
  c.fd_raw = (uint16_t)pick(s, fd_space);
  c.size_raw = (uint16_t)pick(s, 2 * record);
  c.label_raw = a == arm_menu ? pick64(s) : pick(s, UINT64_C(1) << 17);
  for (size_t i = 0; i < runtime_ctl_words; i++) {
    c.words[i] = pick64(s);
  }
  return c;
}

typedef struct {
  runtime_ctl_phase phase;
  int owner;
  /* The reply waiting to be read, valid in reply_ready. */
  uint64_t label;
  uint64_t values[runtime_ctl_words];
  /* The last successful step was a read, so the next read finds no reply. */
  bool just_read;
} model;

static int resolve_fd(const model *m, const command *c) {
  const int owner = m->phase != runtime_ctl_closed ? m->owner : c->fd_raw;
  switch (c->fd_kind) {
  case 0:
    return 0;
  case 1:
    return 1;
  case 2:
    return 2;
  case 3:
    return owner;
  case 4:
    return (owner + 256) % fd_space;
  case 5:
    return owner >= 256 ? owner - 256 : owner + 512;
  case 6:
    return owner_fd;
  case 7:
    return fd_space - 1;
  default:
    return c->fd_raw;
  }
}

static size_t resolve_size(const command *c) {
  const size_t menu[] = {0, 1, record - 1, record, record + 1, 2 * record - 1};
  return c->size_kind < sizeof menu / sizeof menu[0] ? menu[c->size_kind]
                                                     : c->size_raw;
}

static constexpr uint64_t result_count =
    chryso_ctl_result_stale - chryso_ctl_result_ok + 1;

static uint64_t resolve_label(const command *c) {
  const uint64_t member = chryso_ctl_result_ok + c->label_raw % result_count;
  switch (c->label_kind) {
  case 0:
    return 0;
  case 1:
    return member;
  case 2:
    return chryso_ctl_result_stale + 1;
  case 3:
    return member + (UINT64_C(1) << 16);
  case 4:
    return UINT16_MAX;
  case 5:
    return UINT64_MAX;
  default:
    return c->label_raw;
  }
}

static uint64_t resolve_count(const command *c) {
  const uint64_t menu[] = {0, 3, runtime_ctl_words, runtime_ctl_words + 1, 7};
  return c->count_kind < sizeof menu / sizeof menu[0] ? menu[c->count_kind]
                                                      : c->label_raw % 8;
}

static uint64_t resolve_word(const command *c, size_t i) {
  switch (c->word_kind) {
  case 0:
    return 0;
  case 1:
    return 1;
  case 2:
    return UINT64_MAX;
  default:
    return c->words[i];
  }
}

static bool label_valid(uint64_t label, uint64_t count) {
  return count == runtime_ctl_words && label >= chryso_ctl_result_ok &&
         label <= chryso_ctl_result_stale;
}

/* What the laws speak about, counted as it is generated. */
typedef struct {
  uint64_t owner_fd0;
  uint64_t alias_256;
  uint64_t stale_then_write;
  uint64_t wide_label;
  uint64_t big_write;
  uint64_t wide_count;
  uint64_t foreign_close;
  uint64_t writes;
  uint64_t replies;
  uint64_t reads;
  uint64_t closes;
  uint64_t second_read;
} tally;

static void count_reach(const model *m, const command *c, int fd, tally *t) {
  const bool open = m->phase != runtime_ctl_closed;
  const bool foreign = open && fd != m->owner;
  if (c->ev == ev_open && !open && fd == 0) {
    t->owner_fd0++;
  }
  if (foreign && c->ev != ev_open && fd % 256 == m->owner % 256) {
    t->alias_256++;
  }
  if (c->ev == ev_write && m->phase == runtime_ctl_reply_ready && !foreign &&
      m->label == chryso_ctl_result_stale) {
    t->stale_then_write++;
  }
  const uint64_t label = resolve_label(c);
  const uint64_t count = resolve_count(c);
  if (c->ev == ev_reply && m->phase == runtime_ctl_calling && !foreign) {
    t->wide_label += label > UINT16_MAX &&
                     label_valid(label & UINT16_MAX, runtime_ctl_words);
    t->wide_count += count > runtime_ctl_words;
  }
  if (c->ev == ev_write && m->phase == runtime_ctl_idle && !foreign &&
      resolve_size(c) > record) {
    t->big_write++;
  }
  if (c->ev == ev_close && foreign) {
    t->foreign_close++;
  }
  if (c->ev == ev_read && m->phase == runtime_ctl_idle && !foreign &&
      m->just_read) {
    t->second_read++;
  }
}

static chryso_ctl_command command_record(const command *c) {
  chryso_ctl_command record_out = valid_command();
  for (size_t i = 0; i < runtime_ctl_words; i++) {
    record_out.args[i] = resolve_word(c, i);
  }
  switch (c->broken) {
  case 1:
    record_out.magic ^= 1;
    break;
  case 2:
    record_out.version = (uint16_t)(chryso_abi_version + 1);
    break;
  case 3:
    record_out.reserved0 = 1;
    break;
  case 4:
    record_out.opcode = 99;
    break;
  default:
    break;
  }
  return record_out;
}

/* A buffer of up to two records, one byte off alignment. */
typedef struct {
  uint8_t bytes[2 * record + 1];
} wide;

/* Runs one step on the unit and the model and checks every law. False on the
 * first divergence. */
static bool step(runtime_ctl_owner *o, model *m, const command *c, tally *t) {
  const int fd = resolve_fd(m, c);
  count_reach(m, c, fd, t);
  const bool open = m->phase != runtime_ctl_closed;
  const bool foreign = open && fd != m->owner;
  const runtime_ctl_owner before = *o;
  const size_t size = resolve_size(c);
  wide buf = {};
  runtime_ctl_status got = runtime_ctl_out_of_order;
  runtime_ctl_status want = runtime_ctl_out_of_order;
  runtime_ctl_phase next = m->phase;
  bool ok = true;
  switch (c->ev) {
  case ev_open:
    got = runtime_ctl_open(o, fd);
    want = open ? runtime_ctl_busy : runtime_ctl_ok;
    if (want == runtime_ctl_ok) {
      next = runtime_ctl_idle;
      m->owner = fd;
    }
    break;
  case ev_write: {
    const chryso_ctl_command record_in = command_record(c);
    memcpy(&buf.bytes[1], &record_in, sizeof record_in);
    runtime_ctl_call call = {};
    got = runtime_ctl_write(o, fd, &buf.bytes[1], size, &call);
    if (!open || foreign) {
      want = runtime_ctl_not_owner;
    } else if (m->phase != runtime_ctl_idle) {
      want = runtime_ctl_busy;
    } else if (size != record) {
      want = runtime_ctl_size;
    } else if (c->broken != 0) {
      want = runtime_ctl_malformed;
    } else {
      want = runtime_ctl_ok;
      next = runtime_ctl_calling;
      /* A successful write hands out the command's opcode and arguments. */
      ok &= got != runtime_ctl_ok ||
            (call.opcode == record_in.opcode &&
             memcmp(call.args, record_in.args, sizeof call.args) == 0);
    }
    break;
  }
  case ev_reply: {
    const uint64_t label = resolve_label(c);
    const uint64_t count = resolve_count(c);
    uint64_t values[runtime_ctl_words] = {};
    for (size_t i = 0; i < runtime_ctl_words; i++) {
      values[i] = resolve_word(c, i);
    }
    got = runtime_ctl_reply(o, fd, label, count, values);
    if (!open || foreign) {
      want = runtime_ctl_not_owner;
    } else if (m->phase != runtime_ctl_calling) {
      want = runtime_ctl_out_of_order;
    } else if (!label_valid(label, count)) {
      want = runtime_ctl_unavailable;
      next = runtime_ctl_idle;
    } else {
      want = runtime_ctl_ok;
      next = runtime_ctl_reply_ready;
      m->label = label;
      memcpy(m->values, values, sizeof values);
    }
    break;
  }
  case ev_read:
    got = runtime_ctl_read(o, fd, &buf.bytes[1], size);
    if (!open || foreign) {
      want = runtime_ctl_not_owner;
    } else if (m->phase == runtime_ctl_idle) {
      want = runtime_ctl_no_reply;
    } else if (m->phase == runtime_ctl_calling) {
      want = runtime_ctl_busy;
    } else if (size != record) {
      want = runtime_ctl_size;
    } else {
      want = runtime_ctl_ok;
      next = runtime_ctl_idle;
      /* A successful read returns the reply that completed the call. */
      chryso_ctl_reply reply = {};
      memcpy(&reply, &buf.bytes[1], sizeof reply);
      ok &= got != runtime_ctl_ok ||
            (chryso_check_ctl_reply(&buf.bytes[1], record) ==
                 chryso_abi_reject_ok &&
             reply.result == m->label &&
             memcmp(reply.values, m->values, sizeof reply.values) == 0);
    }
    break;
  case ev_close:
    got = runtime_ctl_close(o, fd);
    want = !open || foreign ? runtime_ctl_not_owner : runtime_ctl_ok;
    if (want == runtime_ctl_ok) {
      next = runtime_ctl_closed;
    }
    break;
  case ev_count:
    break;
  }
  /* Every step's status and next phase are the table's, a foreign fd
   * included. */
  ok &= got == want && o->phase == next;
  ok &= next == runtime_ctl_closed || o->fd == m->owner;
  /* A refusal changes nothing, but an invalid frame ends the call. */
  if (want != runtime_ctl_ok && want != runtime_ctl_unavailable) {
    ok &= memcmp(o, &before, sizeof before) == 0;
  }
  if (want == runtime_ctl_ok) {
    t->writes += c->ev == ev_write;
    t->replies += c->ev == ev_reply;
    t->reads += c->ev == ev_read;
    t->closes += c->ev == ev_close;
  }
  m->just_read = want == runtime_ctl_ok && c->ev == ev_read;
  m->phase = next;
  return ok;
}

[[maybe_unused]] static bool holds(const void *items, size_t count, void *ctx) {
  const command *cmds = items;
  runtime_ctl_owner o = {};
  model m = {.phase = runtime_ctl_closed, .owner = -1};
  for (size_t i = 0; i < count; i++) {
    if (!step(&o, &m, &cmds[i], ctx)) {
      return false;
    }
  }
  return true;
}

static void print_commands(const command *cmds, size_t count) {
  for (size_t i = 0; i < count; i++) {
    fprintf(stderr,
            "  ev=%d fd=%u/%u size=%u/%u label=%u/%" PRIu64
            " count=%u words=%u broken=%u\n",
            (int)cmds[i].ev, (unsigned)cmds[i].fd_kind,
            (unsigned)cmds[i].fd_raw, (unsigned)cmds[i].size_kind,
            (unsigned)cmds[i].size_raw, (unsigned)cmds[i].label_kind,
            cmds[i].label_raw, (unsigned)cmds[i].count_kind,
            (unsigned)cmds[i].word_kind, (unsigned)cmds[i].broken);
  }
}

static void report_reach(const char *engine, const tally *t) {
  printf("REACH engine=%s marker=%lu owner_fd0=%" PRIu64 " alias_256=%" PRIu64
         " stale_then_write=%" PRIu64 " wide_label=%" PRIu64
         " big_write=%" PRIu64 " wide_count=%" PRIu64 " foreign_close=%" PRIu64
         " writes=%" PRIu64 " replies=%" PRIu64 " reads=%" PRIu64
         " closes=%" PRIu64 " second_read=%" PRIu64 "\n",
         engine, mutant_reached(), t->owner_fd0, t->alias_256,
         t->stale_then_write, t->wide_label, t->big_write, t->wide_count,
         t->foreign_close, t->writes, t->replies, t->reads, t->closes,
         t->second_read);
}

/* The menus must reach every class the laws and the rare defects need. */
static void check_reach(const char *engine, const tally *t) {
  const uint64_t classes[] = {
      t->owner_fd0, t->alias_256,  t->stale_then_write, t->wide_label,
      t->big_write, t->wide_count, t->foreign_close,    t->writes,
      t->replies,   t->reads,      t->closes,           t->second_read,
  };
  for (size_t i = 0; i < sizeof classes / sizeof classes[0]; i++) {
    if (classes[i] == 0) {
      fprintf(stderr, "%s: reach class %zu never generated\n", engine, i);
    }
    CHECK(classes[i] != 0);
  }
}

#ifndef CHRYSO_HEGEL
static const char suite_name[] = "ctl_device";

static uint64_t prop_source(void *state, uint64_t bound) {
  return prop_below(state, (size_t)bound);
}

/* One prop.c arm: a swarm policy per case, then its commands. */
static void run_arm(arm a, const char *engine, uint64_t seed) {
  const struct timespec started = pilot_now();
  prop_rng rng = prop_seed(seed);
  const source s = {.below = prop_source, .state = &rng};
  tally reach = {};
  mutant_reset();
  for (size_t r = 0; r < rounds; r++) {
    /* A nonempty subset of events, each with a weight of one to four. */
    const uint64_t enabled = 1 + pick(&s, (UINT64_C(1) << ev_count) - 1);
    uint64_t weight[ev_count] = {};
    uint64_t total = 0;
    for (size_t e = 0; e < ev_count; e++) {
      weight[e] = (enabled >> e & 1) != 0 ? 1 + pick(&s, 4) : 0;
      total += weight[e];
    }
    command cmds[max_cmds] = {};
    command scratch[max_cmds] = {};
    const size_t count = 1 + (size_t)pick(&s, max_cmds);
    for (size_t i = 0; i < count; i++) {
      uint64_t w = pick(&s, total);
      size_t e = 0;
      while (w >= weight[e]) {
        w -= weight[e];
        e++;
      }
      cmds[i] = draw_fields(&s, a, (event)e);
    }
    if (holds(cmds, count, &reach)) {
      continue;
    }
    tally ignored = {};
    const size_t shrunk =
        prop_shrink(cmds, count, sizeof cmds[0], scratch, holds, &ignored);
    pilot_line(engine, seed, true, shrunk, pilot_elapsed_ms(&started));
    report_reach(engine, &reach);
    fprintf(stderr, "%s %s: round %zu fails with %zu commands:\n", suite_name,
            engine, r, shrunk);
    print_commands(cmds, shrunk);
    CHECK(false);
    return;
  }
  pilot_line(engine, seed, false, 0, pilot_elapsed_ms(&started));
  report_reach(engine, &reach);
  if (a == arm_menu) {
    check_reach(engine, &reach);
  }
}

static void test_random_sequences(void) {
  const uint64_t seed = pilot_seed(suite_name, UINT64_C(0x510e527fade682d1));
  run_arm(arm_menu, "prop-menu", seed);
  run_arm(arm_uniform, "prop-uniform", seed);
}
#else
static const char suite_name[] = "ctl_device_hegel";

static uint64_t hegel_source(void *state, uint64_t bound) {
  return hp_below(state, bound);
}

typedef struct {
  tally reach;
  size_t count;
  command cmds[max_cmds];
} hegel_run_state;

static void machine_body(hp_case *c, void *ctx) {
  hegel_run_state *st = ctx;
  static const char *const names[ev_count] = {"open", "write", "reply", "read",
                                              "close"};
  static const double weights[ev_count] = {1.0, 1.0, 1.0, 1.0, 1.0};
  hp_machine *machine = hp_machine_new(c, max_cmds, names, weights, ev_count);
  const source s = {.below = hegel_source, .state = c};
  runtime_ctl_owner o = {};
  model m = {.phase = runtime_ctl_closed, .owner = -1};
  command cmds[max_cmds] = {};
  size_t count = 0;
  bool ok = true;
  while (ok && count < max_cmds) {
    const int64_t rule = hp_machine_next(c, machine);
    if (rule < 0) {
      break;
    }
    hp_span_begin(c, 1 + (uint64_t)rule);
    cmds[count] = draw_fields(&s, arm_menu, (event)rule);
    hp_span_end(c);
    if (hp_stopped(c)) {
      break;
    }
    ok = step(&o, &m, &cmds[count], &st->reach);
    count++;
  }
  hp_machine_free(c, machine);
  if (!ok) {
    st->count = count;
    memcpy(st->cmds, cmds, count * sizeof cmds[0]);
    hp_fail(c, "the owner machine disagrees with its model");
  }
}

static void test_random_sequences(void) {
  const uint64_t seed = pilot_seed(suite_name, UINT64_C(0x510e527fade682d1));
  const struct timespec started = pilot_now();
  static hegel_run_state st;
  st = (hegel_run_state){};
  mutant_reset();
  hp_result r = {};
  hp_run(&(hp_config){.name = suite_name, .seed = seed, .cases = rounds},
         machine_body, &st, &r);
  const bool killed = r.verdict == hp_failed;
  pilot_line("hegel-menu", seed, killed, killed ? st.count : 0,
             pilot_elapsed_ms(&started));
  report_reach("hegel-menu", &st.reach);
  if (killed) {
    fprintf(stderr, "%s: fails with %zu commands:\n", suite_name, st.count);
    print_commands(st.cmds, st.count);
  } else {
    check_reach("hegel-menu", &st.reach);
  }
  CHECK_EQ_U64(r.verdict, hp_passed);
}
#endif

int main(void) {
  test_owner_table();
  test_foreign_fd();
  test_write_guards();
  test_reply_frames();
  test_read_guards();
  test_close_drops_reply();
  test_corrupt_phase();
  test_stat_decide();
  test_random_sequences();
  return check_finish(suite_name);
}
