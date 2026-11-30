#ifndef CHRYSOPOLIS_WORKER_NATIVE_EXEC_H
#define CHRYSOPOLIS_WORKER_NATIVE_EXEC_H 1

/* A native worker's request execution: what it does with the entries it
 * takes from its request journal, and the completions it publishes for them.
 * Pure: no globals, allocation, logging or Microkit calls, so worker.elf
 * links it and tests/host runs it. Time is the caller's counter reading.
 * Not reentrant: one caller, the worker PD's single thread.
 *
 * Every accepted work request is answered exactly once on the completion
 * journal. The worker reads an entry, works out how many completions taking
 * it would add (exec_offer_cost: work 1, cancel 0 since it only replaces the
 * cancelled job's answer, a first drain 1, a repeated drain 0), and takes it
 * only when the completion journal has room for those plus every completion
 * it already owes. So publishing a completion never meets a full journal:
 * the BEAM's slowness can stall the worker, never make it drop an answer. An
 * entry that does not fit stays in the journal and the round stops there,
 * keeping the order (genode's block Request_stream: peek, decide, consume or
 * retry). The worker never spins waiting. Queued jobs are bounded by the
 * same credit, so the queue never outgrows the journal.
 *
 * What an entry does, by kind and by the machine's state:
 *
 *   entry    not draining                   draining
 *   work     answered now when past its     answered draining
 *            deadline (deadline_expired,
 *            never run), an undeclared
 *            workload (unsupported) or a
 *            malformed argument
 *            (bad_request), else queued
 *   cancel   a queued job that has run no   the same
 *            chunk is removed and answered
 *            cancelled, anything else is
 *            ignored (the BEAM reads the
 *            job's real answer)
 *   drain    starts draining: one drained   ignored
 *            completion is published once
 *            every job accepted before it
 *            is answered
 *   other    refused: the journal checker   the same
 *            admits no other kind, so the
 *            slot fails rather than guess
 *
 * An entry the journal's entry rules refuse (an undeclared kind, a reserved
 * byte set, a payload past its length or past 192 bytes) under a header that
 * is valid and of this generation is answered, not fatal: one completion of
 * kind rejected, status bad_request, carrying the entry's request id, once
 * the credit affords it, and the worker moves past the entry. It is counted
 * in rejected, never in accepted. A bad header, an entry that is not the one
 * its sequence names (torn) or a page of another generation still fails the
 * slot: nothing in it can be answered safely.
 *
 * Long jobs run in chunks, a bounded budget per step, so the adapter can
 * answer liveness rounds and take a CANCEL between steps. A job expires when
 * the counter reading reaches its deadline (0 means none), checked when it
 * is accepted and before every step, so a job overruns its deadline by at
 * most one step's budget of chunks. The 64-bit counter cannot wrap within
 * the system's life, so a plain comparison is exact.
 *
 * Laws (suite_exec.c), each killed by the planted defect beside it on a
 * copy:
 * - a completion is never refused for want of room: the worker takes an
 *   entry only with credit for every completion it owes plus the entry's
 *   cost (credit counted without the owed completions), and an entry it
 *   cannot afford is left in place, never skipped (a refused entry consumed)
 * - every completion carries the incarnation's generation, and a
 *   completion page of another generation is never written (the generation
 *   check at publication skipped)
 * - a job past its deadline when accepted is answered deadline_expired and
 *   runs no chunk (the deadline checked only between chunks)
 * - accepted = completed + failed + queue depth, and queue depth is at
 *   most the journal's capacity, after every call (a cancelled job not
 *   counted as failed)
 * - every accepted work request is answered exactly once, with its own
 *   request id (a finished job answered again)
 * - echo answers the payload, checksum its CRC-32, spin and stall run
 *   exactly their chunk count, and only spin moves progress (stall moves
 *   progress)
 * - a cancel answers only a queued job that has not run a chunk (a
 *   running job cancelled)
 * - after a drain, work is answered draining and exactly one drained
 *   completion follows every job accepted before it (drained published
 *   while jobs are queued)
 * - an entry its rules refuse under a valid header is answered rejected
 *   once, with its request id, and the round goes on past it; a refusal the
 *   slot cannot answer still fails it (a rejected entry failing the slot, a
 *   torn entry answered rejected) */
