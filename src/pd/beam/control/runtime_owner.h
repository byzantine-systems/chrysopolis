#ifndef CHRYSOPOLIS_RUNTIME_OWNER_H
#define CHRYSOPOLIS_RUNTIME_OWNER_H 1

/*
 * The single-opener protocol shared by /dev/chrysoctl and the command side
 * of /dev/chrysopool. A device opened once at a time takes one record per
 * write, answers it, and hands out the answer on the next read. Pure: the
 * devices own their records, storage and errno mapping.
 *
 * Transitions (an admitted event's device action picks the next phase):
 *
 *   phase \ event | open    | write     | reply        | read     | close
 *   closed        | admit   | not_owner | not_owner    | not_owner| not_owner
 *   idle          | busy    | admit     | out_of_order | no_reply | admit
 *   calling       | busy    | busy      | admit        | busy     | admit
 *   reply_ready   | busy    | busy      | out_of_order | admit    | admit
 *
 * Outside closed, every event but open must come from the owner's fd, else
 * not_owner. A phase outside the enum is out_of_order.
 */
#include <stdint.h>

typedef enum : uint8_t {
  /* Zero, so a BEAM restart's zeroed .bss is closed. */
  runtime_owner_closed = 0,
  runtime_owner_idle,
  runtime_owner_calling,
  runtime_owner_reply_ready,
} runtime_owner_phase;

typedef enum : uint8_t {
  runtime_owner_ev_open,
  runtime_owner_ev_write,
  runtime_owner_ev_reply,
  runtime_owner_ev_read,
  runtime_owner_ev_close,
} runtime_owner_event;

typedef enum : uint8_t {
  runtime_owner_admitted,
  runtime_owner_busy,
  runtime_owner_no_reply,
  runtime_owner_not_owner,
  runtime_owner_out_of_order,
} runtime_owner_verdict;

/* The table's cell for event from fd, against an owner in phase holding
 * owner_fd. Nothing changes: the device applies its own action. */
[[__nodiscard__]] runtime_owner_verdict
runtime_owner_admit(runtime_owner_phase phase, int owner_fd, int fd,
                    runtime_owner_event event);

#endif
