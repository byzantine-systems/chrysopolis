#ifndef CHRYSOPOLIS_WORKER_NATIVE_IDENTITY_GATE_H
#define CHRYSOPOLIS_WORKER_NATIVE_IDENTITY_GATE_H 1

/* A worker slot's identity gate. Pure: no globals, allocation, logging or
 * Microkit calls, so worker.elf links it and tests/host runs it.
 *
 * The worker learns its slot from microkit_name, which the Microkit tool
 * patches per PD ("worker<k>"), and its class from the slot (the small slots
 * come first). It then checks a private copy of its identity page against
 * both with the generated checker, before it touches a queue or its heap.
 *
 * Laws (suite_identity_gate.c), each killed by the planted defect beside
 * it on a copy:
 * - a page the BEAM never wrote (an all-zero body) is dormant, never
 *   invalid (a zero page reported failed)
 * - a page is valid only when the generated checker accepts it and its
 *   slot and class are this PD's (slot cross-check skipped; class skipped)
 * - every rejection names its first failing rule as a fail reason, and
 *   generation 0 is never valid (generation 0 reported as a checksum failure)
 * - slot names parse only as "worker<k>", k below the slot count, no
 *   leading zero (prefix match alone) */
#include <chrysopolis/worker_identity.h>

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef enum : uint8_t {
  /* The BEAM never assigned this slot: stay dormant, write nothing. */
  worker_identity_dormant,
  worker_identity_valid,
  /* Assigned, but wrong: publish failed with the reason. */
  worker_identity_invalid,
} worker_identity_kind;

typedef struct {
  worker_identity_kind kind;
  /* chryso_worker_fail_reason_none unless kind is invalid. */
  chryso_worker_fail_reason reason;
} worker_identity_verdict;

/* The slot named by name ("worker<k>", NUL-terminated within cap bytes, k in
 * decimal with no leading zero, k < slots). False for anything else, and
 * *slot is then left alone. name and slot must be non-null. */
[[__nodiscard__]] bool worker_slot_of_name(const char *name, size_t cap,
                                           unsigned int slots, uint16_t *slot);

/* The class of a slot: 0 for the first small_count slots, 1 after them. */
[[__nodiscard__]] uint16_t worker_class_of(uint16_t slot,
                                           unsigned int small_count);

/* Judges a private copy of the identity page for the slot and class this PD
 * is. page must point at sizeof(chryso_worker_identity) bytes. */
[[__nodiscard__]] worker_identity_verdict
worker_identity_check(const uint8_t page[static sizeof(chryso_worker_identity)],
                      uint16_t slot, uint16_t klass);

#endif
