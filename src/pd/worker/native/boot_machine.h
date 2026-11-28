#ifndef CHRYSOPOLIS_WORKER_NATIVE_BOOT_MACHINE_H
#define CHRYSOPOLIS_WORKER_NATIVE_BOOT_MACHINE_H 1

/* A worker slot's boot machine and its status-page writer. Pure: no globals,
 * allocation, logging or Microkit calls, so worker.elf links it and
 * tests/host runs it.
 *
 *   phase        event            next          effect
 *   booting      identity_valid   scrubbing     header written first
 *   booting      identity_bad     failed        fail reason published
 *   scrubbing    scrubbed         reconciling   only once every heap word is 0
 *   reconciling  reconciled       ready
 *   reconciling  journal_bad      failed        reason journal published
 *   ready        journal_bad      failed        reason journal published
 *   ready        drain_started    draining      a DRAIN was taken
 *   draining     drain_done       drained       its drained completion is out
 *   draining     journal_bad      failed        reason journal published
 *   drained      journal_bad      failed        reason journal published
 *   any other    any              unchanged     the event is refused
 *
 * A draining or drained worker keeps serving: work after the drain is
 * answered draining (exec.h), so the BEAM always gets an answer, and Root
 * stops the slot once the BEAM has seen drained.
 *
 * Reconciling is where the journals are checked (exec_reconcile): the
 * BEAM's request page must be a journal of this generation, or the slot
 * fails with reason journal. A ready worker whose journal later breaks a
 * rule (exec_pump reports failed) stops serving the same way. The heap is
 * zeroed in bounded chunks, each one step, so a large heap never monopolises
 * the slot, and progress moves with every chunk so the BEAM can tell a busy
 * worker from a hung one.
 *
 * Laws (suite_boot_machine.c), each killed by the planted defect beside it on
 * a copy:
 * - ready is reachable only through a complete scrub: every heap word is
 *   zero when the phase first reads ready (scrub stops one chunk short)
 * - the only transitions are the table's, and a refused event changes
 *   nothing (ready accepted straight from booting; the ready to draining
 *   row dropped)
 * - every publication leaves an even, larger status_seq and a page the
 *   generated checker accepts (seq left odd)
 * - progress never decreases within an incarnation (progress reset per
 *   chunk)
 * - a bracketed read is consistent: at the instants a reader can trust,
 *   just before the opening store and just after the closing one, the page
 *   holds exactly the fields of the publication its even status_seq names
 *   (the fields stored after the closing seq) */
#include <chrysopolis/worker_status.h>

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef enum : uint8_t {
  worker_boot_identity_valid,
  worker_boot_identity_bad,
  worker_boot_scrubbed,
  worker_boot_reconciled,
  worker_boot_journal_bad,
  worker_boot_drain_started,
  worker_boot_drain_done,
} worker_boot_event;

typedef struct {
  chryso_worker_phase phase;
  chryso_worker_fail_reason reason;
  /* Heap words zeroed so far, of heap_words. */
  size_t scrubbed;
  size_t heap_words;
} worker_boot;

/* A fresh machine in booting for a heap of heap_words 64-bit words. */
[[__nodiscard__]] worker_boot worker_boot_new(size_t heap_words);

/* Applies one event. Returns false, changing nothing, when the table has no
 * row for it: scrubbed is refused until every word is zeroed. reason is used
 * only by identity_bad and journal_bad. b must be non-null. */
[[__nodiscard__]] bool worker_boot_apply(worker_boot *b,
                                         worker_boot_event event,
                                         chryso_worker_fail_reason reason);

/* Zeroes at most chunk_words more heap words and returns how many remain.
 * Only valid while scrubbing; heap must point at b->heap_words words. */
size_t worker_boot_scrub(worker_boot *b, volatile uint64_t *heap,
                         size_t chunk_words);

/* What one publication says besides the machine's own state. progress on
 * the page is the words scrubbed plus work_progress (the chunks spin ran),
 * saturating, so it never falls within an incarnation. request_ack is the
 * worker's position in its request journal, which the BEAM reads for
 * credit outside the seqlock, so it is stored with release ordering. */
typedef struct {
  /* Largest alignment first, so the struct has no inner padding. */
  uint64_t generation;
  uint64_t round_echo;
  uint64_t heartbeat_ticks;
  uint64_t request_ack;
  uint64_t accepted_count;
  uint64_t completed_count;
  uint64_t failed_count;
  uint64_t work_progress;
  uint32_t identity_crc32;
  uint32_t queue_depth;
  uint16_t slot;
  uint16_t klass;
} worker_status_fields;
/* 76 bytes of fields and 4 of tail padding: a field added out of order
 * fails here instead of growing the struct quietly. */
static_assert(sizeof(worker_status_fields) == 80);

/* Publishes the machine and fields on the worker's status page with the
 * seqlock protocol: odd, payload, then the next even status_seq, with
 * release ordering. Returns false and writes nothing when status_seq could
 * not advance by two without wrapping. page and b must be non-null. */
[[__nodiscard__]] bool worker_status_publish(chryso_worker_status *page,
                                             const worker_boot *b,
                                             const worker_status_fields *f);

/* Starts a new incarnation's page: every byte zero except the header this
 * incarnation writes first, so a page left by the previous generation never
 * reads as this one's. status_seq continues from the old page's value when
 * that is even, so a reader never sees it go back. */
[[__nodiscard__]] bool worker_status_begin(chryso_worker_status *page,
                                           const worker_boot *b,
                                           const worker_status_fields *f);

#endif
