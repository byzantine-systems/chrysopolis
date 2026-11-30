/* The execution machine. Jobs sit in a ring indexed modulo the journal's
 * capacity, which the credit rule keeps the queue within. Answers are
 * built in the caller's exec_completion, field by field, and the payload is
 * copied through byte loops, since worker.elf is built without libc headers
 * and this unit takes no libc dependency (journal.c explains the same rule,
 * and why a copy the compiler emits itself still links). */
#include "exec.h"

#include "journal.h"

#include <stdckdint.h>

/* The fault matrix's injector, a worker.elf flavour (-Dworker-defect=crash)
 * no shipped image stages: workload crash_on_run traps when the step reaches
 * it, after the worker announced it accepted (law acceptance), and
 * crash_on_offer traps when it is offered, before its ack moves. The marker
 * lets pool-nc-absent prove no shipped worker.elf was built this way. */
#ifdef WORKER_DEFECT_CRASH
[[__gnu__::__used__,
  __gnu__::__retain__]] const char chryso_worker_defect_crash[] =
    "worker-defect-crash";
static constexpr uint64_t crash_on_run = 0xC0;
static constexpr uint64_t crash_on_offer = 0xC1;
#endif

static constexpr size_t capacity = chryso_journal_capacity;
static constexpr size_t payload_size = chryso_journal_payload_size;
static_assert(sizeof(((exec_job *)nullptr)->payload) == payload_size);
static_assert(sizeof(((exec_completion *)nullptr)->result) == payload_size);

static void copy_bytes(void *to, const void *from, size_t count) {
  volatile uint8_t *dst = to;
  const uint8_t *src = from;
  for (size_t i = 0; i < count; i++) {
    dst[i] = src[i];
  }
}

static void clear_bytes(void *to, size_t count) {
  volatile uint8_t *dst = to;
  for (size_t i = 0; i < count; i++) {
    dst[i] = 0;
  }
}

void exec_reset(exec_state s[static 1]) { clear_bytes(s, sizeof *s); }

size_t exec_owed(const exec_state s[static 1]) {
  return s->length + (s->drain_owed ? 1u : 0u);
}

size_t exec_queue_depth(const exec_state s[static 1]) { return s->length; }

uint32_t exec_head_workload(const exec_state s[static 1]) {
  return s->length == 0 ? 0 : s->jobs[s->head].workload;
}

/* An answer with no result bytes. */
static void answer(exec_completion out[static 1], uint64_t request_id,
                   uint64_t workload_id, uint32_t kind, uint32_t status) {
  clear_bytes(out, sizeof *out);
  out->request_id = request_id;
  out->workload_id = workload_id;
  out->kind = kind;
  out->status = status;
}

/* Settles one accepted work request with a status, counting it. */
static void settle(exec_state s[static 1], exec_completion out[static 1],
                   uint64_t request_id, uint64_t workload_id, uint32_t status) {
  answer(out, request_id, workload_id, chryso_completion_kind_work, status);
  if (status == chryso_completion_status_ok) {
    s->completed++;
  } else {
    s->failed++;
  }
}

static bool expired(uint64_t deadline, uint64_t now) {
  return deadline != 0 && now >= deadline;
}

/* The chunk count a spin or stall carries, or 0 when it is malformed. */
static uint32_t chunks_of(const chryso_journal_entry e[static 1]) {
  if (e->payload_length != sizeof(uint32_t)) {
    return 0;
  }
  const uint32_t n = chryso_abi_load_u32le(e->payload);
  return n <= exec_max_chunks ? n : 0;
}

static bool is_burn(uint32_t workload) {
  return workload == chryso_native_workload_spin ||
         workload == chryso_native_workload_stall;
}

size_t exec_offer_cost(const exec_state s[static 1],
                       const chryso_journal_entry entry[static 1]) {
  switch (entry->kind) {
  case chryso_request_kind_work:
    return 1;
  case chryso_request_kind_drain:
    return s->draining ? 0 : 1;
  case chryso_request_kind_cancel:
  default:
    return 0;
  }
}

