/* Bounded copy and judgement of one worker's status page. The byte-level
 * rules are the generated checker's, so this reader, the Erlang codec and the
 * golden vectors agree on every verdict.
 *
 * The payload memcpy is a plain read of memory the worker writes. It is not a
 * data race only because the one-core image never runs the worker and the
 * BEAM at once: a worker can preempt a copy, never interleave with it on
 * another core, and the sequence bracket rejects any copy a write overlapped.
 */
#include "worker_status_reader.h"

#include <stdatomic.h>
#include <string.h>

static_assert(sizeof(chryso_worker_status) == 4096);

static bool all_zero(const chryso_worker_status *page) {
  const uint8_t *bytes = (const uint8_t *)page;
  for (size_t i = 0; i < sizeof(*page); i++) {
    if (bytes[i] != 0) {
      return false;
    }
  }
  return true;
}

[[nodiscard]] bool worker_status_copy_begin(const chryso_worker_status *shared,
                                            chryso_worker_status *scratch,
                                            uint64_t *seq) {
  const uint64_t before =
      atomic_load_explicit(&shared->header.status_seq, memory_order_acquire);
  if ((before & 1u) != 0) {
    return false;
  }
  memcpy(scratch, shared, sizeof(*scratch));
  *seq = before;
  return true;
}

[[nodiscard]] worker_status_read_result
worker_status_copy_finish(const chryso_worker_status *shared,
                          const chryso_worker_status *scratch,
                          chryso_worker_status *output, uint64_t seq) {
  atomic_thread_fence(memory_order_acquire);
  const uint64_t after =
      atomic_load_explicit(&shared->header.status_seq, memory_order_relaxed);
  if (after != seq) {
    return worker_status_read_torn;
  }
  /* The copied sequence must match the bracketing reads too. */
  const uint64_t copied =
      atomic_load_explicit(&scratch->header.status_seq, memory_order_relaxed);
  if (copied != seq) {
    return worker_status_read_invalid;
  }
  if (seq == 0) {
    /* No writer leaves bytes behind a zero sequence: its first store is the
     * odd one. */
    if (!all_zero(scratch)) {
      return worker_status_read_invalid;
    }
    memcpy(output, scratch, sizeof(*output));
    return worker_status_read_dormant;
  }
  if (chryso_check_worker_status((const uint8_t *)scratch, sizeof(*scratch)) !=
      chryso_abi_reject_ok) {
    return worker_status_read_invalid;
  }
  memcpy(output, scratch, sizeof(*output));
  return worker_status_read_ok;
}

[[nodiscard]] worker_status_read_result
worker_status_read(const chryso_worker_status *shared,
                   chryso_worker_status *scratch, chryso_worker_status *output,
                   size_t len, unsigned int attempts) {
  if (shared == nullptr || scratch == nullptr || output == nullptr ||
      scratch == output || scratch == shared || output == shared ||
      len != sizeof(*scratch)) {
    return worker_status_read_size;
  }
  for (unsigned int i = 0; i < attempts; i++) {
    uint64_t seq = 0;
    if (!worker_status_copy_begin(shared, scratch, &seq)) {
      continue;
    }
    const worker_status_read_result result =
        worker_status_copy_finish(shared, scratch, output, seq);
    if (result != worker_status_read_torn) {
      return result;
    }
  }
  return worker_status_read_torn;
}

void worker_status_mark_torn(chryso_worker_status *page) {
  memset(page, 0, sizeof(*page));
  /* The checker ranks magic and version ahead of torn, so a zero page with
   * an odd sequence would read as a bad magic. Valid magic and version make
   * the odd sequence the first rule that fails. */
  page->header.magic = chryso_magic_worker_status;
  page->header.abi_version = chryso_abi_version;
  atomic_store_explicit(&page->header.status_seq, 1, memory_order_relaxed);
}
