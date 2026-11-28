#ifndef CHRYSOPOLIS_RUNTIME_POOL_DEVICE_H
#define CHRYSOPOLIS_RUNTIME_POOL_DEVICE_H 1

/*
 * Pure decisions for the command side of /dev/chrysopool (O_RDWR). The
 * adapter (runtime_pool_dev.c) owns the identity pages, the round store,
 * the counter read, the notification and errno mapping.
 *
 * The owner runs runtime_owner.h's table. Admitted events move:
 *
 *   phase \ event | open | write   | answer | read | close
 *   closed        | idle |         |        |      |
 *   idle          |      | calling |        |      | closed
 *   calling       |      |         | ready  |      | closed
 *   reply_ready   |      |         |        | idle | closed
 *
 * write takes one PoolCommand and read hands out one PoolReply, else size.
 * close drops a pending reply. Nothing between write and answer yields, so
 * calling never outlives one write(2).
 *
 * BUMP_ROUND is decided from a copy of the slot's identity page, before
 * anything is written:
 *
 *   slot >= slots                        bad_slot (no page is located)
 *   identity body all zero               dormant
 *   checker rejects, or page slot differs invalid_identity
 *   page generation != command's         stale
 *   round == UINT64_MAX                  exhausted
 *   otherwise                            ok, round + 1, notify base + slot
 *
 * A refusal changes no round and notifies nothing.
 *
 * write also checks the body with the op's own generated checker
 * (pool_empty_body for BUMP_ROUND and HINT, pool_commit_body,
 * pool_publish_body, pool_ack_body), so a malformed body is refused before
 * any decision, like a malformed command.
 *
 * The request ops share the first four rows of BUMP_ROUND's order (a live
 * identity: bad_slot, dormant, invalid_identity, stale), then:
 *
 *   COMMIT_IDENTITY (no live identity needed; slot bound first)
 *     Root's row unreadable, or not stopped     not_stopped
 *     generation <= page's or Root's            stale
 *     otherwise  ok: identity_write at the new generation, then
 *                journal_reset of the request page; no notification
 *   PUBLISH_REQUEST
 *     journal_publish against the worker's request_ack, reserve 2 for WORK
 *     and 0 for DRAIN and CANCEL: ok (value = the new head) and notify, or
 *     full, corrupt, exhausted, invalid_entry, each writing nothing and
 *     answering the request_ack it was judged against as value
 *   ACK_COMPLETION
 *     ack <= the stored ack, or past the completion head     corrupt
 *     otherwise  ok (value = ack), store it, notify
 *   HINT
 *     request head past request_ack,
 *     or the worker reports queued jobs  ok (value = head), notify
 *     otherwise                          idle, nothing
 *     (a worker returns after a bounded number of batches per wake and
 *     shows the jobs it left in its status page's queue_depth; Microkit
 *     gives it no way to wake itself, so the hint wakes it)
 *
 * Every refusal writes no page byte. The adapter hands in copies of
 * everything a peer writes (identity is the BEAM's own page, but it is
 * judged from a copy too); only the pages the BEAM itself writes are passed
 * as pointers, to the pure writers journal_publish, journal_reset and
 * identity_write.
 */
#include "runtime_owner.h"

#include "identity_writer.h"
#include "journal.h"

#include <chrysopolis/pool_control.h>
#include <chrysopolis/worker_identity.h>
#include <chrysopolis/worker_protocol.h>

#include <stddef.h>
#include <stdint.h>

typedef struct {
  runtime_owner_phase phase;
  int fd;
  chryso_pool_reply reply;
} runtime_pool_owner;

typedef enum : uint8_t {
  runtime_pool_ok,
  runtime_pool_busy,
  runtime_pool_size,
  /* Fails the generated PoolCommand checker. */
  runtime_pool_malformed,
  runtime_pool_no_reply,
  runtime_pool_not_owner,
  /* An answer with no command in flight: an adapter bug. */
  runtime_pool_out_of_order,
} runtime_pool_status;

