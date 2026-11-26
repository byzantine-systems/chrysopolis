#include "journal.h"

#include <chrysopolis/orchestrator_abi.h>

#include <stdatomic.h>

static constexpr uint64_t capacity = chryso_journal_capacity;
static_assert(journal_work_reserve < chryso_journal_capacity,
              "work must be able to publish at least one entry");

static uint64_t magic_of(journal_kind kind) {
  return kind == journal_requests ? chryso_magic_request
                                  : chryso_magic_completion;
}

static chryso_abi_reject check_header(journal_kind kind,
                                      const chryso_journal_page *page) {
  const uint8_t *bytes = (const uint8_t *)page;
  return kind == journal_requests
             ? chryso_check_request_journal_header(bytes, sizeof(*page))
             : chryso_check_completion_journal_header(bytes, sizeof(*page));
}

static chryso_abi_reject check_entry(journal_kind kind,
                                     const chryso_journal_page *page,
                                     uint64_t sequence) {
  const uint8_t *bytes = (const uint8_t *)page;
  return kind == journal_requests
             ? chryso_check_request_journal_entry(bytes, sizeof(*page),
                                                  sequence)
             : chryso_check_completion_journal_entry(bytes, sizeof(*page),
                                                     sequence);
}

/* worker.elf is built without libc headers, so the journal has no string.h
 * to call memcpy or memset from, and takes no libc dependency, as Root's
 * freestanding helpers (status.c, command.c). Zig's compiler_rt does supply
 * memcpy and memset for copies the compiler emits itself (worker.c's state
 * reset is one), so those link. The volatile destination keeps these loops
 * as written: byte by byte, in order. */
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

static size_t slot_of(uint64_t sequence) {
  return (size_t)((sequence - 1u) % capacity);
}

void journal_reset(chryso_journal_page *page, journal_kind kind, uint16_t slot,
                   uint64_t generation) {
  clear_bytes(page->entries, sizeof page->entries);
  clear_bytes(page->header.reserved, sizeof page->header.reserved);
  page->header.magic = magic_of(kind);
  page->header.abi_version = chryso_abi_version;
  page->header.slot = slot;
  page->header.reserved0 = 0;
  page->header.generation = generation;
  page->header.capacity = (uint32_t)capacity;
  page->header.entry_size = (uint32_t)sizeof(chryso_journal_entry);
  atomic_store_explicit(&page->header.published_seq, 0, memory_order_release);
}

uint64_t journal_head(const chryso_journal_page *page) {
  return atomic_load_explicit(&page->header.published_seq,
                              memory_order_acquire);
}

journal_result journal_publish(chryso_journal_page *page, uint64_t acked,
                               const journal_item *item, unsigned int reserve) {
  const uint64_t head =
      atomic_load_explicit(&page->header.published_seq, memory_order_relaxed);
  if (acked > head || head - acked > capacity) {
    return journal_corrupt;
  }
  if (head == UINT64_MAX) {
    return journal_exhausted;
  }
  if (head - acked + reserve >= capacity) {
    return journal_full;
  }
  if (item->payload_length >
      sizeof(((chryso_journal_entry *)nullptr)->payload)) {
    return journal_invalid;
  }
  const uint64_t next = head + 1u;
  chryso_journal_entry entry;
  clear_bytes(&entry, sizeof entry);
  entry.generation = page->header.generation;
  entry.sequence = next;
  entry.request_id = item->request_id;
  entry.workload_id = item->workload_id;
  entry.deadline_ticks = item->deadline_ticks;
  entry.kind = item->kind;
  entry.status = item->status;
  entry.payload_length = item->payload_length;
  if (item->payload_length > 0) {
    copy_bytes(entry.payload, item->payload, item->payload_length);
  }
  chryso_journal_entry *slot = &page->entries[slot_of(next)];
  copy_bytes(slot, &entry, sizeof entry);
  /* The producer holds itself to the consumer's checker: an entry the
   * consumer would refuse is never published. Its slot held an entry
   * already taken, so clearing it loses nothing. */
  const journal_kind kind = page->header.magic == chryso_magic_request
                                ? journal_requests
                                : journal_completions;
  if (check_entry(kind, page, next) != chryso_abi_reject_ok) {
    clear_bytes(slot, sizeof *slot);
    return journal_invalid;
  }
  atomic_store_explicit(&page->header.published_seq, next,
                        memory_order_release);
  return journal_ok;
}

journal_result journal_take(const chryso_journal_page *shared,
                            journal_kind kind, uint64_t generation,
                            uint64_t acked, chryso_journal_page *scratch,
                            chryso_journal_entry *out) {
  const uint64_t head = journal_head(shared);
  if (acked > head || head - acked > capacity) {
    return journal_corrupt;
  }
  if (head == acked) {
    return journal_empty;
  }
  const uint64_t sequence = acked + 1u;
  const size_t slot = slot_of(sequence);
  /* The header and the one entry, never the shared head word as a plain
   * read: the copy's head is the value acquire-loaded above. */
  copy_bytes(&scratch->header, &shared->header,
             offsetof(chryso_journal_header, published_seq));
  copy_bytes((uint8_t *)&scratch->header +
                 offsetof(chryso_journal_header, capacity),
             (const uint8_t *)&shared->header +
                 offsetof(chryso_journal_header, capacity),
             sizeof(chryso_journal_header) -
                 offsetof(chryso_journal_header, capacity));
  atomic_store_explicit(&scratch->header.published_seq, head,
                        memory_order_relaxed);
  copy_bytes(&scratch->entries[slot], &shared->entries[slot],
             sizeof(chryso_journal_entry));
  if (check_header(kind, scratch) != chryso_abi_reject_ok) {
    return journal_invalid;
  }
  if (scratch->header.generation != generation) {
    return journal_stale;
  }
  switch (check_entry(kind, scratch, sequence)) {
  case chryso_abi_reject_ok:
    break;
  case chryso_abi_reject_torn:
    /* Credit keeps every entry up to the head whole, so an entry that is
     * not the one its sequence names is the producer breaking the rule. */
    return journal_corrupt;
  default:
    return journal_invalid;
  }
  copy_bytes(out, &scratch->entries[slot], sizeof *out);
  return journal_ok;
}
