/* The boot machine as a table, and the status page's seqlock writer. The
 * one-core image serializes the worker and its readers, as for Root's page;
 * the atomics order the compiler's stores, and the reader retries on an odd
 * or changed sequence. */
#include "boot_machine.h"

#include <stdatomic.h>
#include <stdckdint.h>

static constexpr size_t phase_count = chryso_worker_phase_drained + 1;
static constexpr size_t event_count = worker_boot_drain_done + 1;

/* next[phase][event]; unset (0) means the event is refused in that phase. */
static constexpr chryso_worker_phase next[phase_count][event_count] = {
    [chryso_worker_phase_booting] =
        {
            [worker_boot_identity_valid] = chryso_worker_phase_scrubbing,
            [worker_boot_identity_bad] = chryso_worker_phase_failed,
        },
    [chryso_worker_phase_scrubbing] =
        {
            [worker_boot_scrubbed] = chryso_worker_phase_reconciling,
        },
    [chryso_worker_phase_reconciling] =
        {
            [worker_boot_reconciled] = chryso_worker_phase_ready,
            [worker_boot_journal_bad] = chryso_worker_phase_failed,
        },
    [chryso_worker_phase_ready] =
        {
            [worker_boot_journal_bad] = chryso_worker_phase_failed,
            [worker_boot_drain_started] = chryso_worker_phase_draining,
        },
    [chryso_worker_phase_draining] =
        {
            [worker_boot_drain_done] = chryso_worker_phase_drained,
            [worker_boot_journal_bad] = chryso_worker_phase_failed,
        },
    [chryso_worker_phase_drained] =
        {
            [worker_boot_journal_bad] = chryso_worker_phase_failed,
        },
};

worker_boot worker_boot_new(size_t heap_words) {
  return (worker_boot){
      .phase = chryso_worker_phase_booting,
      .reason = chryso_worker_fail_reason_none,
      .heap_words = heap_words,
  };
}

bool worker_boot_apply(worker_boot *b, worker_boot_event event,
                       chryso_worker_fail_reason reason) {
  if ((size_t)b->phase >= phase_count || (size_t)event >= event_count) {
    return false;
  }
  const chryso_worker_phase to = next[b->phase][event];
  if (to == chryso_worker_phase_unset) {
    return false;
  }
  if (event == worker_boot_scrubbed && b->scrubbed != b->heap_words) {
    return false;
  }
  b->phase = to;
  if (event == worker_boot_identity_bad || event == worker_boot_journal_bad) {
    b->reason = reason;
  }
  return true;
}

size_t worker_boot_scrub(worker_boot *b, volatile uint64_t *heap,
                         size_t chunk_words) {
  if (b->phase != chryso_worker_phase_scrubbing) {
    return b->heap_words - b->scrubbed;
  }
  const size_t left = b->heap_words - b->scrubbed;
  const size_t n = chunk_words < left ? chunk_words : left;
  /* Volatile stores: the compiler may not turn this into a memset call,
   * which a libc-free PD cannot link, nor drop it as dead. */
  for (size_t i = 0; i < n; i++) {
    heap[b->scrubbed + i] = 0;
  }
  b->scrubbed += n;
  return b->heap_words - b->scrubbed;
}

/* The header fields one publication sets. Plain stores, ordered by the
 * caller's release fences. */
static void write_header(chryso_worker_status *page, const worker_boot *b,
                         const worker_status_fields *f) {
  chryso_worker_status_header *h = &page->header;
  h->magic = chryso_magic_worker_status;
  h->abi_version = chryso_abi_version;
  h->slot = f->slot;
  h->class = f->klass;
  h->generation = f->generation;
  h->phase = b->phase;
  h->health = b->phase == chryso_worker_phase_ready
                  ? chryso_worker_health_healthy
                  : chryso_worker_health_unknown;
  h->round_echo = f->round_echo;
  h->heartbeat_ticks = f->heartbeat_ticks;
  h->accepted_count = f->accepted_count;
  h->completed_count = f->completed_count;
  h->failed_count = f->failed_count;
  h->queue_depth = f->queue_depth;
  uint64_t progress = 0;
  if (ckd_add(&progress, (uint64_t)b->scrubbed, f->work_progress)) {
    progress = UINT64_MAX;
  }
  h->progress = progress;
  h->fail_reason = b->reason;
  h->identity_crc32 = f->identity_crc32;
  atomic_store_explicit(&h->request_ack, f->request_ack, memory_order_release);
}

/* The two instants a reader can trust: just before the opening store and
 * just after the closing one. A host test names a function here with
 * -DWORKER_STATUS_OBSERVE=<name> to see the page at both, in its own thread,
 * so the order of the stores is checked with no second thread. Every other
 * build leaves it empty. */
#ifdef WORKER_STATUS_OBSERVE
void WORKER_STATUS_OBSERVE(const chryso_worker_status *page);
#define status_observe(page) WORKER_STATUS_OBSERVE(page)
#else
#define status_observe(page) ((void)0)
#endif

/* Opens a write: status_seq to the next odd value after the current even
 * one (an odd value is a write this incarnation never finished, rounded up).
 * False when closing it would wrap. */
static bool open_write(chryso_worker_status *page, uint64_t *base) {
  const uint64_t seq =
      atomic_load_explicit(&page->header.status_seq, memory_order_relaxed);
  *base = seq + (seq & 1u);
  if (*base > UINT64_MAX - 2) {
    return false;
  }
  status_observe(page);
  atomic_store_explicit(&page->header.status_seq, *base + 1,
                        memory_order_relaxed);
  atomic_thread_fence(memory_order_release);
  return true;
}

static void close_write(chryso_worker_status *page, uint64_t base) {
  atomic_store_explicit(&page->header.status_seq, base + 2,
                        memory_order_release);
  status_observe(page);
}

bool worker_status_publish(chryso_worker_status *page, const worker_boot *b,
                           const worker_status_fields *f) {
  uint64_t base = 0;
  if (!open_write(page, &base)) {
    return false;
  }
  write_header(page, b, f);
  close_write(page, base);
  return true;
}

bool worker_status_begin(chryso_worker_status *page, const worker_boot *b,
                         const worker_status_fields *f) {
  uint64_t base = 0;
  if (!open_write(page, &base)) {
    return false;
  }
  /* Everything but status_seq, so counters and reserved bytes of the last
   * incarnation are gone before this one's header lands. */
  constexpr size_t seq_at = offsetof(chryso_worker_status, header.status_seq);
  constexpr size_t seq_end = seq_at + sizeof(page->header.status_seq);
  volatile uint8_t *bytes = (volatile uint8_t *)page;
  for (size_t i = 0; i < sizeof(*page); i++) {
    if (i < seq_at || i >= seq_end) {
      bytes[i] = 0;
    }
  }
  write_header(page, b, f);
  close_write(page, base);
  return true;
}