typedef struct {
  uint16_t op;
  uint16_t slot;
  uint64_t generation;
  /* The command's body, already held to the op's body checker. */
  uint8_t body[sizeof(((chryso_pool_command *)nullptr)->body)];
} runtime_pool_call;

typedef struct {
  chryso_pool_result result;
  /* True exactly when result is ok. */
  bool notify;
  /* base + slot, meaningful only when notify. */
  uint16_t channel;
  /* The round after the decision: the page's on a refusal, 0 when no page
   * was read. BUMP_ROUND only; 0 for the other ops. */
  uint64_t round;
  /* PoolReply.value: the new head, the stored ack, or the request head. */
  uint64_t value;
} runtime_pool_decision;

/* What the adapter read from Root's status page for the slot's child. */
typedef struct {
  /* False when the page could not be read whole. */
  bool readable;
  /* RootChildWireState. */
  uint8_t state;
  uint64_t slot_generation;
} runtime_pool_root_row;

[[__nodiscard__]] runtime_pool_status
runtime_pool_open(runtime_pool_owner *owner, int fd);

/* buf may be unaligned, and null only when count is 0. On ok, *call is the
 * command to decide and the caller must deliver runtime_pool_answer. */
[[__nodiscard__]] runtime_pool_status
runtime_pool_write(runtime_pool_owner *owner, int fd, const void *buf,
                   size_t count, runtime_pool_call *call);

/* identity is a copy of the slot's page, sizeof(chryso_worker_identity)
 * bytes, unaligned allowed. It may be null only when slot >= slots, and the
 * slot bound is checked first either way. */
[[__nodiscard__]] runtime_pool_decision
runtime_pool_round_decide(uint16_t slot, uint64_t generation, size_t slots,
                          uint16_t channel_base, const uint8_t *identity);

/* COMMIT_IDENTITY. identity is a copy of the slot's identity page; the
 * writes go to identity_page and request_page, and happen only on ok.
 * small_count is the size of the small class (identity_write's class). */
[[__nodiscard__]] runtime_pool_decision runtime_pool_commit(
    const runtime_pool_call *call, size_t slots, size_t small_count,
    const runtime_pool_root_row *root, const uint8_t *identity,
    chryso_worker_identity *identity_page, chryso_journal_page *request_page);

/* PUBLISH_REQUEST. request_ack is the worker's, as loaded from its status
 * page. request_page is written only on ok. */
[[__nodiscard__]] runtime_pool_decision
runtime_pool_publish(const runtime_pool_call *call, size_t slots,
                     uint16_t channel_base, const uint8_t *identity,
                     uint64_t request_ack, chryso_journal_page *request_page);

/* ACK_COMPLETION. stored_ack is the identity's completion_ack, head the
 * completion journal's head. On ok the adapter stores value. */
[[__nodiscard__]] runtime_pool_decision
runtime_pool_ack(const runtime_pool_call *call, size_t slots,
                 uint16_t channel_base, const uint8_t *identity,
                 uint64_t stored_ack, uint64_t head);

/* HINT. head is the request journal's head, request_ack and queue_depth
 * the worker's, as its status page shows them. */
[[__nodiscard__]] runtime_pool_decision
runtime_pool_hint(const runtime_pool_call *call, size_t slots,
                  uint16_t channel_base, const uint8_t *identity, uint64_t head,
                  uint64_t request_ack, uint32_t queue_depth);

/* Stores the reply for call and decision. ticks is the counter read before
 * the round was stored, and goes out only when the decision notified. */
[[__nodiscard__]] runtime_pool_status
runtime_pool_answer(runtime_pool_owner *owner, int fd,
                    const runtime_pool_call *call,
                    const runtime_pool_decision *decision, uint64_t ticks);

/* buf may be unaligned. */
[[__nodiscard__]] runtime_pool_status
runtime_pool_read(runtime_pool_owner *owner, int fd, void *buf, size_t count);

[[__nodiscard__]] runtime_pool_status
runtime_pool_close(runtime_pool_owner *owner, int fd);

#endif