static exec_offer_result offer_work(exec_state s[static 1],
                                    const chryso_journal_entry e[static 1],
                                    uint64_t now,
                                    exec_completion out[static 1]) {
  if (s->length >= capacity) {
    /* The caller broke the credit rule. Nothing is accepted, so the counts
     * still add up, and the slot fails rather than lose an answer. */
    return exec_offer_refused;
  }
#ifdef WORKER_DEFECT_CRASH
  if (e->workload_id == crash_on_offer) {
    __builtin_trap();
  }
#endif
  s->accepted++;
  const uint64_t workload = e->workload_id;
  uint32_t status = chryso_completion_status_ok;
  uint32_t chunks = 0;
  if (s->draining) {
    status = chryso_completion_status_draining;
  } else if (expired(e->deadline_ticks, now)) {
    status = chryso_completion_status_deadline_expired;
  } else if (workload > UINT32_MAX ||
             (!chryso_native_workload_is_member((uint32_t)workload)
#ifdef WORKER_DEFECT_CRASH
              && workload != crash_on_run
#endif
              )) {
    status = chryso_completion_status_unsupported;
  } else if (is_burn((uint32_t)workload)) {
    chunks = chunks_of(e);
    if (chunks == 0) {
      status = chryso_completion_status_bad_request;
    }
  }
  if (status != chryso_completion_status_ok) {
    settle(s, out, e->request_id, workload, status);
    return exec_offer_answered;
  }
  exec_job *job = &s->jobs[(s->head + s->length) % capacity];
  clear_bytes(job, sizeof *job);
  job->request_id = e->request_id;
  job->deadline_ticks = e->deadline_ticks;
  /* Membership was checked above, so the narrowing keeps the value. */
  job->workload = (uint32_t)workload;
  job->chunks = chunks;
  job->length = e->payload_length;
  copy_bytes(job->payload, e->payload, e->payload_length);
  s->length++;
  return exec_offer_queued;
}

/* Removes the queued job at ring position at (0 is the head), keeping the
 * others in order. */
static void remove_at(exec_state s[static 1], size_t at) {
  for (size_t i = at; i + 1 < s->length; i++) {
    copy_bytes(&s->jobs[(s->head + i) % capacity],
               &s->jobs[(s->head + i + 1) % capacity], sizeof(exec_job));
  }
  s->length--;
}

static exec_offer_result offer_cancel(exec_state s[static 1],
                                      const chryso_journal_entry e[static 1],
                                      exec_completion out[static 1]) {
  for (size_t i = 0; i < s->length; i++) {
    const exec_job *job = &s->jobs[(s->head + i) % capacity];
    if (job->request_id != e->request_id) {
      continue;
    }
    /* Only a job that has run nothing may be cancelled: its answer then
     * truthfully says it never ran. */
    if (job->done != 0) {
      return exec_offer_ignored;
    }
    const uint64_t workload = job->workload;
    remove_at(s, i);
    settle(s, out, e->request_id, workload, chryso_completion_status_cancelled);
    return exec_offer_answered;
  }
  return exec_offer_ignored;
}

exec_offer_result exec_offer(exec_state s[static 1],
                             const chryso_journal_entry entry[static 1],
                             uint64_t now, exec_completion out[static 1]) {
  switch (entry->kind) {
  case chryso_request_kind_work:
    return offer_work(s, entry, now, out);
  case chryso_request_kind_cancel:
    return offer_cancel(s, entry, out);
  case chryso_request_kind_drain:
    if (s->draining) {
      return exec_offer_ignored;
    }
    s->draining = true;
    s->drain_owed = true;
    s->drain_id = entry->request_id;
    return exec_offer_queued;
  default:
    return exec_offer_refused;
  }
}

