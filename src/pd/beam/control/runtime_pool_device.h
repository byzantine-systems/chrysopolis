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
 */
#include "runtime_owner.h"

#include <chrysopolis/pool_control.h>
#include <chrysopolis/worker_identity.h>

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
} runtime_pool_call;

typedef struct {
  chryso_pool_result result;
  /* True exactly when result is ok. */
  bool notify;
  /* base + slot, meaningful only when notify. */
  uint16_t channel;
  /* The round after the decision: the page's on a refusal, 0 when no page
   * was read. */
  uint64_t round;
} runtime_pool_decision;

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