#include <chrysopolis/orchestrator_abi.h>
#include <chrysopolis/worker_protocol.h>

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* The largest chunk count spin and stall accept: about 16 million chunks, so
 * a mistaken count cannot hold a slot for good. */
static constexpr uint32_t exec_max_chunks = UINT32_C(1) << 24;

/* One answer to publish. result holds length bytes, the rest are zero. */
typedef struct {
  uint64_t request_id;
  uint64_t workload_id;
  uint32_t kind;
  uint32_t status;
  uint16_t length;
  uint8_t result[chryso_journal_payload_size];
} exec_completion;

/* A queued job. done counts the chunks run so far, of chunks. */
typedef struct {
  uint64_t request_id;
  uint64_t deadline_ticks;
  uint32_t workload;
  uint32_t chunks;
  uint32_t done;
  uint16_t length;
  uint8_t payload[chryso_journal_payload_size];
} exec_job;

/* The machine. Its fields are visible so the worker can hold it statically
 * (a libc-free PD has no allocator) and the adapter can publish the counts.
 * Clients read them and never write them: every change goes through the
 * functions below. Invariant: accepted = completed + failed + length,
 * and length <= chryso_journal_capacity. */
typedef struct {
  uint64_t accepted;
  uint64_t completed;
  uint64_t failed;
  /* Entries answered rejected: never accepted, so outside the invariant. */
  uint64_t rejected;
  /* Chunks spin has run, all jobs together. */
  uint64_t progress;
  /* The drain entry's request id, while drain_owed. */
  uint64_t drain_id;
  /* Ring of queued jobs: the oldest at head. */
  size_t head;
  size_t length;
  bool draining;
  /* A drained completion is still to be published. */
  bool drain_owed;
  exec_job jobs[chryso_journal_capacity];
} exec_state;

/* Empties the machine: nothing queued, not draining, every count zero. Safe
 * to call again at any time. */
void exec_reset(exec_state s[static 1]);

/* Completions the machine owes: one per queued job, plus a drained one. At
 * most chryso_journal_capacity + 1. */
[[__nodiscard__]] size_t exec_owed(const exec_state s[static 1]);

/* Jobs queued, the status page's queue_depth. At most
 * chryso_journal_capacity. */
[[__nodiscard__]] size_t exec_queue_depth(const exec_state s[static 1]);

/* The workload of the job at the head of the queue, the one exec_step runs
 * next, or 0 when nothing is queued. The adapter uses it to stay silent
 * through a stall. */
[[__nodiscard__]] uint32_t exec_head_workload(const exec_state s[static 1]);

/* The completions taking entry would add to exec_owed(s): 1 for work and a
 * first drain, 0 for a cancel (it at most replaces a queued job's answer)
 * and a repeated drain, and 0 for a kind exec_offer refuses. Pure: it reads
 * the entry and the machine and changes neither. */
[[__nodiscard__]] size_t
exec_offer_cost(const exec_state s[static 1],
                const chryso_journal_entry entry[static 1]);

typedef enum : uint8_t {
  /* A job is queued, or a first drain began. The answer comes from
   * exec_step. */
  exec_offer_queued,
  /* out holds the answer to publish now. */
  exec_offer_answered,
  /* Nothing to do: a cancel that names no waiting job, or a second drain. */
  exec_offer_ignored,
  /* A kind the checker admits no longer, or work offered with the queue full
   * (the caller broke the credit rule). Nothing changed. The slot fails. */
  exec_offer_refused,
} exec_offer_result;

/* Takes one request entry, already checked by journal_take, at counter
 * reading now. out is written only for exec_offer_answered. The caller
 * offers an entry only with room for exec_owed(s) + exec_offer_cost(s,
 * entry) completions, and a queue full despite that is refused, never
 * overwritten. */
[[__nodiscard__]] exec_offer_result
exec_offer(exec_state s[static 1], const chryso_journal_entry entry[static 1],
           uint64_t now, exec_completion out[static 1]);

