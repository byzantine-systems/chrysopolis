/* The identity gate. The byte-level rules (magic, version, generation, CRC,
 * reserved bytes, the desired state) are the generated checker's, shared with
 * the BEAM's codec and the golden vectors. This unit adds only what the
 * worker alone knows: which slot and class it is. */
#include "identity_gate.h"

static constexpr char slot_prefix[] = "worker";
/* The body ends where the words the BEAM changes at run time begin, as
 * identity_body_size in orchestrator_abi.zig. */
static constexpr size_t body_size =
    offsetof(chryso_worker_identity_header, desired);
static_assert(body_size == 36);
static constexpr size_t prefix_len = sizeof(slot_prefix) - 1;

/* The readiness smoke's negative control (pool-image-nc) drops the slot
 * cross-check above, so a page naming another slot is accepted. The marker
 * lets pool-nc-absent prove no shipped worker.elf was built this way. retain
 * keeps it through the linker's section GC, which worker.elf runs. */
#ifdef WORKER_SKIP_SLOT_CHECK
[[__gnu__::__used__,
  __gnu__::__retain__]] const char chryso_worker_skip_slot_check[] =
    "worker-skip-slot-check";
#endif

bool worker_slot_of_name(const char *name, size_t cap, unsigned int slots,
                         uint16_t *slot) {
  for (size_t i = 0; i < prefix_len; i++) {
    if (i >= cap || name[i] != slot_prefix[i]) {
      return false;
    }
  }
  unsigned int value = 0;
  size_t digits = 0;
  for (size_t i = prefix_len; i < cap && name[i] != '\0'; i++) {
    const char c = name[i];
    if (c < '0' || c > '9' || (digits == 1 && value == 0)) {
      return false;
    }
    /* slots is at most a few dozen, so a value at or past it ends the parse
     * long before it could wrap. */
    value = value * 10u + (unsigned int)(c - '0');
    digits++;
    if (value >= slots) {
      return false;
    }
  }
  /* Unterminated within cap, or no digits at all. */
  if (digits == 0 || prefix_len + digits >= cap) {
    return false;
  }
  *slot = (uint16_t)value;
  return true;
}

uint16_t worker_class_of(uint16_t slot, unsigned int small_count) {
  return slot < small_count ? 0 : 1;
}

/* The first failing byte-level rule, as the status page names it. No
 * default, so a new rejection class breaks the build here. */
static chryso_worker_fail_reason reason_of(chryso_abi_reject reject) {
  switch (reject) {
  case chryso_abi_reject_ok:
    return chryso_worker_fail_reason_none;
  case chryso_abi_reject_size:
  case chryso_abi_reject_magic:
    return chryso_worker_fail_reason_identity_magic;
  case chryso_abi_reject_version:
    return chryso_worker_fail_reason_identity_version;
  case chryso_abi_reject_torn:
    return chryso_worker_fail_reason_identity_generation;
  case chryso_abi_reject_checksum:
    return chryso_worker_fail_reason_identity_checksum;
  case chryso_abi_reject_reserved:
    return chryso_worker_fail_reason_identity_reserved;
  case chryso_abi_reject_unknown_kind:
  case chryso_abi_reject_range:
    return chryso_worker_fail_reason_identity_desired;
  }
  return chryso_worker_fail_reason_identity_magic;
}

worker_identity_verdict
worker_identity_check(const uint8_t page[static sizeof(chryso_worker_identity)],
                      uint16_t slot, uint16_t klass) {
  bool written = false;
  for (size_t i = 0; i < body_size; i++) {
    written |= page[i] != 0;
  }
  if (!written) {
    return (worker_identity_verdict){.kind = worker_identity_dormant};
  }
  const chryso_abi_reject reject =
      chryso_check_worker_identity(page, sizeof(chryso_worker_identity));
  chryso_worker_fail_reason reason = reason_of(reject);
  if (reason == chryso_worker_fail_reason_none) {
    const uint16_t page_slot = chryso_abi_load_u16le(
        page + offsetof(chryso_worker_identity_header, slot));
    const uint16_t page_class = chryso_abi_load_u16le(
        page + offsetof(chryso_worker_identity_header, class));
#ifndef WORKER_SKIP_SLOT_CHECK
    if (page_slot != slot) {
      reason = chryso_worker_fail_reason_identity_slot;
    } else
#else
    (void)page_slot;
#endif
        if (page_class != klass) {
      reason = chryso_worker_fail_reason_identity_class;
    }
  }
  if (reason != chryso_worker_fail_reason_none) {
    return (worker_identity_verdict){.kind = worker_identity_invalid,
                                     .reason = reason};
  }
  return (worker_identity_verdict){.kind = worker_identity_valid};
}
