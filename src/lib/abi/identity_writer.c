#include "identity_writer.h"

#include <chrysopolis/orchestrator_abi.h>

#include <stdatomic.h>
#include <stddef.h>
#include <string.h>

/* The header is built as a native struct and its bytes are the wire format,
 * which is little-endian (the checker reads it with chryso_abi_load_*le). A
 * big-endian target must not build rather than write pages no worker reads. */
static_assert(__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__,
              "identity pages are little-endian, add byte swapping");

/* The seal covers magic through crc32, with crc32 read as zero. Generation
 * must sit inside it, or a page could change generation and keep its seal. */
static constexpr size_t crc_at = offsetof(chryso_worker_identity_header, crc32);
static constexpr size_t body_size = crc_at + sizeof(uint32_t);
static_assert(offsetof(chryso_worker_identity_header, generation) +
                      sizeof(uint64_t) <=
                  crc_at,
              "the seal covers the generation");
static_assert(offsetof(chryso_worker_identity_header, desired) == body_size,
              "desired follows the sealed body");

void identity_seal(uint8_t page[static sizeof(chryso_worker_identity_header)]) {
  memset(page + crc_at, 0, sizeof(uint32_t));
  const uint32_t crc = chryso_abi_crc32(page, body_size);
  for (size_t i = 0; i < sizeof(uint32_t); i++) {
    page[crc_at + i] = (uint8_t)(crc >> (8 * i));
  }
}

identity_write_result identity_write(chryso_worker_identity *page,
                                     identity_assignment assignment,
                                     unsigned int slots,
                                     unsigned int small_count) {
  if (assignment.slot >= slots) {
    return identity_write_bad_slot;
  }
  if (assignment.generation == 0) {
    return identity_write_zero_generation;
  }
  /* Built and sealed privately. The empty initializer zeroes every byte,
   * padding and the atomic members included, so the CRC sees only the
   * fields set here. */
  chryso_worker_identity_header h = {};
  h.magic = chryso_magic_worker_identity;
  h.abi_version = chryso_abi_version;
  h.slot = assignment.slot;
  h.class = assignment.slot < small_count ? 0 : 1;
  h.generation = assignment.generation;
  h.workload_ref = assignment.workload_ref;
  identity_seal((uint8_t *)&h);

  memcpy(page, &h, body_size);
  page->header.desired = chryso_slot_desired_run;
  atomic_store_explicit(&page->header.completion_ack, 0, memory_order_relaxed);
  atomic_store_explicit(&page->header.round, 0, memory_order_relaxed);
  memset(page->header.reserved, 0, sizeof page->header.reserved);
  memset(page->reserved_tail, 0, sizeof page->reserved_tail);
  /* The worker reads this page only after Root starts the slot, which the
   * caller asks for next. The fence keeps every store above before that
   * request, whatever the call's own asm promises. */
  atomic_thread_fence(memory_order_release);
  return identity_write_ok;
}