typedef enum : uint8_t {
  /* Nothing queued and nothing owed. */
  exec_idle,
  /* The head job ran ran chunks and has more. */
  exec_running,
  /* out holds a completion to publish. */
  exec_answered,
} exec_step_result;

/* Runs the head job for at most budget chunks, or yields the drained
 * completion once the queue is empty. ran is set to the chunks run, which
 * the caller burns. A budget of 0 runs no chunk: a spin or stall job then
 * reads running, though echo, checksum and an expired job still answer.
 * out is written only for exec_answered. */
[[__nodiscard__]] exec_step_result exec_step(exec_state s[static 1],
                                             uint64_t now, uint32_t budget,
                                             uint32_t ran[static 1],
                                             exec_completion out[static 1]);

/* The journals one incarnation pumps, borrowed for each call. requests is
 * the BEAM's page, read through scratch, a private page. completions is the
 * worker's own. request_ack is the worker's position in requests, published
 * on its status page. completion_ack is the BEAM's position in completions,
 * read from the identity page by the caller before the call. */
typedef struct {
  const chryso_journal_page *requests;
  chryso_journal_page *scratch;
  chryso_journal_page *completions;
  uint64_t generation;
  uint64_t request_ack;
  uint64_t completion_ack;
  /* Acceptance comes before effect (law acceptance): exec_pump calls
   * announce(announce_ctx, request_ack) before the first effect of any entry
   * taken since the last call, a completion published or a chunk run, so
   * the caller publishes request_ack first. A worker that faults is then
   * stopped with every entry that had an effect covered by its page's ack,
   * and the BEAM may answer an entry past that ack as never run. announced
   * is the last position announced; null announce announces nothing. */
  void (*announce)(void *announce_ctx, uint64_t request_ack);
  void *announce_ctx;
  uint64_t announced;
} exec_io;

typedef enum : uint8_t {
  /* Nothing to run and nothing the journal offers: wait for a notification. */
  exec_pump_idle,
  /* Nothing to run, and the journal holds entries the worker has no credit
   * for until the BEAM acks completions: wait for a notification. */
  exec_pump_short_of_credit,
  /* Work is left: call again. */
  exec_pump_busy,
  /* A journal broke a rule (wrong generation, a corrupt or invalid page, a
   * completion refused, an entry refused). The slot cannot serve: fail it
   * with reason journal. */
  exec_pump_failed,
} exec_pump_result;

typedef struct {
  uint32_t taken;
  uint32_t published;
  uint32_t ran;
} exec_pump_report;

/* One bounded round: read entries in order and take each one the credit
 * affords (at most the journal's capacity), publishing the completions they
 * answer at once, stopping at the first it cannot afford, then one
 * exec_step of at most budget chunks, publishing its answer. Every effect
 * is preceded by an announcement covering its entry (exec_io.announce). report
 * counts what happened, and report->ran is the chunks the caller burns.
 * io->request_ack moves with each entry taken, never past one left in place.
 * The pages in io must be non-null and distinct. A budget of 0 runs one
 * chunk, so every busy round moves the head job. */
[[__nodiscard__]] exec_pump_result exec_pump(exec_state s[static 1],
                                             exec_io io[static 1], uint64_t now,
                                             uint32_t budget,
                                             exec_pump_report report[static 1]);

typedef enum : uint8_t {
  exec_reconcile_ok,
  /* The request page is not a request journal of this generation. */
  exec_reconcile_requests,
} exec_reconcile_result;

/* Checks a new incarnation's journals before it serves. The BEAM writes the
 * request page for generation before it starts the slot, so any other page,
 * an all-zero one included, fails the slot. Its header is judged on a copy
 * in scratch, never in place. The completion page is the worker's: one that
 * is not a completion journal of this generation is reset to an empty
 * one. */
[[__nodiscard__]] exec_reconcile_result
exec_reconcile(const chryso_journal_page requests[static 1],
               chryso_journal_page scratch[static 1],
               chryso_journal_page completions[static 1], uint16_t slot,
               uint64_t generation);

#endif
