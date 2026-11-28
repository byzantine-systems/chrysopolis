#ifndef CHRYSOPOLIS_LIB_ABI_WORKER_STATUS_READER_H
#define CHRYSOPOLIS_LIB_ABI_WORKER_STATUS_READER_H 1

/* Reader side of a worker slot's status page, in the shape of
 * root_status_reader.h. It depends only on the generated wire contract, so
 * beam_server links it without any worker code.
 *
 * The observation is a verdict plus the bytes handed out:
 *   ok        a stable even sequence and a page the generated checker accepts
 *   dormant   sequence 0 and an all-zero page: the slot never published
 *   torn      no stable even sequence within the attempts
 *   invalid   a stable copy the checker rejects, or sequence 0 over nonzero
 *             bytes (no writer leaves that)
 *
 * Laws (tests/host/lib/abi/suite_worker_status_reader.c), each killed by the
 * planted defect beside it on a copy:
 * - a copy reported ok equals a page some publication left (finish skips
 *   the sequence recheck)
 * - a never-written page is dormant, never torn or invalid (sequence 0
 *   treated as torn, as Root's reader does)
 * - a page torn on every attempt is reported torn, and
 *   worker_status_mark_torn leaves bytes every decoder reads as torn (torn
 *   page handed out as zeros)
 * - a stable page the checker rejects is invalid, never dormant (a
 *   sequence-0 page with junk accepted as dormant) */
#include <chrysopolis/worker_status.h>

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef enum : uint8_t {
  worker_status_read_ok,
  worker_status_read_dormant,
  worker_status_read_torn,
  worker_status_read_invalid,
  /* Bad buffers or length; nothing was read. */
  worker_status_read_size,
} worker_status_read_result;

/* One attempt, split so a test can act as the writer between the halves.
 * begin copies the page into scratch when its sequence is even (0 included)
 * and returns false otherwise. finish rereads the sequence and judges the
 * copy, writing output only for ok and dormant. Unchecked: null or
 * overlapping buffers are undefined behavior. */
[[__nodiscard__]] bool
worker_status_copy_begin(const chryso_worker_status *shared,
                         chryso_worker_status *scratch, uint64_t *seq);
[[__nodiscard__]] worker_status_read_result
worker_status_copy_finish(const chryso_worker_status *shared,
                          const chryso_worker_status *scratch,
                          chryso_worker_status *output, uint64_t seq);

/* Up to `attempts` copies; zero attempts is torn. Returns size, reading
 * nothing, for a null or aliased buffer or len != sizeof(page). output is
 * written only for ok and dormant. */
[[__nodiscard__]] worker_status_read_result
worker_status_read(const chryso_worker_status *shared,
                   chryso_worker_status *scratch, chryso_worker_status *output,
                   size_t len, unsigned int attempts);

/* Fills page with the in-band form of torn: a valid magic and version, an odd
 * sequence and zeros elsewhere. Every decoder that follows the generated
 * checker's precedence (the C checker, the Erlang codec) then reports torn,
 * and none mistakes the slot for a dormant one. page must be non-null. */
void worker_status_mark_torn(chryso_worker_status *page);

#endif