/* Pops the head job and settles it. */
static void finish_head(exec_state s[static 1], exec_completion out[static 1],
                        uint32_t status) {
  const exec_job *job = &s->jobs[s->head];
  settle(s, out, job->request_id, job->workload, status);
  if (status == chryso_completion_status_ok) {
    if (job->workload == chryso_native_workload_echo) {
      out->length = job->length;
      copy_bytes(out->result, job->payload, job->length);
    } else if (job->workload == chryso_native_workload_checksum) {
      const uint32_t crc = chryso_abi_crc32(job->payload, job->length);
      for (size_t i = 0; i < sizeof crc; i++) {
        out->result[i] = (uint8_t)(crc >> (8 * i));
      }
      out->length = sizeof crc;
    }
  }
  s->head = (s->head + 1) % capacity;
  s->length--;
}

exec_step_result exec_step(exec_state s[static 1], uint64_t now,
                           uint32_t budget, uint32_t ran[static 1],
                           exec_completion out[static 1]) {
  *ran = 0;
  if (s->length == 0) {
    if (!s->drain_owed) {
      return exec_idle;
    }
    answer(out, s->drain_id, 0, chryso_completion_kind_drained,
           chryso_completion_status_ok);
    s->drain_owed = false;
    return exec_answered;
  }
  exec_job *job = &s->jobs[s->head];
#ifdef WORKER_DEFECT_CRASH
  if (job->workload == crash_on_run) {
    __builtin_trap();
  }
#endif
  if (expired(job->deadline_ticks, now)) {
    finish_head(s, out, chryso_completion_status_deadline_expired);
    return exec_answered;
  }
  if (!is_burn(job->workload)) {
    finish_head(s, out, chryso_completion_status_ok);
    return exec_answered;
  }
  const uint32_t left = job->chunks - job->done;
  const uint32_t n = budget < left ? budget : left;
  job->done += n;
  *ran = n;
  if (job->workload == chryso_native_workload_spin &&
      ckd_add(&s->progress, s->progress, (uint64_t)n)) {
    s->progress = UINT64_MAX;
  }
  if (job->done < job->chunks) {
    return exec_running;
  }
  finish_head(s, out, chryso_completion_status_ok);
  return exec_answered;
}

/* Completion slots free past the BEAM's ack, or false when the positions
 * contradict each other (the publish would report it as corrupt too). */
static bool free_slots(const exec_io io[static 1], size_t free[static 1]) {
  const uint64_t head = journal_head(io->completions);
  if (io->completion_ack > head || head - io->completion_ack > capacity) {
    return false;
  }
  *free = capacity - (size_t)(head - io->completion_ack);
  return true;
}

/* Tells the caller the worker's position, when it moved since the last
 * time, before an effect of an entry it covers. */
static void announce(exec_io io[static 1]) {
  if (io->announce != nullptr && io->announced != io->request_ack) {
    io->announce(io->announce_ctx, io->request_ack);
    io->announced = io->request_ack;
  }
}

/* Publishes one answer on the worker's completion journal, which must be of
 * this incarnation's generation. The answered entry was taken, so the
 * announcement first covers it. */
static bool publish(exec_io io[static 1], const exec_completion c[static 1]) {
  if (io->completions->header.generation != io->generation) {
    return false;
  }
  announce(io);
  const journal_item item = {
      .kind = c->kind,
      .status = c->status,
      .request_id = c->request_id,
      .workload_id = c->workload_id,
      .deadline_ticks = 0,
      .payload_length = c->length,
      .payload = c->result,
  };
  return journal_publish(io->completions, io->completion_ack, &item, 0) ==
         journal_ok;
}

/* Whether a take the journal refused as invalid is the entry's fault alone:
 * the header journal_take copied into scratch is valid and of this
 * generation, so only the entry broke a rule. */
static bool entry_alone(const exec_io io[static 1]) {
  return chryso_check_request_journal_header((const uint8_t *)io->scratch,
                                             sizeof *io->scratch) ==
             chryso_abi_reject_ok &&
         io->scratch->header.generation == io->generation;
}

/* The rejected answer to the entry journal_take copied into scratch, at
 * sequence io->request_ack + 1. Only its request id is echoed. */
static void reject(const exec_io io[static 1], exec_completion out[static 1]) {
  const chryso_journal_entry *e =
      &io->scratch->entries[(size_t)(io->request_ack % capacity)];
  answer(out, e->request_id, 0, chryso_completion_kind_rejected,
         chryso_completion_status_bad_request);
}

exec_pump_result exec_pump(exec_state s[static 1], exec_io io[static 1],
                           uint64_t now, uint32_t budget,
                           exec_pump_report report[static 1]) {
  report->taken = 0;
  report->published = 0;
  report->ran = 0;
  /* Both records start cleared, so no byte of a previous round survives in
   * them. */
  exec_completion out;
  clear_bytes(&out, sizeof out);
  chryso_journal_entry entry;
  clear_bytes(&entry, sizeof entry);
  /* A zero budget would leave a spin busy without progress. */
  const uint32_t chunks = budget == 0 ? 1 : budget;
  bool waiting = false;
  for (size_t taken = 0; taken < capacity; taken++) {
    const journal_result r =
        journal_take(io->requests, journal_requests, io->generation,
                     io->request_ack, io->scratch, &entry);
    if (r == journal_empty) {
      break;
    }
    if (r == journal_invalid && entry_alone(io)) {
      size_t room = 0;
      if (!free_slots(io, &room)) {
        return exec_pump_failed;
      }
      if (exec_owed(s) + 1 > room) {
        waiting = true;
        break;
      }
      /* Taken before its answer goes out, so the answer's announcement
       * covers it. */
      reject(io, &out);
      io->request_ack++;
      report->taken++;
      if (!publish(io, &out)) {
        return exec_pump_failed;
      }
      s->rejected++;
      report->published++;
      continue;
    }
    if (r != journal_ok) {
      return exec_pump_failed;
    }
    size_t free = 0;
    if (!free_slots(io, &free)) {
      return exec_pump_failed;
    }
    if (exec_owed(s) + exec_offer_cost(s, &entry) > free) {
      /* Left in place, and the round stops here so order is kept. */
      waiting = true;
      break;
    }
    const exec_offer_result offered = exec_offer(s, &entry, now, &out);
    if (offered == exec_offer_refused) {
      return exec_pump_failed;
    }
    io->request_ack++;
    report->taken++;
    if (offered == exec_offer_answered) {
      if (!publish(io, &out)) {
        return exec_pump_failed;
      }
      report->published++;
    }
  }
  /* The head job may run a chunk now: everything taken is announced. */
  announce(io);
  uint32_t ran = 0;
  const exec_step_result stepped = exec_step(s, now, chunks, &ran, &out);
  report->ran = ran;
  if (stepped == exec_answered) {
    if (!publish(io, &out)) {
      return exec_pump_failed;
    }
    report->published++;
  }
  if (stepped != exec_idle || exec_owed(s) != 0) {
    return exec_pump_busy;
  }
  return waiting ? exec_pump_short_of_credit : exec_pump_idle;
}

exec_reconcile_result
exec_reconcile(const chryso_journal_page requests[static 1],
               chryso_journal_page scratch[static 1],
               chryso_journal_page completions[static 1], uint16_t slot,
               uint64_t generation) {
  copy_bytes(&scratch->header, &requests->header, sizeof scratch->header);
  if (chryso_check_request_journal_header(
          (const uint8_t *)scratch, sizeof *scratch) != chryso_abi_reject_ok ||
      scratch->header.generation != generation) {
    return exec_reconcile_requests;
  }
  if (chryso_check_completion_journal_header((const uint8_t *)completions,
                                             sizeof *completions) !=
          chryso_abi_reject_ok ||
      completions->header.generation != generation) {
    journal_reset(completions, journal_completions, slot, generation);
  }
  return exec_reconcile_ok;
}
